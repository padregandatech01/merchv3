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
 for r in select c.*,off.unit_minor,off.effective_from,off.effective_to,off.sku_id current_sku from loxada_merch.cart_line c join loxada_merch.offer off on off.id=c.offer_id where c.buyer_id=a.id order by c.sku_id for share of off loop
 if r.current_sku<>r.sku_id or r.effective_from>clock_timestamp() or (r.effective_to is not null and r.effective_to<=clock_timestamp()) or not exists(select 1 from loxada_merch.stock s where s.sku_id=r.sku_id and s.on_hand-s.reserved-s.allocated>=r.quantity) then raise exception 'cart terms changed';end if;
 insert into loxada_merch.quote_line values(k,r.sku_id,r.offer_id,r.quantity,r.unit_minor);
 end loop;return k;
 else raise exception 'invalid action';end if;
end$function$
;
