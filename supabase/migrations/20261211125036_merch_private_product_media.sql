insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types) values('merch-product-media','merch-product-media',false,768000,array['image/jpeg','image/png','image/webp']);
create table loxada_merch.product_media(
 id uuid primary key, sku_id uuid not null references loxada_merch.sku(id),object_path text not null unique,
 alt_text text not null check(length(trim(alt_text)) between 1 and 200),mime_type text not null check(mime_type in('image/jpeg','image/png','image/webp')),
 asset_evidence text not null check(length(trim(asset_evidence)) between 1 and 500),created_by uuid not null references loxada_merch.account(id),created_at timestamptz not null default clock_timestamp(),
 published_at timestamptz,withdrawn_at timestamptz,
 check(object_path=sku_id::text||'/'||id::text||case mime_type when 'image/jpeg' then '.jpg' when 'image/png' then '.png' else '.webp' end));
alter table loxada_merch.product_media enable row level security;
revoke all on loxada_merch.product_media from public,anon,authenticated,service_role;
create function loxada_merch.media_allowed(p_path text,p_write boolean) returns boolean language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;sku uuid;
begin
 select * into a from loxada_merch.account where auth_id=loxada_enrollment.subject() and active;
 if a.id is null or p_path is null or p_path !~ '^[0-9a-f-]{36}/[0-9a-f-]{36}\.(jpg|png|webp)$' then return false;end if;
 begin sku:=split_part(p_path,'/',1)::uuid;exception when invalid_text_representation then return false;end;
 if a.role='administrator' then return exists(select 1 from loxada_merch.sku where id=sku);end if;
 if p_write or a.role<>'buyer' then return false;end if;
 return exists(select 1 from loxada_merch.product_media m where m.object_path=p_path and m.sku_id=sku and m.published_at is not null and m.withdrawn_at is null and loxada_merch.has_right(sku,'promotion') and loxada_merch.has_right(sku,'distribution') and exists(select 1 from loxada_merch.offer o where o.sku_id=sku and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp())));
