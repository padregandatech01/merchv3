alter table loxada_merch.replacement alter column return_id drop not null;
alter table loxada_merch.replacement add column shortfall_line_id uuid;
alter table loxada_merch.replacement add constraint replacement_origin_check check((return_id is not null and shortfall_line_id is null) or (return_id is null and shortfall_line_id is not null));
alter table loxada_merch.replacement add constraint replacement_shortfall_line_id_fkey foreign key(shortfall_line_id) references loxada_merch.delivery_shortfall_line(shipment_line_id);
alter table loxada_merch.replacement drop constraint replacement_state_check;
alter table loxada_merch.replacement add constraint replacement_state_check check(state=any(array['requested','offered','accepted','allocated','picked','packed','dispatched','delivered','declined','cancelled']::text[]));
alter table loxada_merch.replacement_step drop constraint replacement_step_action_check;
alter table loxada_merch.replacement_step add constraint replacement_step_action_check check(action=any(array['request','offer','accept','decline','allocate','pick','pack','dispatch','cancel']::text[]));
create index replacement_shortfall_line_state_idx on loxada_merch.replacement(shortfall_line_id,state) where shortfall_line_id is not null;
CREATE OR REPLACE FUNCTION loxada_merch.replacement_command(p_actor uuid, p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;c loxada_merch.customer_case;o loxada_merch.customer_order;l loxada_merch.order_line;rt loxada_merch.customer_return;dl loxada_merch.delivery_shortfall_line;ds loxada_merch.delivery_shortfall;r loxada_merch.replacement;step loxada_merch.replacement_step;obs loxada_merch.replacement_receipt;k uuid;ck uuid;ev text;qty bigint;target text;prior bigint;
begin
 select * into a from loxada_merch.account where id=p_actor and active for update; if a.id is null then raise exception 'not authorized' using errcode='42501';end if;
 if a.role not in('administrator','buyer') or jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>6000 then raise exception 'not authorized or invalid' using errcode='42501';end if;
 ev:=trim(p_data->>'evidence');k:=(p_data->>'key')::uuid;
 if p_action='propose_replacement' then
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select case_id into strict ck from loxada_merch.customer_return where id=(p_data->>'id')::uuid;
 elsif p_action='request_shortfall_replacement' then
 select ds.case_id into strict ck from loxada_merch.delivery_shortfall_line dl join loxada_merch.delivery_shortfall ds on ds.order_id=dl.order_id where dl.shipment_line_id=(p_data->>'id')::uuid and ds.completed_at is null;
 elsif p_action='resolve_replacement_case' then ck:=(p_data->>'id')::uuid;
 else select case_id into strict ck from loxada_merch.replacement where id=(p_data->>'id')::uuid;end if;
 select * into strict c from loxada_merch.customer_case where id=ck and (a.role='administrator' or buyer_id=a.id) for update;
 select * into strict o from loxada_merch.customer_order where id=c.order_id for update;
 if p_action='request_shortfall_replacement' then
  if a.role<>'buyer' then raise exception 'buyer request required' using errcode='42501';end if;
  select * into strict dl from loxada_merch.delivery_shortfall_line where shipment_line_id=(p_data->>'id')::uuid and order_id=o.id for update;
  select * into strict ds from loxada_merch.delivery_shortfall where order_id=o.id and case_id=c.id and completed_at is null for update;
  select * into strict l from loxada_merch.order_line ol join loxada_merch.shipment_line sl on sl.order_line_id=ol.id where sl.id=dl.shipment_line_id and ol.order_id=o.id for update of ol;
  qty:=(p_data->>'quantity')::bigint;
  select * into r from loxada_merch.replacement where id=k;
  if found then
   if (r.return_id,r.shortfall_line_id,r.case_id,r.order_line_id,r.terms_id,r.sku_id,r.quantity,r.policy_evidence,r.proposed_by) is distinct from (null,dl.shipment_line_id,c.id,l.id,o.customer_terms_id,l.sku_id,qty,ev,a.id) then raise exception 'shortfall replacement request replay conflict';end if;
   return k;
  end if;
  if k is null or c.state='resolved' or c.reason<>'missing' or o.state<>'dispatched' or ds.completed_at is not null or o.customer_terms_id is null or not exists(select 1 from loxada_merch.customer_terms t where t.id=o.customer_terms_id and nullif(trim(t.sections->>'replacements'),'') is not null) or qty is null or qty<=0 or qty<>dl.missing_quantity or coalesce(length(ev),0) not between 1 and 500 then raise exception 'exact missing-item replacement request under current customer terms required';end if;
  if loxada_merch.active_replacement_for_line(l.id) or exists(select 1 from loxada_merch.refund_proposal pr where pr.case_id=c.id and pr.order_line_id=l.id and (pr.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=pr.id))) then raise exception 'line already has a refund or replacement remedy';end if;
  insert into loxada_merch.replacement(id,return_id,shortfall_line_id,case_id,order_line_id,terms_id,sku_id,quantity,state,policy_evidence,proposed_by) values(k,null,dl.shipment_line_id,c.id,l.id,o.customer_terms_id,l.sku_id,qty,'requested',ev,a.id);
  insert into loxada_merch.replacement_step(replacement_id,action,actor_id,evidence,quantity) values(k,'request',a.id,ev,qty);
  update loxada_merch.customer_case set state='investigating',updated_at=clock_timestamp() where id=c.id;
  return k;
 elsif p_action='offer_shortfall_replacement' then
  if a.role<>'administrator' then raise exception 'administrator offer required' using errcode='42501';end if;
  select * into strict r from loxada_merch.replacement where id=(p_data->>'id')::uuid and case_id=c.id for update;
  if r.return_id is not null or r.shortfall_line_id is null then raise exception 'not a missing-delivery replacement';end if;
  select * into strict step from loxada_merch.replacement_step where replacement_id=r.id and action='offer';
  if found then
   if (step.actor_id,step.evidence,step.quantity) is distinct from (a.id,ev,r.quantity) then raise exception 'replacement offer replay conflict';end if;
   return r.id;
  end if;
  select * into strict dl from loxada_merch.delivery_shortfall_line where shipment_line_id=r.shortfall_line_id and order_id=o.id for update;
  select * into strict ds from loxada_merch.delivery_shortfall where order_id=o.id and case_id=c.id and completed_at is null for update;
  select * into strict l from loxada_merch.order_line where id=r.order_line_id and order_id=o.id for update;
  qty:=coalesce((p_data->>'quantity')::bigint,r.quantity);
  if r.state<>'requested' or c.state='resolved' or ds.completed_at is not null or qty is distinct from r.quantity or qty is distinct from dl.missing_quantity or o.customer_terms_id is null or not exists(select 1 from loxada_merch.customer_terms t where t.id=o.customer_terms_id and nullif(trim(t.sections->>'replacements'),'') is not null) or coalesce(length(ev),0) not between 1 and 500 then raise exception 'exact requested replacement and current policy evidence required';end if;
  if exists(select 1 from loxada_merch.refund_proposal pr where pr.case_id=c.id and pr.order_line_id=l.id and (pr.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=pr.id))) or exists(select 1 from loxada_merch.replacement other where other.order_line_id=l.id and other.id<>r.id and other.state not in('declined','cancelled')) then raise exception 'line already has a financial or replacement remedy';end if;
  if loxada_merch.stock_count_hold(r.sku_id) or not exists(select 1 from loxada_merch.stock st where st.sku_id=r.sku_id and st.on_hand-st.reserved-st.allocated>=r.quantity) then raise exception 'replacement stock unavailable';end if;
  insert into loxada_merch.replacement_step(replacement_id,action,actor_id,evidence,quantity) values(r.id,'offer',a.id,ev,r.quantity);
  update loxada_merch.replacement set state='offered' where id=r.id;
  update loxada_merch.customer_case set state='awaiting_customer',updated_at=clock_timestamp() where id=c.id;
  return r.id;
 elsif p_action='resolve_replacement_case' then
 if a.role<>'buyer' then raise exception 'buyer acknowledgement required' using errcode='42501';end if;
 if exists(select 1 from loxada_merch.replacement_case_resolution where case_id=c.id and buyer_id=a.id) then return c.id;end if;
 if c.state='resolved' or not loxada_merch.replacement_case_ready(c.id) then raise exception 'replacement obligations remain';end if;
 insert into loxada_merch.replacement_case_resolution(case_id,buyer_id) values(c.id,a.id);
 update loxada_merch.customer_case set state='resolved',updated_at=clock_timestamp() where id=c.id;return c.id;
 elsif p_action='propose_replacement' then
 select * into strict rt from loxada_merch.customer_return where id=(p_data->>'id')::uuid and case_id=c.id for update;
 select * into strict l from loxada_merch.order_line where id=rt.order_line_id and order_id=o.id for update;
 qty:=(p_data->>'quantity')::bigint;
 select * into r from loxada_merch.replacement where id=k;
 if found then if (r.return_id,r.quantity,r.policy_evidence,r.proposed_by) is distinct from (rt.id,qty,ev,a.id) then raise exception 'replacement replay conflict';end if;return k;end if;
 if k is null or c.state='resolved' or c.reason not in('damaged','wrong_item') or o.state not in('delivered','partially_delivered') or o.customer_terms_id is null or rt.state<>'inspected' or qty is null or qty<=0 or qty<>rt.eligible_quantity or coalesce(length(ev),0) not between 1 and 500 or not exists(select 1 from loxada_merch.return_disposition where return_id=rt.id) then raise exception 'review actual accepted terms and inspected return scope';end if;
 if loxada_merch.active_replacement_for_line(l.id) or exists(select 1 from loxada_merch.refund_proposal pr where pr.order_line_id=l.id and (pr.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=pr.id))) then raise exception 'line already has financial or replacement remedy';end if;
 insert into loxada_merch.replacement(id,return_id,case_id,order_line_id,terms_id,sku_id,quantity,state,policy_evidence,proposed_by) values(k,rt.id,c.id,l.id,o.customer_terms_id,l.sku_id,qty,'offered',ev,a.id);
 update loxada_merch.customer_case set state='awaiting_customer',updated_at=clock_timestamp() where id=c.id;return k;
 end if;
 select * into strict r from loxada_merch.replacement where id=(p_data->>'id')::uuid and case_id=c.id for update;
 if p_action='record_replacement_receipt' then
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 qty:=(p_data->>'quantity')::bigint;
 select * into obs from loxada_merch.replacement_receipt where id=k;
 if found then if (obs.replacement_id,obs.received_quantity,obs.evidence,obs.recorded_by) is distinct from (r.id,qty,ev,a.id) then raise exception 'receipt replay conflict';end if;return r.id;end if;
 select coalesce(max(received_quantity),0) into prior from loxada_merch.replacement_receipt where replacement_id=r.id;
 if c.state='resolved' or r.state<>'dispatched' or k is null or qty is null or qty<prior or qty>r.quantity or coalesce(length(ev),0) not between 1 and 500 then raise exception 'actual cumulative replacement receipt required';end if;
 insert into loxada_merch.replacement_receipt(id,replacement_id,received_quantity,evidence,recorded_by) values(k,r.id,qty,ev,a.id);
 if qty=r.quantity then update loxada_merch.replacement set state='delivered' where id=r.id;end if;
 update loxada_merch.customer_case set state=case when qty=r.quantity then 'awaiting_customer' else 'investigating' end,updated_at=clock_timestamp() where id=c.id;return r.id;
 end if;
 if p_action in('accept','decline') then if a.role<>'buyer' then raise exception 'buyer decision required' using errcode='42501';end if;
 else if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;end if;
 qty:=case when p_action in('pick','pack') then (p_data->>'quantity')::bigint else r.quantity end;
 if qty is distinct from r.quantity or coalesce(length(ev),0) not between 1 and 500 then raise exception 'exact replacement quantity and evidence required';end if;
 select * into step from loxada_merch.replacement_step where replacement_id=r.id and action=p_action;
 if found then if (step.actor_id,step.evidence,step.quantity) is distinct from (a.id,ev,qty) then raise exception 'replacement step replay conflict';end if;return r.id;end if;
 if c.state='resolved' then raise exception 'case closed';end if;
 if p_action='accept' and r.state='offered' then target:='accepted';
 elsif p_action='decline' and r.state='offered' then target:='declined';
 elsif p_action='allocate' and r.state='accepted' then
 perform loxada_merch.require_distribution(r.sku_id);
 if loxada_merch.stock_count_hold(r.sku_id) then raise exception 'stock discrepancy';end if;
 update loxada_merch.stock set allocated=allocated+r.quantity where sku_id=r.sku_id and on_hand-reserved-allocated>=r.quantity;
 if not found then raise exception 'replacement stock unavailable';end if;target:='allocated';
 elsif p_action='pick' and r.state='allocated' then
 perform 1 from loxada_merch.sku where id=r.sku_id for update;
 if loxada_merch.stock_count_hold(r.sku_id) then raise exception 'stock discrepancy';end if;target:='picked';
 elsif p_action='pack' and r.state='picked' then
 perform 1 from loxada_merch.sku where id=r.sku_id for update;
 if loxada_merch.stock_count_hold(r.sku_id) then raise exception 'stock discrepancy';end if;target:='packed';
 elsif p_action='dispatch' and r.state='packed' then
 perform loxada_merch.require_distribution(r.sku_id);
 if loxada_merch.stock_count_hold(r.sku_id) then raise exception 'stock discrepancy';end if;
 update loxada_merch.stock set allocated=allocated-r.quantity,on_hand=on_hand-r.quantity where sku_id=r.sku_id and allocated>=r.quantity;
 if not found then raise exception 'replacement allocation missing';end if;
 insert into loxada_merch.stock_movement(sku_id,replacement_id,delta) values(r.sku_id,r.id,-r.quantity);target:='dispatched';
 elsif p_action='cancel' and r.state in('requested','offered','accepted','allocated','picked','packed') then
 if r.state in('allocated','picked','packed') then
 perform 1 from loxada_merch.sku where id=r.sku_id for update;
 update loxada_merch.stock set allocated=allocated-r.quantity where sku_id=r.sku_id and allocated>=r.quantity;if not found then raise exception 'replacement allocation missing';end if;end if;
 target:='cancelled';
 else raise exception 'replacement step not eligible';end if;
 insert into loxada_merch.replacement_step(replacement_id,action,actor_id,evidence,quantity) values(r.id,p_action,a.id,ev,qty);
 update loxada_merch.replacement set state=target where id=r.id;
 update loxada_merch.customer_case set state='investigating',updated_at=clock_timestamp() where id=c.id;return r.id;
