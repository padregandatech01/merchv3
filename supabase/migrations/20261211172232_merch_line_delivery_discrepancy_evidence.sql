create table loxada_merch.delivery_observation(id uuid primary key,shipment_line_id uuid not null references loxada_merch.shipment_line(id),received_quantity bigint not null check(received_quantity>=0),evidence text not null check(length(trim(evidence)) between 1 and 2000),recorded_by uuid not null references loxada_merch.account(id),recorded_at timestamptz not null default clock_timestamp());
create index delivery_observation_latest on loxada_merch.delivery_observation(shipment_line_id,recorded_at desc,id desc);
alter table loxada_merch.delivery_observation enable row level security;
revoke all on loxada_merch.delivery_observation from public,anon,authenticated,service_role;
create function loxada_merch.has_delivery_discrepancy(p_order uuid) returns boolean language sql stable set search_path=pg_catalog as $$
 select exists(select 1 from loxada_merch.shipment sh join loxada_merch.shipment_line sl on sl.shipment_id=sh.id join lateral(select received_quantity from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 1) obs on true where sh.order_id=p_order and obs.received_quantity<sl.quantity)
$$;
revoke all on function loxada_merch.has_delivery_discrepancy(uuid) from public,anon,authenticated,service_role;
create function public.merch_record_delivery_observation(p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;o loxada_merch.customer_order;sl loxada_merch.shipment_line;obs loxada_merch.delivery_observation;k uuid;qty bigint;ev text;previous bigint;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>8000 then raise exception 'invalid observation';end if;
 k:=(p_data->>'key')::uuid;qty:=(p_data->>'quantity')::bigint;ev:=trim(p_data->>'evidence');
 select * into strict o from loxada_merch.customer_order where id=(p_data->>'id')::uuid for update;
 select sl0.* into strict sl from loxada_merch.shipment_line sl0 join loxada_merch.shipment sh on sh.id=sl0.shipment_id where sh.order_id=o.id and sl0.order_line_id=(p_data->>'line')::uuid;
 select * into obs from loxada_merch.delivery_observation where id=k;
 if found then if (obs.shipment_line_id,obs.received_quantity,obs.evidence,obs.recorded_by) is distinct from (sl.id,qty,ev,a.id) then raise exception 'observation conflict';end if;return k;end if;
 if o.state<>'dispatched' or k is null or qty is null or qty<0 or qty>sl.quantity or coalesce(length(ev),0) not between 1 and 2000 then raise exception 'dispatched line and physical evidence required';end if;
 select received_quantity into previous from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 1;
 if previous is not null and qty<previous then raise exception 'receipt count decrease requires separate evidence correction';end if;
 insert into loxada_merch.delivery_observation(id,shipment_line_id,received_quantity,evidence,recorded_by) values(k,sl.id,qty,ev,a.id);
 return k;
end$$;
revoke all on function public.merch_record_delivery_observation(jsonb) from public,anon,service_role;
grant execute on function public.merch_record_delivery_observation(jsonb) to authenticated;
CREATE OR REPLACE FUNCTION loxada_merch.confirm_delivery(p_actor uuid, p_order uuid, p_evidence text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare o customer_order;s shipment;r record;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict o from customer_order where id=p_order for update;
 select * into strict s from shipment where order_id=p_order for update;
 if o.state='delivered' then if s.delivery_evidence is distinct from p_evidence then raise exception 'delivery conflict';end if;return s.id;end if;
 if o.state<>'dispatched' or coalesce(length(trim(p_evidence)),0)=0 then raise exception 'invalid delivery';end if;
 if loxada_merch.has_delivery_discrepancy(p_order) then raise exception 'unresolved physical delivery discrepancy';end if;
 update shipment set delivery_evidence=p_evidence,delivered_by=p_actor,delivered_at=now() where id=s.id;
 update customer_order set state='delivered' where id=p_order;
 for r in select sl.id,sl.quantity,l.id line_id,l.net_minor,sm.id movement_id,ce.value_delta_minor cost_delta from shipment_line sl join order_line l on l.id=sl.order_line_id left join stock_movement sm on sm.shipment_id=s.id and sm.sku_id=l.sku_id left join inventory_cost_entry ce on ce.movement_id=sm.id where sl.shipment_id=s.id loop
  if r.movement_id is null or r.cost_delta is null or r.cost_delta>0 then raise exception 'missing original acquisition cost';end if;
  insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('sale.line.fulfilled','fulfillment_line',r.id,'fulfill:'||r.id,jsonb_build_object('order_line_id',r.line_id::text,'shipment_line_id',r.id::text,'quantity',r.quantity::text,'unit','each','net_minor',r.net_minor::text,'currency','PHP'));
  insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('sale.cost.recorded','sale_cost',r.movement_id,'sale-cost:'||r.movement_id,jsonb_build_object('currency','PHP','cost_kind','delivery','cost_minor',(-r.cost_delta)::text,'fulfillment_line_id',r.id::text,'stock_movement_id',r.movement_id::text,'quantity',r.quantity::text,'unit','each'));
 end loop;
 return s.id;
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
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.code,s.name,s.category,s.description,s.rights_reference,s.product_id,s.variant_label,s.size_label,coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'alt',m.alt_text,'published',m.published_at is not null,'withdrawn',m.withdrawn_at is not null,'evidence',m.asset_evidence) order by m.created_at,m.id) from loxada_merch.product_media m where m.sku_id=s.id),'[]') media,(select value_minor from loxada_merch.inventory_cost_pool where sku_id=s.id) inventory_cost_minor,coalesce(st.on_hand,0) on_hand,coalesce(st.reserved,0) reserved,coalesce(st.allocated,0) allocated,o.unit_minor from loxada_merch.sku s left join loxada_merch.stock st on st.sku_id=s.id left join lateral (select unit_minor from loxada_merch.offer where sku_id=s.id and effective_from<=now() and (effective_to is null or effective_to>now()) order by effective_from desc limit 1) o on true order by s.name limit 200) x;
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
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;
CREATE OR REPLACE FUNCTION public.merch_work_queue()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; result jsonb;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(w) order by priority),'[]') into result from (
 select 1 priority,'quotes' section,'Review supplier quotations' name,count(*) quantity from loxada_merch.supplier_quote q where q.intent_id is null and q.declined_at is null and q.valid_until>clock_timestamp()
 union all select 2,'quotes','Bind accepted authorized commitments',count(*) from loxada_merch.supplier_quote q join loxada_merch.procurement_intent i on i.id=q.intent_id join loxada_merch.authority_evidence e on e.id=i.hold_id where i.state='granted' and q.supplier_decision='accepted' and q.valid_until>clock_timestamp() and e.expires_at>clock_timestamp()
 union all select 3,'supply','Inspect incoming shipments',count(*) from loxada_merch.supply_delivery where inspected_at is null
 union all select 4,'orders','Dispatch paid orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is null
 union all select 4,'orders','Review held paid orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is not null
 union all select 5,'orders','Confirm dispatched deliveries',count(*) from loxada_merch.customer_order where state='dispatched' and not loxada_merch.has_delivery_discrepancy(id)
 union all select 5,'orders','Resolve delivery discrepancies',count(*) from loxada_merch.customer_order where state='dispatched' and loxada_merch.has_delivery_discrepancy(id)
 union all select 6,'cases','Investigate unresolved cases',count(*) from loxada_merch.customer_case where state in('open','investigating','escalated')
 union all select 7,'orders','Release expired unpaid reservations',count(*) from loxada_merch.customer_order where state='awaiting_payment' and expires_at<=clock_timestamp()
 ) w where quantity>0;
 return result;
end$function$;;
