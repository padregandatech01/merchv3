-- One dispatched shipment; permanent shortfall must preserve the original dispatch and exact financial remedy.
alter table loxada_merch.customer_order drop constraint customer_order_state_check,add check(state in('awaiting_payment','paid','dispatched','delivered','expired','cancelled','partially_delivered','delivery_failed'));
create table loxada_merch.delivery_shortfall(order_id uuid primary key references loxada_merch.customer_order(id),case_id uuid not null unique references loxada_merch.customer_case(id),recorded_by uuid not null references loxada_merch.account(id),evidence text not null check(length(trim(evidence)) between 1 and 2000),recorded_at timestamptz not null default clock_timestamp(),completed_at timestamptz);
create table loxada_merch.delivery_shortfall_line(shipment_line_id uuid primary key references loxada_merch.shipment_line(id),order_id uuid not null references loxada_merch.delivery_shortfall(order_id),observation_id uuid not null unique references loxada_merch.delivery_observation(id),received_quantity bigint not null check(received_quantity>=0),missing_quantity bigint not null check(missing_quantity>=0),received_minor bigint not null check(received_minor>=0),missing_minor bigint not null check(missing_minor>=0),received_cost_minor bigint not null check(received_cost_minor>=0),missing_cost_minor bigint not null check(missing_cost_minor>=0),check(received_quantity+missing_quantity>0));
create table loxada_merch.shortfall_refund_proposal(proposal_id uuid primary key references loxada_merch.refund_proposal(id),shipment_line_id uuid not null references loxada_merch.delivery_shortfall_line(shipment_line_id));
alter table loxada_merch.delivery_shortfall enable row level security;
alter table loxada_merch.delivery_shortfall_line enable row level security;
alter table loxada_merch.shortfall_refund_proposal enable row level security;
revoke all on loxada_merch.delivery_shortfall,loxada_merch.delivery_shortfall_line,loxada_merch.shortfall_refund_proposal from public,anon,authenticated,service_role;
create function public.merch_shortfall_command(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;o loxada_merch.customer_order;s loxada_merch.delivery_shortfall;r record;line loxada_merch.delivery_shortfall_line;ob loxada_merch.obligation;pr loxada_merch.refund_proposal;ch uuid;paid bigint;k uuid;ev text;missing_total bigint;received_total bigint;rf uuid;stamp timestamptz:=clock_timestamp();
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>8000 then raise exception 'invalid input';end if;
 k:=(p_data->>'key')::uuid;ev:=trim(p_data->>'evidence');
 select * into strict o from loxada_merch.customer_order where id=(p_data->>'id')::uuid for update;
 select * into s from loxada_merch.delivery_shortfall where order_id=o.id;
 if p_action='record_permanent_shortfall' then
  if s.order_id is not null then if s.case_id<>k or s.evidence is distinct from ev then raise exception 'shortfall conflict';end if;return o.id;end if;
  if o.state<>'dispatched' or k is null or coalesce(length(ev),0) not between 1 and 2000 or not loxada_merch.has_delivery_discrepancy(o.id) then raise exception 'verified permanent discrepancy required';end if;
  if exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.customer_case c on c.id=p.case_id where c.order_id=o.id and p.state<>'withdrawn') then raise exception 'existing refund requires reconciliation before shortfall';end if;
  insert into loxada_merch.customer_case(id,order_id,buyer_id,reason,description,state) values(k,o.id,o.buyer_id,'missing',ev,'escalated');
  insert into loxada_merch.delivery_shortfall(order_id,case_id,recorded_by,evidence) values(o.id,k,a.id,ev);
  for r in select sl.id,sl.quantity,l.net_minor,obs.id observation_id,obs.received_quantity,ce.value_delta_minor cost_delta from loxada_merch.shipment sh join loxada_merch.shipment_line sl on sl.shipment_id=sh.id join loxada_merch.order_line l on l.id=sl.order_line_id left join lateral(select * from loxada_merch.delivery_observation x where x.shipment_line_id=sl.id order by x.recorded_at desc,x.id desc limit 1)obs on true left join loxada_merch.stock_movement sm on sm.shipment_id=sh.id and sm.sku_id=l.sku_id left join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id where sh.order_id=o.id order by sl.id loop
   if r.observation_id is null or r.cost_delta is null or r.cost_delta>0 then raise exception 'every dispatched line needs receipt evidence and cost';end if;
   insert into loxada_merch.delivery_shortfall_line values(r.id,o.id,r.observation_id,r.received_quantity,r.quantity-r.received_quantity,floor(r.net_minor::numeric*r.received_quantity/r.quantity)::bigint,r.net_minor-floor(r.net_minor::numeric*r.received_quantity/r.quantity)::bigint,floor(-r.cost_delta::numeric*r.received_quantity/r.quantity)::bigint,-r.cost_delta-floor(-r.cost_delta::numeric*r.received_quantity/r.quantity)::bigint);
  end loop;
  return o.id;
 end if;
 if s.order_id is null then raise exception 'shortfall not recorded';end if;
 if p_action='complete_permanent_shortfall' and s.completed_at is not null then return o.id;end if;
 if s.completed_at is not null or o.state<>'dispatched' then raise exception 'shortfall not current';end if;
 if p_action='propose_shortfall_refund' then
  select * into strict line from loxada_merch.delivery_shortfall_line where order_id=o.id and shipment_line_id=(p_data->>'line')::uuid;
  select b.* into strict ob from loxada_merch.obligation b join loxada_merch.shipment_line sl on sl.order_line_id=b.order_line_id where sl.id=line.shipment_line_id for update of b;
  select m.id,ma.amount_minor into strict ch,paid from loxada_merch.money_event m join loxada_merch.money_allocation ma on ma.event_id=m.id where m.order_id=o.id and ma.obligation_id=ob.id and m.signed_minor>0;
  select * into pr from loxada_merch.refund_proposal where id=k;
  if found then if not exists(select 1 from loxada_merch.shortfall_refund_proposal sr where sr.proposal_id=k and sr.shipment_line_id=line.shipment_line_id) or pr.evidence is distinct from ev or pr.proposed_by<>a.id then raise exception 'refund replay conflict';end if;return k;end if;
  if line.missing_minor<=0 or line.missing_minor>paid or k is null or coalesce(length(ev),0) not between 1 and 2000 or exists(select 1 from loxada_merch.refund_proposal p where p.obligation_id=ob.id and p.state<>'withdrawn') then raise exception 'missing component already covered or invalid';end if;
  insert into loxada_merch.refund_proposal(id,case_id,order_line_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by) values(k,s.case_id,ob.order_line_id,ch,ob.id,line.missing_minor,'PHP',ev,encode(sha256(convert_to(jsonb_build_object('case',s.case_id,'line',ob.order_line_id,'return',null,'charge',ch,'obligation',ob.id,'amount_minor',line.missing_minor,'currency','PHP','evidence',ev)::text,'UTF8')),'hex'),a.id);
  insert into loxada_merch.shortfall_refund_proposal values(k,line.shipment_line_id);return k;
 elsif p_action='complete_permanent_shortfall' then
  if coalesce(length(ev),0) not between 1 and 2000 then raise exception 'final financial and shipping policy reconciliation evidence required';end if;
  if exists(select 1 from loxada_merch.delivery_shortfall_line dl where dl.order_id=o.id and dl.missing_minor>0 and not exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_operation op on op.proposal_id=sr.proposal_id and op.state='confirmed' join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where sr.shipment_line_id=dl.shipment_line_id and cf.amount_minor=dl.missing_minor)) then raise exception 'missing units require confirmed exact refund';end if;
  if exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.customer_case c on c.id=p.case_id where c.order_id=o.id and p.state<>'withdrawn' and not exists(select 1 from loxada_merch.shortfall_refund_proposal sr where sr.proposal_id=p.id)) then raise exception 'other refund requires reconciliation';end if;
  select sum(received_quantity),sum(missing_quantity) into received_total,missing_total from loxada_merch.delivery_shortfall_line where order_id=o.id;
  if missing_total is null or missing_total<=0 then raise exception 'missing line outcome';end if;
  update loxada_merch.delivery_shortfall set completed_at=stamp where order_id=o.id;
  update loxada_merch.customer_order set state=case when received_total=0 then 'delivery_failed' else 'partially_delivered' end where id=o.id;
  insert into loxada_merch.case_message(id,case_id,actor_id,body) values(gen_random_uuid(),s.case_id,a.id,ev);
  update loxada_merch.customer_case set state='resolved',updated_at=stamp where id=s.case_id;
  for r in select dl.*,sl.order_line_id,sm.id movement_id,obs.recorded_at observed_at from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.stock_movement sm on sm.shipment_id=sl.shipment_id and sm.sku_id=l.sku_id join loxada_merch.delivery_observation obs on obs.id=dl.observation_id where dl.order_id=o.id loop
   select op.id into rf from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_operation op on op.proposal_id=sr.proposal_id and op.state='confirmed' where sr.shipment_line_id=r.shipment_line_id;
   insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload,occurred_at) values('shipment.line.shortfall_resolved','shipment_line',r.shipment_line_id,'shortfall:'||r.shipment_line_id,jsonb_build_object('currency','PHP','order_line_id',r.order_line_id::text,'shipment_line_id',r.shipment_line_id::text,'stock_movement_id',r.movement_id::text,'received_quantity',r.received_quantity::text,'missing_quantity',r.missing_quantity::text,'received_minor',r.received_minor::text,'missing_minor',r.missing_minor::text,'received_cost_minor',r.received_cost_minor::text,'missing_cost_minor',r.missing_cost_minor::text,'refund_key',coalesce(rf::text,'none'),'unit','each'),r.observed_at);
  end loop;
  return o.id;
 else raise exception 'invalid shortfall action';end if;
