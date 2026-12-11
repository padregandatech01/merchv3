-- IX02: replace single-item proof cardinalities with order-line transaction grain.
-- Classroom only; no business rows are deleted.
do $$begin
 if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'wrong environment';end if;
 if exists(select 1 from loxada_merch.customer_order) then raise exception 'migration requires explicit historical backfill';end if;
end$$;
alter table loxada_merch.quote alter column offer_id drop not null, alter column quantity drop not null, alter column unit_minor drop not null;
alter table loxada_merch.quote add constraint quote_legacy_or_cart check ((offer_id is null and quantity is null and unit_minor is null) or (offer_id is not null and quantity is not null and unit_minor is not null));
create table loxada_merch.cart_line(buyer_id uuid not null references loxada_merch.account(id),sku_id uuid not null references loxada_merch.sku(id),offer_id uuid not null references loxada_merch.offer(id),quantity bigint not null check(quantity between 1 and 1000),primary key(buyer_id,sku_id));
create table loxada_merch.quote_line(quote_id uuid not null references loxada_merch.quote(id),sku_id uuid not null references loxada_merch.sku(id),offer_id uuid not null references loxada_merch.offer(id),quantity bigint not null check(quantity between 1 and 1000),unit_minor bigint not null check(unit_minor>0),primary key(quote_id,sku_id));
alter table loxada_merch.order_line drop constraint order_line_order_id_key,add unique(order_id,sku_id);
alter table loxada_merch.stock_claim drop constraint stock_claim_pkey,add primary key(order_id,sku_id),add foreign key(order_id,sku_id) references loxada_merch.order_line(order_id,sku_id);
alter table loxada_merch.stock_movement drop constraint stock_movement_shipment_id_key,add unique(shipment_id,sku_id);
alter table loxada_merch.obligation drop constraint obligation_order_id_kind_key,add column order_line_id uuid references loxada_merch.order_line(id),add constraint obligation_line_kind check ((kind='item' and order_line_id is not null) or (kind='shipping' and order_line_id is null));
create unique index obligation_item_once on loxada_merch.obligation(order_line_id) where kind='item';
create unique index obligation_shipping_once on loxada_merch.obligation(order_id) where kind='shipping';
create table loxada_merch.shipment_line(id uuid primary key default gen_random_uuid(),shipment_id uuid not null references loxada_merch.shipment(id),order_line_id uuid not null unique references loxada_merch.order_line(id),quantity bigint not null check(quantity>0));
alter table loxada_merch.cart_line enable row level security;
alter table loxada_merch.quote_line enable row level security;
alter table loxada_merch.shipment_line enable row level security;
revoke all on loxada_merch.cart_line,loxada_merch.quote_line,loxada_merch.shipment_line from public,anon,authenticated,service_role;
alter table loxada_merch.checkout_config add column reservation_minutes integer check(reservation_minutes between 1 and 1440),add column quote_minutes integer check(quote_minutes between 1 and 1440);
create or replace function loxada_merch.accept_checkout(p_actor uuid,p_quote uuid,p_key text) returns uuid language plpgsql set search_path=pg_catalog,loxada_merch as $$
declare q quote; existing customer_order; r record; result uuid; line_id uuid; net bigint; total bigint; duration integer;
begin
 perform loxada_merch.require_actor(p_actor,'buyer');
 if p_key is null or length(trim(p_key)) not between 1 and 128 then raise exception 'invalid operation key';end if;
 select * into strict q from quote where id=p_quote and buyer_id=p_actor for update;
 select * into existing from customer_order where buyer_id=p_actor and operation_key=p_key;
 if found then if existing.quote_id<>p_quote then raise exception 'checkout key conflict';end if;return existing.id;end if;
 if q.expires_at<=clock_timestamp() then raise exception 'quote expired';end if;
 select reservation_minutes into duration from checkout_config where singleton;
 if duration is null then raise exception 'reservation configuration required';end if;
 if q.offer_id is not null then
  insert into quote_line select q.id,o.sku_id,o.id,q.quantity,q.unit_minor from offer o where o.id=q.offer_id on conflict do nothing;
 end if;
 select sum(quantity*unit_minor) into total from quote_line where quote_id=q.id;
 if total is null then raise exception 'empty quote';end if;
 -- Acquire all offer and stock locks in deterministic SKU order, revalidate each line.
 for r in select ql.*,o.effective_from,o.effective_to,o.unit_minor current_price,o.sku_id current_sku from quote_line ql join offer o on o.id=ql.offer_id where ql.quote_id=q.id order by ql.sku_id for share of o loop
  if r.current_sku<>r.sku_id or r.current_price<>r.unit_minor or r.effective_from>clock_timestamp() or (r.effective_to is not null and r.effective_to<=clock_timestamp()) then raise exception 'offer changed';end if;
  update stock set reserved=reserved+r.quantity where sku_id=r.sku_id and on_hand-reserved-allocated>=r.quantity;
  if not found then raise exception 'insufficient stock';end if;
 end loop;
 insert into customer_order(quote_id,buyer_id,operation_key,expires_at,shipping_minor,total_minor,currency,delivery_snapshot,state)
 values(q.id,p_actor,p_key,clock_timestamp()+make_interval(mins=>duration),q.shipping_minor,total+q.shipping_minor,'PHP',q.delivery_snapshot,'awaiting_payment') returning id into result;
 for r in select * from quote_line where quote_id=q.id order by sku_id loop
  net:=r.quantity*r.unit_minor;
  insert into order_line(order_id,sku_id,offer_id,quantity,unit_minor) values(result,r.sku_id,r.offer_id,r.quantity,r.unit_minor) returning id into line_id;
  insert into stock_claim values(result,r.sku_id,r.quantity,'reserved');
  insert into obligation(order_id,kind,amount_minor,order_line_id) values(result,'item',net,line_id);
  insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('order.line.accepted','order_line',line_id,'accept:'||line_id,jsonb_build_object('order_id',result::text,'customer_key',p_actor::text,'sku_id',r.sku_id::text,'offer_version_id',r.offer_id::text,'quantity',r.quantity::text,'unit','each','net_minor',net::text,'currency','PHP'));
 end loop;
 if q.shipping_minor>0 then insert into obligation(order_id,kind,amount_minor) values(result,'shipping',q.shipping_minor);end if;
 -- Remove only the accepted, unchanged cart quantities; other cart edits survive.
 delete from cart_line c using quote_line ql where ql.quote_id=q.id and c.buyer_id=p_actor and c.sku_id=ql.sku_id and c.offer_id=ql.offer_id and c.quantity=ql.quantity;
 return result;
