-- P06, P08, FR-21/28, I14/I19, L07/L16: independently derive actual supplier supply and settlement completion.
-- No new approval, payment, contractual termination, irreversible closure or release of bound budget exposure.
create function loxada_merch.supplier_completion(p_commitment uuid) returns jsonb
language sql stable set search_path=pg_catalog as $$
with contract as (
 select c.*,i.id intent_id,i.advance_minor agreed_advance,
  (i.id is not null and q.id is not null and q.supplier_decision='accepted'
   and (i.supplier_id,i.sku_id,i.quantity,i.unit_cost_minor,i.hold_id) is not distinct from
       (c.supplier_id,c.sku_id,c.quantity,c.unit_cost_minor,c.authority_id)) binding_evidence
 from loxada_merch.supplier_commitment c
 left join loxada_merch.procurement_intent i on i.commitment_id=c.id and i.state='bound'
 left join loxada_merch.supplier_quote q on q.intent_id=i.id
 where c.id=p_commitment
), receipt_totals as (
 select coalesce(sum(r.quantity),0)::bigint accepted,
 count(*) filter(where d.id is null or d.inspected_at is null or d.accepted_quantity is distinct from r.quantity or d.commitment_id is distinct from c.id) receipt_evidence_errors,
 count(*) filter(where p.id is null or p.commitment_id is distinct from c.id or p.supplier_id is distinct from c.supplier_id or p.amount_minor::numeric is distinct from r.quantity::numeric*c.unit_cost_minor) payable_evidence_errors
 from contract c join loxada_merch.receipt r on r.commitment_id=c.id
 left join loxada_merch.supply_delivery d on d.receipt_id=r.id
 left join loxada_merch.supplier_payable p on p.receipt_id=r.id
), delivery_totals as (
 select count(*) filter(where d.inspected_at is null) pending_inspections,
 coalesce(sum(q.remaining_quantity),0)::bigint quarantined,
 count(*) filter(where d.inspected_at is not null and d.accepted_quantity>0 and not exists(select 1 from loxada_merch.receipt r where r.id=d.receipt_id and r.commitment_id=c.id and r.quantity=d.accepted_quantity)) delivery_evidence_errors
 from contract c join loxada_merch.supply_delivery d on d.commitment_id=c.id
 left join loxada_merch.quarantine_custody q on q.source_kind='supply' and q.source_id=d.id
), payables as (
 select p.id,p.amount_minor,p.due_on, 
  case when s.id is not null and b.id is null and i.id=s.invoice_id and i.amount_minor=p.amount_minor and i.supplier_id=c.supplier_id and s.amount_minor=p.amount_minor and s.currency=p.currency then true
       when b.id is not null and s.id is null and i.id=b.invoice_id and i.amount_minor=p.amount_minor and i.supplier_id=c.supplier_id and b.gross_minor=p.amount_minor and b.advance_minor+b.cash_minor=p.amount_minor and a.commitment_id=c.id and a.supplier_id=c.supplier_id and a.confirmed_at is not null then true
       else false end valid_closure,
  (s.id is not null or b.id is not null) closure_recorded,
  i.id is null awaiting_invoice,
  case when s.id is not null then s.amount_minor when b.id is not null then b.cash_minor else 0 end cash_minor,
  coalesce(b.advance_minor,0) applied_minor,
  e.action dispute_action
 from contract c join loxada_merch.supplier_payable p on p.commitment_id=c.id
 left join loxada_merch.supplier_invoice i on i.payable_id=p.id
 left join loxada_merch.supplier_settlement s on s.payable_id=p.id
 left join loxada_merch.supplier_balance b on b.payable_id=p.id
 left join loxada_merch.supplier_advance a on a.id=b.advance_id
 left join lateral(select action from loxada_merch.supplier_payable_dispute_event where payable_id=p.id order by sequence desc limit 1)e on true
), finance as (
 select coalesce(sum(amount_minor),0) gross_minor,
 coalesce(sum(amount_minor) filter(where not valid_closure),0) outstanding_minor,
 coalesce(sum(amount_minor) filter(where not valid_closure and due_on<=(current_timestamp at time zone 'Asia/Manila')::date),0) due_minor,
 coalesce(sum(cash_minor) filter(where valid_closure),0) cash_minor,
 coalesce(sum(applied_minor) filter(where valid_closure),0) applied_minor,
 count(*) filter(where awaiting_invoice) awaiting_invoice,
 count(*) filter(where closure_recorded and not valid_closure) closure_errors,
 count(*) filter(where dispute_action in('raise','respond')) unresolved_concerns
 from payables
), evidence as (
 select c.*,r.*,d.*,f.*,coalesce(a.amount_minor,0) requested_advance,
 case when a.confirmed_at is not null then a.amount_minor else 0 end confirmed_advance,
 (a.id is not null and (a.amount_minor is distinct from c.agreed_advance or a.supplier_id is distinct from c.supplier_id)) advance_error
 from contract c cross join receipt_totals r cross join delivery_totals d cross join finance f
 left join loxada_merch.supplier_advance a on a.commitment_id=c.id
), checks as (
 select *,
  (not binding_evidence or accepted>quantity or receipt_evidence_errors>0 or delivery_evidence_errors>0 or payable_evidence_errors>0
   or gross_minor is distinct from accepted::numeric*unit_cost_minor or closure_errors>0
   or advance_error or applied_minor>confirmed_advance or quarantined<0
   or confirmed_advance>coalesce(agreed_advance,0) or (accepted>0 and confirmed_advance<coalesce(agreed_advance,0))) evidence_issue,
  (accepted=quantity and pending_inspections=0 and quarantined=0) supply_complete,
  (outstanding_minor=0 and awaiting_invoice=0 and confirmed_advance=coalesce(agreed_advance,0) and applied_minor=confirmed_advance) recognized_finance_complete
 from evidence
)
select jsonb_build_object(
 'accepted_quantity',accepted,'outstanding_quantity',greatest(quantity-accepted,0),'pending_inspections',pending_inspections,'quarantined_quantity',quarantined,
 'gross_payable_minor',gross_minor,'outstanding_payable_minor',outstanding_minor,'due_payable_minor',due_minor,
 'agreed_advance_minor',agreed_advance,'confirmed_advance_minor',confirmed_advance,'applied_advance_minor',applied_minor,'unapplied_advance_minor',confirmed_advance-applied_minor,
 'residual_cash_minor',cash_minor,'awaiting_invoice',awaiting_invoice,'unresolved_concerns',unresolved_concerns,
 'evidence_issue',evidence_issue,'supply_complete',supply_complete and not evidence_issue,
 'recognized_finance_complete',recognized_finance_complete and not evidence_issue,
 'state',case when evidence_issue then 'evidence_review'
 when not supply_complete then 'supply_outstanding'
 when not recognized_finance_complete then 'finance_outstanding'
 when unresolved_concerns>0 then 'concern_outstanding'
 else 'supply_finance_reconciled' end
)
from checks
$$;
revoke all on function loxada_merch.supplier_completion(uuid) from public,anon,authenticated,service_role;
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
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.name,s.category,s.description,o.id offer_id,o.unit_minor,(st.on_hand-st.reserved-st.allocated>0) available from loxada_merch.sku s join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id where loxada_merch.has_right(s.id,'distribution') and loxada_merch.product_media_ready(s.id) and not loxada_merch.stock_count_hold(s.id) and o.effective_from<=now() and (o.effective_to is null or o.effective_to>now()) and st.on_hand-st.reserved-st.allocated>0 order by s.name limit 200) x;
  elsif a.role='administrator' then
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.code,s.name,s.category,s.description,s.rights_reference,s.product_id,s.variant_label,s.size_label,loxada_merch.product_media_ready(s.id) media_ready,o.id offer_id,coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'alt',m.alt_text,'published',m.published_at is not null,'withdrawn',m.withdrawn_at is not null,'evidence',m.asset_evidence) order by m.created_at,m.id) from loxada_merch.product_media m where m.sku_id=s.id),'[]') media,(select value_minor from loxada_merch.inventory_cost_pool where sku_id=s.id) inventory_cost_minor,st.revision stock_revision,(select jsonb_build_object('id',ic.id,'state',ic.state,'expected_on_hand',ic.expected_on_hand,'observed_on_hand',ic.observed_on_hand,'counted_at',ic.counted_at,'stock_revision',ic.stock_revision) from loxada_merch.inventory_count ic where ic.sku_id=s.id order by ic.counted_at desc,ic.id desc limit 1) inventory_count,coalesce(st.on_hand,0) on_hand,coalesce(st.reserved,0) reserved,coalesce(st.allocated,0) allocated,o.unit_minor from loxada_merch.sku s left join loxada_merch.stock st on st.sku_id=s.id left join lateral (select id,unit_minor from loxada_merch.offer where sku_id=s.id and effective_from<=now() and (effective_to is null or effective_to>now()) order by effective_from desc limit 1) o on true order by s.name limit 200) x;
  else
   raise exception 'supplier catalog not available' using errcode='42501';
  end if;
 when 'requests' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select r.id,s.name,r.quantity,r.specifications,r.required_by,ac.display_name supplier,ac.role supplier_role,r.supplier_id,(select jsonb_build_object('quote_id',v.quote_id,'state',v.quote_state,'revision_event_id',v.event_id,'event_action',v.event_action,'event_evidence',v.event_evidence,'revisable',v.revisable,'quantity',sq.quantity,'unit_cost_minor',sq.unit_cost_minor,'advance_minor',sq.advance_minor,'lead_days',sq.lead_days,'pack_size',sq.pack_size,'payment_due_days',sq.payment_due_days,'terms',sq.terms,'rights_terms',sq.rights_terms,'valid_until',sq.valid_until) from loxada_merch.quote_version_status v join loxada_merch.supplier_quote sq on sq.id=v.quote_id where v.request_id=r.id and not v.superseded) current_quote from loxada_merch.supply_request r join loxada_merch.sku s on s.id=r.sku_id join loxada_merch.account ac on ac.id=r.supplier_id where a.role='administrator' or (r.supplier_id=a.id and exists(select 1 from loxada_merch.supplier_relationship where supplier_id=a.id and active)) order by r.created_at desc limit 200) x;
 when 'relationships' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select ac.id,ac.display_name name,ac.role,coalesce(r.active,false) eligible,r.evidence,r.reviewed_at from loxada_merch.account ac left join loxada_merch.supplier_relationship r on r.supplier_id=ac.id where ac.role in ('wholesale_supplier','commission_supplier') and ac.active order by ac.display_name limit 200) x;
 when 'quotes' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select q.id,q.quantity,q.unit_cost_minor,q.terms,q.valid_until,q.declined_at,q.intent_id,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.advance_minor,q.supplier_decision,s.name,ac.display_name supplier,i.state intent_state,v.quote_state,v.reviewable,v.withdrawable,v.event_id,v.event_action,v.event_evidence,v.superseded,q.revision_of,q.revision_event_id from loxada_merch.supplier_quote q join loxada_merch.sku s on s.id=q.sku_id join loxada_merch.account ac on ac.id=q.supplier_id left join loxada_merch.procurement_intent i on i.id=q.intent_id join loxada_merch.quote_version_status v on v.quote_id=q.id where a.role='administrator' or q.supplier_id=a.id order by q.created_at desc limit 200) x;
 when 'supply' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select c.id,s.name,ac.display_name supplier,c.quantity,c.unit_cost_minor,loxada_merch.contract_advance(c.id) advance_minor,loxada_merch.advance_remaining(c.id) advance_remaining_minor,loxada_merch.supplier_completion(c.id) completion,(select jsonb_build_object('id',sa.id,'invoice_ref',sa.invoice_ref,'confirmed_at',sa.confirmed_at,'amount_minor',sa.amount_minor) from loxada_merch.supplier_advance sa where sa.commitment_id=c.id) advance_record,case when a.role='administrator' then (select supplier_sandbox_enabled from loxada_merch.checkout_config where singleton) else false end sandbox_enabled,coalesce((select sum(quantity) from loxada_merch.receipt where commitment_id=c.id),0) received,coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'quantity',d.quantity,'evidence',d.evidence,'inspected',d.inspected_at is not null,'accepted_quantity',d.accepted_quantity,'observed_quantity',d.observed_quantity,'observation_evidence',d.observation_evidence,'rejected_disposition',d.rejected_disposition,'rejection_reason',d.rejection_reason) order by d.submitted_at) from loxada_merch.supply_delivery d where d.commitment_id=c.id),'[]') deliveries from loxada_merch.supplier_commitment c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=c.supplier_id where a.role='administrator' or c.supplier_id=a.id order by c.bound_at desc limit 200) x;
 when 'settlement' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select p.id,s.name,ac.display_name supplier,p.amount_minor,p.due_on,r.quantity,i.invoice_ref,coalesce(ss.confirmed_at,bl.confirmed_at) confirmed_at,coalesce(bl.advance_minor,0) applied_advance_minor,case when bl.id is not null then bl.cash_minor when ss.id is not null then ss.amount_minor else null end confirmed_cash_minor,case when bl.id is null and ss.id is null then least(p.amount_minor,loxada_merch.advance_remaining(p.commitment_id)) else null end available_advance_minor,case when ss.id is not null or bl.id is not null then 'settled' when i.id is not null then 'invoiced' else 'awaiting_invoice' end state,case when a.role='administrator' then cfg.supplier_sandbox_enabled else false end sandbox_enabled from loxada_merch.supplier_payable p join loxada_merch.receipt r on r.id=p.receipt_id join loxada_merch.supplier_commitment c on c.id=p.commitment_id join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=p.supplier_id cross join loxada_merch.checkout_config cfg left join loxada_merch.supplier_invoice i on i.payable_id=p.id left join loxada_merch.supplier_settlement ss on ss.payable_id=p.id left join loxada_merch.supplier_balance bl on bl.payable_id=p.id where a.role='administrator' or p.supplier_id=a.id order by p.due_on,p.id limit 200) x;
 when 'orders' then
  if a.role not in ('administrator','buyer') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when a.role='administrator' then loxada_merch.preparation_complete(o.id) else false end preparation_complete,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'shipping_minor',o.shipping_minor,'shipping_review',(select jsonb_build_object('amount_minor',ss.amount_minor,'evidence',ss.evidence,'confirmed',ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor)) from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal pr on pr.id=ss.proposal_id where ss.order_id=o.id and (ss.proposal_id is null or pr.state<>'withdrawn') order by ss.recorded_at desc limit 1),'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'recovered_quantity',coalesce((select sum(received_quantity) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),0),'recovery_records',coalesce((select jsonb_agg(jsonb_build_object('received_quantity',rs.received_quantity,'sellable_quantity',rs.sellable_quantity,'quarantined_quantity',rs.quarantined_quantity,'disposed_quantity',rs.disposed_quantity,'recorded_at',rs.recorded_at) order by rs.recorded_at) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),'[]'),'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,case when a.role='administrator' then loxada_merch.routine_cancel_eligible(o.id) else false end routine_cancel_eligible,loxada_merch.customer_terms_view(o.customer_terms_id) customer_terms,case when a.role='administrator' then loxada_merch.contractual_cancel_due(o.id) else false end contractual_cancel_due,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'preparation',case when a.role='administrator' then (select jsonb_build_object('picked_at',f.picked_at,'packed_at',f.packed_at) from loxada_merch.fulfillment_preparation f where f.order_line_id=l.id) end,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;