end$$;
revoke all on function public.merch_shortfall_command(text,jsonb) from public,anon,service_role;
grant execute on function public.merch_shortfall_command(text,jsonb) to authenticated;
alter table loxada_merch.outbox drop constraint outbox_event_type_check,add check(event_type in('order.line.accepted','sale.line.fulfilled','money.verified','stock.movement.recorded','supplier.payable.recognized','supplier.settlement.confirmed','customer.refund.confirmed','sale.cost.recorded','shipping.refund.confirmed','sale.adjustment.recorded','shipment.line.shortfall_resolved'));
CREATE OR REPLACE FUNCTION public.merch_record_delivery_observation(p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;o loxada_merch.customer_order;sl loxada_merch.shipment_line;obs loxada_merch.delivery_observation;k uuid;qty bigint;ev text;previous bigint;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>8000 then raise exception 'invalid observation';end if;
 k:=(p_data->>'key')::uuid;qty:=(p_data->>'quantity')::bigint;ev:=trim(p_data->>'evidence');
 select * into strict o from loxada_merch.customer_order where id=(p_data->>'id')::uuid for update;
 select sl0.* into strict sl from loxada_merch.shipment_line sl0 join loxada_merch.shipment sh on sh.id=sl0.shipment_id where sh.order_id=o.id and sl0.order_line_id=(p_data->>'line')::uuid;
 select * into obs from loxada_merch.delivery_observation where id=k;
 if found then if (obs.shipment_line_id,obs.received_quantity,obs.evidence,obs.recorded_by) is distinct from (sl.id,qty,ev,a.id) then raise exception 'observation conflict';end if;return k;end if;
 if exists(select 1 from loxada_merch.delivery_shortfall where order_id=o.id) then raise exception 'permanent outcome frozen';end if;
 if o.state<>'dispatched' or k is null or qty is null or qty<0 or qty>sl.quantity or coalesce(length(ev),0) not between 1 and 2000 then raise exception 'dispatched line and physical evidence required';end if;
 select received_quantity into previous from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 1;
 if previous is not null and qty<previous then raise exception 'receipt count decrease requires separate evidence correction';end if;
 insert into loxada_merch.delivery_observation(id,shipment_line_id,received_quantity,evidence,recorded_by) values(k,sl.id,qty,ev,a.id);
 return k;
end$function$;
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
 if exists(select 1 from loxada_merch.delivery_shortfall where order_id=p_order) or loxada_merch.has_delivery_discrepancy(p_order) then raise exception 'unresolved physical delivery discrepancy';end if;
 update shipment set delivery_evidence=p_evidence,delivered_by=p_actor,delivered_at=now() where id=s.id;
 update customer_order set state='delivered' where id=p_order;
 for r in select sl.id,sl.quantity,l.id line_id,l.net_minor,sm.id movement_id,ce.value_delta_minor cost_delta from shipment_line sl join order_line l on l.id=sl.order_line_id left join stock_movement sm on sm.shipment_id=s.id and sm.sku_id=l.sku_id left join inventory_cost_entry ce on ce.movement_id=sm.id where sl.shipment_id=s.id loop
  if r.movement_id is null or r.cost_delta is null or r.cost_delta>0 then raise exception 'missing original acquisition cost';end if;
  insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('sale.line.fulfilled','fulfillment_line',r.id,'fulfill:'||r.id,jsonb_build_object('order_line_id',r.line_id::text,'shipment_line_id',r.id::text,'quantity',r.quantity::text,'unit','each','net_minor',r.net_minor::text,'currency','PHP'));
  insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('sale.cost.recorded','sale_cost',r.movement_id,'sale-cost:'||r.movement_id,jsonb_build_object('currency','PHP','cost_kind','delivery','cost_minor',(-r.cost_delta)::text,'fulfillment_line_id',r.id::text,'stock_movement_id',r.movement_id::text,'quantity',r.quantity::text,'unit','each'));
 end loop;
 return s.id;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.refund_case_complete(p_case uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
 select exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.refund_operation o on o.proposal_id=p.id join loxada_merch.refund_confirmation cf on cf.operation_id=o.id where p.case_id=p_case and o.state='confirmed')
 and not exists(select 1 from loxada_merch.refund_proposal p left join loxada_merch.refund_operation o on o.proposal_id=p.id left join loxada_merch.refund_confirmation cf on cf.operation_id=o.id where p.case_id=p_case and p.state<>'withdrawn' and (o.state is distinct from 'confirmed' or cf.operation_id is null))
 and not exists(select 1 from loxada_merch.customer_return r left join loxada_merch.return_disposition d on d.return_id=r.id where r.case_id=p_case and r.state<>'declined' and (r.state<>'inspected' or d.return_id is null))
 and not exists(select 1 from loxada_merch.paid_cancellation pc where pc.case_id=p_case and pc.state in('requested','approved'))
 and not exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.refund_operation op on op.proposal_id=p.id and op.state='confirmed' join loxada_merch.shipment_line sl on sl.order_line_id=p.order_line_id join loxada_merch.shipment sh on sh.id=sl.shipment_id and sh.delivered_at is not null where p.case_id=p_case and not exists(select 1 from loxada_merch.sale_adjustment sa where sa.refund_operation_id=op.id))
 and not exists(select 1 from loxada_merch.delivery_shortfall s where s.case_id=p_case and s.completed_at is null)
