-- FR-22/FR-PH05: do not allow case labels to bypass remedy/obligation checks.
create function loxada_merch.direct_case_resolution_eligible(p_case uuid) returns boolean language sql stable set search_path=pg_catalog as $$
select exists(select 1 from loxada_merch.customer_case c where c.id=p_case and c.state<>'resolved'
 and (loxada_merch.refund_case_complete(c.id) or (c.reason='other' and c.state<>'escalated'
 and not exists(select 1 from loxada_merch.customer_return r where r.case_id=c.id)
 and not exists(select 1 from loxada_merch.replacement r where r.case_id=c.id)
 and not exists(select 1 from loxada_merch.refund_proposal p where p.case_id=c.id)
 and not exists(select 1 from loxada_merch.paid_cancellation p where p.case_id=c.id)
 and not exists(select 1 from loxada_merch.delivery_shortfall s where s.case_id=c.id)
 and not exists(select 1 from loxada_merch.case_nonfinancial_resolution r where r.case_id=c.id and r.superseded_at is null and r.acknowledged_at is null))))
$$;
revoke all on function loxada_merch.direct_case_resolution_eligible(uuid) from public,anon,authenticated,service_role;
CREATE FUNCTION loxada_merch.case_command(p_actor uuid, p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;c loxada_merch.customer_case;k uuid;result uuid;target text;msg text;
begin
 select * into a from loxada_merch.account where id=p_actor and active for update; if a.id is null then raise exception 'not authorized' using errcode='42501';end if;
 if a.role not in ('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 k:=(p_data->>'key')::uuid;
 if p_action='open_case' then
  if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
  perform 1 from loxada_merch.customer_order where id=(p_data->>'id')::uuid and buyer_id=a.id;
  if not found then raise exception 'not authorized' using errcode='42501';end if;
  insert into loxada_merch.customer_case(id,order_id,buyer_id,reason,description) values(k,(p_data->>'id')::uuid,a.id,p_data->>'reason',trim(p_data->>'description')) on conflict(id) do nothing returning id into result;
  if result is null then select id into result from loxada_merch.customer_case where id=k and buyer_id=a.id and order_id=(p_data->>'id')::uuid and reason=p_data->>'reason' and description=trim(p_data->>'description');end if;
  if result is null then raise exception 'case key conflict';end if;return result;
 end if;
 select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and (a.role='administrator' or buyer_id=a.id) for update;
 if p_action='reply_case' then
  if c.state='resolved' then raise exception 'case resolved';end if;
  msg:=trim(p_data->>'message');
  insert into loxada_merch.case_message(id,case_id,actor_id,body) values(k,c.id,a.id,msg) on conflict(id) do nothing returning id into result;
  if result is null then select id into result from loxada_merch.case_message where id=k and case_id=c.id and actor_id=a.id and body=msg;end if;
  if result is null then raise exception 'message key conflict';end if;
  if a.role='buyer' then update loxada_merch.case_nonfinancial_resolution set superseded_at=clock_timestamp(),superseded_by=a.id where case_id=c.id and superseded_at is null and acknowledged_at is null;end if;
  update loxada_merch.customer_case set updated_at=clock_timestamp(),state=case when state='awaiting_customer' and a.role='buyer' then 'investigating' else state end where id=c.id;
  return result;
 elsif p_action='update_case' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  target:=p_data->>'state';msg:=trim(p_data->>'message');
  if c.state='resolved' then raise exception 'case resolved';end if;
  if target not in ('investigating','awaiting_customer','escalated','resolved') then raise exception 'invalid state';end if;
  if target='resolved' and not loxada_merch.direct_case_resolution_eligible(c.id) then raise exception 'verified remedy or buyer acknowledgement required';end if;
  if target='resolved' and exists(select 1 from loxada_merch.case_nonfinancial_resolution where case_id=c.id and superseded_at is null and acknowledged_at is null) and not loxada_merch.refund_case_complete(c.id) then raise exception 'buyer acknowledgement of resolution required';end if;
  if target='resolved' and exists(select 1 from loxada_merch.replacement r where r.case_id=c.id and r.state not in('declined','cancelled')) then raise exception 'verify replacement delivery and buyer resolution';end if;
  -- Financial and physical remedy execution is deliberately not represented by a status change.
  if target='resolved' and (c.reason in ('payment','missing','damaged','wrong_item') or c.state='escalated') and not loxada_merch.refund_case_complete(c.id) then raise exception 'independent remedy review required';end if;
  insert into loxada_merch.case_message(id,case_id,actor_id,body) values(k,c.id,a.id,msg);
  update loxada_merch.customer_case set state=target,updated_at=clock_timestamp() where id=c.id;return c.id;
 else raise exception 'invalid action';end if;
end $function$;
revoke all on function loxada_merch.case_command(uuid,text,jsonb) from public,anon,authenticated,service_role;
create or replace function public.merch_case_command(p_action text, p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$ declare a loxada_merch.account;begin a:=loxada_merch.workspace_actor();return loxada_merch.case_command(a.id,p_action,p_data);end $$;
CREATE FUNCTION loxada_merch.remedy_command(p_actor uuid, p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;c loxada_merch.customer_case;l loxada_merch.order_line;o loxada_merch.customer_order;rt loxada_merch.customer_return;pr loxada_merch.refund_proposal;k uuid;qty bigint;msg text;amount_value bigint;ob uuid;charge uuid;paid bigint;cap bigint;
begin
 select * into a from loxada_merch.account where id=p_actor and active for update; if a.id is null then raise exception 'not authorized' using errcode='42501';end if;
 if a.role not in ('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid remedy input';end if;
 msg:=trim(p_data->>'evidence');k:=(p_data->>'key')::uuid;
 if p_action='request_return' then
  if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
  select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and buyer_id=a.id and state<>'resolved' for update;
  select * into strict l from loxada_merch.order_line where id=(p_data->>'line')::uuid and order_id=c.order_id for update;
  select * into strict o from loxada_merch.customer_order where id=l.order_id and buyer_id=a.id and state in ('delivered','partially_delivered');
  qty:=(p_data->>'quantity')::bigint;
  select * into rt from loxada_merch.customer_return where id=k;
  if found then if (rt.case_id,rt.order_line_id,rt.buyer_id,rt.requested_quantity,rt.request_reason) is distinct from (c.id,l.id,a.id,qty,msg) then raise exception 'return replay conflict';end if;return k;end if;
  if qty is null or qty<=0 or qty+coalesce((select sum(case when state in('received','inspected') then received_quantity else requested_quantity end) from loxada_merch.customer_return where order_line_id=l.id and state<>'declined'),0) >coalesce(loxada_merch.recognized_quantity(l.id),0) then raise exception 'return exceeds delivered line';end if;
  insert into loxada_merch.customer_return(id,case_id,order_line_id,buyer_id,requested_quantity,request_reason) values(k,c.id,l.id,a.id,qty,msg);return k;
 end if;
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if p_action='propose_refund' then
  select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and state<>'resolved' for update;
  select * into strict o from loxada_merch.customer_order where id=c.order_id for update;
  select * into strict l from loxada_merch.order_line where id=(p_data->>'line')::uuid and order_id=c.order_id for update;
  select m.id,obligation.id,ma.amount_minor into strict charge,ob,paid from loxada_merch.money_event m join loxada_merch.money_allocation ma on ma.event_id=m.id join loxada_merch.obligation obligation on obligation.id=ma.obligation_id where m.order_id=c.order_id and m.signed_minor>0 and obligation.order_line_id=l.id;
  if exists(select 1 from loxada_merch.delivery_shortfall ds where ds.order_id=o.id and ds.completed_at is null) then raise exception 'use the scoped shortfall refund workflow';end if;
  if loxada_merch.active_replacement_for_line(l.id) then raise exception 'replacement remedy requires reconciliation before refund';end if;
  amount_value:=(p_data->>'cost')::bigint;
  if nullif(p_data->>'return_id','') is not null then
   select * into strict rt from loxada_merch.customer_return where id=(p_data->>'return_id')::uuid and case_id=c.id and order_line_id=l.id and state='inspected';
   cap:=least(paid,rt.eligible_quantity*l.unit_minor);
  else cap:=paid;end if;
  select * into pr from loxada_merch.refund_proposal where id=k;
  if found then if (pr.case_id,pr.order_line_id,pr.return_id,pr.amount_minor,pr.evidence,pr.proposed_by) is distinct from (c.id,l.id,rt.id,amount_value,msg,a.id) then raise exception 'refund proposal replay conflict';end if;return k;end if;
  if amount_value is null or amount_value<=0 or amount_value>cap or amount_value+coalesce((select sum(amount_minor) from loxada_merch.refund_proposal where obligation_id=ob and state<>'withdrawn'),0)>paid then raise exception 'refund exceeds original allocation';end if;
  if rt.id is not null and amount_value+coalesce((select sum(amount_minor) from loxada_merch.refund_proposal where return_id=rt.id and state<>'withdrawn'),0)>cap then raise exception 'refund exceeds inspected quantity';end if;
  insert into loxada_merch.refund_proposal(id,case_id,order_line_id,return_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by)
  values(k,c.id,l.id,rt.id,charge,ob,amount_value,'PHP',msg,encode(sha256(convert_to(jsonb_build_object('case',c.id,'line',l.id,'return',rt.id,'charge',charge,'obligation',ob,'amount_minor',amount_value,'currency','PHP','evidence',msg)::text,'UTF8')),'hex'),a.id);
  update loxada_merch.customer_case set state='escalated',updated_at=clock_timestamp() where id=c.id;return k;
 end if;
 select * into strict rt from loxada_merch.customer_return where id=(p_data->>'id')::uuid for update;
 if coalesce(length(msg),0) not between 1 and 2000 then raise exception 'evidence required';end if;
 if p_action in ('authorize_return','decline_return') then
  if rt.state<>'requested' then raise exception 'return already decided';end if;
  update loxada_merch.customer_return set state=case when p_action='authorize_return' then 'authorized' else 'declined' end,decision_by=a.id,decision_at=clock_timestamp(),policy_evidence=msg where id=rt.id;
 elsif p_action='receive_return' then
  qty:=(p_data->>'quantity')::bigint;
  if rt.state<>'authorized' or qty is null or qty<0 or qty>rt.requested_quantity then raise exception 'invalid physical receipt';end if;
  update loxada_merch.customer_return set state='received',received_quantity=qty,received_by=a.id,received_at=clock_timestamp(),receipt_evidence=msg where id=rt.id;
 elsif p_action='inspect_return' then
  qty:=(p_data->>'quantity')::bigint;
  if rt.state<>'received' or qty is null or qty<0 or qty>rt.received_quantity then raise exception 'invalid inspection';end if;
  -- Physical goods remain segregated pending disposition. No automatic restock or cash.
  update loxada_merch.customer_return set state='inspected',eligible_quantity=qty,inspected_by=a.id,inspected_at=clock_timestamp(),inspection_evidence=msg where id=rt.id;
 else raise exception 'invalid action';end if;
 return rt.id;
end$function$;
revoke all on function loxada_merch.remedy_command(uuid,text,jsonb) from public,anon,authenticated,service_role;
create or replace function public.merch_remedy_command(p_action text, p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$ declare a loxada_merch.account;begin a:=loxada_merch.workspace_actor();return loxada_merch.remedy_command(a.id,p_action,p_data);end $$;
CREATE FUNCTION loxada_merch.replacement_command(p_actor uuid, p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;c loxada_merch.customer_case;o loxada_merch.customer_order;l loxada_merch.order_line;rt loxada_merch.customer_return;r loxada_merch.replacement;step loxada_merch.replacement_step;obs loxada_merch.replacement_receipt;k uuid;ck uuid;ev text;qty bigint;target text;prior bigint;
begin
 select * into a from loxada_merch.account where id=p_actor and active for update; if a.id is null then raise exception 'not authorized' using errcode='42501';end if;
 if a.role not in('administrator','buyer') or jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>6000 then raise exception 'not authorized or invalid' using errcode='42501';end if;
 ev:=trim(p_data->>'evidence');k:=(p_data->>'key')::uuid;
 if p_action='propose_replacement' then
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select case_id into strict ck from loxada_merch.customer_return where id=(p_data->>'id')::uuid;
 elsif p_action='resolve_replacement_case' then ck:=(p_data->>'id')::uuid;
 else select case_id into strict ck from loxada_merch.replacement where id=(p_data->>'id')::uuid;end if;
 select * into strict c from loxada_merch.customer_case where id=ck and (a.role='administrator' or buyer_id=a.id) for update;
 select * into strict o from loxada_merch.customer_order where id=c.order_id for update;
 if p_action='resolve_replacement_case' then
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
 elsif p_action='cancel' and r.state in('offered','accepted','allocated','picked','packed') then
 if r.state in('allocated','picked','packed') then
 perform 1 from loxada_merch.sku where id=r.sku_id for update;
 update loxada_merch.stock set allocated=allocated-r.quantity where sku_id=r.sku_id and allocated>=r.quantity;if not found then raise exception 'replacement allocation missing';end if;end if;
 target:='cancelled';
 else raise exception 'replacement step not eligible';end if;
 insert into loxada_merch.replacement_step(replacement_id,action,actor_id,evidence,quantity) values(r.id,p_action,a.id,ev,qty);
 update loxada_merch.replacement set state=target where id=r.id;
 update loxada_merch.customer_case set state='investigating',updated_at=clock_timestamp() where id=c.id;return r.id;
end$function$;
revoke all on function loxada_merch.replacement_command(uuid,text,jsonb) from public,anon,authenticated,service_role;
create or replace function public.merch_replacement_command(p_action text, p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$ declare a loxada_merch.account;begin a:=loxada_merch.workspace_actor();return loxada_merch.replacement_command(a.id,p_action,p_data);end $$;
CREATE FUNCTION loxada_merch.dispose_return(p_actor uuid, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;r loxada_merch.customer_return;l loxada_merch.order_line;d loxada_merch.return_disposition;sell bigint;quarantine bigint;disposed bigint;ev text;
begin
 select * into a from loxada_merch.account where id=p_actor and active for update; if a.id is null then raise exception 'not authorized' using errcode='42501';end if;if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select * into strict r from loxada_merch.customer_return where id=(p_data->>'id')::uuid and state='inspected' for update;
 select * into strict l from loxada_merch.order_line where id=r.order_line_id for update;
 sell:=(p_data->>'sellable')::bigint;quarantine:=(p_data->>'quarantined')::bigint;disposed:=(p_data->>'disposed')::bigint;ev:=trim(p_data->>'evidence');
 if sell is null or quarantine is null or disposed is null or sell<0 or quarantine<0 or disposed<0 or sell>r.eligible_quantity or sell+quarantine+disposed<>r.received_quantity or coalesce(length(ev),0) not between 1 and 2000 then raise exception 'invalid disposition';end if;
 select * into d from loxada_merch.return_disposition where return_id=r.id;
 if found then if (d.sellable_quantity,d.quarantined_quantity,d.disposed_quantity,d.evidence) is distinct from (sell,quarantine,disposed,ev) then raise exception 'disposition conflict';end if;return r.id;end if;
 insert into loxada_merch.return_disposition(return_id,sellable_quantity,quarantined_quantity,disposed_quantity,evidence,recorded_by) values(r.id,sell,quarantine,disposed,ev,a.id);
 if sell>0 then
 update loxada_merch.stock set on_hand=on_hand+sell where sku_id=l.sku_id;
 if not found then raise exception 'stock missing';end if;
 insert into loxada_merch.stock_movement(sku_id,return_id,delta) values(l.sku_id,r.id,sell);
 end if;
 return r.id;
end$function$;
revoke all on function loxada_merch.dispose_return(uuid,jsonb) from public,anon,authenticated,service_role;
create or replace function public.merch_dispose_return(p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$ declare a loxada_merch.account;begin a:=loxada_merch.workspace_actor();return loxada_merch.dispose_return(a.id,p_data);end $$;
CREATE FUNCTION loxada_merch.nonfinancial_resolution(p_actor uuid, p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;c loxada_merch.customer_case;r loxada_merch.case_nonfinancial_resolution;o uuid;v text;ev text;msg text;k uuid;
begin
 select * into a from loxada_merch.account where id=p_actor and active for update; if a.id is null then raise exception 'not authorized' using errcode='42501';end if;
 if p_action not in('propose_nonfinancial_resolution','acknowledge_nonfinancial_resolution') or jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>6000 then raise exception 'invalid resolution';end if;
 select order_id into strict o from loxada_merch.customer_case where id=(p_data->>'id')::uuid and (a.role='administrator' or (a.role='buyer' and buyer_id=a.id));
 -- Same case-first order as refund proposal. Other order workflows need synchronized concurrency testing.
 select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and order_id=o for update;
 perform 1 from loxada_merch.customer_order where id=o for update;
 if p_action='propose_nonfinancial_resolution' then
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 k:=(p_data->>'key')::uuid;v:=p_data->>'decision';ev:=trim(p_data->>'evidence');msg:=trim(p_data->>'message');
 if k is null or v not in('corrected','no_refund_owed') or coalesce(length(ev),0) not between 1 and 2000 or coalesce(length(msg),0) not between 1 and 1000 then raise exception 'specific verified outcome and explanation required';end if;
 select * into r from loxada_merch.case_nonfinancial_resolution where id=k;
 if found then if (r.case_id,r.decision,r.evidence,r.explanation,r.proposed_by) is distinct from (c.id,v,ev,msg,a.id) then raise exception 'resolution replay conflict';end if;return k;end if;
 if c.state='resolved' or not loxada_merch.nonfinancial_resolution_eligible(c.id) then raise exception 'outstanding obligations or unverified order';end if;
 update loxada_merch.case_nonfinancial_resolution set superseded_at=clock_timestamp(),superseded_by=a.id where case_id=c.id and superseded_at is null and acknowledged_at is null;
 insert into loxada_merch.case_nonfinancial_resolution(id,case_id,decision,explanation,evidence,proposed_by) values(k,c.id,v,msg,ev,a.id);
 update loxada_merch.customer_case set state='awaiting_customer',updated_at=clock_timestamp() where id=c.id;
 else
 if a.role<>'buyer' or a.id<>c.buyer_id then raise exception 'buyer acknowledgement required' using errcode='42501';end if;
 k:=(p_data->>'line')::uuid;
 select * into strict r from loxada_merch.case_nonfinancial_resolution where id=k and case_id=c.id for update;
 if r.acknowledged_by=a.id and c.state='resolved' then return k;end if;
 if r.superseded_at is not null or c.state='resolved' or c.state<>'awaiting_customer' or not loxada_merch.nonfinancial_resolution_eligible(c.id) then raise exception 'resolution no longer current';end if;
 update loxada_merch.case_nonfinancial_resolution set acknowledged_by=a.id,acknowledged_at=clock_timestamp() where id=k;
 update loxada_merch.customer_case set state='resolved',updated_at=clock_timestamp() where id=c.id;
 end if;
 return k;
end$function$;
revoke all on function loxada_merch.nonfinancial_resolution(uuid,text,jsonb) from public,anon,authenticated,service_role;
create or replace function public.merch_nonfinancial_resolution(p_action text, p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$ declare a loxada_merch.account;begin a:=loxada_merch.workspace_actor();return loxada_merch.nonfinancial_resolution(a.id,p_action,p_data);end $$;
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
 loxada_merch.replacement_case_ready(c.id) replacement_case_ready,coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'return_id',r.return_id,'quantity',r.quantity,'state',r.state,'name',s.name,'policy_evidence',case when a.role='administrator' then r.policy_evidence end,'received_quantity',coalesce((select max(received_quantity) from loxada_merch.replacement_receipt ro where ro.replacement_id=r.id),0)) order by r.proposed_at) from loxada_merch.replacement r join loxada_merch.sku s on s.id=r.sku_id where r.case_id=c.id),'[]') replacements,
 coalesce((select jsonb_agg((to_jsonb(rt)-'buyer_id'-'decision_by'-'received_by'-'inspected_by')||jsonb_build_object('replacement_eligible',a.role='administrator' and c.reason in('damaged','wrong_item') and c.state<>'resolved' and rt.state='inspected' and rt.eligible_quantity>0 and exists(select 1 from loxada_merch.return_disposition rd where rd.return_id=rt.id) and exists(select 1 from loxada_merch.customer_order o where o.id=c.order_id and o.customer_terms_id is not null and o.state in('delivered','partially_delivered')) and not loxada_merch.active_replacement_for_line(rt.order_line_id) and not exists(select 1 from loxada_merch.refund_proposal pr where pr.order_line_id=rt.order_line_id and (pr.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=pr.id))),'disposition',(select to_jsonb(rd)-'recorded_by' from loxada_merch.return_disposition rd where rd.return_id=rt.id)) order by rt.requested_at) from loxada_merch.customer_return rt where rt.case_id=c.id),'[]') returns,
 coalesce((select jsonb_agg(jsonb_build_object('id',pr.id,'order_line_id',pr.order_line_id,'return_id',pr.return_id,'amount_minor',pr.amount_minor,'state',case when exists(select 1 from loxada_merch.refund_confirmation c where c.operation_id=(select id from loxada_merch.refund_operation where proposal_id=pr.id)) then 'classroom_refund_confirmed' when exists(select 1 from loxada_merch.refund_operation where proposal_id=pr.id) then 'refund_requested' when exists(select 1 from loxada_merch.refund_authority where proposal_id=pr.id and terminal is null) then 'authority_received' when exists(select 1 from loxada_merch.refund_assessment where proposal_id=pr.id and decision='recommend') and pr.state<>'withdrawn' then 'awaiting_hq' else pr.state end,'evidence',case when a.role='administrator' then pr.evidence end) order by pr.proposed_at) from loxada_merch.refund_proposal pr where pr.case_id=c.id),'[]') refund_proposals,
 coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'body',m.body,'sender',ma.role,'created_at',m.created_at) order by m.created_at) from loxada_merch.case_message m join loxada_merch.account ma on ma.id=m.actor_id where m.case_id=c.id),'[]') messages
 from loxada_merch.customer_case c join loxada_merch.account ac on ac.id=c.buyer_id

 where a.role='administrator' or c.buyer_id=a.id order by c.updated_at desc limit 100) x;
 return j;
end $function$;