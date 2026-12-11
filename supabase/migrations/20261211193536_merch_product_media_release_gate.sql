-- B12 / FR-16,17 / AD04: require approved applicable image evidence before new offer or purchase.
create function loxada_merch.product_media_ready(p_sku uuid) returns boolean language sql stable set search_path=pg_catalog as $$
 select loxada_merch.has_right(p_sku,'promotion') and exists(select 1 from loxada_merch.product_media m where m.sku_id=p_sku and m.published_at is not null and m.published_at<=clock_timestamp() and m.withdrawn_at is null)
$$;
create function loxada_merch.require_product_media(p_sku uuid) returns void language plpgsql set search_path=pg_catalog as $$
begin
 perform 1 from loxada_merch.sku where id=p_sku for update;
 if not loxada_merch.product_media_ready(p_sku) then raise exception 'publish a reviewed product image before offering this item';end if;
end$$;
revoke all on function loxada_merch.product_media_ready(uuid),loxada_merch.require_product_media(uuid) from public,anon,authenticated,service_role;
alter table loxada_merch.offer add column withdrawn_by uuid references loxada_merch.account(id),add column withdrawal_evidence text,add check((withdrawn_by is null)=(withdrawal_evidence is null));
CREATE OR REPLACE FUNCTION loxada_merch.guard_offer_rights()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
begin perform loxada_merch.require_distribution(new.sku_id);perform loxada_merch.require_product_media(new.sku_id);return new;end$function$;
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
 if q.routine_cancel_policy_id is distinct from loxada_merch.current_routine_cancel_policy() then raise exception 'cancellation terms changed; review a new quote';end if;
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
  if r.current_sku<>r.sku_id or r.current_price<>r.unit_minor or r.effective_from>clock_timestamp() or (r.effective_to is not null and r.effective_to<=clock_timestamp()) then raise exception 'offer changed';end if;
  update stock set reserved=reserved+r.quantity where sku_id=r.sku_id and on_hand-reserved-allocated>=r.quantity;
  if not found then raise exception 'insufficient stock';end if;
 end loop;
 perform pg_advisory_xact_lock(80451330);
 if q.routine_cancel_policy_id is distinct from loxada_merch.current_routine_cancel_policy() then raise exception 'cancellation terms changed; review a new quote';end if;
 insert into customer_order(quote_id,buyer_id,operation_key,accepted_at,expires_at,shipping_minor,total_minor,currency,delivery_snapshot,state,routine_cancel_policy_id)
 values(q.id,p_actor,p_key,clock_timestamp(),clock_timestamp()+make_interval(mins=>duration),q.shipping_minor,total+q.shipping_minor,'PHP',q.delivery_snapshot,'awaiting_payment',q.routine_cancel_policy_id) returning id into result;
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
CREATE OR REPLACE FUNCTION public.merch_cart_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;o loxada_merch.offer;q loxada_merch.quote;cfg loxada_merch.checkout_config;rate loxada_merch.shipping_rate;k uuid;n bigint;r record;delivery jsonb;zip text;rec text;addr text;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 if p_action='remove_cart' then
 delete from loxada_merch.cart_line where buyer_id=a.id and sku_id=(p_data->>'id')::uuid;return a.id;
 elsif p_action='set_cart' then
 n:=(p_data->>'quantity')::bigint;
 select * into strict o from loxada_merch.offer where id=(p_data->>'id')::uuid and effective_from<=clock_timestamp() and (effective_to is null or effective_to>clock_timestamp());
 perform loxada_merch.require_distribution(o.sku_id);perform loxada_merch.require_product_media(o.sku_id);
 if n not between 1 and 1000 then raise exception 'invalid quantity';end if;
 if not exists(select 1 from loxada_merch.cart_line where buyer_id=a.id and sku_id=o.sku_id) and (select count(*) from loxada_merch.cart_line where buyer_id=a.id)>=50 then raise exception 'cart limit';end if;
 insert into loxada_merch.cart_line values(a.id,o.sku_id,o.id,n) on conflict(buyer_id,sku_id) do update set quantity=excluded.quantity,offer_id=excluded.offer_id;
 return o.sku_id;
 elsif p_action='quote_cart' then
 k:=(p_data->>'key')::uuid;zip:=trim(p_data->>'postal_code');rec:=trim(p_data->>'recipient');addr:=trim(p_data->>'address');
 if coalesce(length(rec),0) not between 1 and 150 or coalesce(length(addr),0) not between 1 and 500 then raise exception 'invalid address';end if;
 delivery:=jsonb_build_object('recipient',rec,'address',addr,'postal_code',zip);
 select * into q from loxada_merch.quote where id=k;
 if found then if q.buyer_id<>a.id or q.delivery_snapshot is distinct from delivery or q.offer_id is not null then raise exception 'quote conflict';end if;return k;end if;
 select * into strict cfg from loxada_merch.checkout_config where singleton for share;
 if not cfg.classroom_enabled or cfg.quote_minutes is null or not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'checkout unavailable';end if;
 select * into strict rate from loxada_merch.shipping_rate where postal_code=zip and enabled for share;
 if not exists(select 1 from loxada_merch.cart_line where buyer_id=a.id) then raise exception 'empty cart';end if;
 insert into loxada_merch.quote(id,buyer_id,shipping_minor,delivery_snapshot,expires_at) values(k,a.id,rate.amount_minor,delivery,clock_timestamp()+make_interval(mins=>cfg.quote_minutes));
 for r in select c.*,off.unit_minor,off.effective_from,off.effective_to,off.sku_id current_sku from loxada_merch.cart_line c join loxada_merch.offer off on off.id=c.offer_id where c.buyer_id=a.id order by c.sku_id for share of off loop
 perform loxada_merch.require_distribution(r.sku_id);perform loxada_merch.require_product_media(r.sku_id);
 if r.current_sku<>r.sku_id or r.effective_from>clock_timestamp() or (r.effective_to is not null and r.effective_to<=clock_timestamp()) or not exists(select 1 from loxada_merch.stock s where s.sku_id=r.sku_id and s.on_hand-s.reserved-s.allocated>=r.quantity) then raise exception 'cart terms changed';end if;
 insert into loxada_merch.quote_line values(k,r.sku_id,r.offer_id,r.quantity,r.unit_minor);
 end loop;return k;
 else raise exception 'invalid action';end if;