end$$;
revoke all on function loxada_merch.media_allowed(text,boolean) from public,anon,service_role;
grant execute on function loxada_merch.media_allowed(text,boolean) to authenticated;
create policy merch_media_insert on storage.objects for insert to authenticated with check(bucket_id='merch-product-media' and loxada_merch.media_allowed(name,true));
create policy merch_media_read on storage.objects for select to authenticated using(bucket_id='merch-product-media' and loxada_merch.media_allowed(name,false));
create function public.merch_media_command(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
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
 update loxada_merch.product_media set published_at=coalesce(published_at,clock_timestamp()) where id=k;return k;
 elsif p_action='withdraw' then update loxada_merch.product_media set withdrawn_at=coalesce(withdrawn_at,clock_timestamp()) where id=k;return k;
 else raise exception 'invalid action';end if;
end$$;
create function public.merch_media_path(p_id uuid) returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare m loxada_merch.product_media;
begin
 select * into m from loxada_merch.product_media where id=p_id;
 if not found or not loxada_merch.media_allowed(m.object_path,false) then raise exception 'not authorized' using errcode='42501';end if;
 return jsonb_build_object('path',m.object_path,'mime',m.mime_type);
end$$;
revoke all on function public.merch_media_command(text,jsonb),public.merch_media_path(uuid) from public,anon,service_role;
grant execute on function public.merch_media_command(text,jsonb),public.merch_media_path(uuid) to authenticated;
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
 where loxada_merch.has_right(s.id,'distribution') and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and st.on_hand-st.reserved-st.allocated>0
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
CREATE OR REPLACE FUNCTION public.merch_workspace(p_section text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; j jsonb;
begin
 a:=loxada_merch.workspace_actor();
 case p_section
 when 'products' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select p.id,p.name,p.category,p.franchise,p.description,coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'code',s.code,'variant_label',s.variant_label,'size_label',s.size_label) order by s.variant_label) from loxada_merch.sku s where s.product_id=p.id),'[]') variants from loxada_merch.product p order by p.name,p.id limit 200) x;
 when 'catalog' then
  if a.role='buyer' then
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.name,s.category,s.description,o.id offer_id,o.unit_minor,(st.on_hand-st.reserved-st.allocated>0) available from loxada_merch.sku s join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id where loxada_merch.has_right(s.id,'distribution') and o.effective_from<=now() and (o.effective_to is null or o.effective_to>now()) and st.on_hand-st.reserved-st.allocated>0 order by s.name limit 200) x;
  elsif a.role='administrator' then
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.code,s.name,s.category,s.description,s.rights_reference,s.product_id,s.variant_label,s.size_label,coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'alt',m.alt_text,'published',m.published_at is not null,'withdrawn',m.withdrawn_at is not null,'evidence',m.asset_evidence) order by m.created_at,m.id) from loxada_merch.product_media m where m.sku_id=s.id),'[]') media,coalesce(st.on_hand,0) on_hand,coalesce(st.reserved,0) reserved,coalesce(st.allocated,0) allocated,o.unit_minor from loxada_merch.sku s left join loxada_merch.stock st on st.sku_id=s.id left join lateral (select unit_minor from loxada_merch.offer where sku_id=s.id and effective_from<=now() and (effective_to is null or effective_to>now()) order by effective_from desc limit 1) o on true order by s.name limit 200) x;
  else
   raise exception 'supplier catalog not available' using errcode='42501';
  end if;
 when 'requests' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select r.id,s.name,r.quantity,r.specifications,r.required_by,ac.display_name supplier,ac.role supplier_role,r.supplier_id from loxada_merch.supply_request r join loxada_merch.sku s on s.id=r.sku_id join loxada_merch.account ac on ac.id=r.supplier_id where a.role='administrator' or (r.supplier_id=a.id and exists(select 1 from loxada_merch.supplier_relationship where supplier_id=a.id and active)) order by r.created_at desc limit 200) x;
 when 'relationships' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select ac.id,ac.display_name name,ac.role,coalesce(r.active,false) eligible,r.evidence,r.reviewed_at from loxada_merch.account ac left join loxada_merch.supplier_relationship r on r.supplier_id=ac.id where ac.role in ('wholesale_supplier','commission_supplier') and ac.active order by ac.display_name limit 200) x;
 when 'quotes' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select q.id,q.quantity,q.unit_cost_minor,q.terms,q.valid_until,q.declined_at,q.intent_id,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.supplier_decision,s.name,ac.display_name supplier,i.state intent_state from loxada_merch.supplier_quote q join loxada_merch.sku s on s.id=q.sku_id join loxada_merch.account ac on ac.id=q.supplier_id left join loxada_merch.procurement_intent i on i.id=q.intent_id where a.role='administrator' or q.supplier_id=a.id order by q.created_at desc limit 200) x;
 when 'supply' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select c.id,s.name,ac.display_name supplier,c.quantity,c.unit_cost_minor,coalesce((select sum(quantity) from loxada_merch.receipt where commitment_id=c.id),0) received,coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'quantity',d.quantity,'evidence',d.evidence,'inspected',d.inspected_at is not null,'accepted_quantity',d.accepted_quantity,'observed_quantity',d.observed_quantity,'observation_evidence',d.observation_evidence,'rejected_disposition',d.rejected_disposition,'rejection_reason',d.rejection_reason) order by d.submitted_at) from loxada_merch.supply_delivery d where d.commitment_id=c.id),'[]') deliveries from loxada_merch.supplier_commitment c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=c.supplier_id where a.role='administrator' or c.supplier_id=a.id order by c.bound_at desc limit 200) x;
 when 'settlement' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select p.id,s.name,ac.display_name supplier,p.amount_minor,p.due_on,r.quantity,i.invoice_ref,ss.confirmed_at,case when ss.id is not null then 'settled' when i.id is not null then 'invoiced' else 'awaiting_invoice' end state,case when a.role='administrator' then cfg.supplier_sandbox_enabled else false end sandbox_enabled from loxada_merch.supplier_payable p join loxada_merch.receipt r on r.id=p.receipt_id join loxada_merch.supplier_commitment c on c.id=p.commitment_id join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=p.supplier_id cross join loxada_merch.checkout_config cfg left join loxada_merch.supplier_invoice i on i.payable_id=p.id left join loxada_merch.supplier_settlement ss on ss.payable_id=p.id where a.role='administrator' or p.supplier_id=a.id order by p.due_on,p.id limit 200) x;
 when 'orders' then
  if a.role not in ('administrator','buyer') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;;