end$$;
create or replace function loxada_merch.confirm_sandbox_charge(p_order uuid,p_effect text,p_amount bigint) returns uuid language plpgsql set search_path=pg_catalog,loxada_merch as $$
declare o customer_order;c stock_claim;m money_event;result uuid;
begin
 select * into strict o from customer_order where id=p_order for update;
 select * into m from money_event where provider_account_key='classroom-sandbox' and provider_effect_id=p_effect;
 if found then if (m.order_id,m.signed_minor) is distinct from (p_order,p_amount) then raise exception 'provider effect conflict';end if;return m.id;end if;
 if o.state<>'awaiting_payment' or o.expires_at<=clock_timestamp() or o.total_minor<>p_amount then raise exception 'charge requires reconciliation';end if;
 for c in select * from stock_claim where order_id=p_order order by sku_id for update loop
  if c.state<>'reserved' then raise exception 'claim not reserved';end if;
  update stock set reserved=reserved-c.quantity,allocated=allocated+c.quantity where sku_id=c.sku_id;
 end loop;
 update stock_claim set state='allocated' where order_id=p_order;
 insert into money_event(provider_account_key,provider_effect_id,order_id,signed_minor,currency) values('classroom-sandbox',p_effect,p_order,p_amount,'PHP') returning id into result;
 insert into money_allocation select result,id,amount_minor from obligation where order_id=p_order;
 if (select sum(amount_minor) from money_allocation where event_id=result) is distinct from p_amount then raise exception 'allocation mismatch';end if;
 update customer_order set state='paid' where id=p_order;
 insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('money.verified','money_event',result,'money:'||result,jsonb_build_object('provider_account_key','classroom-sandbox','provider_effect_id',p_effect,'kind','charge','signed_minor',p_amount::text,'currency','PHP'));
 return result;