$function$;
CREATE OR REPLACE FUNCTION loxada_merch.source_evidence_audit()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
 with expected(event_type,entity_type,entity_id,effect_key,payload) as (
 select 'order.line.accepted','order_line',l.id,'accept:'||l.id,jsonb_build_object('order_id',o.id::text,'customer_key',o.buyer_id::text,'sku_id',l.sku_id::text,'offer_version_id',l.offer_id::text,'quantity',l.quantity::text,'unit','each','net_minor',l.net_minor::text,'currency',o.currency) from loxada_merch.order_line l join loxada_merch.customer_order o on o.id=l.order_id
 union all select 'sale.line.fulfilled','fulfillment_line',sl.id,'fulfill:'||sl.id,jsonb_build_object('order_line_id',l.id::text,'shipment_line_id',sl.id::text,'quantity',sl.quantity::text,'unit','each','net_minor',l.net_minor::text,'currency','PHP') from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id and sh.delivered_at is not null join loxada_merch.order_line l on l.id=sl.order_line_id
 union all select 'money.verified','money_event',m.id,'money:'||m.id,jsonb_build_object('provider_account_key',m.provider_account_key,'provider_effect_id',m.provider_effect_id,'kind','charge','signed_minor',m.signed_minor::text,'currency',m.currency) from loxada_merch.money_event m
 union all select 'stock.movement.recorded','stock_movement',m.id,'stock:'||m.id,jsonb_build_object('currency','PHP','movement_kind',case when m.receipt_id is not null then 'receipt' when m.return_id is not null then 'return' else 'dispatch' end,'quantity',m.delta::text,'sku_id',m.sku_id::text,'source_record_key',coalesce(m.receipt_id,m.shipment_id,m.return_id)::text,'unit','each') from loxada_merch.stock_movement m
 union all select 'supplier.payable.recognized','supplier_payable',p.id,'payable:'||p.id,jsonb_build_object('amount_minor',p.amount_minor::text,'commitment_key',p.commitment_id::text,'currency',p.currency,'due_on',p.due_on::text,'receipt_key',p.receipt_id::text,'supplier_key',p.supplier_id::text) from loxada_merch.supplier_payable p
 union all select 'supplier.settlement.confirmed','supplier_settlement',s.id,'settlement:'||s.id,jsonb_build_object('amount_minor',s.amount_minor::text,'currency',s.currency,'payable_key',p.id::text,'provider_effect_key',s.provider_effect_key,'supplier_key',p.supplier_id::text) from loxada_merch.supplier_settlement s join loxada_merch.supplier_payable p on p.id=s.payable_id
 union all select case when pr.order_line_id is null then 'shipping.refund.confirmed' else 'customer.refund.confirmed' end,'refund_operation',op.id,'refund:'||op.id,(jsonb_build_object('currency','PHP','amount_minor',op.amount_minor::text,'charge_key',op.original_charge_id::text,'provider_effect_key',op.provider_effect_key)||case when pr.order_line_id is null then jsonb_build_object('order_id',b.order_id::text,'obligation_id',b.id::text) else jsonb_build_object('order_line_key',pr.order_line_id::text) end) from loxada_merch.refund_confirmation c join loxada_merch.refund_operation op on op.id=c.operation_id join loxada_merch.refund_proposal pr on pr.id=op.proposal_id join loxada_merch.obligation b on b.id=op.obligation_id
 union all select 'sale.cost.recorded','sale_cost',sm.id,'sale-cost:'||sm.id,jsonb_build_object('currency','PHP','cost_kind','delivery','cost_minor',(-ce.value_delta_minor)::text,'fulfillment_line_id',sl.id::text,'stock_movement_id',sm.id::text,'quantity',sl.quantity::text,'unit','each') from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id and sh.delivered_at is not null join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.stock_movement sm on sm.shipment_id=sh.id and sm.sku_id=l.sku_id join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id
 union all select 'sale.cost.recorded','sale_cost',sm.id,'sale-cost:'||sm.id,jsonb_build_object('currency','PHP','cost_kind','return','cost_minor',ce.value_delta_minor::text,'fulfillment_line_id',sl.id::text,'stock_movement_id',sm.id::text,'quantity',sm.delta::text,'unit','each') from loxada_merch.stock_movement sm join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id join loxada_merch.customer_return rt on rt.id=sm.return_id join loxada_merch.shipment_line sl on sl.order_line_id=rt.order_line_id
 union all select 'sale.adjustment.recorded','sale_adjustment',sa.refund_operation_id,'sale-adjustment:'||sa.refund_operation_id,jsonb_build_object('currency','PHP','refund_key',sa.refund_operation_id::text,'fulfillment_line_id',sa.shipment_line_id::text,'reduction_minor',sa.reduction_minor::text) from loxada_merch.sale_adjustment sa
 union all select 'shipment.line.shortfall_resolved','shipment_line',dl.shipment_line_id,'shortfall:'||dl.shipment_line_id,jsonb_build_object('currency','PHP','order_line_id',sl.order_line_id::text,'shipment_line_id',dl.shipment_line_id::text,'stock_movement_id',sm.id::text,'received_quantity',dl.received_quantity::text,'missing_quantity',dl.missing_quantity::text,'received_minor',dl.received_minor::text,'missing_minor',dl.missing_minor::text,'received_cost_minor',dl.received_cost_minor::text,'missing_cost_minor',dl.missing_cost_minor::text,'refund_key',coalesce((select op.id::text from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_operation op on op.proposal_id=sr.proposal_id and op.state='confirmed' where sr.shipment_line_id=dl.shipment_line_id),'none'),'unit','each') from loxada_merch.delivery_shortfall_line dl join loxada_merch.delivery_shortfall ds on ds.order_id=dl.order_id and ds.completed_at is not null join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.stock_movement sm on sm.shipment_id=sl.shipment_id and sm.sku_id=l.sku_id
 ), matched as (
 select coalesce(x.event_type,o.event_type) family,x.effect_key expected_key,o.effect_key actual_key,
 (x.event_type,x.entity_type,x.entity_id,x.payload) is not distinct from (o.event_type,o.entity_type,o.entity_id,o.payload) exact
 from expected x full join loxada_merch.outbox o on o.effect_key=x.effect_key
 ), stats as (
 select family,count(*) filter(where expected_key is not null) expected_count,count(*) filter(where actual_key is not null) actual_count,count(*) filter(where actual_key is null) missing_count,count(*) filter(where expected_key is null) orphan_count,count(*) filter(where expected_key is not null and actual_key is not null and not exact) mismatch_count from matched group by family
 ), structural as (
 select
 (select count(*) from loxada_merch.stock_movement sm where not exists(select 1 from loxada_merch.inventory_cost_entry ce where ce.movement_id=sm.id and ce.sku_id=sm.sku_id and ce.quantity_delta=sm.delta)) missing_cost,
 (select count(*) from loxada_merch.receipt r where not exists(select 1 from loxada_merch.supplier_payable p where p.receipt_id=r.id)) missing_payable,
 (select count(*) from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id join loxada_merch.order_line l on l.id=sl.order_line_id where not exists(select 1 from loxada_merch.stock_movement sm where sm.shipment_id=sh.id and sm.sku_id=l.sku_id and sm.delta=-sl.quantity)) missing_dispatch_movement,
 (select count(*) from loxada_merch.refund_operation op join loxada_merch.refund_proposal p on p.id=op.proposal_id join loxada_merch.refund_confirmation cf on cf.operation_id=op.id join loxada_merch.shipment_line sl on sl.order_line_id=p.order_line_id join loxada_merch.shipment sh on sh.id=sl.shipment_id and sh.delivered_at is not null where op.state='confirmed' and not exists(select 1 from loxada_merch.sale_adjustment sa where sa.refund_operation_id=op.id)) missing_sale_classification
 )
 select jsonb_build_object('complete',not exists(select 1 from stats where missing_count+orphan_count+mismatch_count>0) and missing_cost+missing_payable+missing_dispatch_movement+missing_sale_classification=0,'families',coalesce((select jsonb_agg(to_jsonb(s) order by family) from stats s),'[]'),'missing_cost',missing_cost,'missing_payable',missing_payable,'missing_dispatch_movement',missing_dispatch_movement,'missing_sale_classification',missing_sale_classification) from structural
$function$;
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
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;;
