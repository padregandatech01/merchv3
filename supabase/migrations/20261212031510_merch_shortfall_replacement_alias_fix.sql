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
 select shortfall.case_id into strict ck from loxada_merch.delivery_shortfall_line short_line join loxada_merch.delivery_shortfall shortfall on shortfall.order_id=short_line.order_id where short_line.shipment_line_id=(p_data->>'id')::uuid and shortfall.completed_at is null;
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
  select * into step from loxada_merch.replacement_step where replacement_id=r.id and action='offer';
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
