CREATE OR REPLACE FUNCTION public.merch_finance_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;pr loxada_merch.refund_proposal;r loxada_merch.refund_assessment;d loxada_merch.finance_review_delegation;g loxada_merch.refund_authority;op loxada_merch.refund_operation;ev text;decision_value text;h text;k uuid;paid bigint;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>8000 then raise exception 'invalid input';end if;
 select * into strict pr from loxada_merch.refund_proposal where id=(p_data->>'id')::uuid for update;
 if p_action='assess_refund' then
 if a.id=pr.proposed_by then raise exception 'self review forbidden' using errcode='42501';end if;
 select * into strict d from loxada_merch.finance_review_delegation where staff_id=a.id and valid_until>clock_timestamp() order by valid_until desc,id limit 1;
 ev:=trim(p_data->>'evidence');decision_value:=p_data->>'decision';
 if coalesce(length(ev),0) not between 1 and 2000 or coalesce(decision_value,'') not in('recommend','reject') then raise exception 'assessment evidence required';end if;
 select * into r from loxada_merch.refund_assessment where proposal_id=pr.id;
 if found then if (r.reviewer_id,r.findings,r.decision) is distinct from (a.id,ev,decision_value) then raise exception 'assessment conflict';end if;return pr.id;end if;
 if pr.state<>'awaiting_independent_review' then raise exception 'proposal not current';end if;
 h:=encode(sha256(convert_to(jsonb_build_object('proposal_hash',pr.evidence_hash,'reviewer',a.id,'delegation',d.id,'decision',decision_value,'findings',ev)::text,'UTF8')),'hex');
 insert into loxada_merch.refund_assessment(proposal_id,reviewer_id,delegation_id,findings,decision,evidence_hash) values(pr.id,a.id,d.id,ev,decision_value,h);
 if decision_value='recommend' then
 perform loxada_link.enqueue('hq-v3-classroom','refund.request',pr.id::text,jsonb_build_object('proposal_id',pr.id,'case_id',pr.case_id,'line_id',pr.order_line_id,'charge_id',pr.original_charge_id,'obligation_id',pr.obligation_id,'amount_minor',pr.amount_minor::text,'currency','PHP','evidence_hash',h,'proposer',pr.proposed_by,'reviewer',a.id,'delegation_id',d.id,'proposal_hash',pr.evidence_hash,'proposal_evidence',pr.evidence,'findings',ev,'return_id',pr.return_id));
 else update loxada_merch.refund_proposal set state='withdrawn' where id=pr.id;end if;
 return pr.id;
 end if;
 select * into strict g from loxada_merch.refund_authority where proposal_id=pr.id for update;
 if p_action='expire_refund_authority' then
 if g.terminal='never_consumed' then return g.id;end if;
 if g.terminal is not null or g.expires_at>clock_timestamp() then raise exception 'authority not expired unused';end if;
 update loxada_merch.refund_authority set terminal='never_consumed' where id=g.id;
 update loxada_merch.refund_proposal set state='withdrawn' where id=pr.id;
 perform loxada_link.enqueue('hq-v3-classroom','refund.terminal',g.id::text,jsonb_build_object('authority_id',g.id,'proposal_id',pr.id,'evidence_hash',g.evidence_hash,'amount_minor',g.amount_minor::text,'currency','PHP','disposition','never_consumed','operation_id',null));
 return g.id;
 elsif p_action='initiate_refund' then
 select * into op from loxada_merch.refund_operation where proposal_id=pr.id;
 if found then return op.id;end if;
 if g.terminal is not null or g.expires_at<=clock_timestamp() or pr.state<>'awaiting_independent_review' or not exists(select 1 from loxada_merch.checkout_config where singleton and classroom_enabled) or not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'refund unavailable';end if;
 perform 1 from loxada_merch.order_line where id=pr.order_line_id for update;
 select amount_minor into strict paid from loxada_merch.money_allocation where event_id=pr.original_charge_id and obligation_id=pr.obligation_id;
 if pr.amount_minor+coalesce((select sum(amount_minor) from loxada_merch.refund_operation where obligation_id=pr.obligation_id),0)>paid then raise exception 'refund exceeds paid allocation';end if;
 insert into loxada_merch.refund_operation(proposal_id,authority_id,actor_id,original_charge_id,obligation_id,amount_minor,provider_effect_key) values(pr.id,g.id,a.id,pr.original_charge_id,pr.obligation_id,pr.amount_minor,'classroom-refund:'||pr.id) returning id into k;
 update loxada_merch.refund_authority set terminal='consumed' where id=g.id;
 perform loxada_link.enqueue('hq-v3-classroom','refund.terminal',g.id::text,jsonb_build_object('authority_id',g.id,'proposal_id',pr.id,'evidence_hash',g.evidence_hash,'amount_minor',g.amount_minor::text,'currency','PHP','disposition','consumed','operation_id',k));
 return k;
 elsif p_action='confirm_classroom_refund' then
 select * into strict op from loxada_merch.refund_operation where proposal_id=pr.id for update;
 if op.state='confirmed' then return op.id;end if;
 if op.state<>'requested' or not exists(select 1 from loxada_merch.checkout_config where singleton and classroom_enabled) or not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'classroom refund unavailable';end if;
 insert into loxada_merch.refund_confirmation(operation_id,provider_effect_key,amount_minor,currency,provider_account_key) values(op.id,op.provider_effect_key,op.amount_minor,'PHP','classroom-sandbox');
 update loxada_merch.refund_operation set state='confirmed' where id=op.id;return op.id;
 else raise exception 'invalid action';end if;
