-- B14 / FR-PH04 / CMD27: exact line preparation, no inventory effect until actual dispatch.
create table loxada_merch.fulfillment_preparation(
 order_line_id uuid primary key references loxada_merch.order_line(id),quantity bigint not null check(quantity>0),
 picked_by uuid not null references loxada_merch.account(id),picked_at timestamptz not null default clock_timestamp(),pick_evidence text not null check(length(trim(pick_evidence)) between 1 and 500),
 packed_by uuid references loxada_merch.account(id),packed_at timestamptz,pack_evidence text check(length(trim(pack_evidence)) between 1 and 500),
 check((packed_by is null and packed_at is null and pack_evidence is null) or (packed_by is not null and packed_at>=picked_at and pack_evidence is not null)));
alter table loxada_merch.fulfillment_preparation enable row level security;
revoke all on loxada_merch.fulfillment_preparation from public,anon,authenticated,service_role;
create function loxada_merch.preparation_complete(p_order uuid) returns boolean language sql stable set search_path=pg_catalog as $$
 select exists(select 1 from loxada_merch.order_line where order_id=p_order) and not exists(select 1 from loxada_merch.order_line l left join loxada_merch.fulfillment_preparation f on f.order_line_id=l.id where l.order_id=p_order and (f.quantity is distinct from l.quantity or f.packed_at is null))
$$;
revoke all on function loxada_merch.preparation_complete(uuid) from public,anon,authenticated,service_role;
create function public.merch_prepare_fulfillment(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;o loxada_merch.customer_order;l loxada_merch.order_line;f loxada_merch.fulfillment_preparation;q bigint;ev text;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if p_action not in('record_pick','record_pack') or jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 then raise exception 'invalid preparation action';end if;
 select * into strict o from loxada_merch.customer_order where id=(p_data->>'id')::uuid for update;
 select * into strict l from loxada_merch.order_line where id=(p_data->>'line')::uuid and order_id=o.id;
 q:=(p_data->>'quantity')::bigint;ev:=trim(p_data->>'evidence');
 if q is distinct from l.quantity or coalesce(length(ev),0) not between 1 and 500 then raise exception 'verify exact allocated line quantity and evidence';end if;
 select * into f from loxada_merch.fulfillment_preparation where order_line_id=l.id for update;
 if found and p_action='record_pick' then if (f.quantity,f.pick_evidence,f.picked_by) is distinct from (q,ev,a.id) then raise exception 'pick replay conflict';end if;return l.id;end if;
 if f.packed_at is not null and p_action='record_pack' then if (f.quantity,f.pack_evidence,f.packed_by) is distinct from (q,ev,a.id) then raise exception 'pack replay conflict';end if;return l.id;end if;
 if o.state<>'paid' or loxada_merch.dispatch_block_reason(o.id) is not null or not exists(select 1 from loxada_merch.stock_claim c where c.order_id=o.id and c.sku_id=l.sku_id and c.quantity=l.quantity and c.state='allocated') then raise exception 'order not eligible for preparation';end if;
 if p_action='record_pick' then
 insert into loxada_merch.fulfillment_preparation(order_line_id,quantity,picked_by,pick_evidence) values(l.id,q,a.id,ev);
 else
 if f.order_line_id is null then raise exception 'pick verification required';end if;
 update loxada_merch.fulfillment_preparation set packed_by=a.id,packed_at=clock_timestamp(),pack_evidence=ev where order_line_id=l.id;
 end if;
 return l.id;
end$$;
revoke all on function public.merch_prepare_fulfillment(text,jsonb) from public,anon,service_role;
grant execute on function public.merch_prepare_fulfillment(text,jsonb) to authenticated;

-- B15 / P09 / CMD07 / I19: acknowledged nonfinancial resolution, never substitute for outstanding obligations.
create table loxada_merch.case_nonfinancial_resolution(
 case_id uuid primary key references loxada_merch.customer_case(id),decision text not null check(decision in('corrected','no_refund_owed')),
 explanation text not null check(length(trim(explanation)) between 1 and 1000),evidence text not null check(length(trim(evidence)) between 1 and 2000),
 proposed_by uuid not null references loxada_merch.account(id),proposed_at timestamptz not null default clock_timestamp(),
 acknowledged_by uuid references loxada_merch.account(id),acknowledged_at timestamptz,
 check((acknowledged_by is null)=(acknowledged_at is null)));
alter table loxada_merch.case_nonfinancial_resolution enable row level security;
revoke all on loxada_merch.case_nonfinancial_resolution from public,anon,authenticated,service_role;
create function loxada_merch.nonfinancial_resolution_eligible(p_case uuid) returns boolean language sql stable set search_path=pg_catalog as $$
 select exists(select 1 from loxada_merch.customer_case c join loxada_merch.customer_order o on o.id=c.order_id join loxada_merch.payment_operation po on po.order_id=o.id and po.state='confirmed' join loxada_merch.money_event m on m.id=po.money_event_id and m.order_id=o.id and m.signed_minor=o.total_minor and m.currency=o.currency
 where c.id=p_case and o.state='delivered'
 and not loxada_merch.has_delivery_discrepancy(o.id)
 and not exists(select 1 from loxada_merch.paid_cancellation pc where pc.order_id=o.id and pc.state in('requested','approved'))
 and not exists(select 1 from loxada_merch.delivery_shortfall ds where ds.order_id=o.id and ds.completed_at is null)
 and not exists(select 1 from loxada_merch.customer_return r join loxada_merch.customer_case rc on rc.id=r.case_id left join loxada_merch.return_disposition rd on rd.return_id=r.id where rc.order_id=o.id and r.state<>'declined' and (r.state<>'inspected' or rd.return_id is null))
 and not exists(select 1 from loxada_merch.refund_proposal pr join loxada_merch.customer_case rc on rc.id=pr.case_id where rc.order_id=o.id and (pr.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=pr.id)))
 and not exists(select 1 from loxada_merch.obligation ob where ob.order_id=o.id and not exists(select 1 from loxada_merch.money_allocation ma where ma.obligation_id=ob.id and ma.event_id=m.id and ma.amount_minor=ob.amount_minor)))