end$function$
;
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
  if line.missing_minor<=0 or line.missing_minor>paid or k is null or coalesce(length(ev),0) not between 1 and 2000 or exists(select 1 from loxada_merch.refund_proposal p where p.obligation_id=ob.id and p.state<>'withdrawn') then raise exception 'missing component already covered or invalid';end if;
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
 select c.id,c.order_id,c.reason,c.description,c.state,c.created_at,c.updated_at,(select jsonb_build_object('id',r.id,'decision',r.decision,'explanation',r.explanation,'acknowledged_at',r.acknowledged_at) from loxada_merch.case_nonfinancial_resolution r where r.case_id=c.id and r.superseded_at is null) nonfinancial_resolution,case when a.role='administrator' then loxada_merch.nonfinancial_resolution_eligible(c.id) else false end nonfinancial_eligible,case when a.role='administrator' then loxada_merch.refund_case_complete(c.id) else false end can_resolve_refund,case when a.role='administrator' then loxada_merch.direct_case_resolution_eligible(c.id) else false end can_resolve_direct,(select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=c.order_id) name,
 case when a.role='administrator' then ac.display_name end buyer,
 (select coalesce(jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name),'[]') from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=c.order_id) lines,
 (select o.state from loxada_merch.customer_order o where o.id=c.order_id) order_state,(select loxada_merch.customer_terms_view(o.customer_terms_id) from loxada_merch.customer_order o where o.id=c.order_id) customer_terms,
 loxada_merch.replacement_case_ready(c.id) replacement_case_ready,coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'return_id',r.return_id,'shortfall_line_id',r.shortfall_line_id,'origin',case when r.shortfall_line_id is null then 'return' else 'delivery_shortfall' end,'quantity',r.quantity,'state',r.state,'name',s.name,'policy_evidence',case when a.role='administrator' then r.policy_evidence end,'offer_evidence',(select st.evidence from loxada_merch.replacement_step st where st.replacement_id=r.id and st.action='offer'),'received_quantity',coalesce((select max(received_quantity) from loxada_merch.replacement_receipt ro where ro.replacement_id=r.id),0)) order by r.proposed_at) from loxada_merch.replacement r join loxada_merch.sku s on s.id=r.sku_id where r.case_id=c.id),'[]') replacements,
 coalesce((select jsonb_agg((to_jsonb(rt)-'buyer_id'-'decision_by'-'received_by'-'inspected_by')||jsonb_build_object('replacement_eligible',a.role='administrator' and c.reason in('damaged','wrong_item') and c.state<>'resolved' and rt.state='inspected' and rt.eligible_quantity>0 and exists(select 1 from loxada_merch.return_disposition rd where rd.return_id=rt.id) and exists(select 1 from loxada_merch.customer_order o where o.id=c.order_id and o.customer_terms_id is not null and o.state in('delivered','partially_delivered')) and not loxada_merch.active_replacement_for_line(rt.order_line_id) and not exists(select 1 from loxada_merch.refund_proposal pr where pr.order_line_id=rt.order_line_id and (pr.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=pr.id))),'disposition',(select to_jsonb(rd)-'recorded_by' from loxada_merch.return_disposition rd where rd.return_id=rt.id)) order by rt.requested_at) from loxada_merch.customer_return rt where rt.case_id=c.id),'[]') returns,
 coalesce((select jsonb_agg(jsonb_build_object('id',pr.id,'order_line_id',pr.order_line_id,'return_id',pr.return_id,'amount_minor',pr.amount_minor,'state',case when exists(select 1 from loxada_merch.refund_confirmation c where c.operation_id=(select id from loxada_merch.refund_operation where proposal_id=pr.id)) then 'classroom_refund_confirmed' when exists(select 1 from loxada_merch.refund_operation where proposal_id=pr.id) then 'refund_requested' when exists(select 1 from loxada_merch.refund_authority where proposal_id=pr.id and terminal is null) then 'authority_received' when exists(select 1 from loxada_merch.refund_assessment where proposal_id=pr.id and decision='recommend') and pr.state<>'withdrawn' then 'awaiting_hq' else pr.state end,'evidence',case when a.role='administrator' then pr.evidence end) order by pr.proposed_at) from loxada_merch.refund_proposal pr where pr.case_id=c.id),'[]') refund_proposals,
 coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'body',m.body,'sender',ma.role,'created_at',m.created_at) order by m.created_at) from loxada_merch.case_message m join loxada_merch.account ma on ma.id=m.actor_id where m.case_id=c.id),'[]') messages
 from loxada_merch.customer_case c join loxada_merch.account ac on ac.id=c.buyer_id

 where a.role='administrator' or c.buyer_id=a.id order by c.updated_at desc limit 100) x;
 return j;
