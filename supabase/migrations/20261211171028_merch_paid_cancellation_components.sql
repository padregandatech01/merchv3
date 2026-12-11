alter table loxada_merch.refund_proposal alter column order_line_id drop not null,add check(order_line_id is not null or return_id is null);
create table loxada_merch.paid_cancellation(order_id uuid primary key references loxada_merch.customer_order(id),case_id uuid not null unique references loxada_merch.customer_case(id),requested_by uuid not null references loxada_merch.account(id),reason text not null check(length(trim(reason)) between 1 and 2000),requested_at timestamptz not null default clock_timestamp(),state text not null default 'requested' check(state in('requested','approved','declined','completed')),decision_by uuid references loxada_merch.account(id),decision_evidence text,decided_at timestamptz,completed_at timestamptz,check((state='requested')=(decided_at is null)));
alter table loxada_merch.paid_cancellation enable row level security;
revoke all on loxada_merch.paid_cancellation from public,anon,authenticated,service_role;
create function public.merch_paid_cancel_command(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;o loxada_merch.customer_order;c loxada_merch.paid_cancellation;ob loxada_merch.obligation;pr loxada_merch.refund_proposal;ch uuid;k uuid;ev text;paid bigint;remaining bigint;cl loxada_merch.stock_claim;stamp timestamptz:=clock_timestamp();target text;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>8000 then raise exception 'invalid input';end if;
 ev:=trim(p_data->>'evidence');k:=(p_data->>'key')::uuid;
 select * into strict o from loxada_merch.customer_order where id=(p_data->>'id')::uuid and (a.role='administrator' or buyer_id=a.id) for update;
 select * into c from loxada_merch.paid_cancellation where order_id=o.id;
 if p_action='request_paid_cancel' then
  if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
  if c.order_id is not null then if c.requested_by<>a.id or c.reason is distinct from ev or c.case_id<>k then raise exception 'request conflict';end if;return o.id;end if;
  if o.state<>'paid' or exists(select 1 from loxada_merch.shipment where order_id=o.id) or k is null or coalesce(length(ev),0) not between 1 and 2000 then raise exception 'paid unshipped order and reason required';end if;
  insert into loxada_merch.customer_case(id,order_id,buyer_id,reason,description,state) values(k,o.id,a.id,'payment',ev,'escalated');
  insert into loxada_merch.paid_cancellation(order_id,case_id,requested_by,reason) values(o.id,k,a.id,ev);return o.id;
 end if;
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if c.order_id is null then raise exception 'cancellation not requested';end if;
 if p_action in('approve_paid_cancel','decline_paid_cancel') then
  target:=case when p_action='approve_paid_cancel' then 'approved' else 'declined' end;
  if c.state=target and c.decision_evidence=ev then return o.id;end if;
  if c.state<>'requested' or o.state<>'paid' or coalesce(length(ev),0) not between 1 and 2000 then raise exception 'current request and policy evidence required';end if;
  if p_action='decline_paid_cancel' and exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.customer_case cs on cs.id=p.case_id where cs.order_id=o.id and p.state<>'withdrawn') then raise exception 'financial remedy already active';end if;
  update loxada_merch.paid_cancellation set state=target,decision_by=a.id,decision_evidence=ev,decided_at=stamp where order_id=o.id;
  if target='declined' then update loxada_merch.customer_case set state='resolved',updated_at=stamp where id=c.case_id;end if;
  return o.id;
 elsif p_action='propose_cancel_component' then
  if c.state<>'approved' or o.state<>'paid' or k is null or coalesce(length(ev),0) not between 1 and 2000 then raise exception 'approved paid cancellation required';end if;
  select * into strict ob from loxada_merch.obligation where id=(p_data->>'line')::uuid and order_id=o.id for update;
  select m.id,ma.amount_minor into strict ch,paid from loxada_merch.money_event m join loxada_merch.money_allocation ma on ma.event_id=m.id where m.order_id=o.id and ma.obligation_id=ob.id and m.signed_minor>0;
  select * into pr from loxada_merch.refund_proposal where id=k;
  if found then if (pr.case_id,pr.obligation_id,pr.evidence,pr.proposed_by) is distinct from (c.case_id,ob.id,ev,a.id) then raise exception 'proposal conflict';end if;return k;end if;
  remaining:=paid-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal where obligation_id=ob.id and state<>'withdrawn'),0);
  if remaining<=0 then raise exception 'component already covered by proposals';end if;
  insert into loxada_merch.refund_proposal(id,case_id,order_line_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by) values(k,c.case_id,ob.order_line_id,ch,ob.id,remaining,'PHP',ev,encode(sha256(convert_to(jsonb_build_object('case',c.case_id,'line',ob.order_line_id,'return',null,'charge',ch,'obligation',ob.id,'amount_minor',remaining,'currency','PHP','evidence',ev)::text,'UTF8')),'hex'),a.id);
  return k;
 elsif p_action='complete_paid_cancel' then
  if c.state='completed' and o.state='cancelled' then return o.id;end if;
  if c.state<>'approved' or o.state<>'paid' or exists(select 1 from loxada_merch.shipment where order_id=o.id) then raise exception 'not eligible for cancellation';end if;
  if not exists(select 1 from loxada_merch.money_event where order_id=o.id and signed_minor=o.total_minor) or exists(select 1 from loxada_merch.obligation b where b.order_id=o.id and (b.amount_minor is distinct from (select coalesce(sum(cf.amount_minor),0)::bigint from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.obligation_id=b.id and op.state='confirmed'))) then raise exception 'all paid components must be refunded and confirmed';end if;
  if exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.customer_case cs on cs.id=p.case_id where cs.order_id=o.id and p.state<>'withdrawn' and not exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=p.id and op.state='confirmed')) then raise exception 'unresolved refund proposal';end if;
  for cl in select * from loxada_merch.stock_claim where order_id=o.id order by sku_id for update loop
   if cl.state<>'allocated' then raise exception 'allocation not current';end if;
   update loxada_merch.stock set allocated=allocated-cl.quantity where sku_id=cl.sku_id;
   update loxada_merch.stock_claim set state='released' where order_id=o.id and sku_id=cl.sku_id;
  end loop;
  update loxada_merch.customer_order set state='cancelled' where id=o.id;
  update loxada_merch.paid_cancellation set state='completed',completed_at=stamp where order_id=o.id;
  update loxada_merch.customer_case set state='resolved',updated_at=stamp where id=c.case_id;
  return o.id;
 else raise exception 'invalid cancellation action';end if;
