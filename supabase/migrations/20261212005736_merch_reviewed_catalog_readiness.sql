-- FR-ME05/06, FR-16/17, DA10: exact reviewed specification readiness is independent of image readiness.
create function loxada_merch.catalog_spec_ready(p_sku uuid) returns boolean language sql stable set search_path=pg_catalog as $$
select coalesce((select length(btrim(v.specifications))>0 and (s.size_label is null or coalesce(length(btrim(v.measurements)),0)>0)
from loxada_merch.sku s join lateral(select specifications,measurements from loxada_merch.sku_specification where sku_id=s.id order by version desc limit 1)v on true where s.id=p_sku),false)
$$;
create function loxada_merch.catalog_ready(p_sku uuid) returns boolean language sql stable set search_path=pg_catalog as $$
select loxada_merch.product_media_ready(p_sku) and loxada_merch.catalog_spec_ready(p_sku)
$$;
revoke all on function loxada_merch.catalog_spec_ready(uuid),loxada_merch.catalog_ready(uuid) from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION loxada_merch.require_product_media(p_sku uuid)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
begin
 perform 1 from loxada_merch.sku where id=p_sku for update;
 if loxada_merch.stock_count_hold(p_sku) then raise exception 'inventory count discrepancy requires review';end if;
 if not loxada_merch.product_media_ready(p_sku) then raise exception 'publish a reviewed product image before offering this item';end if;
 if not loxada_merch.catalog_spec_ready(p_sku) then raise exception 'reviewed variant specifications and applicable measurements required';end if;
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
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.name,s.category,s.description,o.id offer_id,o.unit_minor,(st.on_hand-st.reserved-st.allocated>0) available from loxada_merch.sku s join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id where loxada_merch.has_right(s.id,'distribution') and loxada_merch.catalog_ready(s.id) and not loxada_merch.stock_count_hold(s.id) and o.effective_from<=now() and (o.effective_to is null or o.effective_to>now()) and st.on_hand-st.reserved-st.allocated>0 order by s.name limit 200) x;
  elsif a.role='administrator' then
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.code,s.name,s.category,s.description,s.rights_reference,s.product_id,s.variant_label,s.size_label,(select to_jsonb(v) from loxada_merch.sku_specification v where v.sku_id=s.id order by v.version desc limit 1) specification,loxada_merch.product_media_ready(s.id) media_ready,loxada_merch.catalog_spec_ready(s.id) specification_ready,o.id offer_id,coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'alt',m.alt_text,'published',m.published_at is not null,'withdrawn',m.withdrawn_at is not null,'evidence',m.asset_evidence) order by m.created_at,m.id) from loxada_merch.product_media m where m.sku_id=s.id),'[]') media,(select value_minor from loxada_merch.inventory_cost_pool where sku_id=s.id) inventory_cost_minor,st.revision stock_revision,(select jsonb_build_object('id',ic.id,'state',ic.state,'expected_on_hand',ic.expected_on_hand,'observed_on_hand',ic.observed_on_hand,'counted_at',ic.counted_at,'stock_revision',ic.stock_revision,'recovered_loss_movement_id',ic.recovered_loss_movement_id,'recovery_options',case when ic.state='discrepancy' and ic.observed_on_hand>ic.expected_on_hand then loxada_merch.count_recovery_options(s.id,ic.observed_on_hand-ic.expected_on_hand) else '[]'::jsonb end) from loxada_merch.inventory_count ic where ic.sku_id=s.id order by ic.counted_at desc,ic.id desc limit 1) inventory_count,coalesce(st.on_hand,0) on_hand,coalesce(st.reserved,0) reserved,coalesce(st.allocated,0) allocated,o.unit_minor from loxada_merch.sku s left join loxada_merch.stock st on st.sku_id=s.id left join lateral (select id,unit_minor from loxada_merch.offer where sku_id=s.id and effective_from<=now() and (effective_to is null or effective_to>now()) order by effective_from desc limit 1) o on true order by s.name limit 200) x;
  else
   raise exception 'supplier catalog not available' using errcode='42501';
  end if;
 when 'requests' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select r.id,s.name,r.quantity,r.specifications,r.required_by,r.predecessor_termination_id,ac.display_name supplier,ac.role supplier_role,r.supplier_id,(select jsonb_build_object('quote_id',v.quote_id,'state',v.quote_state,'revision_event_id',v.event_id,'event_action',v.event_action,'event_evidence',v.event_evidence,'revisable',v.revisable,'quantity',sq.quantity,'unit_cost_minor',sq.unit_cost_minor,'fixed_fee_minor',sq.fixed_fee_minor,'advance_minor',sq.advance_minor,'recover_unused_advance',sq.recover_unused_advance,'credit_limit_minor',sq.credit_limit_minor,'credit_terms',sq.credit_terms,'lead_days',sq.lead_days,'pack_size',sq.pack_size,'payment_due_days',sq.payment_due_days,'terms',sq.terms,'rights_terms',sq.rights_terms,'valid_until',sq.valid_until) from loxada_merch.quote_version_status v join loxada_merch.supplier_quote sq on sq.id=v.quote_id where v.request_id=r.id and not v.superseded) current_quote from loxada_merch.supply_request r join loxada_merch.sku s on s.id=r.sku_id join loxada_merch.account ac on ac.id=r.supplier_id where a.role='administrator' or (r.supplier_id=a.id and exists(select 1 from loxada_merch.supplier_relationship where supplier_id=a.id and active)) order by r.created_at desc limit 200) x;
 when 'relationships' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select ac.id,ac.display_name name,ac.role,coalesce(r.active,false) eligible,r.evidence,r.reviewed_at from loxada_merch.account ac left join loxada_merch.supplier_relationship r on r.supplier_id=ac.id where ac.role in ('wholesale_supplier','commission_supplier') and ac.active order by ac.display_name limit 200) x;
 when 'quotes' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select q.id,q.quantity,q.unit_cost_minor,q.fixed_fee_minor,q.terms,q.valid_until,q.declined_at,q.intent_id,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.advance_minor,q.recover_unused_advance,q.credit_limit_minor,q.credit_terms,q.supplier_decision,s.name,ac.display_name supplier,i.state intent_state,v.quote_state,v.reviewable,v.withdrawable,v.event_id,v.event_action,v.event_evidence,v.superseded,q.revision_of,q.revision_event_id from loxada_merch.supplier_quote q join loxada_merch.sku s on s.id=q.sku_id join loxada_merch.account ac on ac.id=q.supplier_id left join loxada_merch.procurement_intent i on i.id=q.intent_id join loxada_merch.quote_version_status v on v.quote_id=q.id where a.role='administrator' or q.supplier_id=a.id order by q.created_at desc limit 200) x;
 when 'supply' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select c.id,s.name,ac.display_name supplier,c.quantity,c.unit_cost_minor,c.fixed_fee_minor,loxada_merch.supply_uncommitted_quantity(c.id) shipment_capacity,loxada_merch.termination_workspace(c.id) termination,loxada_merch.replacement_workspace(c.id) replacement,loxada_merch.contract_advance(c.id) advance_minor,loxada_merch.advance_remaining(c.id) advance_remaining_minor,loxada_merch.supplier_completion_with_record(c.id) completion,loxada_merch.advance_recovery_workspace(c.id) advance_recovery,(select jsonb_build_object('id',sa.id,'invoice_ref',sa.invoice_ref,'confirmed_at',sa.confirmed_at,'amount_minor',sa.amount_minor) from loxada_merch.supplier_advance sa where sa.commitment_id=c.id) advance_record,case when a.role='administrator' then (select supplier_sandbox_enabled from loxada_merch.checkout_config where singleton) else false end sandbox_enabled,coalesce((select sum(quantity) from loxada_merch.receipt where commitment_id=c.id),0) received,coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'quantity',d.quantity,'evidence',d.evidence,'inspected',d.inspected_at is not null,'accepted_quantity',d.accepted_quantity,'observed_quantity',d.observed_quantity,'observation_evidence',d.observation_evidence,'rejected_disposition',d.rejected_disposition,'rejection_reason',d.rejection_reason,'quarantined_quantity',d.quarantined_quantity,'returned_to_supplier_quantity',d.returned_to_supplier_quantity,'inspected_by',d.inspected_by,'reinspected_accepted',coalesce((select sum(z.quantity) from loxada_merch.quarantine_release z where z.supply_delivery_id=d.id and z.disposition='accepted_after_reinspection'),0)) order by d.submitted_at) from loxada_merch.supply_delivery d where d.commitment_id=c.id),'[]') deliveries from loxada_merch.supplier_commitment c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=c.supplier_id where a.role='administrator' or c.supplier_id=a.id order by c.bound_at desc limit 200) x;
 when 'settlement' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select p.id,s.name,ac.display_name supplier,p.amount_minor,p.due_on,r.quantity,i.invoice_ref,loxada_merch.credit_workspace(p.id) credit,coalesce(bl.credit_minor,0) applied_credit_minor,coalesce(ss.confirmed_at,bl.confirmed_at) confirmed_at,coalesce(bl.advance_minor,0) applied_advance_minor,case when bl.id is not null then bl.cash_minor when ss.id is not null then ss.amount_minor else null end confirmed_cash_minor,case when bl.id is null and ss.id is null then least(p.amount_minor-coalesce((select n.amount_minor from loxada_merch.supplier_credit_note n where n.payable_id=p.id and n.cancelled_at is null),0),loxada_merch.advance_remaining(p.commitment_id)) else null end available_advance_minor,case when ss.id is not null or bl.id is not null then 'settled' when i.id is not null then 'invoiced' else 'awaiting_invoice' end state,case when a.role='administrator' then cfg.supplier_sandbox_enabled else false end sandbox_enabled from loxada_merch.supplier_payable p join loxada_merch.receipt r on r.id=p.receipt_id join loxada_merch.supplier_commitment c on c.id=p.commitment_id join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=p.supplier_id cross join loxada_merch.checkout_config cfg left join loxada_merch.supplier_invoice i on i.payable_id=p.id left join loxada_merch.supplier_settlement ss on ss.payable_id=p.id left join loxada_merch.supplier_balance bl on bl.payable_id=p.id where a.role='administrator' or p.supplier_id=a.id order by p.due_on,p.id limit 200) x;
 when 'orders' then
  if a.role not in ('administrator','buyer') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when a.role='administrator' then loxada_merch.preparation_complete(o.id) else false end preparation_complete,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'shipping_minor',o.shipping_minor,'shipping_review',(select jsonb_build_object('amount_minor',ss.amount_minor,'evidence',ss.evidence,'confirmed',ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor)) from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal pr on pr.id=ss.proposal_id where ss.order_id=o.id and (ss.proposal_id is null or pr.state<>'withdrawn') order by ss.recorded_at desc limit 1),'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'recovered_quantity',coalesce((select sum(received_quantity) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),0),'recovery_records',coalesce((select jsonb_agg(jsonb_build_object('received_quantity',rs.received_quantity,'sellable_quantity',rs.sellable_quantity,'quarantined_quantity',rs.quarantined_quantity,'disposed_quantity',rs.disposed_quantity,'recorded_at',rs.recorded_at) order by rs.recorded_at) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),'[]'),'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,case when a.role='administrator' then loxada_merch.routine_cancel_eligible(o.id) else false end routine_cancel_eligible,loxada_merch.customer_terms_view(o.customer_terms_id) customer_terms,case when a.role='administrator' then loxada_merch.contractual_cancel_due(o.id) else false end contractual_cancel_due,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'preparation',case when a.role='administrator' then (select jsonb_build_object('picked_at',f.picked_at,'packed_at',f.packed_at) from loxada_merch.fulfillment_preparation f where f.order_line_id=l.id) end,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;
