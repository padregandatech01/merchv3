-- FR-ME05/06 and I08: stable product identity independent of sellable SKU and source supplier.
do $$begin if exists(select 1 from loxada_merch.sku) then raise exception 'existing SKU mapping required';end if;end$$;
create table loxada_merch.product(id uuid primary key default gen_random_uuid(),name text not null check(length(trim(name)) between 1 and 200),category text not null check(length(trim(category)) between 1 and 100),franchise text check(length(trim(franchise)) between 1 and 150),description text check(length(description)<=2000),created_by uuid not null references loxada_merch.account(id),created_at timestamptz not null default clock_timestamp());
alter table loxada_merch.sku add column product_id uuid not null references loxada_merch.product(id),add column variant_label text not null check(length(trim(variant_label)) between 1 and 150),add column size_label text check(length(trim(size_label)) between 1 and 100),add column base_unit text not null default 'each' check(base_unit='each'),add unique(product_id,variant_label);
alter table loxada_merch.product enable row level security;
revoke all on loxada_merch.product from public,anon,authenticated,service_role;
create index sku_product_idx on loxada_merch.sku(product_id);
CREATE OR REPLACE FUNCTION public.merch_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; q loxada_merch.supplier_quote; c loxada_merch.supplier_commitment; d loxada_merch.supply_delivery; k uuid; result uuid; qty bigint; cost bigint; at_time timestamptz; ref text; req loxada_merch.supply_request; lead integer; pack integer; accepted text; product_row loxada_merch.product;
begin
 a:=loxada_merch.workspace_actor();
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 if p_action='submit_quote' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  perform loxada_merch.require_supplier_relationship(a.id);
  select * into strict req from loxada_merch.supply_request where id=(p_data->>'id')::uuid and supplier_id=a.id;
  k:=req.sku_id;lead:=(p_data->>'lead_days')::integer;pack:=(p_data->>'pack_size')::integer; qty:=(p_data->>'quantity')::bigint;cost:=(p_data->>'cost')::bigint;
  if qty is null or pack is null or pack<1 or qty%pack<>0 or qty>req.quantity then raise exception 'invalid quoted units';end if;
  at_time:=(p_data->>'valid_until')::timestamptz;
  if at_time<=clock_timestamp() or at_time>clock_timestamp()+interval '366 days' then raise exception 'invalid validity';end if;
  insert into loxada_merch.supplier_quote(id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,request_id,lead_days,pack_size,rights_terms) values((p_data->>'key')::uuid,a.id,k,qty,cost,p_data->>'terms',at_time,req.id,lead,pack,p_data->>'rights_terms') on conflict(id) do nothing returning id into result;
  if result is null then select id into result from loxada_merch.supplier_quote where id=(p_data->>'key')::uuid and supplier_id=a.id and sku_id=k and quantity=qty and unit_cost_minor=cost and terms=p_data->>'terms' and valid_until=at_time and request_id=req.id and lead_days=lead and pack_size=pack and rights_terms=p_data->>'rights_terms'; if result is null then raise exception 'quote key conflict';end if;end if;
  return result;
 elsif p_action='supplier_accept_order' or p_action='supplier_decline_order' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  perform loxada_merch.require_supplier_relationship(a.id);
  select * into strict q from loxada_merch.supplier_quote where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  accepted:=case when p_action='supplier_accept_order' then 'accepted' else 'declined' end;
  if q.supplier_decision is not null then if q.supplier_decision<>accepted then raise exception 'decision conflict';end if;return q.id;end if;
  if q.valid_until<=clock_timestamp() or not exists(select 1 from loxada_merch.procurement_intent i join loxada_merch.authority_evidence e on e.id=i.hold_id where i.id=q.intent_id and i.state='granted' and e.expires_at>clock_timestamp()) then raise exception 'current authorized order required';end if;
  update loxada_merch.supplier_quote set supplier_decision=accepted,supplier_decided_at=clock_timestamp() where id=q.id;return q.id;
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
  insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,evidence_hash,created_by) values(q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,encode(sha256(convert_to(jsonb_build_object('quote',q.id,'supplier',q.supplier_id,'sku',q.sku_id,'quantity',q.quantity,'cost',q.unit_cost_minor,'terms',q.terms,'valid_until',q.valid_until,'request',q.request_id,'lead_days',q.lead_days,'pack_size',q.pack_size,'rights_terms',q.rights_terms)::text,'UTF8')),'hex'),a.id) returning id into result;
  update loxada_merch.supplier_quote set intent_id=result where id=q.id;
  perform loxada_link.request_intent(result,a.id);
 when 'decline_quote' then
  update loxada_merch.supplier_quote set declined_at=clock_timestamp() where id=(p_data->>'id')::uuid and intent_id is null and declined_at is null returning id into result;
  if result is null then raise exception 'quote not available';end if;
 when 'bind_intent','release_intent' then
  select * into strict q from loxada_merch.supplier_quote where intent_id=(p_data->>'id')::uuid for update;
  if p_action='bind_intent' then perform loxada_merch.require_supplier_relationship(q.supplier_id);if q.valid_until<=clock_timestamp() or q.supplier_decision is distinct from 'accepted' then raise exception 'current mutual acceptance required';end if;end if;
  result:=loxada_link.resolve_intent(q.intent_id,a.id,p_action='bind_intent');
 when 'receive_delivery' then
  select * into strict d from loxada_merch.supply_delivery where id=(p_data->>'id')::uuid for update;
  qty:=(p_data->>'quantity')::bigint;ref:=nullif(trim(p_data->>'evidence'),'');
  if qty is null or qty<0 or qty>d.quantity or (qty<d.quantity and ref is null) or coalesce(length(ref),0)>500 then raise exception 'invalid inspection';end if;
  if d.inspected_at is not null then if (d.accepted_quantity,d.rejection_reason) is distinct from (qty,ref) then raise exception 'inspection conflict';end if;return coalesce(d.receipt_id,d.id);end if;
  if qty>0 then result:=loxada_merch.accept_receipt(a.id,d.commitment_id,'delivery:'||d.id,qty);end if;
  update loxada_merch.supply_delivery set receipt_id=result,accepted_quantity=qty,rejection_reason=ref,inspected_at=clock_timestamp() where id=d.id;
  result:=coalesce(result,d.id);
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
end $function$;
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
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.name,s.category,s.description,o.id offer_id,o.unit_minor,(st.on_hand-st.reserved-st.allocated>0) available from loxada_merch.sku s join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id where o.effective_from<=now() and (o.effective_to is null or o.effective_to>now()) and st.on_hand-st.reserved-st.allocated>0 order by s.name limit 200) x;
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
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select q.id,q.quantity,q.unit_cost_minor,q.terms,q.valid_until,q.declined_at,q.intent_id,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.supplier_decision,s.name,ac.display_name supplier,i.state intent_state from loxada_merch.supplier_quote q join loxada_merch.sku s on s.id=q.sku_id join loxada_merch.account ac on ac.id=q.supplier_id left join loxada_merch.procurement_intent i on i.id=q.intent_id where a.role='administrator' or q.supplier_id=a.id order by q.created_at desc limit 200) x;
 when 'supply' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select c.id,s.name,ac.display_name supplier,c.quantity,c.unit_cost_minor,coalesce((select sum(quantity) from loxada_merch.receipt where commitment_id=c.id),0) received,coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'quantity',d.quantity,'evidence',d.evidence,'inspected',d.inspected_at is not null,'accepted_quantity',d.accepted_quantity,'rejection_reason',d.rejection_reason) order by d.submitted_at) from loxada_merch.supply_delivery d where d.commitment_id=c.id),'[]') deliveries from loxada_merch.supplier_commitment c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=c.supplier_id where a.role='administrator' or c.supplier_id=a.id order by c.bound_at desc limit 200) x;
 when 'orders' then
  if a.role not in ('administrator','buyer') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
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
 where o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and st.on_hand-st.reserved-st.allocated>0
 ), page as (
 select * from eligible e where
 (search_value='' or position(search_value in lower(e.name||' '||coalesce(e.description,'')||' '||coalesce(e.franchise,'')||' '||coalesce(e.size_label,'')))>0)
 and (category_value='' or e.category=category_value)
 and (p_min_minor is null or e.unit_minor>=p_min_minor) and (p_max_minor is null or e.unit_minor<=p_max_minor)
 and (last_id is null or (e.sort_name,e.id)>(last_name,last_id)) order by e.sort_name,e.id limit 25
 ), visible as (select * from page order by sort_name,id limit 24)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(v)-'sort_name' order by sort_name,id) from visible v),'[]'),'categories',coalesce((select jsonb_agg(category order by category) from (select distinct category from eligible where category is not null) cats),'[]'),'next',case when (select count(*) from page)>24 then (select jsonb_build_object('scope',scope,'name',sort_name,'id',id) from visible order by sort_name desc,id desc limit 1) end) into result;
 return result;
end$function$;;
