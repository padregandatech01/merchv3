-- P05: scoped, versioned staff-reviewed rights record, not a legal determination.
create table loxada_merch.sku_rights(
 id uuid primary key, sku_id uuid not null references loxada_merch.sku(id), rights_holder text not null check(length(trim(rights_holder)) between 1 and 200),
 evidence_ref text not null check(length(trim(evidence_ref)) between 1 and 500), covered_version text not null check(length(trim(covered_version)) between 1 and 200),
 territory text not null check(territory='PH'), distribution boolean not null, manufacture boolean not null, promotion boolean not null,
 restrictions text not null check(length(trim(restrictions)) between 1 and 2000), valid_from timestamptz not null,valid_to timestamptz not null,
 reviewed_by uuid not null references loxada_merch.account(id),reviewed_at timestamptz not null default clock_timestamp(),
 revoked_at timestamptz,revoked_by uuid references loxada_merch.account(id),revocation_reason text,
 check(valid_to>valid_from),check(distribution or manufacture or promotion),check((revoked_at is null and revoked_by is null and revocation_reason is null) or (revoked_at is not null and revoked_by is not null and length(trim(revocation_reason))>0)));
create index sku_rights_scope on loxada_merch.sku_rights(sku_id,valid_from,valid_to);
alter table loxada_merch.sku_rights enable row level security;
revoke all on loxada_merch.sku_rights from public,anon,authenticated,service_role;
create function loxada_merch.has_right(p_sku uuid,p_scope text,p_at timestamptz default clock_timestamp()) returns boolean language sql stable set search_path=pg_catalog as $$
 select exists(select 1 from loxada_merch.sku_rights r where r.sku_id=p_sku and r.territory='PH' and r.revoked_at is null and r.valid_from<=p_at and r.valid_to>p_at and case p_scope when 'distribution' then r.distribution when 'manufacture' then r.manufacture when 'promotion' then r.promotion else false end)
$$;
revoke all on function loxada_merch.has_right(uuid,text,timestamptz) from public,anon,authenticated,service_role;
create function loxada_merch.require_distribution(p_sku uuid) returns void language plpgsql set search_path=pg_catalog as $$
begin
 -- Serialize revocation and sale/commitment on the stable SKU row.
 perform 1 from loxada_merch.sku where id=p_sku for update;
 if not loxada_merch.has_right(p_sku,'distribution') then raise exception 'current distribution rights required';end if;
end$$;
revoke all on function loxada_merch.require_distribution(uuid) from public,anon,authenticated,service_role;
create function public.merch_rights_command(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account; k uuid; s uuid;r loxada_merch.sku_rights;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>5000 then raise exception 'invalid input';end if;
 if p_action='record_rights' then
 k:=(p_data->>'key')::uuid;s:=(p_data->>'id')::uuid;
 perform 1 from loxada_merch.sku where id=s for update;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by)
 values(k,s,trim(p_data->>'holder'),trim(p_data->>'evidence'),trim(p_data->>'covered_version'),'PH',(p_data->>'distribution')::boolean,(p_data->>'manufacture')::boolean,(p_data->>'promotion')::boolean,trim(p_data->>'restrictions'),(p_data->>'valid_from')::timestamptz,(p_data->>'valid_to')::timestamptz,a.id);
 return k;
 elsif p_action='revoke_rights' then
 k:=(p_data->>'id')::uuid;select sku_id into strict s from loxada_merch.sku_rights where id=k;
 perform 1 from loxada_merch.sku where id=s for update;
 select * into strict r from loxada_merch.sku_rights where id=k for update;
 if coalesce(length(trim(p_data->>'evidence')),0) not between 1 and 500 then raise exception 'reason required';end if;
 if r.revoked_at is not null then if r.revocation_reason is distinct from trim(p_data->>'evidence') then raise exception 'revocation conflict';end if;return k;end if;
 update loxada_merch.sku_rights set revoked_at=clock_timestamp(),revoked_by=a.id,revocation_reason=trim(p_data->>'evidence') where id=k;
 return k;
 else raise exception 'invalid action';end if;
