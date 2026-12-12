CREATE OR REPLACE FUNCTION public.merch_shortfall_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;o loxada_merch.customer_order;s loxada_merch.delivery_shortfall;r record;line loxada_merch.delivery_shortfall_line;ob loxada_merch.obligation;pr loxada_merch.refund_proposal;ch uuid;paid bigint;k uuid;ev text;missing_total bigint;received_total bigint;rf uuid;shipping_review loxada_merch.shortfall_shipping_review;previous_shipping_review loxada_merch.shortfall_shipping_review;previous_shipping_proposal loxada_merch.refund_proposal;next_revision integer;shipping_amount bigint;stamp timestamptz:=clock_timestamp();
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
  if line.missing_minor<=0 or line.missing_minor>paid or k is null or coalesce(length(ev),0) not between 1 and 2000 or exists(select 1 from loxada_merch.refund_proposal p where p.obligation_id=ob.id and p.state<>'withdrawn') or loxada_merch.active_replacement_for_line(ob.order_line_id) then raise exception 'missing component already covered or invalid';end if;
  insert into loxada_merch.refund_proposal(id,case_id,order_line_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by) values(k,s.case_id,ob.order_line_id,ch,ob.id,line.missing_minor,'PHP',ev,encode(sha256(convert_to(jsonb_build_object('case',s.case_id,'line',ob.order_line_id,'return',null,'charge',ch,'obligation',ob.id,'amount_minor',line.missing_minor,'currency','PHP','evidence',ev)::text,'UTF8')),'hex'),a.id);
  insert into loxada_merch.shortfall_refund_proposal values(k,line.shipment_line_id);return k;
 elsif p_action='review_shortfall_shipping' then
  shipping_amount:=(p_data->>'cost')::bigint;
  select * into strict ob from loxada_merch.obligation where order_id=o.id and kind='shipping' for update;
  select m.id,ma.amount_minor into strict ch,paid from loxada_merch.money_event m join loxada_merch.money_allocation ma on ma.event_id=m.id where m.order_id=o.id and ma.obligation_id=ob.id and m.signed_minor>0;
  if k is null or shipping_amount is null or shipping_amount<0 or shipping_amount>paid or coalesce(length(ev),0) not between 1 and 2000 then raise exception 'shipping amount or evidence invalid';end if;
  select * into shipping_review from loxada_merch.shortfall_shipping_review where id=k;
  if found then
   if (shipping_review.order_id,shipping_review.amount_minor,shipping_review.evidence,shipping_review.recorded_by) is distinct from (o.id,shipping_amount,ev,a.id) then raise exception 'shipping review conflict';end if;
   return k;
  end if;
  select * into previous_shipping_review from loxada_merch.shortfall_shipping_review where order_id=o.id order by revision desc limit 1;
  if found then
   if previous_shipping_review.amount_minor>0 then
    select * into previous_shipping_proposal from loxada_merch.refund_proposal where id=previous_shipping_review.proposal_id;
    if previous_shipping_proposal.id is null or previous_shipping_proposal.state<>'withdrawn' then raise exception 'shipping review already current';end if;
   end if;
   if exists(select 1 from loxada_merch.refund_proposal rp join loxada_merch.refund_operation op on op.proposal_id=rp.id join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where rp.obligation_id=ob.id and op.state='confirmed' and cf.amount_minor=op.amount_minor) then raise exception 'confirmed shipping refund cannot be revised';end if;
   next_revision:=previous_shipping_review.revision+1;
  else
   next_revision:=1;
  end if;
  if exists(select 1 from loxada_merch.refund_proposal rp where rp.obligation_id=ob.id and rp.state<>'withdrawn') then raise exception 'shipping refund already covered';end if;
  if shipping_amount>0 then
   insert into loxada_merch.refund_proposal(id,case_id,order_line_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by) values(k,s.case_id,null,ch,ob.id,shipping_amount,'PHP',ev,encode(sha256(convert_to(jsonb_build_object('case',s.case_id,'line',null,'return',null,'charge',ch,'obligation',ob.id,'amount_minor',shipping_amount,'currency','PHP','evidence',ev)::text,'UTF8')),'hex'),a.id);
  end if;
  insert into loxada_merch.shortfall_shipping_review(id,order_id,amount_minor,proposal_id,evidence,recorded_by,revision,supersedes_id)
  values(k,o.id,shipping_amount,case when shipping_amount>0 then k end,ev,a.id,next_revision,case when next_revision=1 then null else previous_shipping_review.id end);
  return k;
 elsif p_action='complete_permanent_shortfall' then
  if coalesce(length(ev),0) not between 1 and 2000 then raise exception 'final financial and shipping policy reconciliation evidence required';end if;
  if exists(select 1 from loxada_merch.delivery_shortfall_line dl where dl.order_id=o.id and dl.missing_minor>0
   and not exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_operation op on op.proposal_id=sr.proposal_id and op.state='confirmed' join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where sr.shipment_line_id=dl.shipment_line_id and cf.amount_minor=dl.missing_minor)
   and not exists(select 1 from loxada_merch.replacement rp join loxada_merch.replacement_receipt rr on rr.replacement_id=rp.id where rp.shortfall_line_id=dl.shipment_line_id and rp.state='delivered' and rp.quantity=dl.missing_quantity and rr.received_quantity=rp.quantity)) then raise exception 'missing units require confirmed exact refund or delivered replacement';end if;
  if exists(select 1 from loxada_merch.obligation where order_id=o.id and kind='shipping') then
   select * into shipping_review from loxada_merch.shortfall_shipping_review where order_id=o.id order by revision desc limit 1;
   if not found then raise exception 'shipping review or confirmed refund required';
   elsif shipping_review.amount_minor=0 then
    if shipping_review.proposal_id is not null then raise exception 'zero shipping outcome conflicts with refund proposal';end if;
   elsif not exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=shipping_review.proposal_id and op.state='confirmed' and cf.amount_minor=shipping_review.amount_minor) then
    raise exception 'latest shipping refund requires exact confirmation';
   end if;
  end if;
  if exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.customer_case c on c.id=p.case_id where c.order_id=o.id and p.state<>'withdrawn' and not exists(select 1 from loxada_merch.shortfall_refund_proposal sr where sr.proposal_id=p.id) and not exists(select 1 from loxada_merch.shortfall_shipping_review ss where ss.proposal_id=p.id)) then raise exception 'other refund requires reconciliation';end if;
  select sum(received_quantity),sum(missing_quantity) into received_total,missing_total from loxada_merch.delivery_shortfall_line where order_id=o.id;
  if missing_total is null or missing_total<=0 then raise exception 'missing line outcome';end if;
  update loxada_merch.delivery_shortfall set completed_at=stamp,final_evidence=ev where order_id=o.id;
  update loxada_merch.customer_order set state=case when received_total=0 then 'delivery_failed' else 'partially_delivered' end where id=o.id;
  insert into loxada_merch.case_message(id,case_id,actor_id,body) values(gen_random_uuid(),s.case_id,a.id,ev);
  update loxada_merch.customer_case set state=case when exists(select 1 from loxada_merch.replacement rp where rp.case_id=s.case_id and rp.shortfall_line_id is not null and rp.state='delivered') then 'awaiting_customer' else 'resolved' end,updated_at=stamp where id=s.case_id;
  for r in select dl.*,sl.order_line_id,sm.id movement_id,obs.recorded_at observed_at,(select rp.id from loxada_merch.replacement rp where rp.shortfall_line_id=dl.shipment_line_id and rp.state='delivered' order by rp.proposed_at desc limit 1) replacement_id,coalesce((select sum(rp.quantity) from loxada_merch.replacement rp where rp.shortfall_line_id=dl.shipment_line_id and rp.state='delivered'),0) replacement_quantity from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.stock_movement sm on sm.shipment_id=sl.shipment_id and sm.sku_id=l.sku_id join loxada_merch.delivery_observation obs on obs.id=dl.observation_id where dl.order_id=o.id loop
   select op.id into rf from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_operation op on op.proposal_id=sr.proposal_id and op.state='confirmed' where sr.shipment_line_id=r.shipment_line_id;
   insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload,occurred_at) values('shipment.line.shortfall_resolved','shipment_line',r.shipment_line_id,'shortfall:'||r.shipment_line_id,jsonb_build_object('currency','PHP','order_line_id',r.order_line_id::text,'shipment_line_id',r.shipment_line_id::text,'stock_movement_id',r.movement_id::text,'received_quantity',r.received_quantity::text,'missing_quantity',r.missing_quantity::text,'received_minor',r.received_minor::text,'missing_minor',r.missing_minor::text,'received_cost_minor',r.received_cost_minor::text,'missing_cost_minor',r.missing_cost_minor::text,'refund_key',coalesce(rf::text,'none'),'replacement_key',coalesce(r.replacement_id::text,'none'),'replacement_quantity',r.replacement_quantity::text,'unit','each'),r.observed_at);
  end loop;
  return o.id;
 else raise exception 'invalid shortfall action';end if;
end$function$
;
