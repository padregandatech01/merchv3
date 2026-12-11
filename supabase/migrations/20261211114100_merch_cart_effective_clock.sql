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
 for r in select c.*,o.unit_minor,o.effective_from,o.effective_to,o.sku_id current_sku from loxada_merch.cart_line c join loxada_merch.offer o on o.id=c.offer_id where c.buyer_id=a.id order by c.sku_id for share of o loop
 if r.current_sku<>r.sku_id or r.effective_from>clock_timestamp() or (r.effective_to is not null and r.effective_to<=clock_timestamp()) or not exists(select 1 from loxada_merch.stock s where s.sku_id=r.sku_id and s.on_hand-s.reserved-s.allocated>=r.quantity) then raise exception 'cart terms changed';end if;
 insert into loxada_merch.quote_line values(k,r.sku_id,r.offer_id,r.quantity,r.unit_minor);
 end loop;return k;
 else raise exception 'invalid action';end if;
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
 select jsonb_build_object('enabled',cfg.classroom_enabled,'reservation_minutes',cfg.reservation_minutes,'quote_minutes',cfg.quote_minutes,'rates',coalesce(jsonb_agg(to_jsonb(r)),'[]')) into result from loxada_merch.shipping_rate r;
 elsif a.role='buyer' then
 select jsonb_build_object('enabled',cfg.classroom_enabled,'cart',coalesce((select jsonb_agg(jsonb_build_object('id',c.sku_id,'name',s.name,'quantity',c.quantity,'offer_id',c.offer_id,'unit_minor',o.unit_minor,'available',o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and coalesce(st.on_hand-st.reserved-st.allocated,0)>=c.quantity) order by s.name) from loxada_merch.cart_line c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.offer o on o.id=c.offer_id left join loxada_merch.stock st on st.sku_id=c.sku_id where c.buyer_id=a.id),'[]'),'quotes',coalesce((select jsonb_agg(to_jsonb(x)) from (select q.id,coalesce((select string_agg(s.name,', ' order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id),(select s.name from loxada_merch.offer o join loxada_merch.sku s on s.id=o.sku_id where o.id=q.offer_id)) name,coalesce((select sum(quantity) from loxada_merch.quote_line where quote_id=q.id),q.quantity) quantity,q.unit_minor,q.shipping_minor,coalesce((select sum(quantity*unit_minor) from loxada_merch.quote_line where quote_id=q.id),q.quantity*q.unit_minor)+q.shipping_minor total_minor,q.expires_at,(select jsonb_agg(jsonb_build_object('name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id) lines from loxada_merch.quote q where q.buyer_id=a.id and q.expires_at>clock_timestamp() and not exists(select 1 from loxada_merch.customer_order co where co.quote_id=q.id) order by q.expires_at desc limit 30) x),'[]')) into result;
 else raise exception 'not authorized' using errcode='42501';end if;return result;
end$function$;;