end$function$;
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
  perform loxada_merch.require_distribution(o.sku_id);perform loxada_merch.require_product_media(o.sku_id);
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
end $function$;
CREATE OR REPLACE FUNCTION public.merch_catalog(p_search text DEFAULT ''::text, p_category text DEFAULT ''::text, p_min_minor bigint DEFAULT NULL::bigint, p_max_minor bigint DEFAULT NULL::bigint, p_cursor jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; search_value text;category_value text;scope jsonb;last_name text;last_id uuid; result jsonb;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
 search_value:=lower(trim(coalesce(p_search,'')));category_value:=trim(coalesce(p_category,''));
 if length(search_value)>120 or length(category_value)>100 or coalesce(p_min_minor,0)<0 or coalesce(p_max_minor,0)<0 or (p_min_minor is not null and p_max_minor is not null and p_min_minor>p_max_minor) then raise exception 'invalid filter';end if;
 scope:=jsonb_build_object('search',search_value,'category',category_value,'min',p_min_minor,'max',p_max_minor);
 if p_cursor is not null then
 if jsonb_typeof(p_cursor) is distinct from 'object' or length(p_cursor::text)>1200 or p_cursor->'scope' is distinct from scope or coalesce(length(p_cursor->>'name'),0)=0 or p_cursor->>'id' is null then raise exception 'invalid cursor';end if;
 last_name:=p_cursor->>'name';last_id:=(p_cursor->>'id')::uuid;
 end if;
 with eligible as (
 select s.id,s.name,s.category,s.description,s.product_id,s.variant_label,s.size_label,p.franchise,o.id offer_id,o.unit_minor,true available,lower(s.name) sort_name
 from loxada_merch.sku s join loxada_merch.product p on p.id=s.product_id join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id
 where loxada_merch.has_right(s.id,'distribution') and loxada_merch.product_media_ready(s.id) and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and st.on_hand-st.reserved-st.allocated>0
 ), page as (
 select * from eligible e where
 (search_value='' or position(search_value in lower(e.name||' '||coalesce(e.description,'')||' '||coalesce(e.franchise,'')||' '||coalesce(e.size_label,'')))>0)
 and (category_value='' or e.category=category_value)
 and (p_min_minor is null or e.unit_minor>=p_min_minor) and (p_max_minor is null or e.unit_minor<=p_max_minor)
 and (last_id is null or (e.sort_name,e.id)>(last_name,last_id)) order by e.sort_name,e.id limit 25
 ), visible as (select * from page order by sort_name,id limit 24)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(v)-'sort_name' order by sort_name,id) from visible v),'[]'),'categories',coalesce((select jsonb_agg(category order by category) from (select distinct category from eligible where category is not null) cats),'[]'),'next',case when (select count(*) from page)>24 then (select jsonb_build_object('scope',scope,'name',sort_name,'id',id) from visible order by sort_name desc,id desc limit 1) end) into result;
 return result;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_catalog_v2(p_search text DEFAULT ''::text, p_category text DEFAULT ''::text, p_min_minor bigint DEFAULT NULL::bigint, p_max_minor bigint DEFAULT NULL::bigint, p_cursor jsonb DEFAULT NULL::jsonb, p_franchise text DEFAULT ''::text, p_size text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; search_value text;category_value text;scope jsonb;franchise_value text;size_value text;last_name text;last_id uuid; result jsonb;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
 search_value:=lower(trim(coalesce(p_search,'')));category_value:=trim(coalesce(p_category,''));franchise_value:=trim(coalesce(p_franchise,''));size_value:=trim(coalesce(p_size,''));
 if length(search_value)>120 or length(category_value)>100 or length(franchise_value)>150 or length(size_value)>100 or coalesce(p_min_minor,0)<0 or coalesce(p_max_minor,0)<0 or (p_min_minor is not null and p_max_minor is not null and p_min_minor>p_max_minor) then raise exception 'invalid filter';end if;
 scope:=jsonb_build_object('search',search_value,'category',category_value,'min',p_min_minor,'max',p_max_minor,'franchise',franchise_value,'size',size_value);
 if p_cursor is not null then
 if jsonb_typeof(p_cursor) is distinct from 'object' or length(p_cursor::text)>1200 or p_cursor->'scope' is distinct from scope or coalesce(length(p_cursor->>'name'),0)=0 or p_cursor->>'id' is null then raise exception 'invalid cursor';end if;
 last_name:=p_cursor->>'name';last_id:=(p_cursor->>'id')::uuid;
 end if;
 with eligible as (
 select s.id,s.name,s.category,s.description,s.product_id,s.variant_label,s.size_label,p.franchise,coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'alt',m.alt_text) order by m.published_at,m.id) from loxada_merch.product_media m where m.sku_id=s.id and m.published_at is not null and m.withdrawn_at is null and loxada_merch.has_right(s.id,'promotion')),'[]') media,o.id offer_id,o.unit_minor,true available,lower(s.name) sort_name
 from loxada_merch.sku s join loxada_merch.product p on p.id=s.product_id join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id
 where loxada_merch.has_right(s.id,'distribution') and loxada_merch.product_media_ready(s.id) and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and st.on_hand-st.reserved-st.allocated>0
 ), page as (
 select * from eligible e where
 (search_value='' or position(search_value in lower(e.name||' '||coalesce(e.description,'')||' '||coalesce(e.franchise,'')||' '||coalesce(e.size_label,'')))>0)
 and (category_value='' or e.category=category_value) and (franchise_value='' or e.franchise=franchise_value) and (size_value='' or e.size_label=size_value)
 and (p_min_minor is null or e.unit_minor>=p_min_minor) and (p_max_minor is null or e.unit_minor<=p_max_minor)
 and (last_id is null or (e.sort_name,e.id)>(last_name,last_id)) order by e.sort_name,e.id limit 25
 ), visible as (select * from page order by sort_name,id limit 24)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(v)-'sort_name' order by sort_name,id) from visible v),'[]'),'categories',coalesce((select jsonb_agg(category order by category) from (select distinct category from eligible where category is not null) cats),'[]'),'franchises',coalesce((select jsonb_agg(franchise order by franchise) from (select distinct franchise from eligible where franchise is not null) f),'[]'),'sizes',coalesce((select jsonb_agg(size_label order by size_label) from (select distinct size_label from eligible where size_label is not null) sz),'[]'),'next',case when (select count(*) from page)>24 then (select jsonb_build_object('scope',scope,'name',sort_name,'id',id) from visible order by sort_name desc,id desc limit 1) end) into result;
 return result;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_media_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;k uuid;s uuid;path_value text;mime text;m loxada_merch.product_media;object_meta jsonb;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>5000 then raise exception 'invalid media input';end if;
 k:=(p_data->>'id')::uuid;
 if p_action='attach' then
 s:=(p_data->>'sku')::uuid;path_value:=p_data->>'path';mime:=p_data->>'mime';
 perform 1 from loxada_merch.sku where id=s for update;
 if (select count(*) from loxada_merch.product_media where sku_id=s and withdrawn_at is null)>=8 then raise exception 'media limit';end if;
 select metadata into strict object_meta from storage.objects where bucket_id='merch-product-media' and name=path_value and owner_id=a.auth_id::text;
 if object_meta->>'mimetype' is distinct from mime or coalesce((object_meta->>'size')::bigint,0) not between 1 and 768000 then raise exception 'object metadata mismatch';end if;
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by) values(k,s,path_value,trim(p_data->>'alt'),mime,trim(p_data->>'evidence'),a.id);
 return k;
 end if;
 select sku_id into strict s from loxada_merch.product_media where id=k;
 perform 1 from loxada_merch.sku where id=s for update;
 select * into strict m from loxada_merch.product_media where id=k for update;
 if p_action='publish' then
 if m.withdrawn_at is not null or not loxada_merch.has_right(s,'promotion') or not loxada_merch.has_right(s,'distribution') then raise exception 'current image usage rights required';end if;
 select metadata into strict object_meta from storage.objects where bucket_id='merch-product-media' and name=m.object_path;
 if object_meta->>'mimetype' is distinct from m.mime_type or coalesce((object_meta->>'size')::bigint,0) not between 1 and 768000 then raise exception 'uploaded image missing or invalid';end if;
 update loxada_merch.product_media set published_at=coalesce(published_at,clock_timestamp()) where id=k;return k;
 elsif p_action='withdraw' then update loxada_merch.product_media set withdrawn_at=coalesce(withdrawn_at,clock_timestamp()) where id=k;return k;
 else raise exception 'invalid action';end if;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; q loxada_merch.supplier_quote; c loxada_merch.supplier_commitment; d loxada_merch.supply_delivery; k uuid; result uuid; qty bigint; cost bigint; at_time timestamptz; ref text; req loxada_merch.supply_request; lead integer; pack integer; accepted text; product_row loxada_merch.product; due_days integer; observed bigint; disp text; pay loxada_merch.supplier_payable; inv loxada_merch.supplier_invoice; settled loxada_merch.supplier_settlement;