end$function$;
CREATE OR REPLACE FUNCTION loxada_link.on_result(p_job loxada_link.job, p_result jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare v_status text:=p_result->>'status'; v_disposition text; expected_disposition text;
begin
 if p_job.operation='ping' and v_status='accepted' and p_result->>'peer' is distinct from p_job.peer then raise exception 'peer response mismatch';end if;
 if p_job.operation='authority.intent' and v_status='accepted' then
  if p_result->>'intent_id' is distinct from p_job.payload->>'intent_id' then raise exception 'intent response mismatch';end if;
  update loxada_merch.procurement_intent set hq_intent_id=(p_result->>'hq_intent_id')::uuid where id=(p_job.payload->>'intent_id')::uuid and (hq_intent_id is null or hq_intent_id=(p_result->>'hq_intent_id')::uuid);
  if not found then raise exception 'intent receipt conflict';end if;
 end if;
 if p_job.operation='authority.terminal' and v_status='accepted' then
  expected_disposition:=case when p_job.payload->>'disposition'='bound' then 'bound' else 'released' end;
  if p_result->>'hold_id' is distinct from p_job.payload->>'hold_id' or p_result->>'disposition' is distinct from expected_disposition then raise exception 'terminal response mismatch';end if;
 end if;
 if p_job.operation='analytics.query' and v_status='accepted' then
  if p_result->>'request_id' is distinct from p_job.payload->>'request_id' or p_result->>'actor_id' is distinct from p_job.payload->>'actor_id' or p_result->>'query_hash' is distinct from encode(sha256(convert_to((p_job.payload->'query')::text,'UTF8')),'hex') or jsonb_typeof(p_result->'report') is distinct from 'object' or octet_length((p_result->'report')::text)>45000 then raise exception 'analytics response scope mismatch';end if;
  update loxada_merch.analytics_request set report=p_result->'report',completed_at=clock_timestamp() where job_id=p_job.id and actor_id=(p_job.payload->>'actor_id')::uuid and expires_at>clock_timestamp();
  if not found then raise exception 'analytics result expired';end if;
 end if;
 if p_job.operation='warehouse.manifest' and v_status='accepted' then
  if p_result->>'batch_id' is distinct from p_job.payload->>'batch_id' or p_result->>'fingerprint' is distinct from encode(sha256(convert_to(p_job.payload::text,'UTF8')),'hex') or (p_result->>'count')::integer is distinct from jsonb_array_length(p_job.payload->'members') then raise exception 'manifest response mismatch';end if;
  update loxada_merch.export_batch set reconciled_at=coalesce(reconciled_at,clock_timestamp()) where job_id=p_job.id and fingerprint=p_result->>'fingerprint';
  if not found then raise exception 'manifest missing';end if;
 end if;
 if p_job.operation='refund.request' and v_status='accepted' and p_result->>'proposal_id' is distinct from p_job.payload->>'proposal_id' then raise exception 'refund request receipt mismatch';end if;
 if p_job.operation='refund.terminal' and v_status='accepted' and (p_result->>'authority_id',p_result->>'disposition') is distinct from (p_job.payload->>'authority_id',p_job.payload->>'disposition') then raise exception 'refund terminal receipt mismatch';end if;
 if p_job.operation='warehouse.event' then
  if p_result->>'event_id' is distinct from p_job.payload->>'event_id' or coalesce(p_result->>'receipt_key','')='' then raise exception 'event response mismatch';end if;
  v_disposition:=case when v_status='accepted' then 'applied' when v_status='staged' then 'staged' else 'quarantined' end;
  insert into loxada_merch.outbox_disposition(event_id,consumer,state,receipt_key) values((p_job.payload->>'event_id')::uuid,'hq_dw',v_disposition,p_result->>'receipt_key') on conflict(event_id,consumer) do update set state=excluded.state,receipt_key=excluded.receipt_key,updated_at=clock_timestamp() where loxada_merch.outbox_disposition.state<>'applied';
 end if;
end $function$;;
