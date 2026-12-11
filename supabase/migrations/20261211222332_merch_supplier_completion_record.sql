-- FR-28 / P06 / I19 / L07: record evidence-backed completion of current supplier order scope.
-- No contract cancellation, release of rights, budget release, money effect, or waiver of later concerns.
create table loxada_merch.supplier_completion_record(
 id uuid primary key,
 commitment_id uuid not null references loxada_merch.supplier_commitment(id),
 evidence_hash text not null check(evidence_hash ~ '^[0-9a-f]{64}$'),
 reconciliation jsonb not null check(jsonb_typeof(reconciliation)='object' and reconciliation->>'state'='supply_finance_reconciled'),
 review_evidence text not null check(length(btrim(review_evidence)) between 1 and 500),
 recorded_by uuid not null references loxada_merch.account(id),
 recorded_at timestamptz not null default clock_timestamp(),
 unique(commitment_id,evidence_hash)
);
alter table loxada_merch.supplier_completion_record enable row level security;
revoke all on loxada_merch.supplier_completion_record from public,anon,authenticated,service_role;
create index supplier_completion_record_history on loxada_merch.supplier_completion_record(commitment_id,recorded_at desc,id desc);
-- Canonical evidence digest changes even if later dispute activity returns to the same summary.
-- Source records are hashed locally, not exported as an analytical payload.
create function loxada_merch.supplier_completion_revision(p_commitment uuid) returns text
language sql stable set search_path=pg_catalog as $$
select encode(sha256(convert_to(jsonb_build_object(
 'commitment',to_jsonb(c),
 'authority',to_jsonb(a),
 'intent',to_jsonb(i),
 'quote',to_jsonb(q),
 'advance',(select to_jsonb(x) from loxada_merch.supplier_advance x where x.commitment_id=c.id),
 'deliveries',coalesce((select jsonb_agg(to_jsonb(x) order by x.id) from loxada_merch.supply_delivery x where x.commitment_id=c.id),'[]'::jsonb),
 'receipts',coalesce((select jsonb_agg(to_jsonb(x) order by x.id) from loxada_merch.receipt x where x.commitment_id=c.id),'[]'::jsonb),
 'payables',coalesce((select jsonb_agg(jsonb_build_object('payable',to_jsonb(p),'invoice',to_jsonb(inv),'settlement',to_jsonb(s),'balance',to_jsonb(b),'concerns',coalesce((select jsonb_agg(to_jsonb(e) order by e.sequence) from loxada_merch.supplier_payable_dispute_event e where e.payable_id=p.id),'[]'::jsonb)) order by p.id)
 from loxada_merch.supplier_payable p left join loxada_merch.supplier_invoice inv on inv.payable_id=p.id left join loxada_merch.supplier_settlement s on s.payable_id=p.id left join loxada_merch.supplier_balance b on b.payable_id=p.id where p.commitment_id=c.id),'[]'::jsonb),
 'custody_removals',coalesce((select jsonb_agg(to_jsonb(r) order by r.id) from loxada_merch.quarantine_release r join loxada_merch.supply_delivery d on d.id=r.supply_delivery_id where d.commitment_id=c.id),'[]'::jsonb)
)::text,'UTF8')),'hex')
from loxada_merch.supplier_commitment c join loxada_merch.authority_evidence a on a.id=c.authority_id
join loxada_merch.procurement_intent i on i.commitment_id=c.id and i.state='bound'
join loxada_merch.supplier_quote q on q.intent_id=i.id
where c.id=p_commitment
$$;
create function loxada_merch.supplier_completion_with_record(p_commitment uuid) returns jsonb
language plpgsql stable set search_path=pg_catalog as $$
declare current_state jsonb; v text; latest loxada_merch.supplier_completion_record;current_record loxada_merch.supplier_completion_record;
begin
 current_state:=loxada_merch.supplier_completion(p_commitment);
 if current_state is null then return null;end if;
 select * into latest from loxada_merch.supplier_completion_record where commitment_id=p_commitment order by recorded_at desc,id desc limit 1;
 if current_state->>'state'='supply_finance_reconciled' then
  v:=loxada_merch.supplier_completion_revision(p_commitment);
  select * into current_record from loxada_merch.supplier_completion_record where commitment_id=p_commitment and evidence_hash=v;
 end if;
 return current_state||jsonb_build_object('completion_revision',v,'record_current',current_record.id is not null,'completion_record',case when latest.id is not null then jsonb_build_object('id',latest.id,'recorded_at',latest.recorded_at,'review_evidence',latest.review_evidence) else null end);
