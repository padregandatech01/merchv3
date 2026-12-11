
-- Scoped operational first slice. No payment provider, invented stock, or direct client table grants.
alter table loxada_merch.sku add column category text, add column description text, add column rights_reference text;
create table loxada_merch.supplier_quote (
 id uuid primary key default gen_random_uuid(), supplier_id uuid not null references loxada_merch.account(id),
 sku_id uuid not null references loxada_merch.sku(id), quantity bigint not null check(quantity between 1 and 1000000),
 unit_cost_minor bigint not null check(unit_cost_minor between 1 and 1000000000), terms text not null check(length(trim(terms)) between 1 and 2000),
 valid_until timestamptz not null, created_at timestamptz not null default clock_timestamp(),
 intent_id uuid unique references loxada_merch.procurement_intent(id), declined_at timestamptz
);
alter table loxada_merch.supplier_quote enable row level security;
revoke all on loxada_merch.supplier_quote from public, anon, authenticated, service_role;
create table loxada_merch.supply_delivery (
 id uuid primary key default gen_random_uuid(), commitment_id uuid not null references loxada_merch.supplier_commitment(id),
 operation_key uuid not null unique, quantity bigint not null check(quantity>0), evidence text not null check(length(trim(evidence)) between 1 and 500),
 submitted_at timestamptz not null default clock_timestamp(), receipt_id uuid unique references loxada_merch.receipt(id)
);
alter table loxada_merch.supply_delivery enable row level security;
revoke all on loxada_merch.supply_delivery from public, anon, authenticated, service_role;
create function loxada_merch.workspace_actor() returns loxada_merch.account language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;
begin
 select * into a from loxada_merch.account where auth_id=loxada_enrollment.subject() and active for update;
 if a.id is null then raise exception 'not authorized' using errcode='42501'; end if;
 return a;
end $$;
revoke all on function loxada_merch.workspace_actor() from public,anon,authenticated,service_role;
create function public.merch_workspace(p_section text) returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account; j jsonb;
begin
 a:=loxada_merch.workspace_actor();
 case p_section
 when 'catalog' then
  if a.role='buyer' then
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.name,s.category,s.description,o.id offer_id,o.unit_minor,(st.on_hand-st.reserved-st.allocated>0) available from loxada_merch.sku s join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id where o.effective_from<=now() and (o.effective_to is null or o.effective_to>now()) and st.on_hand-st.reserved-st.allocated>0 order by s.name limit 200) x;
  elsif a.role='administrator' then
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.code,s.name,s.category,s.description,s.rights_reference,coalesce(st.on_hand,0) on_hand,coalesce(st.reserved,0) reserved,coalesce(st.allocated,0) allocated,o.unit_minor from loxada_merch.sku s left join loxada_merch.stock st on st.sku_id=s.id left join lateral (select unit_minor from loxada_merch.offer where sku_id=s.id and effective_from<=now() and (effective_to is null or effective_to>now()) order by effective_from desc limit 1) o on true order by s.name limit 200) x;
  else
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select id,code,name,category,description from loxada_merch.sku order by name limit 200) x;
  end if;
 when 'quotes' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select q.id,q.quantity,q.unit_cost_minor,q.terms,q.valid_until,q.declined_at,q.intent_id,s.name,ac.display_name supplier,i.state intent_state from loxada_merch.supplier_quote q join loxada_merch.sku s on s.id=q.sku_id join loxada_merch.account ac on ac.id=q.supplier_id left join loxada_merch.procurement_intent i on i.id=q.intent_id where a.role='administrator' or q.supplier_id=a.id order by q.created_at desc limit 200) x;
 when 'supply' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select c.id,s.name,ac.display_name supplier,c.quantity,c.unit_cost_minor,coalesce((select sum(quantity) from loxada_merch.receipt where commitment_id=c.id),0) received,coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'quantity',d.quantity,'evidence',d.evidence,'accepted',d.receipt_id is not null) order by d.submitted_at) from loxada_merch.supply_delivery d where d.commitment_id=c.id),'[]') deliveries from loxada_merch.supplier_commitment c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=c.supplier_id where a.role='administrator' or c.supplier_id=a.id order by c.bound_at desc limit 200) x;
 when 'orders' then
  if a.role not in ('administrator','buyer') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,o.total_minor,o.accepted_at,o.expires_at,s.name,l.quantity,l.unit_minor,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.order_line l on l.order_id=o.id join loxada_merch.sku s on s.id=l.sku_id join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $$;
