create table loxada_merch.shortfall_shipping_review(id uuid primary key,order_id uuid not null references loxada_merch.delivery_shortfall(order_id),amount_minor bigint not null check(amount_minor>=0),proposal_id uuid unique references loxada_merch.refund_proposal(id),evidence text not null check(length(trim(evidence)) between 1 and 2000),recorded_by uuid not null references loxada_merch.account(id),recorded_at timestamptz not null default clock_timestamp(),check((amount_minor=0)=(proposal_id is null)));
alter table loxada_merch.shortfall_shipping_review enable row level security;
revoke all on loxada_merch.shortfall_shipping_review from public,anon,authenticated,service_role;
alter table loxada_merch.delivery_shortfall add column final_evidence text;

CREATE OR REPLACE FUNCTION public.merch_shortfall_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;o loxada_merch.customer_order;s loxada_merch.delivery_shortfall;r record;line loxada_merch.delivery_shortfall_line;ob loxada_merch.obligation;pr loxada_merch.refund_proposal;ch uuid;paid bigint;k uuid;ev text;missing_total bigint;received_total bigint;rf uuid;shipping_review loxada_merch.shortfall_shipping_review;shipping_amount bigint;stamp timestamptz:=clock_timestamp();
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
 if p_action='complete_permanent_shortfall' and s.completed_at is not null then if s.final_evidence is distinct from ev then raise exception 'completion replay conflict';end if;return o.id;end if;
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
 elsif p_action='review_shortfall_shipping' then
  shipping_amount:=(p_data->>'cost')::bigint;
  select * into strict ob from loxada_merch.obligation where order_id=o.id and kind='shipping' for update;
  select m.id,ma.amount_minor into strict ch,paid from loxada_merch.money_event m join loxada_merch.money_allocation ma on ma.event_id=m.id where m.order_id=o.id and ma.obligation_id=ob.id and m.signed_minor>0;
  if k is null or shipping_amount is null or shipping_amount<0 or shipping_amount>paid or coalesce(length(ev),0) not between 1 and 2000 then raise exception 'shipping amount or evidence invalid';end if;
  select * into shipping_review from loxada_merch.shortfall_shipping_review where id=k;
  if found then if (shipping_review.order_id,shipping_review.amount_minor,shipping_review.evidence,shipping_review.recorded_by) is distinct from (o.id,shipping_amount,ev,a.id) then raise exception 'shipping review conflict';end if;return k;end if;
  if exists(select 1 from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal p on p.id=ss.proposal_id where ss.order_id=o.id and (ss.proposal_id is null or p.state<>'withdrawn')) then raise exception 'shipping review already current';end if;
  if exists(select 1 from loxada_merch.refund_proposal p where p.obligation_id=ob.id and p.state<>'withdrawn') then raise exception 'shipping refund already covered';end if;
  if shipping_amount>0 then
   insert into loxada_merch.refund_proposal(id,case_id,order_line_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by) values(k,s.case_id,null,ch,ob.id,shipping_amount,'PHP',ev,encode(sha256(convert_to(jsonb_build_object('case',s.case_id,'line',null,'return',null,'charge',ch,'obligation',ob.id,'amount_minor',shipping_amount,'currency','PHP','evidence',ev)::text,'UTF8')),'hex'),a.id);
  end if;
  insert into loxada_merch.shortfall_shipping_review(id,order_id,amount_minor,proposal_id,evidence,recorded_by) values(k,o.id,shipping_amount,case when shipping_amount>0 then k end,ev,a.id);
  return k;
 elsif p_action='complete_permanent_shortfall' then
  if coalesce(length(ev),0) not between 1 and 2000 then raise exception 'final financial and shipping policy reconciliation evidence required';end if;
  if exists(select 1 from loxada_merch.delivery_shortfall_line dl where dl.order_id=o.id and dl.missing_minor>0 and not exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_operation op on op.proposal_id=sr.proposal_id and op.state='confirmed' join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where sr.shipment_line_id=dl.shipment_line_id and cf.amount_minor=dl.missing_minor)) then raise exception 'missing units require confirmed exact refund';end if;
  if exists(select 1 from loxada_merch.obligation where order_id=o.id and kind='shipping') and not exists(select 1 from loxada_merch.shortfall_shipping_review ss where ss.order_id=o.id and (ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor))) then raise exception 'shipping review or confirmed refund required';end if;
  if exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.customer_case c on c.id=p.case_id where c.order_id=o.id and p.state<>'withdrawn' and not exists(select 1 from loxada_merch.shortfall_refund_proposal sr where sr.proposal_id=p.id) and not exists(select 1 from loxada_merch.shortfall_shipping_review ss where ss.proposal_id=p.id)) then raise exception 'other refund requires reconciliation';end if;
  select sum(received_quantity),sum(missing_quantity) into received_total,missing_total from loxada_merch.delivery_shortfall_line where order_id=o.id;
  if missing_total is null or missing_total<=0 then raise exception 'missing line outcome';end if;
  update loxada_merch.delivery_shortfall set completed_at=stamp,final_evidence=ev where order_id=o.id;
  update loxada_merch.customer_order set state=case when received_total=0 then 'delivery_failed' else 'partially_delivered' end where id=o.id;
  insert into loxada_merch.case_message(id,case_id,actor_id,body) values(gen_random_uuid(),s.case_id,a.id,ev);
  update loxada_merch.customer_case set state='resolved',updated_at=stamp where id=s.case_id;
  for r in select dl.*,sl.order_line_id,sm.id movement_id,obs.recorded_at observed_at from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.stock_movement sm on sm.shipment_id=sl.shipment_id and sm.sku_id=l.sku_id join loxada_merch.delivery_observation obs on obs.id=dl.observation_id where dl.order_id=o.id loop
   select op.id into rf from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_operation op on op.proposal_id=sr.proposal_id and op.state='confirmed' where sr.shipment_line_id=r.shipment_line_id;
   insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload,occurred_at) values('shipment.line.shortfall_resolved','shipment_line',r.shipment_line_id,'shortfall:'||r.shipment_line_id,jsonb_build_object('currency','PHP','order_line_id',r.order_line_id::text,'shipment_line_id',r.shipment_line_id::text,'stock_movement_id',r.movement_id::text,'received_quantity',r.received_quantity::text,'missing_quantity',r.missing_quantity::text,'received_minor',r.received_minor::text,'missing_minor',r.missing_minor::text,'received_cost_minor',r.received_cost_minor::text,'missing_cost_minor',r.missing_cost_minor::text,'refund_key',coalesce(rf::text,'none'),'unit','each'),r.observed_at);
  end loop;
  return o.id;
 else raise exception 'invalid shortfall action';end if;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_capture_period(p_start date, p_end_exclusive date, p_key uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;cap timestamptz:=date_trunc('milliseconds',clock_timestamp());n integer;fp text;members uuid[];manifest jsonb;jid uuid;r loxada_merch.period_revision;integrity_ok boolean;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if p_start is null or p_end_exclusive is null or p_key is null or p_end_exclusive<=p_start or p_end_exclusive-p_start>1097 or p_end_exclusive>(cap at time zone 'Asia/Manila')::date then raise exception 'select completed calendar days';end if;
 select * into r from loxada_merch.period_revision where id=p_key for update;
 if found then if (r.period_start,r.period_end) is distinct from (p_start,p_end_exclusive) then raise exception 'revision key conflict';end if;return r.id;end if;
 -- Snapshot all committed events in the source interval, including those not delivered or applied yet.
 select ((loxada_merch.source_evidence_audit()->>'complete')::boolean and not exists(select 1 from loxada_merch.delivery_shortfall ds join loxada_merch.delivery_shortfall_line dl on dl.order_id=ds.order_id join loxada_merch.delivery_observation obs on obs.id=dl.observation_id where ds.completed_at is null and (obs.recorded_at at time zone 'Asia/Manila')::date>=p_start and (obs.recorded_at at time zone 'Asia/Manila')::date<p_end_exclusive)),count(*)::integer,array_agg(event_id order by event_id),encode(sha256(convert_to(coalesce(string_agg(event_id::text||':'||event_type||':'||encode(sha256(convert_to(payload::text,'UTF8')),'hex')||':'||to_char(occurred_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')||':'||to_char(recorded_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),E'\n' order by event_id),''),'UTF8')),'hex') into integrity_ok,n,members,fp
 from (select * from loxada_merch.outbox where (occurred_at at time zone 'Asia/Manila')::date>=p_start and (occurred_at at time zone 'Asia/Manila')::date<p_end_exclusive and recorded_at<=cap order by event_id limit 10001) candidates;
 if integrity_ok is distinct from true then raise exception 'source evidence mismatch' using errcode='23514';end if;
 if n>10000 then raise exception 'narrow period to at most 10000 events';end if;
 manifest:=jsonb_build_object('revision_id',p_key,'start',p_start,'end_exclusive',p_end_exclusive,'captured_at',cap,'event_count',n,'fingerprint',fp);
 jid:=loxada_link.enqueue('hq-v3-classroom','warehouse.period',p_key::text,manifest);
 insert into loxada_merch.period_revision(id,period_start,period_end,captured_at,manifest,job_id) values(p_key,p_start,p_end_exclusive,cap,manifest,jid);
 insert into loxada_merch.period_revision_member select p_key,unnest(members);
 return p_key;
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
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'shipping_minor',o.shipping_minor,'shipping_review',(select jsonb_build_object('amount_minor',ss.amount_minor,'evidence',ss.evidence,'confirmed',ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor)) from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal pr on pr.id=ss.proposal_id where ss.order_id=o.id and (ss.proposal_id is null or pr.state<>'withdrawn') order by ss.recorded_at desc limit 1),'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;;