begin
 a:=loxada_merch.workspace_actor();
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 if p_action='submit_quote' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  perform loxada_merch.require_supplier_relationship(a.id);
  select * into strict req from loxada_merch.supply_request where id=(p_data->>'id')::uuid and supplier_id=a.id;
  due_days:=(p_data->>'payment_due_days')::integer;
  k:=req.sku_id;lead:=(p_data->>'lead_days')::integer;pack:=(p_data->>'pack_size')::integer; qty:=(p_data->>'quantity')::bigint;cost:=(p_data->>'cost')::bigint;
  if qty is null or pack is null or pack<1 or qty%pack<>0 or qty>req.quantity then raise exception 'invalid quoted units';end if;
  at_time:=(p_data->>'valid_until')::timestamptz;
  if at_time<=clock_timestamp() or at_time>clock_timestamp()+interval '366 days' then raise exception 'invalid validity';end if;
  insert into loxada_merch.supplier_quote(id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,request_id,lead_days,pack_size,rights_terms,payment_due_days) values((p_data->>'key')::uuid,a.id,k,qty,cost,p_data->>'terms',at_time,req.id,lead,pack,p_data->>'rights_terms',due_days) on conflict(id) do nothing returning id into result;
  if result is null then select id into result from loxada_merch.supplier_quote where id=(p_data->>'key')::uuid and supplier_id=a.id and sku_id=k and quantity=qty and unit_cost_minor=cost and terms=p_data->>'terms' and valid_until=at_time and request_id=req.id and lead_days=lead and pack_size=pack and rights_terms=p_data->>'rights_terms' and payment_due_days=due_days; if result is null then raise exception 'quote key conflict';end if;end if;
  return result;
 elsif p_action='supplier_accept_order' or p_action='supplier_decline_order' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  perform loxada_merch.require_supplier_relationship(a.id);
  select * into strict q from loxada_merch.supplier_quote where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  accepted:=case when p_action='supplier_accept_order' then 'accepted' else 'declined' end;
  if q.supplier_decision is not null then if q.supplier_decision<>accepted then raise exception 'decision conflict';end if;return q.id;end if;
  if q.valid_until<=clock_timestamp() or not exists(select 1 from loxada_merch.procurement_intent i join loxada_merch.authority_evidence e on e.id=i.hold_id where i.id=q.intent_id and i.state='granted' and e.expires_at>clock_timestamp()) then raise exception 'current authorized order required';end if;
  update loxada_merch.supplier_quote set supplier_decision=accepted,supplier_decided_at=clock_timestamp() where id=q.id;return q.id;
 elsif p_action='submit_invoice' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select * into strict pay from loxada_merch.supplier_payable where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  k:=(p_data->>'key')::uuid;ref:=trim(p_data->>'invoice_ref');cost:=(p_data->>'cost')::bigint;
  if cost is distinct from pay.amount_minor then raise exception 'invoice amount mismatch';end if;
  select * into inv from loxada_merch.supplier_invoice where payable_id=pay.id;
  if found then if (inv.id,inv.supplier_id,inv.invoice_ref,inv.amount_minor) is distinct from (k,a.id,ref,cost) then raise exception 'invoice conflict';end if;return inv.id;end if;
  insert into loxada_merch.supplier_invoice(id,payable_id,supplier_id,invoice_ref,amount_minor) values(k,pay.id,a.id,ref,cost);return k;
 elsif p_action='submit_delivery' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select * into strict c from loxada_merch.supplier_commitment where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  qty:=(p_data->>'quantity')::bigint;k:=(p_data->>'key')::uuid;
  select * into d from loxada_merch.supply_delivery where operation_key=k;
  if found then if (d.commitment_id,d.quantity,d.evidence) is distinct from (c.id,qty,p_data->>'evidence') then raise exception 'delivery key conflict';end if;return d.id;end if;
  if qty<=0 or qty+coalesce((select sum(case when inspected_at is null then quantity else accepted_quantity end) from loxada_merch.supply_delivery where commitment_id=c.id),0)>c.quantity then raise exception 'quantity exceeds commitment';end if;
  insert into loxada_merch.supply_delivery(commitment_id,operation_key,quantity,evidence) values(c.id,k,qty,p_data->>'evidence') returning id into result;return result;
 end if;
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 case p_action
 when 'review_supplier' then
  k:=(p_data->>'id')::uuid;ref:=trim(p_data->>'evidence');
  if not exists(select 1 from loxada_merch.account where id=k and active and role in ('wholesale_supplier','commission_supplier')) or coalesce(length(ref),0) not between 1 and 500 then raise exception 'supplier review evidence required';end if;
  insert into loxada_merch.supplier_relationship(supplier_id,active,evidence,reviewed_by) values(k,(p_data->>'enabled')::boolean,ref,a.id) on conflict(supplier_id) do update set active=excluded.active,evidence=excluded.evidence,reviewed_by=excluded.reviewed_by,reviewed_at=clock_timestamp();
  insert into loxada_merch.supplier_relationship_event(supplier_id,active,evidence,reviewed_by) values(k,(p_data->>'enabled')::boolean,ref,a.id);
  result:=k;
 when 'create_supply_request' then
  k:=(p_data->>'id')::uuid;perform loxada_merch.require_supplier_relationship(k);
  if (p_data->>'required_by')::date<(clock_timestamp() at time zone 'Asia/Manila')::date then raise exception 'delivery date already past';end if;
  insert into loxada_merch.supply_request(id,supplier_id,sku_id,quantity,specifications,required_by,created_by) values((p_data->>'key')::uuid,k,(p_data->>'sku')::uuid,(p_data->>'quantity')::bigint,p_data->>'terms',(p_data->>'required_by')::date,a.id) on conflict(id) do nothing returning id into result;
  if result is null then select id into result from loxada_merch.supply_request where id=(p_data->>'key')::uuid and supplier_id=k and sku_id=(p_data->>'sku')::uuid and quantity=(p_data->>'quantity')::bigint and specifications=p_data->>'terms' and required_by=(p_data->>'required_by')::date and created_by=a.id; if result is null then raise exception 'request key conflict';end if;end if;
 when 'create_product' then
  insert into loxada_merch.product(name,category,franchise,description,created_by) values(trim(p_data->>'name'),trim(p_data->>'category'),nullif(trim(p_data->>'franchise'),''),nullif(trim(p_data->>'description'),''),a.id) returning id into result;
 when 'create_sku' then
  if coalesce(length(trim(p_data->>'code')),0) not between 1 and 80 or coalesce(length(trim(p_data->>'rights')),0) not between 1 and 500 then raise exception 'required SKU details';end if;
  select * into strict product_row from loxada_merch.product where id=(p_data->>'id')::uuid for share;
  insert into loxada_merch.sku(product_id,code,name,category,description,rights_reference,variant_label,size_label) values(product_row.id,trim(p_data->>'code'),product_row.name||' — '||trim(p_data->>'variant_label'),product_row.category,product_row.description,trim(p_data->>'rights'),trim(p_data->>'variant_label'),nullif(trim(p_data->>'size_label'),'')) returning id into result;
 when 'request_quote' then
  select * into strict q from loxada_merch.supplier_quote where id=(p_data->>'id')::uuid for update;
  if q.intent_id is not null then return q.intent_id;end if;
  perform loxada_merch.require_supplier_relationship(q.supplier_id);
  perform 1 from loxada_merch.supply_request where id=q.request_id for update;
  if exists(select 1 from loxada_merch.supplier_quote other join loxada_merch.procurement_intent pi on pi.id=other.intent_id where other.request_id=q.request_id and other.id<>q.id and pi.state<>'never_bound') then raise exception 'another quotation already under authority';end if;
  if q.valid_until<=clock_timestamp() or q.declined_at is not null then raise exception 'quote not valid';end if;
  insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,evidence_hash,created_by) values(q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,encode(sha256(convert_to(jsonb_build_object('quote',q.id,'supplier',q.supplier_id,'sku',q.sku_id,'quantity',q.quantity,'cost',q.unit_cost_minor,'terms',q.terms,'valid_until',q.valid_until,'request',q.request_id,'lead_days',q.lead_days,'pack_size',q.pack_size,'rights_terms',q.rights_terms,'payment_due_days',q.payment_due_days)::text,'UTF8')),'hex'),a.id) returning id into result;
  update loxada_merch.supplier_quote set intent_id=result where id=q.id;
  perform loxada_link.request_intent(result,a.id);
 when 'decline_quote' then
  update loxada_merch.supplier_quote set declined_at=clock_timestamp() where id=(p_data->>'id')::uuid and intent_id is null and declined_at is null returning id into result;
  if result is null then raise exception 'quote not available';end if;
 when 'bind_intent','release_intent' then
  select * into strict q from loxada_merch.supplier_quote where intent_id=(p_data->>'id')::uuid for update;
  if p_action='bind_intent' then perform loxada_merch.require_supplier_relationship(q.supplier_id);if q.valid_until<=clock_timestamp() or q.supplier_decision is distinct from 'accepted' then raise exception 'current mutual acceptance required';end if;end if;
  result:=loxada_link.resolve_intent(q.intent_id,a.id,p_action='bind_intent');
 when 'configure_supplier_sandbox' then
  if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'classroom only';end if;
  update loxada_merch.checkout_config set supplier_sandbox_enabled=(p_data->>'enabled')::boolean where singleton;result:=a.id;
 when 'settle_supplier' then
  select * into strict pay from loxada_merch.supplier_payable where id=(p_data->>'id')::uuid for update;
  select * into settled from loxada_merch.supplier_settlement where payable_id=pay.id;
  if found then return settled.id;end if;
  if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') or not exists(select 1 from loxada_merch.checkout_config where singleton and supplier_sandbox_enabled) then raise exception 'supplier sandbox unavailable';end if;
  select * into strict inv from loxada_merch.supplier_invoice where payable_id=pay.id and supplier_id=pay.supplier_id and amount_minor=pay.amount_minor;
  -- Deterministic classroom-only simulated provider. No external transfer.
  insert into loxada_merch.supplier_settlement(payable_id,invoice_id,approved_by,amount_minor,currency,provider_account_key,provider_effect_key) values(pay.id,inv.id,a.id,pay.amount_minor,'PHP','classroom-supplier-sandbox','supplier-payable:'||pay.id) returning id into result;
 when 'observe_delivery' then
  select * into strict d from loxada_merch.supply_delivery where id=(p_data->>'id')::uuid for update;
  observed:=(p_data->>'quantity')::bigint;ref:=trim(p_data->>'evidence');
  if observed is null or observed<0 or observed>d.quantity or coalesce(length(ref),0) not between 1 and 500 then raise exception 'invalid actual receipt';end if;
  if d.observed_at is not null then if (d.observed_quantity,d.observation_evidence) is distinct from (observed,ref) then raise exception 'receipt observation conflict';end if;return d.id;end if;
  update loxada_merch.supply_delivery set observed_quantity=observed,observation_evidence=ref,observed_at=clock_timestamp(),observed_by=a.id where id=d.id;result:=d.id;
 when 'receive_delivery' then
  select * into strict d from loxada_merch.supply_delivery where id=(p_data->>'id')::uuid for update;
  qty:=(p_data->>'quantity')::bigint;ref:=nullif(trim(p_data->>'evidence'),'');
  disp:=nullif(trim(p_data->>'disposition'),'');
  if d.observed_at is null or qty is null or qty<0 or qty>d.observed_quantity or (qty<d.quantity and ref is null) or (qty<d.observed_quantity and coalesce(disp,'') not in ('quarantined','returned_to_supplier')) or (qty=d.observed_quantity and disp is not null) or coalesce(length(ref),0)>500 then raise exception 'invalid inspection';end if;
  if d.inspected_at is not null then if (d.accepted_quantity,d.rejection_reason,d.rejected_disposition) is distinct from (qty,ref,disp) then raise exception 'inspection conflict';end if;return coalesce(d.receipt_id,d.id);end if;
  if qty>0 then
   select * into strict c from loxada_merch.supplier_commitment where id=d.commitment_id for update;
   select sq.* into strict q from loxada_merch.supplier_quote sq join loxada_merch.procurement_intent pi on pi.id=sq.intent_id where pi.commitment_id=c.id and sq.supplier_decision='accepted';
   result:=loxada_merch.accept_receipt(a.id,d.commitment_id,'delivery:'||d.id,qty);
   insert into loxada_merch.supplier_payable(receipt_id,commitment_id,supplier_id,amount_minor,currency,due_on) values(result,c.id,c.supplier_id,qty*c.unit_cost_minor,'PHP',(clock_timestamp() at time zone 'Asia/Manila')::date+q.payment_due_days);
  end if;
  update loxada_merch.supply_delivery set receipt_id=result,accepted_quantity=qty,rejection_reason=ref,rejected_disposition=disp,inspected_at=clock_timestamp() where id=d.id;
  result:=coalesce(result,d.id);
 when 'withdraw_offer' then
  k:=(p_data->>'id')::uuid;ref:=trim(p_data->>'evidence');
  if coalesce(length(ref),0) not between 1 and 500 then raise exception 'withdrawal reason required';end if;
  perform 1 from loxada_merch.sku where id=k for update;
  if not found then raise exception 'item unavailable';end if;
  at_time:=clock_timestamp();
  update loxada_merch.offer set effective_to=at_time,withdrawn_by=a.id,withdrawal_evidence=ref where sku_id=k and effective_from<at_time and (effective_to is null or effective_to>at_time) returning id into result;
  if result is null then select id into result from loxada_merch.offer where sku_id=k and withdrawn_by=a.id and withdrawal_evidence=ref order by effective_to desc limit 1;end if;
  if result is null then raise exception 'no current offer';end if;
 when 'publish_offer' then
  k:=(p_data->>'id')::uuid;cost:=(p_data->>'cost')::bigint;
  if cost not between 1 and 1000000000 then raise exception 'invalid price';end if;
  perform 1 from loxada_merch.sku where id=k and length(trim(rights_reference))>0 for update;
  if not found then raise exception 'rights evidence missing';end if;
  perform 1 from loxada_merch.stock where sku_id=k and on_hand>0;
  if not found then raise exception 'received stock required';end if;
  at_time:=clock_timestamp();
  update loxada_merch.offer set effective_to=at_time where sku_id=k and effective_from<at_time and (effective_to is null or effective_to>at_time);
  insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(k,cost,'PHP',at_time) returning id into result;
 when 'dispatch','deliver' then
  ref:=trim(p_data->>'evidence');if coalesce(length(ref),0) not between 1 and 500 then raise exception 'evidence required';end if;
  if p_action='dispatch' then result:=loxada_merch.dispatch(a.id,(p_data->>'id')::uuid,ref);else result:=loxada_merch.confirm_delivery(a.id,(p_data->>'id')::uuid,ref);end if;
 else raise exception 'invalid action';
 end case;
 return result;
end $function$;;