$$;
revoke all on function loxada_merch.nonfinancial_resolution_eligible(uuid) from public,anon,authenticated,service_role;
create function public.merch_nonfinancial_resolution(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;c loxada_merch.customer_case;r loxada_merch.case_nonfinancial_resolution;o uuid;v text;ev text;msg text;
begin
 a:=loxada_merch.workspace_actor();
 if p_action not in('propose_nonfinancial_resolution','acknowledge_nonfinancial_resolution') or jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>6000 then raise exception 'invalid resolution';end if;
 select order_id into strict o from loxada_merch.customer_case where id=(p_data->>'id')::uuid and (a.role='administrator' or (a.role='buyer' and buyer_id=a.id));
 perform 1 from loxada_merch.customer_order where id=o for update;
 select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and order_id=o for update;
 select * into r from loxada_merch.case_nonfinancial_resolution where case_id=c.id for update;
 if p_action='propose_nonfinancial_resolution' then
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 v:=p_data->>'decision';ev:=trim(p_data->>'evidence');msg:=trim(p_data->>'message');
 if v not in('corrected','no_refund_owed') or coalesce(length(ev),0) not between 1 and 2000 or coalesce(length(msg),0) not between 1 and 1000 then raise exception 'specific verified outcome and explanation required';end if;
 if r.case_id is not null then if (r.decision,r.evidence,r.explanation,r.proposed_by) is distinct from (v,ev,msg,a.id) then raise exception 'resolution replay conflict';end if;return c.id;end if;
 if c.state='resolved' or not loxada_merch.nonfinancial_resolution_eligible(c.id) then raise exception 'outstanding obligations or unverified order';end if;
 insert into loxada_merch.case_nonfinancial_resolution(case_id,decision,explanation,evidence,proposed_by) values(c.id,v,msg,ev,a.id);
 update loxada_merch.customer_case set state='awaiting_customer',updated_at=clock_timestamp() where id=c.id;
 else
 if a.role<>'buyer' or a.id<>c.buyer_id then raise exception 'buyer acknowledgement required' using errcode='42501';end if;
 if r.case_id is null then raise exception 'no resolution proposed';end if;
 if r.acknowledged_by=a.id and c.state='resolved' then return c.id;end if;
 if c.state='resolved' or c.state<>'awaiting_customer' or not loxada_merch.nonfinancial_resolution_eligible(c.id) then raise exception 'resolution no longer current';end if;
 update loxada_merch.case_nonfinancial_resolution set acknowledged_by=a.id,acknowledged_at=clock_timestamp() where case_id=c.id;
 update loxada_merch.customer_case set state='resolved',updated_at=clock_timestamp() where id=c.id;
 end if;
 return c.id;
end$$;
revoke all on function public.merch_nonfinancial_resolution(text,jsonb) from public,anon,service_role;
grant execute on function public.merch_nonfinancial_resolution(text,jsonb) to authenticated;

CREATE OR REPLACE FUNCTION loxada_merch.dispatch(p_actor uuid, p_order uuid, p_evidence text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare o customer_order;c stock_claim;s shipment;result uuid;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict o from customer_order where id=p_order for update;
 select * into s from shipment where order_id=p_order;
 if found then if s.dispatch_evidence is distinct from p_evidence then raise exception 'dispatch conflict';end if;return s.id;end if;
 if o.state<>'paid' then raise exception 'order not paid';end if;
 if coalesce(length(trim(p_evidence)),0) not between 1 and 500 then raise exception 'dispatch evidence required';end if;
 -- Lock the same order as proposal creation, then lock SKUs in stable order to serialize rights revocation.
 perform 1 from sku where id in(select sku_id from order_line where order_id=p_order) order by id for update;
 if loxada_merch.dispatch_block_reason(p_order) is not null then raise exception 'dispatch held for financial or rights review';end if;
 if not loxada_merch.preparation_complete(o.id) then raise exception 'verify all picked and packed lines before dispatch';end if;
 insert into shipment(order_id,dispatch_evidence,dispatched_by) values(p_order,p_evidence,p_actor) returning id into result;
 for c in select * from stock_claim where order_id=p_order order by sku_id for update loop
  if c.state<>'allocated' then raise exception 'claim not allocated';end if;
  update stock set on_hand=on_hand-c.quantity,allocated=allocated-c.quantity where sku_id=c.sku_id;
  insert into stock_movement(sku_id,shipment_id,delta) values(c.sku_id,result,-c.quantity);
  insert into shipment_line(shipment_id,order_line_id,quantity) select result,id,c.quantity from order_line where order_id=p_order and sku_id=c.sku_id;
 end loop;
 update stock_claim set state='consumed' where order_id=p_order;
 update customer_order set state='dispatched' where id=p_order;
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
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when a.role='administrator' then loxada_merch.preparation_complete(o.id) else false end preparation_complete,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'shipping_minor',o.shipping_minor,'shipping_review',(select jsonb_build_object('amount_minor',ss.amount_minor,'evidence',ss.evidence,'confirmed',ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor)) from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal pr on pr.id=ss.proposal_id where ss.order_id=o.id and (ss.proposal_id is null or pr.state<>'withdrawn') order by ss.recorded_at desc limit 1),'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,case when a.role='administrator' then loxada_merch.routine_cancel_eligible(o.id) else false end routine_cancel_eligible,loxada_merch.routine_cancel_terms(o.routine_cancel_policy_id) routine_cancel_terms,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'preparation',case when a.role='administrator' then (select jsonb_build_object('picked_at',f.picked_at,'packed_at',f.packed_at) from loxada_merch.fulfillment_preparation f where f.order_line_id=l.id) end,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;
CREATE OR REPLACE FUNCTION public.merch_cases()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; j jsonb;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in ('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (
 select c.id,c.order_id,c.reason,c.description,c.state,c.created_at,c.updated_at,(select jsonb_build_object('decision',r.decision,'explanation',r.explanation,'acknowledged_at',r.acknowledged_at) from loxada_merch.case_nonfinancial_resolution r where r.case_id=c.id) nonfinancial_resolution,case when a.role='administrator' then loxada_merch.nonfinancial_resolution_eligible(c.id) else false end nonfinancial_eligible,case when a.role='administrator' then loxada_merch.refund_case_complete(c.id) else false end can_resolve_refund,(select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=c.order_id) name,
 case when a.role='administrator' then ac.display_name end buyer,
 (select coalesce(jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name),'[]') from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=c.order_id) lines,
 (select o.state from loxada_merch.customer_order o where o.id=c.order_id) order_state,
 coalesce((select jsonb_agg((to_jsonb(rt)-'buyer_id'-'decision_by'-'received_by'-'inspected_by')||jsonb_build_object('disposition',(select to_jsonb(rd)-'recorded_by' from loxada_merch.return_disposition rd where rd.return_id=rt.id)) order by rt.requested_at) from loxada_merch.customer_return rt where rt.case_id=c.id),'[]') returns,
 coalesce((select jsonb_agg(jsonb_build_object('id',pr.id,'order_line_id',pr.order_line_id,'return_id',pr.return_id,'amount_minor',pr.amount_minor,'state',case when exists(select 1 from loxada_merch.refund_confirmation c where c.operation_id=(select id from loxada_merch.refund_operation where proposal_id=pr.id)) then 'classroom_refund_confirmed' when exists(select 1 from loxada_merch.refund_operation where proposal_id=pr.id) then 'refund_requested' when exists(select 1 from loxada_merch.refund_authority where proposal_id=pr.id and terminal is null) then 'authority_received' when exists(select 1 from loxada_merch.refund_assessment where proposal_id=pr.id and decision='recommend') and pr.state<>'withdrawn' then 'awaiting_hq' else pr.state end,'evidence',case when a.role='administrator' then pr.evidence end) order by pr.proposed_at) from loxada_merch.refund_proposal pr where pr.case_id=c.id),'[]') refund_proposals,
 coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'body',m.body,'sender',ma.role,'created_at',m.created_at) order by m.created_at) from loxada_merch.case_message m join loxada_merch.account ma on ma.id=m.actor_id where m.case_id=c.id),'[]') messages
 from loxada_merch.customer_case c join loxada_merch.account ac on ac.id=c.buyer_id

 where a.role='administrator' or c.buyer_id=a.id order by c.updated_at desc limit 100) x;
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
 union all select 4,'orders','Pick and pack paid orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is null and not loxada_merch.preparation_complete(id)
 union all select 4,'orders','Dispatch packed orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is null and loxada_merch.preparation_complete(id)
 union all select 4,'orders','Review held paid orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is not null
 union all select 5,'orders','Confirm dispatched deliveries',count(*) from loxada_merch.customer_order where state='dispatched' and not loxada_merch.has_delivery_discrepancy(id)
 union all select 5,'orders','Resolve delivery discrepancies',count(*) from loxada_merch.customer_order where state='dispatched' and loxada_merch.has_delivery_discrepancy(id)
 union all select 6,'cases','Investigate unresolved cases',count(*) from loxada_merch.customer_case where state in('open','investigating','escalated')
 union all select 7,'settlement','Settle invoiced supplier payables',count(*) from loxada_merch.supplier_payable p join loxada_merch.supplier_invoice i on i.payable_id=p.id where p.due_on<=(clock_timestamp() at time zone 'Asia/Manila')::date and not exists(select 1 from loxada_merch.supplier_settlement s where s.payable_id=p.id)
 union all select 8,'finance','Confirm requested classroom refunds',count(*) from loxada_merch.refund_operation where state='requested' and exists(select 1 from loxada_merch.checkout_config where singleton and classroom_enabled)
 union all select 9,'finance','Assess exceptional refund requests',count(*) from loxada_merch.refund_proposal pr where pr.state='awaiting_independent_review' and pr.proposed_by<>a.id and not exists(select 1 from loxada_merch.refund_assessment r where r.proposal_id=pr.id) and exists(select 1 from loxada_merch.finance_review_delegation d where d.staff_id=a.id and d.valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=d.id))
 ) w where quantity>0;
 return result;
end$function$;;
