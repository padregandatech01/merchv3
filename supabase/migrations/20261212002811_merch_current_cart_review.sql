-- FR-ME07/FR-19/FR-25/P07/P08: exact cart and delivery review, not stale parallel quotes.
alter table loxada_merch.quote add column cart_review boolean not null default false,add column superseded_at timestamptz,add check(not cart_review or offer_id is null);
create function loxada_merch.supersede_cart_quotes(p_actor uuid) returns void language sql set search_path=pg_catalog as $$
 update loxada_merch.quote q set superseded_at=clock_timestamp() where q.buyer_id=p_actor and q.offer_id is null and q.superseded_at is null and not exists(select 1 from loxada_merch.customer_order o where o.quote_id=q.id)
$$;
create function loxada_merch.cart_quote_matches(p_actor uuid,p_quote uuid) returns boolean language sql stable set search_path=pg_catalog as $$
 select not exists((select sku_id,offer_id,quantity from loxada_merch.cart_line where buyer_id=p_actor except select sku_id,offer_id,quantity from loxada_merch.quote_line where quote_id=p_quote) union all (select sku_id,offer_id,quantity from loxada_merch.quote_line where quote_id=p_quote except select sku_id,offer_id,quantity from loxada_merch.cart_line where buyer_id=p_actor))