end $function$
;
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
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,loxada_merch.delivery_attempt_view(o.id,a.role='administrator') delivery_attempt,loxada_merch.delivery_receipts_complete(o.id) receipt_lines_complete,case when a.role='administrator' then loxada_merch.preparation_complete(o.id) else false end preparation_complete,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'shipping_minor',o.shipping_minor,'replacement_available',exists(select 1 from loxada_merch.customer_terms t where t.id=o.customer_terms_id and nullif(trim(t.sections->>'replacements'),'') is not null),'shipping_review',(select jsonb_build_object('amount_minor',ss.amount_minor,'evidence',ss.evidence,'revision',ss.revision,'proposal_id',ss.proposal_id,'proposal_state',pr.state,'confirmed',ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor),'can_revise',not exists(select 1 from loxada_merch.refund_proposal rp join loxada_merch.refund_operation op on op.proposal_id=rp.id join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where rp.obligation_id=(select id from loxada_merch.obligation where order_id=o.id and kind='shipping') and op.state='confirmed') and (ss.amount_minor=0 or pr.state='withdrawn')) from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal pr on pr.id=ss.proposal_id where ss.order_id=o.id order by ss.revision desc limit 1),'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'recovered_quantity',coalesce((select sum(received_quantity) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),0),'recovery_records',coalesce((select jsonb_agg(jsonb_build_object('received_quantity',rs.received_quantity,'sellable_quantity',rs.sellable_quantity,'quarantined_quantity',rs.quarantined_quantity,'disposed_quantity',rs.disposed_quantity,'recorded_at',rs.recorded_at) order by rs.recorded_at) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),'[]'),'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id),'replacement_pending',exists(select 1 from loxada_merch.replacement rp where rp.shortfall_line_id=dl.shipment_line_id and rp.state not in('declined','cancelled')),'replacement_delivered',exists(select 1 from loxada_merch.replacement rp join loxada_merch.replacement_receipt rr on rr.replacement_id=rp.id where rp.shortfall_line_id=dl.shipment_line_id and rp.state='delivered' and rr.received_quantity=rp.quantity)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,case when a.role='administrator' then loxada_merch.routine_cancel_eligible(o.id) else false end routine_cancel_eligible,loxada_merch.customer_terms_view(o.customer_terms_id) customer_terms,case when a.role='administrator' then loxada_merch.contractual_cancel_due(o.id) else false end contractual_cancel_due,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'preparation',case when a.role='administrator' then (select jsonb_build_object('picked_at',f.picked_at,'packed_at',f.packed_at) from loxada_merch.fulfillment_preparation f where f.order_line_id=l.id) end,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$
;
