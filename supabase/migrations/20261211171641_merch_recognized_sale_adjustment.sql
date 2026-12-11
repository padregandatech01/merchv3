create table loxada_merch.sale_adjustment(refund_operation_id uuid primary key references loxada_merch.refund_operation(id),shipment_line_id uuid not null references loxada_merch.shipment_line(id),reduction_minor bigint not null check(reduction_minor>=0),evidence text not null check(length(trim(evidence)) between 1 and 2000),classified_by uuid not null references loxada_merch.account(id),classified_at timestamptz not null default clock_timestamp());
alter table loxada_merch.sale_adjustment enable row level security;
revoke all on loxada_merch.sale_adjustment from public,anon,authenticated,service_role;
alter table loxada_merch.outbox drop constraint outbox_event_type_check,add check(event_type in('order.line.accepted','sale.line.fulfilled','money.verified','stock.movement.recorded','supplier.payable.recognized','supplier.settlement.confirmed','customer.refund.confirmed','sale.cost.recorded','shipping.refund.confirmed','sale.adjustment.recorded'));
create function public.merch_record_sale_adjustment(p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;pr loxada_merch.refund_proposal;op loxada_merch.refund_operation;cf loxada_merch.refund_confirmation;l loxada_merch.order_line;sl loxada_merch.shipment_line;s loxada_merch.sale_adjustment;ev text;v bigint;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>8000 then raise exception 'invalid input';end if;
 select * into strict pr from loxada_merch.refund_proposal where id=(p_data->>'id')::uuid;
 select * into strict l from loxada_merch.order_line where id=pr.order_line_id for update;
 select * into strict op from loxada_merch.refund_operation where proposal_id=pr.id and state='confirmed';
 select * into strict cf from loxada_merch.refund_confirmation where operation_id=op.id;
 select sl0.* into strict sl from loxada_merch.shipment_line sl0 join loxada_merch.shipment sh on sh.id=sl0.shipment_id where sl0.order_line_id=l.id and sh.delivered_at is not null;
 ev:=trim(p_data->>'evidence');v:=(p_data->>'cost')::bigint;
 if coalesce(length(ev),0) not between 1 and 2000 or v is null or v<0 or v>cf.amount_minor then raise exception 'classification evidence and capped reduction required';end if;
 select * into s from loxada_merch.sale_adjustment where refund_operation_id=op.id;
 if found then if (s.reduction_minor,s.evidence,s.classified_by) is distinct from (v,ev,a.id) then raise exception 'classification conflict';end if;return op.id;end if;
 if v+coalesce((select sum(sa.reduction_minor) from loxada_merch.sale_adjustment sa where sa.shipment_line_id=sl.id),0)>l.net_minor then raise exception 'reduction exceeds recognized sale';end if;
 insert into loxada_merch.sale_adjustment(refund_operation_id,shipment_line_id,reduction_minor,evidence,classified_by) values(op.id,sl.id,v,ev,a.id);
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('sale.adjustment.recorded','sale_adjustment',op.id,'sale-adjustment:'||op.id,jsonb_build_object('currency','PHP','refund_key',op.id::text,'fulfillment_line_id',sl.id::text,'reduction_minor',v::text));
 return op.id;
end$$;
revoke all on function public.merch_record_sale_adjustment(jsonb) from public,anon,service_role;
grant execute on function public.merch_record_sale_adjustment(jsonb) to authenticated;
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
CREATE OR REPLACE FUNCTION public.merch_finance_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 return jsonb_build_object('staff_key',a.id,'qualified',exists(select 1 from loxada_merch.finance_review_delegation where staff_id=a.id and valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=finance_review_delegation.id)),'rows',coalesce((select jsonb_agg(to_jsonb(x) order by x.proposed_at desc) from (select pr.id,coalesce(s.name,'Shipping charge') name,pr.case_id,pr.amount_minor,pr.evidence,pr.state,pr.proposed_at,pr.proposed_by=a.id own_proposal,ass.decision,ass.findings,ass.evidence_hash,g.id authority_id,g.expires_at,g.terminal,op.state operation_state,op.id operation_id,co.confirmed_at,sa.reduction_minor,sa.evidence classification_evidence,exists(select 1 from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id and sh.delivered_at is not null where sl.order_line_id=pr.order_line_id) has_recognized_sale,case when g.id is not null then g.expires_at>clock_timestamp() and exists(select 1 from loxada_merch.finance_review_delegation d join loxada_merch.account reviewer on reviewer.id=d.staff_id where d.id=ass.delegation_id and d.valid_until>clock_timestamp() and reviewer.active and reviewer.role='administrator' and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=d.id)) else false end authority_current from loxada_merch.refund_proposal pr left join loxada_merch.order_line ol on ol.id=pr.order_line_id left join loxada_merch.sku s on s.id=ol.sku_id left join loxada_merch.refund_assessment ass on ass.proposal_id=pr.id left join loxada_merch.refund_authority g on g.proposal_id=pr.id left join loxada_merch.refund_operation op on op.proposal_id=pr.id left join loxada_merch.refund_confirmation co on co.operation_id=op.id left join loxada_merch.sale_adjustment sa on sa.refund_operation_id=op.id order by pr.proposed_at desc limit 100) x),'[]'));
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
$function$;;