$$;
create function loxada_merch.cart_current_offer(p_sku uuid) returns jsonb language sql stable set search_path=pg_catalog as $$
select jsonb_build_object('id',o.id,'unit_minor',o.unit_minor) from loxada_merch.offer o join loxada_merch.stock s on s.sku_id=o.sku_id where o.sku_id=p_sku and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and loxada_merch.has_right(p_sku,'distribution') and loxada_merch.product_media_ready(p_sku) and not loxada_merch.stock_count_hold(p_sku) and s.on_hand-s.reserved-s.allocated>0 order by o.effective_from desc limit 1
$$;
create function loxada_merch.cart_quote_issue(p_quote uuid) returns text language sql stable set search_path=pg_catalog as $$
select case when q.superseded_at is not null or q.expires_at<=clock_timestamp() then 'quote_expired' when q.cart_review and not loxada_merch.cart_quote_matches(q.buyer_id,q.id) then 'cart_changed' when q.customer_terms_id is distinct from loxada_merch.current_customer_terms() or q.customer_terms_id is null then 'terms_changed' when not exists(select 1 from loxada_merch.shipping_rate r where r.postal_code=q.delivery_snapshot->>'postal_code' and r.enabled and r.amount_minor=q.shipping_minor) then 'delivery_changed' when exists(select 1 from loxada_merch.quote_line l join loxada_merch.offer o on o.id=l.offer_id left join loxada_merch.stock s on s.sku_id=l.sku_id where l.quote_id=q.id and (o.unit_minor<>l.unit_minor or o.sku_id<>l.sku_id or o.effective_from>clock_timestamp() or (o.effective_to is not null and o.effective_to<=clock_timestamp()) or not loxada_merch.has_right(l.sku_id,'distribution') or not loxada_merch.product_media_ready(l.sku_id) or loxada_merch.stock_count_hold(l.sku_id) or coalesce(s.on_hand-s.reserved-s.allocated,0)<l.quantity)) then 'items_changed' else null end from loxada_merch.quote q where q.id=p_quote
$$;
CREATE FUNCTION loxada_merch.cart_command(p_actor uuid,p_action text,p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare o loxada_merch.offer;q loxada_merch.quote;cfg loxada_merch.checkout_config;rate loxada_merch.shipping_rate;k uuid;n bigint;r record;delivery jsonb;zip text;rec text;addr text;
begin
 perform loxada_merch.require_actor(p_actor,'buyer');
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 if p_action='remove_cart' then
 delete from loxada_merch.cart_line where buyer_id=p_actor and sku_id=(p_data->>'id')::uuid;if found then perform loxada_merch.supersede_cart_quotes(p_actor);end if;return p_actor;
 elsif p_action='set_cart' then
 n:=(p_data->>'quantity')::bigint;
 select * into strict o from loxada_merch.offer where id=(p_data->>'id')::uuid and effective_from<=clock_timestamp() and (effective_to is null or effective_to>clock_timestamp());
 perform loxada_merch.require_distribution(o.sku_id);perform loxada_merch.require_product_media(o.sku_id);
 if n is null or n not between 1 and 1000 then raise exception 'invalid quantity';end if;
 if not exists(select 1 from loxada_merch.cart_line where buyer_id=p_actor and sku_id=o.sku_id) and (select count(*) from loxada_merch.cart_line where buyer_id=p_actor)>=50 then raise exception 'cart limit';end if;
 insert into loxada_merch.cart_line as c values(p_actor,o.sku_id,o.id,n) on conflict(buyer_id,sku_id) do update set quantity=excluded.quantity,offer_id=excluded.offer_id where (c.quantity,c.offer_id) is distinct from (excluded.quantity,excluded.offer_id);
 if found then perform loxada_merch.supersede_cart_quotes(p_actor);end if;
 return o.sku_id;
 elsif p_action='quote_cart' then
 k:=(p_data->>'key')::uuid;zip:=trim(p_data->>'postal_code');rec:=trim(p_data->>'recipient');addr:=trim(p_data->>'address');
 if k is null or coalesce(length(rec),0) not between 1 and 150 or coalesce(length(addr),0) not between 1 and 500 then raise exception 'invalid address';end if;
 delivery:=jsonb_build_object('recipient',rec,'address',addr,'postal_code',zip);
 select * into q from loxada_merch.quote where id=k;
 if found then if q.buyer_id<>p_actor or q.delivery_snapshot is distinct from delivery or q.offer_id is not null then raise exception 'quote conflict';end if;if q.superseded_at is not null then raise exception 'cart quote superseded';end if;return k;end if;
 select * into strict cfg from loxada_merch.checkout_config where singleton for share;
 if not cfg.classroom_enabled or cfg.quote_minutes is null or not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'checkout unavailable';end if;
 select * into rate from loxada_merch.shipping_rate where postal_code=zip and enabled for share;if not found then raise exception 'delivery unavailable';end if;
 if not exists(select 1 from loxada_merch.cart_line where buyer_id=p_actor) then raise exception 'empty cart';end if;
 perform loxada_merch.supersede_cart_quotes(p_actor);
 insert into loxada_merch.quote(id,buyer_id,shipping_minor,delivery_snapshot,expires_at,cart_review) values(k,p_actor,rate.amount_minor,delivery,clock_timestamp()+make_interval(mins=>cfg.quote_minutes),true);
 for r in select c.*,off.unit_minor,off.effective_from,off.effective_to,off.sku_id current_sku from loxada_merch.cart_line c join loxada_merch.offer off on off.id=c.offer_id where c.buyer_id=p_actor order by c.sku_id for share of off loop
 perform loxada_merch.require_distribution(r.sku_id);perform loxada_merch.require_product_media(r.sku_id);
 if loxada_merch.stock_count_hold(r.sku_id) or r.current_sku<>r.sku_id or r.effective_from>clock_timestamp() or (r.effective_to is not null and r.effective_to<=clock_timestamp()) or not exists(select 1 from loxada_merch.stock s where s.sku_id=r.sku_id and s.on_hand-s.reserved-s.allocated>=r.quantity) then raise exception 'cart terms changed';end if;
 insert into loxada_merch.quote_line values(k,r.sku_id,r.offer_id,r.quantity,r.unit_minor);
 end loop;return k;
 else raise exception 'invalid action';end if;
end$function$;
create or replace function public.merch_cart_command(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;
begin a:=loxada_merch.workspace_actor();return loxada_merch.cart_command(a.id,p_action,p_data);end $$;
revoke all on function loxada_merch.cart_command(uuid,text,jsonb),loxada_merch.supersede_cart_quotes(uuid),loxada_merch.cart_quote_matches(uuid,uuid),loxada_merch.cart_current_offer(uuid),loxada_merch.cart_quote_issue(uuid) from public,anon,authenticated,service_role;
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
 if q.superseded_at is not null then raise exception 'cart quote superseded';end if;
 if q.cart_review and not loxada_merch.cart_quote_matches(p_actor,q.id) then raise exception 'cart terms changed';end if;
 if q.cart_review then perform 1 from loxada_merch.shipping_rate where postal_code=q.delivery_snapshot->>'postal_code' and enabled and amount_minor=q.shipping_minor for share;if not found then raise exception 'delivery terms changed';end if;end if;
 if q.customer_terms_id is null or q.customer_terms_id is distinct from loxada_merch.current_customer_terms() then raise exception 'customer terms changed; review a new quote';end if;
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
  perform loxada_merch.require_distribution(r.sku_id);perform loxada_merch.require_product_media(r.sku_id);
  if loxada_merch.stock_count_hold(r.sku_id) then raise exception 'inventory under review';end if;
  if r.current_sku<>r.sku_id or r.current_price<>r.unit_minor or r.effective_from>clock_timestamp() or (r.effective_to is not null and r.effective_to<=clock_timestamp()) then raise exception 'offer changed';end if;
  update stock set reserved=reserved+r.quantity where sku_id=r.sku_id and on_hand-reserved-allocated>=r.quantity;
  if not found then raise exception 'insufficient stock';end if;
 end loop;
 perform pg_advisory_xact_lock(80451331);
 if q.customer_terms_id is null or q.customer_terms_id is distinct from loxada_merch.current_customer_terms() then raise exception 'customer terms changed; review a new quote';end if;
 insert into customer_order(quote_id,buyer_id,operation_key,accepted_at,expires_at,shipping_minor,total_minor,currency,delivery_snapshot,state,routine_cancel_policy_id,customer_terms_id)
 values(q.id,p_actor,p_key,clock_timestamp(),clock_timestamp()+make_interval(mins=>duration),q.shipping_minor,total+q.shipping_minor,'PHP',q.delivery_snapshot,'awaiting_payment',q.routine_cancel_policy_id,q.customer_terms_id) returning id into result;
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
CREATE OR REPLACE FUNCTION public.merch_checkout_view()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; cfg loxada_merch.checkout_config; result jsonb;
begin
 a:=loxada_merch.workspace_actor();select * into cfg from loxada_merch.checkout_config where singleton;
 if a.role='administrator' then
 select jsonb_build_object('enabled',cfg.classroom_enabled,'reservation_minutes',cfg.reservation_minutes,'quote_minutes',cfg.quote_minutes,'routine_cancel_terms',loxada_merch.routine_cancel_terms(loxada_merch.current_routine_cancel_policy()),'customer_terms',loxada_merch.customer_terms_view(loxada_merch.current_customer_terms()),'rates',coalesce(jsonb_agg(to_jsonb(r)),'[]')) into result from loxada_merch.shipping_rate r;
 elsif a.role='buyer' then
 select jsonb_build_object('enabled',cfg.classroom_enabled,'new_checkout_enabled',cfg.classroom_enabled and loxada_merch.current_customer_terms() is not null,'cart',coalesce((select jsonb_agg(jsonb_build_object('id',c.sku_id,'name',s.name,'quantity',c.quantity,'offer_id',c.offer_id,'unit_minor',o.unit_minor,'current_offer',loxada_merch.cart_current_offer(c.sku_id),'available',loxada_merch.has_right(c.sku_id,'distribution') and loxada_merch.product_media_ready(c.sku_id) and not loxada_merch.stock_count_hold(c.sku_id) and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and coalesce(st.on_hand-st.reserved-st.allocated,0)>=c.quantity) order by s.name) from loxada_merch.cart_line c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.offer o on o.id=c.offer_id left join loxada_merch.stock st on st.sku_id=c.sku_id where c.buyer_id=a.id),'[]'),'quotes',coalesce((select jsonb_agg(to_jsonb(x)) from (select q.id,coalesce((select string_agg(s.name,', ' order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id),(select s.name from loxada_merch.offer o join loxada_merch.sku s on s.id=o.sku_id where o.id=q.offer_id)) name,coalesce((select sum(quantity) from loxada_merch.quote_line where quote_id=q.id),q.quantity) quantity,q.unit_minor,q.shipping_minor,coalesce((select sum(quantity*unit_minor) from loxada_merch.quote_line where quote_id=q.id),q.quantity*q.unit_minor)+q.shipping_minor total_minor,q.expires_at,q.delivery_snapshot,loxada_merch.cart_quote_issue(q.id) review_issue,loxada_merch.customer_terms_view(q.customer_terms_id) customer_terms,(select jsonb_agg(jsonb_build_object('name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id) lines from loxada_merch.quote q where q.buyer_id=a.id and q.expires_at>clock_timestamp() and q.superseded_at is null and not exists(select 1 from loxada_merch.customer_order co where co.quote_id=q.id) order by q.expires_at desc limit 30) x),'[]')) into result;
 else raise exception 'not authorized' using errcode='42501';end if;return result;
end$function$;