end$$;
revoke all on function public.merch_paid_cancel_command(text,jsonb) from public,anon,service_role;
grant execute on function public.merch_paid_cancel_command(text,jsonb) to authenticated;
alter table loxada_merch.outbox drop constraint outbox_event_type_check,add check(event_type in('order.line.accepted','sale.line.fulfilled','money.verified','stock.movement.recorded','supplier.payable.recognized','supplier.settlement.confirmed','customer.refund.confirmed','sale.cost.recorded','shipping.refund.confirmed'));
CREATE OR REPLACE FUNCTION loxada_merch.dispatch_block_reason(p_order uuid)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
 select case
 when exists(select 1 from loxada_merch.paid_cancellation pc where pc.order_id=p_order and pc.state in('requested','approved')) then 'cancellation_review'
 when exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.customer_case c on c.id=p.case_id where c.order_id=p_order and (p.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=p.id))) then 'financial_remedy'
 when exists(select 1 from loxada_merch.order_line l where l.order_id=p_order and not loxada_merch.has_right(l.sku_id,'distribution')) then 'rights_review'
 else null end
$function$;
CREATE OR REPLACE FUNCTION public.merch_finance_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;pr loxada_merch.refund_proposal;r loxada_merch.refund_assessment;d loxada_merch.finance_review_delegation;g loxada_merch.refund_authority;op loxada_merch.refund_operation;ev text;decision_value text;h text;k uuid;paid bigint;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>8000 then raise exception 'invalid input';end if;
 select * into strict pr from loxada_merch.refund_proposal where id=(p_data->>'id')::uuid for update;
 if p_action='assess_refund' then
 if a.id=pr.proposed_by then raise exception 'self review forbidden' using errcode='42501';end if;
 select * into strict d from loxada_merch.finance_review_delegation where staff_id=a.id and valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=finance_review_delegation.id) order by valid_until desc,id limit 1;
 if not loxada_merch.lock_reviewer_delegation(d.id) then raise exception 'reviewer qualification no longer current' using errcode='42501';end if;
 ev:=trim(p_data->>'evidence');decision_value:=p_data->>'decision';
 if coalesce(length(ev),0) not between 1 and 2000 or coalesce(decision_value,'') not in('recommend','reject') then raise exception 'assessment evidence required';end if;
 select * into r from loxada_merch.refund_assessment where proposal_id=pr.id;
 if found then if (r.reviewer_id,r.findings,r.decision) is distinct from (a.id,ev,decision_value) then raise exception 'assessment conflict';end if;return pr.id;end if;
 if pr.state<>'awaiting_independent_review' then raise exception 'proposal not current';end if;
 h:=encode(sha256(convert_to(jsonb_build_object('proposal_hash',pr.evidence_hash,'reviewer',a.id,'delegation',d.id,'decision',decision_value,'findings',ev)::text,'UTF8')),'hex');
 insert into loxada_merch.refund_assessment(proposal_id,reviewer_id,delegation_id,findings,decision,evidence_hash) values(pr.id,a.id,d.id,ev,decision_value,h);
 if decision_value='recommend' then
 perform loxada_link.enqueue('hq-v3-classroom','refund.request',pr.id::text,jsonb_build_object('proposal_id',pr.id,'case_id',pr.case_id,'line_id',pr.order_line_id,'charge_id',pr.original_charge_id,'obligation_id',pr.obligation_id,'amount_minor',pr.amount_minor::text,'currency','PHP','evidence_hash',h,'proposer',pr.proposed_by,'reviewer',a.id,'delegation_id',d.id,'proposal_hash',pr.evidence_hash,'proposal_evidence',pr.evidence,'findings',ev,'return_id',pr.return_id));
 else update loxada_merch.refund_proposal set state='withdrawn' where id=pr.id;end if;
 return pr.id;
 end if;
 select * into strict g from loxada_merch.refund_authority where proposal_id=pr.id for update;
 if p_action='expire_refund_authority' then
 if g.terminal='never_consumed' then return g.id;end if;
 select * into strict r from loxada_merch.refund_assessment where proposal_id=pr.id;
 if g.terminal is not null or (g.expires_at>clock_timestamp() and loxada_merch.lock_reviewer_delegation(r.delegation_id)) then raise exception 'authority still current or already consumed';end if;
 update loxada_merch.refund_authority set terminal='never_consumed' where id=g.id;
 update loxada_merch.refund_proposal set state='withdrawn' where id=pr.id;
 perform loxada_link.enqueue('hq-v3-classroom','refund.terminal',g.id::text,jsonb_build_object('authority_id',g.id,'proposal_id',pr.id,'evidence_hash',g.evidence_hash,'amount_minor',g.amount_minor::text,'currency','PHP','disposition','never_consumed','operation_id',null));
 return g.id;
 elsif p_action='initiate_refund' then
 select * into op from loxada_merch.refund_operation where proposal_id=pr.id;
 if found then return op.id;end if;
 select * into strict r from loxada_merch.refund_assessment where proposal_id=pr.id;
 if not loxada_merch.lock_reviewer_delegation(r.delegation_id) then raise exception 'reviewer qualification no longer current' using errcode='42501';end if;
 if g.terminal is not null or g.expires_at<=clock_timestamp() or pr.state<>'awaiting_independent_review' or not exists(select 1 from loxada_merch.checkout_config where singleton and classroom_enabled) or not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'refund unavailable';end if;
 perform 1 from loxada_merch.obligation where id=pr.obligation_id for update;
 select amount_minor into strict paid from loxada_merch.money_allocation where event_id=pr.original_charge_id and obligation_id=pr.obligation_id;
 if pr.amount_minor+coalesce((select sum(amount_minor) from loxada_merch.refund_operation where obligation_id=pr.obligation_id),0)>paid then raise exception 'refund exceeds paid allocation';end if;
 insert into loxada_merch.refund_operation(proposal_id,authority_id,actor_id,original_charge_id,obligation_id,amount_minor,provider_effect_key) values(pr.id,g.id,a.id,pr.original_charge_id,pr.obligation_id,pr.amount_minor,'classroom-refund:'||pr.id) returning id into k;
 update loxada_merch.refund_authority set terminal='consumed' where id=g.id;
 perform loxada_link.enqueue('hq-v3-classroom','refund.terminal',g.id::text,jsonb_build_object('authority_id',g.id,'proposal_id',pr.id,'evidence_hash',g.evidence_hash,'amount_minor',g.amount_minor::text,'currency','PHP','disposition','consumed','operation_id',k));
 return k;
 elsif p_action='confirm_classroom_refund' then
 select * into strict op from loxada_merch.refund_operation where proposal_id=pr.id for update;
 if op.state='confirmed' then return op.id;end if;
 if op.state<>'requested' or not exists(select 1 from loxada_merch.checkout_config where singleton and classroom_enabled) or not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'classroom refund unavailable';end if;
 insert into loxada_merch.refund_confirmation(operation_id,provider_effect_key,amount_minor,currency,provider_account_key) values(op.id,op.provider_effect_key,op.amount_minor,'PHP','classroom-sandbox');
 update loxada_merch.refund_operation set state='confirmed' where id=op.id;return op.id;
 else raise exception 'invalid action';end if;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_finance_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 return jsonb_build_object('staff_key',a.id,'qualified',exists(select 1 from loxada_merch.finance_review_delegation where staff_id=a.id and valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=finance_review_delegation.id)),'rows',coalesce((select jsonb_agg(to_jsonb(x) order by x.proposed_at desc) from (select pr.id,coalesce(s.name,'Shipping charge') name,pr.case_id,pr.amount_minor,pr.evidence,pr.state,pr.proposed_at,pr.proposed_by=a.id own_proposal,ass.decision,ass.findings,ass.evidence_hash,g.id authority_id,g.expires_at,g.terminal,op.state operation_state,op.id operation_id,co.confirmed_at,case when g.id is not null then g.expires_at>clock_timestamp() and exists(select 1 from loxada_merch.finance_review_delegation d join loxada_merch.account reviewer on reviewer.id=d.staff_id where d.id=ass.delegation_id and d.valid_until>clock_timestamp() and reviewer.active and reviewer.role='administrator' and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=d.id)) else false end authority_current from loxada_merch.refund_proposal pr left join loxada_merch.order_line ol on ol.id=pr.order_line_id left join loxada_merch.sku s on s.id=ol.sku_id left join loxada_merch.refund_assessment ass on ass.proposal_id=pr.id left join loxada_merch.refund_authority g on g.proposal_id=pr.id left join loxada_merch.refund_operation op on op.proposal_id=pr.id left join loxada_merch.refund_confirmation co on co.operation_id=op.id order by pr.proposed_at desc limit 100) x),'[]'));
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.capture_refund_confirmation()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare op loxada_merch.refund_operation;pr loxada_merch.refund_proposal;
begin
 select * into strict op from loxada_merch.refund_operation where id=new.operation_id;
 select * into strict pr from loxada_merch.refund_proposal where id=op.proposal_id;
 if (new.amount_minor,new.provider_effect_key) is distinct from (op.amount_minor,op.provider_effect_key) then raise exception 'refund confirmation mismatch';end if;
 if pr.order_line_id is null then
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) select 'shipping.refund.confirmed','refund_operation',op.id,'refund:'||op.id,jsonb_build_object('currency','PHP','amount_minor',op.amount_minor::text,'charge_key',op.original_charge_id::text,'order_id',b.order_id::text,'obligation_id',b.id::text,'provider_effect_key',op.provider_effect_key) from loxada_merch.obligation b where b.id=op.obligation_id and b.kind='shipping';
 if not found then raise exception 'shipping obligation mismatch';end if;
 else
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('customer.refund.confirmed','refund_operation',op.id,'refund:'||op.id,jsonb_build_object('currency','PHP','amount_minor',op.amount_minor::text,'charge_key',op.original_charge_id::text,'order_line_key',pr.order_line_id::text,'provider_effect_key',op.provider_effect_key));
 end if;
 return new;
end$function$;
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
 (select count(*) from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id join loxada_merch.order_line l on l.id=sl.order_line_id where not exists(select 1 from loxada_merch.stock_movement sm where sm.shipment_id=sh.id and sm.sku_id=l.sku_id and sm.delta=-sl.quantity)) missing_dispatch_movement
 )
 select jsonb_build_object('complete',not exists(select 1 from stats where missing_count+orphan_count+mismatch_count>0) and missing_cost+missing_payable+missing_dispatch_movement=0,'families',coalesce((select jsonb_agg(to_jsonb(s) order by family) from stats s),'[]'),'missing_cost',missing_cost,'missing_payable',missing_payable,'missing_dispatch_movement',missing_dispatch_movement) from structural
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
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;;