CREATE OR REPLACE FUNCTION loxada_merch.buyer_product_detail(p_actor uuid, p_sku uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare result jsonb;
begin
 perform loxada_merch.require_actor(p_actor,'buyer');
 with eligible as (
 select s.id,s.product_id,s.name,s.variant_label,s.size_label,s.description,o.id offer_id,o.unit_minor,
 (not loxada_merch.stock_count_hold(s.id) and coalesce(st.on_hand-st.reserved-st.allocated,0)>0) available,
 coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'alt',m.alt_text) order by m.published_at,m.id) from loxada_merch.product_media m where m.sku_id=s.id and m.published_at<=clock_timestamp() and m.withdrawn_at is null),'[]') media,
 (select jsonb_build_object('specifications',v.specifications,'measurements',v.measurements) from loxada_merch.sku_specification v where v.sku_id=s.id order by v.version desc limit 1) specification,
 (select c.quantity from loxada_merch.cart_line c where c.buyer_id=p_actor and c.sku_id=s.id) cart_quantity
 from loxada_merch.sku s join loxada_merch.offer o on o.sku_id=s.id left join loxada_merch.stock st on st.sku_id=s.id
 where s.product_id=(select product_id from loxada_merch.sku where id=p_sku) and loxada_merch.has_right(s.id,'distribution') and loxada_merch.catalog_ready(s.id)
 and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp())
 )
 select jsonb_build_object('id',p.id,'name',p.name,'category',p.category,'franchise',p.franchise,'description',p.description,'selected',to_jsonb(e)-'product_id','size_chart',(select coalesce(jsonb_agg(jsonb_build_object('id',v.id,'size_label',v.size_label,'measurements',v.specification->>'measurements') order by v.size_label,v.id),'[]'::jsonb) from eligible v where v.variant_label=e.variant_label and v.size_label is not null and v.specification->>'measurements' is not null),'variants',(select jsonb_agg(jsonb_build_object('id',v.id,'variant_label',v.variant_label,'size_label',v.size_label,'unit_minor',v.unit_minor,'available',v.available) order by v.variant_label,v.size_label,v.id) from eligible v)) into result from eligible e join loxada_merch.product p on p.id=e.product_id where e.id=p_sku;
 return result;