end$$;
create function public.merch_rights_workspace() returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 return coalesce((select jsonb_agg(to_jsonb(x)) from (select s.id,s.name,loxada_merch.has_right(s.id,'distribution') eligible,coalesce((select jsonb_agg(to_jsonb(r)-'reviewed_by'-'revoked_by' order by r.reviewed_at desc) from loxada_merch.sku_rights r where r.sku_id=s.id),'[]') rights from loxada_merch.sku s order by s.name,s.id limit 200) x),'[]');
end$$;
revoke all on function public.merch_rights_command(text,jsonb),public.merch_rights_workspace() from public,anon,service_role;
grant execute on function public.merch_rights_command(text,jsonb),public.merch_rights_workspace() to authenticated;
create function loxada_merch.guard_offer_rights() returns trigger language plpgsql set search_path=pg_catalog as $$
begin perform loxada_merch.require_distribution(new.sku_id);return new;end$$;
revoke all on function loxada_merch.guard_offer_rights() from public,anon,authenticated,service_role;
create trigger offer_rights_gate before insert on loxada_merch.offer for each row execute function loxada_merch.guard_offer_rights();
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
 where loxada_merch.has_right(s.id,'distribution') and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and st.on_hand-st.reserved-st.allocated>0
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
 select s.id,s.name,s.category,s.description,s.product_id,s.variant_label,s.size_label,p.franchise,o.id offer_id,o.unit_minor,true available,lower(s.name) sort_name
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
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.code,s.name,s.category,s.description,s.rights_reference,s.product_id,s.variant_label,s.size_label,coalesce(st.on_hand,0) on_hand,coalesce(st.reserved,0) reserved,coalesce(st.allocated,0) allocated,o.unit_minor from loxada_merch.sku s left join loxada_merch.stock st on st.sku_id=s.id left join lateral (select unit_minor from loxada_merch.offer where sku_id=s.id and effective_from<=now() and (effective_to is null or effective_to>now()) order by effective_from desc limit 1) o on true order by s.name limit 200) x;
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
end $function$;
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
 perform loxada_merch.require_distribution(o.sku_id);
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
 perform loxada_merch.require_distribution(r.sku_id);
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
  perform loxada_merch.require_distribution(o.sku_id);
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
 select jsonb_build_object('enabled',cfg.classroom_enabled,'cart',coalesce((select jsonb_agg(jsonb_build_object('id',c.sku_id,'name',s.name,'quantity',c.quantity,'offer_id',c.offer_id,'unit_minor',o.unit_minor,'available',loxada_merch.has_right(c.sku_id,'distribution') and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and coalesce(st.on_hand-st.reserved-st.allocated,0)>=c.quantity) order by s.name) from loxada_merch.cart_line c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.offer o on o.id=c.offer_id left join loxada_merch.stock st on st.sku_id=c.sku_id where c.buyer_id=a.id),'[]'),'quotes',coalesce((select jsonb_agg(to_jsonb(x)) from (select q.id,coalesce((select string_agg(s.name,', ' order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id),(select s.name from loxada_merch.offer o join loxada_merch.sku s on s.id=o.sku_id where o.id=q.offer_id)) name,coalesce((select sum(quantity) from loxada_merch.quote_line where quote_id=q.id),q.quantity) quantity,q.unit_minor,q.shipping_minor,coalesce((select sum(quantity*unit_minor) from loxada_merch.quote_line where quote_id=q.id),q.quantity*q.unit_minor)+q.shipping_minor total_minor,q.expires_at,(select jsonb_agg(jsonb_build_object('name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id) lines from loxada_merch.quote q where q.buyer_id=a.id and q.expires_at>clock_timestamp() and not exists(select 1 from loxada_merch.customer_order co where co.quote_id=q.id) order by q.expires_at desc limit 30) x),'[]')) into result;
 else raise exception 'not authorized' using errcode='42501';end if;return result;
end$function$;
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
  perform loxada_merch.require_distribution(r.sku_id);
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
CREATE OR REPLACE FUNCTION loxada_merch.bind_commitment(p_actor uuid, p_authority uuid, p_sku uuid, p_quantity bigint, p_cost bigint)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare a loxada_merch.authority_evidence%rowtype; c loxada_merch.supplier_commitment%rowtype; result uuid;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict a from loxada_merch.authority_evidence where id=p_authority for update;
 select * into c from loxada_merch.supplier_commitment where authority_id=p_authority;
 if found then
  if (c.sku_id,c.quantity,c.unit_cost_minor) is distinct from (p_sku,p_quantity,p_cost) then raise exception 'authority reused with different terms'; end if;
  return c.id;
 end if;
 perform loxada_merch.require_distribution(p_sku);
 if exists(select 1 from loxada_merch.account where id=a.supplier_id and role='commission_supplier') and not loxada_merch.has_right(p_sku,'manufacture') then raise exception 'current manufacture rights required';end if;
 if a.expires_at<=clock_timestamp() or p_quantity<=0 or p_cost<=0 or p_quantity*p_cost<>a.amount_minor or (p_sku,p_quantity,p_cost) is distinct from (a.sku_id,a.quantity,a.unit_cost_minor) then raise exception 'authority scope invalid'; end if;
 perform 1 from loxada_merch.account where id=a.supplier_id and active and role in ('wholesale_supplier','commission_supplier') for update;
 if not found then raise exception 'supplier not eligible'; end if;
 insert into loxada_merch.supplier_commitment(supplier_id,sku_id,authority_id,quantity,unit_cost_minor) values(a.supplier_id,p_sku,p_authority,p_quantity,p_cost) returning id into result;
 return result;
end $function$;;