end $$;
create function public.merch_record_supplier_completion(p_data jsonb) returns uuid
language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account; c loxada_merch.supplier_commitment; old loxada_merch.supplier_completion_record; state jsonb; v text; k uuid; ev text;
begin
 a:=loxada_merch.workspace_actor(); if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 then raise exception 'invalid completion input';end if;
 k:=(p_data->>'key')::uuid;ev:=btrim(p_data->>'evidence');
 if k is null or coalesce(length(ev),0) not between 1 and 500 or coalesce(p_data->>'revision','') !~ '^[0-9a-f]{64}$' then raise exception 'current reviewed completion evidence required';end if;
 select * into strict c from loxada_merch.supplier_commitment where id=(p_data->>'id')::uuid for update;
 select * into old from loxada_merch.supplier_completion_record where id=k;
 if found then
  if (old.commitment_id,old.evidence_hash,old.review_evidence,old.recorded_by) is distinct from (c.id,p_data->>'revision',ev,a.id) then raise exception 'completion replay conflict';end if;
  return k;
 end if;
 -- Serialize with payable settlement and concern commands and physical custody releases.
 perform 1 from loxada_merch.supplier_payable where commitment_id=c.id order by id for update;
 perform 1 from loxada_merch.supply_delivery where commitment_id=c.id order by id for update;
 state:=loxada_merch.supplier_completion(c.id);v:=loxada_merch.supplier_completion_revision(c.id);
 if state->>'state' is distinct from 'supply_finance_reconciled' or v is distinct from p_data->>'revision' then raise exception 'supplier completion evidence changed';end if;
 select * into old from loxada_merch.supplier_completion_record where commitment_id=c.id and evidence_hash=v;
 if found then return old.id;end if;
 insert into loxada_merch.supplier_completion_record(id,commitment_id,evidence_hash,reconciliation,review_evidence,recorded_by) values(k,c.id,v,state,ev,a.id);
 return k;
end $$;
revoke all on function loxada_merch.supplier_completion_revision(uuid),loxada_merch.supplier_completion_with_record(uuid),public.merch_record_supplier_completion(jsonb) from public,anon,authenticated,service_role;
grant execute on function public.merch_record_supplier_completion(jsonb) to authenticated;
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
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select c.id,s.name,ac.display_name supplier,c.quantity,c.unit_cost_minor,loxada_merch.contract_advance(c.id) advance_minor,loxada_merch.advance_remaining(c.id) advance_remaining_minor,loxada_merch.supplier_completion_with_record(c.id) completion,(select jsonb_build_object('id',sa.id,'invoice_ref',sa.invoice_ref,'confirmed_at',sa.confirmed_at,'amount_minor',sa.amount_minor) from loxada_merch.supplier_advance sa where sa.commitment_id=c.id) advance_record,case when a.role='administrator' then (select supplier_sandbox_enabled from loxada_merch.checkout_config where singleton) else false end sandbox_enabled,coalesce((select sum(quantity) from loxada_merch.receipt where commitment_id=c.id),0) received,coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'quantity',d.quantity,'evidence',d.evidence,'inspected',d.inspected_at is not null,'accepted_quantity',d.accepted_quantity,'observed_quantity',d.observed_quantity,'observation_evidence',d.observation_evidence,'rejected_disposition',d.rejected_disposition,'rejection_reason',d.rejection_reason) order by d.submitted_at) from loxada_merch.supply_delivery d where d.commitment_id=c.id),'[]') deliveries from loxada_merch.supplier_commitment c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=c.supplier_id where a.role='administrator' or c.supplier_id=a.id order by c.bound_at desc limit 200) x;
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