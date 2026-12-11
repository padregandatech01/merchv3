CREATE OR REPLACE FUNCTION loxada_merch.media_allowed(p_path text, p_write boolean)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;target_sku uuid;
begin
 select * into a from loxada_merch.account where auth_id=loxada_enrollment.subject() and active;
 if a.id is null or p_path is null or p_path !~ '^[0-9a-f-]{36}/[0-9a-f-]{36}\.(jpg|png|webp)$' then return false;end if;
 begin target_sku:=split_part(p_path,'/',1)::uuid;exception when invalid_text_representation then return false;end;
 if a.role='administrator' then return exists(select 1 from loxada_merch.sku where id=target_sku);end if;
 if p_write or a.role<>'buyer' then return false;end if;
 return exists(select 1 from loxada_merch.product_media m where m.object_path=p_path and m.sku_id=target_sku and m.published_at is not null and m.withdrawn_at is null and loxada_merch.has_right(target_sku,'promotion') and loxada_merch.has_right(target_sku,'distribution') and exists(select 1 from loxada_merch.offer o where o.sku_id=target_sku and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp())));
end$function$
;