end $function$;
CREATE OR REPLACE FUNCTION loxada_merch.media_allowed(p_path text, p_write boolean)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;target_sku uuid;
begin
 select * into a from loxada_merch.account where auth_id=loxada_enrollment.subject() and active;
 if a.id is null or p_path is null or p_path !~ '^[0-9a-f-]{36}/[0-9a-f-]{36}\.(jpg|png|webp)$' then return false;end if;
 begin target_sku:=split_part(p_path,'/',1)::uuid;exception when invalid_text_representation then return false;end;
 if a.role='administrator' then return exists(select 1 from loxada_merch.sku where id=target_sku);end if;
 if p_write or a.role<>'buyer' then return false;end if;
 return exists(select 1 from loxada_merch.product_media m where m.object_path=p_path and m.sku_id=target_sku and m.published_at is not null and m.published_at<=clock_timestamp() and m.withdrawn_at is null and loxada_merch.catalog_ready(target_sku) and loxada_merch.has_right(target_sku,'promotion') and loxada_merch.has_right(target_sku,'distribution') and exists(select 1 from loxada_merch.offer o where o.sku_id=target_sku and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp())));
end$function$;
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
 where loxada_merch.has_right(s.id,'distribution') and loxada_merch.catalog_ready(s.id) and not loxada_merch.stock_count_hold(s.id) and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and st.on_hand-st.reserved-st.allocated>0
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
CREATE OR REPLACE FUNCTION loxada_merch.cart_current_offer(p_sku uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
select jsonb_build_object('id',o.id,'unit_minor',o.unit_minor) from loxada_merch.offer o join loxada_merch.stock s on s.sku_id=o.sku_id where o.sku_id=p_sku and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and loxada_merch.has_right(p_sku,'distribution') and loxada_merch.catalog_ready(p_sku) and not loxada_merch.stock_count_hold(p_sku) and s.on_hand-s.reserved-s.allocated>0 order by o.effective_from desc limit 1
$function$;
CREATE OR REPLACE FUNCTION loxada_merch.cart_quote_issue(p_quote uuid)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
select case when q.superseded_at is not null or q.expires_at<=clock_timestamp() then 'quote_expired' when q.cart_review and not loxada_merch.cart_quote_matches(q.buyer_id,q.id) then 'cart_changed' when q.customer_terms_id is distinct from loxada_merch.current_customer_terms() or q.customer_terms_id is null then 'terms_changed' when not exists(select 1 from loxada_merch.shipping_rate r where r.postal_code=q.delivery_snapshot->>'postal_code' and r.enabled and r.amount_minor=q.shipping_minor) then 'delivery_changed' when exists(select 1 from loxada_merch.quote_line l join loxada_merch.offer o on o.id=l.offer_id left join loxada_merch.stock s on s.sku_id=l.sku_id where l.quote_id=q.id and (o.unit_minor<>l.unit_minor or o.sku_id<>l.sku_id or o.effective_from>clock_timestamp() or (o.effective_to is not null and o.effective_to<=clock_timestamp()) or not loxada_merch.has_right(l.sku_id,'distribution') or not loxada_merch.catalog_ready(l.sku_id) or loxada_merch.stock_count_hold(l.sku_id) or coalesce(s.on_hand-s.reserved-s.allocated,0)<l.quantity)) then 'items_changed' else null end from loxada_merch.quote q where q.id=p_quote
$function$;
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
 select jsonb_build_object('enabled',cfg.classroom_enabled,'reservation_minutes',cfg.reservation_minutes,'quote_minutes',cfg.quote_minutes,'routine_cancel_terms',loxada_merch.routine_cancel_terms(loxada_merch.current_routine_cancel_policy()),'customer_terms',loxada_merch.customer_terms_view(loxada_merch.current_customer_terms()),'rates',coalesce(jsonb_agg(to_jsonb(r)),'[]')) into result from loxada_merch.shipping_rate r;
 elsif a.role='buyer' then
 select jsonb_build_object('enabled',cfg.classroom_enabled,'new_checkout_enabled',cfg.classroom_enabled and loxada_merch.current_customer_terms() is not null,'cart',coalesce((select jsonb_agg(jsonb_build_object('id',c.sku_id,'name',s.name,'quantity',c.quantity,'offer_id',c.offer_id,'unit_minor',o.unit_minor,'current_offer',loxada_merch.cart_current_offer(c.sku_id),'available',loxada_merch.has_right(c.sku_id,'distribution') and loxada_merch.catalog_ready(c.sku_id) and not loxada_merch.stock_count_hold(c.sku_id) and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and coalesce(st.on_hand-st.reserved-st.allocated,0)>=c.quantity) order by s.name) from loxada_merch.cart_line c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.offer o on o.id=c.offer_id left join loxada_merch.stock st on st.sku_id=c.sku_id where c.buyer_id=a.id),'[]'),'quotes',coalesce((select jsonb_agg(to_jsonb(x)) from (select q.id,coalesce((select string_agg(s.name,', ' order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id),(select s.name from loxada_merch.offer o join loxada_merch.sku s on s.id=o.sku_id where o.id=q.offer_id)) name,coalesce((select sum(quantity) from loxada_merch.quote_line where quote_id=q.id),q.quantity) quantity,q.unit_minor,q.shipping_minor,coalesce((select sum(quantity*unit_minor) from loxada_merch.quote_line where quote_id=q.id),q.quantity*q.unit_minor)+q.shipping_minor total_minor,q.expires_at,q.delivery_snapshot,loxada_merch.cart_quote_issue(q.id) review_issue,loxada_merch.customer_terms_view(q.customer_terms_id) customer_terms,(select jsonb_agg(jsonb_build_object('name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id) lines from loxada_merch.quote q where q.buyer_id=a.id and q.expires_at>clock_timestamp() and q.superseded_at is null and not exists(select 1 from loxada_merch.customer_order co where co.quote_id=q.id) order by q.expires_at desc limit 30) x),'[]')) into result;
 else raise exception 'not authorized' using errcode='42501';end if;return result;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.buyer_catalog_query(p_actor uuid, p_search text DEFAULT ''::text, p_category text DEFAULT ''::text, p_min_minor bigint DEFAULT NULL::bigint, p_max_minor bigint DEFAULT NULL::bigint, p_cursor jsonb DEFAULT NULL::jsonb, p_franchise text DEFAULT ''::text, p_size text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare search_value text;category_value text;scope jsonb;franchise_value text;size_value text;last_name text;last_id uuid; result jsonb;
begin
 perform loxada_merch.require_actor(p_actor,'buyer');
 search_value:=lower(trim(coalesce(p_search,'')));category_value:=trim(coalesce(p_category,''));franchise_value:=trim(coalesce(p_franchise,''));size_value:=trim(coalesce(p_size,''));
 if length(search_value)>120 or length(category_value)>100 or length(franchise_value)>150 or length(size_value)>100 or coalesce(p_min_minor,0)<0 or coalesce(p_max_minor,0)<0 or (p_min_minor is not null and p_max_minor is not null and p_min_minor>p_max_minor) then raise exception 'invalid filter';end if;
 scope:=jsonb_build_object('search',search_value,'category',category_value,'min',p_min_minor,'max',p_max_minor,'franchise',franchise_value,'size',size_value);
 if p_cursor is not null then
 if jsonb_typeof(p_cursor) is distinct from 'object' or length(p_cursor::text)>1200 or p_cursor->'scope' is distinct from scope or coalesce(length(p_cursor->>'name'),0)=0 or p_cursor->>'id' is null then raise exception 'invalid cursor';end if;
 last_name:=p_cursor->>'name';last_id:=(p_cursor->>'id')::uuid;
 end if;
 with eligible as (
 select s.id,s.name,s.category,s.description,s.product_id,p.name product_name,s.variant_label,s.size_label,p.franchise,coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'alt',m.alt_text) order by m.published_at,m.id) from loxada_merch.product_media m where m.sku_id=s.id and m.published_at is not null and m.published_at<=clock_timestamp() and m.withdrawn_at is null and loxada_merch.has_right(s.id,'promotion')),'[]') media,o.id offer_id,o.unit_minor,true available,lower(s.name) sort_name
 from loxada_merch.sku s join loxada_merch.product p on p.id=s.product_id join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id
 where loxada_merch.has_right(s.id,'distribution') and loxada_merch.catalog_ready(s.id) and not loxada_merch.stock_count_hold(s.id) and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and st.on_hand-st.reserved-st.allocated>0
 ), page as (
 select * from eligible e where
 (search_value='' or position(search_value in lower(e.name||' '||coalesce(e.product_name,'')||' '||coalesce(e.variant_label,'')||' '||coalesce(e.description,'')||' '||coalesce(e.franchise,'')||' '||coalesce(e.size_label,'')))>0)
 and (category_value='' or e.category=category_value) and (franchise_value='' or e.franchise=franchise_value) and (size_value='' or e.size_label=size_value)
 and (p_min_minor is null or e.unit_minor>=p_min_minor) and (p_max_minor is null or e.unit_minor<=p_max_minor)
 and (last_id is null or (e.sort_name,e.id)>(last_name,last_id)) order by e.sort_name,e.id limit 25
 ), visible as (select * from page order by sort_name,id limit 24)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(v)-'sort_name' order by sort_name,id) from visible v),'[]'),'categories',coalesce((select jsonb_agg(category order by category) from (select distinct category from eligible where category is not null) cats),'[]'),'franchises',coalesce((select jsonb_agg(franchise order by franchise) from (select distinct franchise from eligible where franchise is not null) f),'[]'),'sizes',coalesce((select jsonb_agg(size_label order by size_label) from (select distinct size_label from eligible where size_label is not null) sz),'[]'),'next',case when (select count(*) from page)>24 then (select jsonb_build_object('scope',scope,'name',sort_name,'id',id) from visible order by sort_name desc,id desc limit 1) end) into result;
 return result;
end$function$;