revoke all on function public.merch_workspace(text) from public,anon,authenticated,service_role;
grant execute on function public.merch_workspace(text) to authenticated;
create function public.merch_command(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account; q loxada_merch.supplier_quote; c loxada_merch.supplier_commitment; d loxada_merch.supply_delivery; k uuid; result uuid; qty bigint; cost bigint; at_time timestamptz; ref text;
begin
 a:=loxada_merch.workspace_actor();
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 if p_action='submit_quote' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  k:=(p_data->>'sku')::uuid; qty:=(p_data->>'quantity')::bigint;cost:=(p_data->>'cost')::bigint;
  at_time:=(p_data->>'valid_until')::timestamptz;
  if at_time<=clock_timestamp() or at_time>clock_timestamp()+interval '366 days' then raise exception 'invalid validity';end if;
  insert into loxada_merch.supplier_quote(id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until) values((p_data->>'key')::uuid,a.id,k,qty,cost,p_data->>'terms',at_time) on conflict(id) do nothing returning id into result;
  if result is null then select id into result from loxada_merch.supplier_quote where id=(p_data->>'key')::uuid and supplier_id=a.id and sku_id=k and quantity=qty and unit_cost_minor=cost and terms=p_data->>'terms' and valid_until=at_time; if result is null then raise exception 'quote key conflict';end if;end if;
  return result;
 elsif p_action='submit_delivery' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select * into strict c from loxada_merch.supplier_commitment where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  qty:=(p_data->>'quantity')::bigint;k:=(p_data->>'key')::uuid;
  select * into d from loxada_merch.supply_delivery where operation_key=k;
  if found then if (d.commitment_id,d.quantity,d.evidence) is distinct from (c.id,qty,p_data->>'evidence') then raise exception 'delivery key conflict';end if;return d.id;end if;
  if qty<=0 or qty+coalesce((select sum(quantity) from loxada_merch.supply_delivery where commitment_id=c.id),0)>c.quantity then raise exception 'quantity exceeds commitment';end if;
  insert into loxada_merch.supply_delivery(commitment_id,operation_key,quantity,evidence) values(c.id,k,qty,p_data->>'evidence') returning id into result;return result;
 end if;
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 case p_action
 when 'create_sku' then
  if coalesce(length(trim(p_data->>'code')),0) not between 1 and 80 or coalesce(length(trim(p_data->>'name')),0) not between 1 and 200 or coalesce(length(trim(p_data->>'category')),0) not between 1 and 100 or coalesce(length(trim(p_data->>'rights')),0) not between 1 and 500 then raise exception 'required product details';end if;
  insert into loxada_merch.sku(code,name,category,description,rights_reference) values(trim(p_data->>'code'),trim(p_data->>'name'),trim(p_data->>'category'),p_data->>'description',trim(p_data->>'rights')) returning id into result;
 when 'request_quote' then
  select * into strict q from loxada_merch.supplier_quote where id=(p_data->>'id')::uuid for update;
  if q.intent_id is not null then return q.intent_id;end if;
  if q.valid_until<=clock_timestamp() or q.declined_at is not null then raise exception 'quote not valid';end if;
  insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,evidence_hash,created_by) values(q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,encode(sha256(convert_to(jsonb_build_object('quote',q.id,'supplier',q.supplier_id,'sku',q.sku_id,'quantity',q.quantity,'cost',q.unit_cost_minor,'terms',q.terms,'valid_until',q.valid_until)::text,'UTF8')),'hex'),a.id) returning id into result;
  update loxada_merch.supplier_quote set intent_id=result where id=q.id;
  perform loxada_link.request_intent(result,a.id);
 when 'decline_quote' then
  update loxada_merch.supplier_quote set declined_at=clock_timestamp() where id=(p_data->>'id')::uuid and intent_id is null and declined_at is null returning id into result;
  if result is null then raise exception 'quote not available';end if;
 when 'bind_intent','release_intent' then
  select * into strict q from loxada_merch.supplier_quote where intent_id=(p_data->>'id')::uuid for update;
  if p_action='bind_intent' and q.valid_until<=clock_timestamp() then raise exception 'quote expired';end if;
  result:=loxada_link.resolve_intent(q.intent_id,a.id,p_action='bind_intent');
 when 'receive_delivery' then
  select * into strict d from loxada_merch.supply_delivery where id=(p_data->>'id')::uuid for update;
  if d.receipt_id is not null then return d.receipt_id;end if;
  result:=loxada_merch.accept_receipt(a.id,d.commitment_id,'delivery:'||d.id,d.quantity);
  update loxada_merch.supply_delivery set receipt_id=result where id=d.id;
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
end $$;
revoke all on function public.merch_command(text,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.merch_command(text,jsonb) to authenticated;