end$$;
create or replace function loxada_merch.expire_checkout(p_order uuid) returns boolean language plpgsql set search_path=pg_catalog,loxada_merch as $$
declare o customer_order;c stock_claim;
begin
 select * into strict o from customer_order where id=p_order for update;
 if o.state<>'awaiting_payment' or o.expires_at>clock_timestamp() then return false;end if;
 for c in select * from stock_claim where order_id=p_order order by sku_id for update loop
  if c.state<>'reserved' then raise exception 'claim inconsistent';end if;
  update stock set reserved=reserved-c.quantity where sku_id=c.sku_id;
 end loop;
 update stock_claim set state='released' where order_id=p_order;
 update customer_order set state='expired' where id=p_order;
 return true;
end$$;
create or replace function loxada_merch.dispatch(p_actor uuid,p_order uuid,p_evidence text) returns uuid language plpgsql set search_path=pg_catalog,loxada_merch as $$
declare o customer_order;c stock_claim;s shipment;result uuid;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict o from customer_order where id=p_order for update;
 select * into s from shipment where order_id=p_order;
 if found then if s.dispatch_evidence is distinct from p_evidence then raise exception 'dispatch conflict';end if;return s.id;end if;
 if o.state<>'paid' then raise exception 'order not paid';end if;
 insert into shipment(order_id,dispatch_evidence,dispatched_by) values(p_order,p_evidence,p_actor) returning id into result;
 for c in select * from stock_claim where order_id=p_order order by sku_id for update loop
  if c.state<>'allocated' then raise exception 'claim not allocated';end if;
  update stock set on_hand=on_hand-c.quantity,allocated=allocated-c.quantity where sku_id=c.sku_id;
  insert into stock_movement(sku_id,shipment_id,delta) values(c.sku_id,result,-c.quantity);
  insert into shipment_line(shipment_id,order_line_id,quantity) select result,id,c.quantity from order_line where order_id=p_order and sku_id=c.sku_id;
 end loop;
 update stock_claim set state='consumed' where order_id=p_order;
 update customer_order set state='dispatched' where id=p_order;
 return result;
end$$;
create or replace function loxada_merch.confirm_delivery(p_actor uuid,p_order uuid,p_evidence text) returns uuid language plpgsql set search_path=pg_catalog,loxada_merch as $$
declare o customer_order;s shipment;r record;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict o from customer_order where id=p_order for update;
 select * into strict s from shipment where order_id=p_order for update;
 if o.state='delivered' then if s.delivery_evidence is distinct from p_evidence then raise exception 'delivery conflict';end if;return s.id;end if;
 if o.state<>'dispatched' or coalesce(length(trim(p_evidence)),0)=0 then raise exception 'invalid delivery';end if;
 update shipment set delivery_evidence=p_evidence,delivered_by=p_actor,delivered_at=now() where id=s.id;
 update customer_order set state='delivered' where id=p_order;
 for r in select sl.id,sl.quantity,l.id line_id,l.net_minor from shipment_line sl join order_line l on l.id=sl.order_line_id where sl.shipment_id=s.id loop
  insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('sale.line.fulfilled','fulfillment_line',r.id,'fulfill:'||r.id,jsonb_build_object('order_line_id',r.line_id::text,'shipment_line_id',r.id::text,'quantity',r.quantity::text,'unit','each','net_minor',r.net_minor::text,'currency','PHP'));
 end loop;
 return s.id;
end$$;;
