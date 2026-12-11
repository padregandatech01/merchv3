-- CMD18/20/25/28: independent durable payment operation and cancellation truth.
do $$begin if exists(select 1 from loxada_merch.customer_order) then raise exception 'historical payment backfill required';end if;end$$;
alter table loxada_merch.customer_order drop constraint customer_order_state_check,add check(state in ('awaiting_payment','paid','dispatched','delivered','expired','cancelled'));
create table loxada_merch.payment_operation(id uuid primary key default gen_random_uuid(),order_id uuid not null unique references loxada_merch.customer_order(id),provider_account_key text not null check(provider_account_key='classroom-sandbox'),effect_key text not null unique,requested_minor bigint not null check(requested_minor>0),currency text not null check(currency='PHP'),state text not null check(state in('requested','confirmed','cancelled','reconciliation_required')),requested_at timestamptz not null default clock_timestamp(),resolved_at timestamptz,money_event_id uuid unique references loxada_merch.money_event(id),check((state='confirmed')=(money_event_id is not null)));
create table loxada_merch.payment_attempt(id uuid primary key default gen_random_uuid(),operation_id uuid not null references loxada_merch.payment_operation(id),attempted_at timestamptz not null default clock_timestamp(),outcome text not null check(outcome in('confirmed','unknown','failed')),provider_effect_key text not null);
create table loxada_merch.order_cancellation(order_id uuid primary key references loxada_merch.customer_order(id),actor_id uuid not null references loxada_merch.account(id),cancelled_at timestamptz not null default clock_timestamp());
alter table loxada_merch.payment_operation enable row level security;
alter table loxada_merch.payment_attempt enable row level security;
alter table loxada_merch.order_cancellation enable row level security;
revoke all on loxada_merch.payment_operation,loxada_merch.payment_attempt,loxada_merch.order_cancellation from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION loxada_merch.accept_checkout(p_actor uuid, p_quote uuid, p_key text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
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
 insert into payment_operation(order_id,provider_account_key,effect_key,requested_minor,currency,state) values(result,'classroom-sandbox','classroom-order:'||result,total+q.shipping_minor,'PHP','requested');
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
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.confirm_sandbox_charge(p_order uuid, p_effect text, p_amount bigint)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare o customer_order;c stock_claim;m money_event;result uuid;op payment_operation;
begin
 select * into strict o from customer_order where id=p_order for update;
 select * into strict op from payment_operation where order_id=p_order for update;
 if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'sandbox only';end if;
 if op.requested_minor<>p_amount or op.currency<>'PHP' or op.effect_key<>p_effect then raise exception 'payment operation mismatch';end if;
 select * into m from money_event where provider_account_key='classroom-sandbox' and provider_effect_id=p_effect;
 if found then if (m.order_id,m.signed_minor) is distinct from (p_order,p_amount) then raise exception 'provider effect conflict';end if;return m.id;end if;
 if op.state<>'requested' or o.state<>'awaiting_payment' or o.expires_at<=clock_timestamp() or o.total_minor<>p_amount then raise exception 'charge requires reconciliation';end if;
 for c in select * from stock_claim where order_id=p_order order by sku_id for update loop
  if c.state<>'reserved' then raise exception 'claim not reserved';end if;
  update stock set reserved=reserved-c.quantity,allocated=allocated+c.quantity where sku_id=c.sku_id;
 end loop;
 update stock_claim set state='allocated' where order_id=p_order;
 insert into money_event(provider_account_key,provider_effect_id,order_id,signed_minor,currency) values('classroom-sandbox',p_effect,p_order,p_amount,'PHP') returning id into result;
 insert into money_allocation select result,id,amount_minor from obligation where order_id=p_order;
 if (select sum(amount_minor) from money_allocation where event_id=result) is distinct from p_amount then raise exception 'allocation mismatch';end if;
 insert into payment_attempt(operation_id,outcome,provider_effect_key) values(op.id,'confirmed',p_effect);
 update payment_operation set state='confirmed',money_event_id=result,resolved_at=clock_timestamp() where id=op.id;
 update customer_order set state='paid' where id=p_order;
 insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('money.verified','money_event',result,'money:'||result,jsonb_build_object('provider_account_key','classroom-sandbox','provider_effect_id',p_effect,'kind','charge','signed_minor',p_amount::text,'currency','PHP'));
 return result;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.expire_checkout(p_order uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare o customer_order;c stock_claim;op payment_operation;
begin
 select * into strict o from customer_order where id=p_order for update;
 if o.state<>'awaiting_payment' or o.expires_at>clock_timestamp() then return false;end if;
 select * into strict op from payment_operation where order_id=p_order for update;
 if op.state<>'requested' then return false;end if;
 for c in select * from stock_claim where order_id=p_order order by sku_id for update loop
  if c.state<>'reserved' then raise exception 'claim inconsistent';end if;
  update stock set reserved=reserved-c.quantity where sku_id=c.sku_id;
 end loop;
 update stock_claim set state='released' where order_id=p_order;
 update payment_operation set state='cancelled',resolved_at=clock_timestamp() where id=op.id;
 update customer_order set state='expired' where id=p_order;
 return true;
end$function$;
create function loxada_merch.cancel_unpaid(p_actor uuid,p_order uuid) returns uuid language plpgsql set search_path=pg_catalog,loxada_merch as $$
declare o customer_order; c stock_claim; op payment_operation;
begin
 perform loxada_merch.require_actor(p_actor,'buyer');
 select * into strict o from customer_order where id=p_order and buyer_id=p_actor for update;
 if o.state='cancelled' then return o.id;end if;
 if o.state<>'awaiting_payment' then raise exception 'cannot cancel';end if;
 select * into strict op from payment_operation where order_id=o.id for update;
 if op.state<>'requested' or exists(select 1 from money_event where order_id=o.id) then raise exception 'payment outcome requires reconciliation';end if;
 for c in select * from stock_claim where order_id=o.id order by sku_id for update loop
  if c.state<>'reserved' then raise exception 'invalid claim';end if;
  update stock set reserved=reserved-c.quantity where sku_id=c.sku_id;
 end loop;
 update stock_claim set state='released' where order_id=o.id;
 update payment_operation set state='cancelled',resolved_at=clock_timestamp() where id=op.id;
 insert into order_cancellation(order_id,actor_id) values(o.id,p_actor);
 update customer_order set state='cancelled' where id=o.id;
 return o.id;
end$$;
revoke all on function loxada_merch.cancel_unpaid(uuid,uuid) from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.merch_checkout_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; o loxada_merch.offer; q loxada_merch.quote; co loxada_merch.customer_order; c loxada_merch.stock_claim; rate loxada_merch.shipping_rate; k uuid; n bigint; result uuid; checkout_enabled boolean; quote_duration integer; zip text; rec text; addr text; delivery jsonb;
begin
 a:=loxada_merch.workspace_actor();
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 if a.role='administrator' then
  if p_action='configure_checkout' then
   if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'classroom only';end if;
   update loxada_merch.checkout_config set classroom_enabled=(p_data->>'enabled')::boolean, reservation_minutes=coalesce((p_data->>'reservation_minutes')::integer,reservation_minutes),quote_minutes=coalesce((p_data->>'quote_minutes')::integer,quote_minutes) where singleton; if (p_data->>'enabled')::boolean and exists(select 1 from loxada_merch.checkout_config where reservation_minutes is null or quote_minutes is null) then raise exception 'configure quote and reservation duration';end if;
   return a.id;
  elsif p_action='set_shipping' then
   zip:=trim(p_data->>'postal_code');n:=(p_data->>'cost')::bigint;
   insert into loxada_merch.shipping_rate(postal_code,amount_minor,enabled) values(zip,n,true) on conflict(postal_code) do update set amount_minor=excluded.amount_minor,enabled=true;
   return a.id;
  elsif p_action='disable_shipping' then
   update loxada_merch.shipping_rate set enabled=false where postal_code=p_data->>'postal_code';return a.id;
  else raise exception 'invalid action';end if;
 end if;
 if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
 if p_action='cancel_unpaid' then return loxada_merch.cancel_unpaid(a.id,(p_data->>'id')::uuid);end if;
 select classroom_enabled,quote_minutes into checkout_enabled,quote_duration from loxada_merch.checkout_config where singleton for share;
 if not checkout_enabled or not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'payment unavailable';end if;
 if p_action='prepare_quote' then
  k:=(p_data->>'key')::uuid;n:=(p_data->>'quantity')::bigint;
  zip:=trim(p_data->>'postal_code');rec:=trim(p_data->>'recipient');addr:=trim(p_data->>'address');
  if n not between 1 and 1000 or coalesce(length(rec),0) not between 1 and 150 or coalesce(length(addr),0) not between 1 and 500 then raise exception 'invalid delivery information';end if;
  delivery:=jsonb_build_object('recipient',rec,'address',addr,'postal_code',zip);
  select * into q from loxada_merch.quote where id=k;
  if found then
   if (q.buyer_id,q.offer_id,q.quantity,q.delivery_snapshot) is distinct from (a.id,(p_data->>'id')::uuid,n,delivery) then raise exception 'quote conflict';end if;return q.id;
  end if;
  select * into strict o from loxada_merch.offer where id=(p_data->>'id')::uuid and effective_from<=clock_timestamp() and (effective_to is null or effective_to>clock_timestamp()) for share;
  select * into strict rate from loxada_merch.shipping_rate where postal_code=zip and enabled for share;
  if not exists(select 1 from loxada_merch.stock where sku_id=o.sku_id and on_hand-reserved-allocated>=n) then raise exception 'insufficient stock';end if;
  insert into loxada_merch.quote(id,buyer_id,offer_id,quantity,unit_minor,shipping_minor,delivery_snapshot,expires_at) values(k,a.id,o.id,n,o.unit_minor,rate.amount_minor,delivery,clock_timestamp()+make_interval(mins=>quote_duration)) returning id into result;
  return result;
 elsif p_action='place_order' then
  k:=(p_data->>'id')::uuid;
  select * into strict q from loxada_merch.quote where id=k and buyer_id=a.id;
  select id into result from loxada_merch.customer_order where quote_id=k and buyer_id=a.id;
  if result is not null then return result;end if;
  if not exists(select 1 from loxada_merch.shipping_rate where postal_code=q.delivery_snapshot->>'postal_code' and enabled and amount_minor=q.shipping_minor) then raise exception 'delivery terms changed';end if;
  return loxada_merch.accept_checkout(a.id,k,'quote:'||k);
 elsif p_action='classroom_payment' then
  select * into strict co from loxada_merch.customer_order where id=(p_data->>'id')::uuid and buyer_id=a.id for update;
  return loxada_merch.confirm_sandbox_charge(co.id,'classroom-order:'||co.id,co.total_minor);
 else raise exception 'invalid action';end if;
end $function$;;
