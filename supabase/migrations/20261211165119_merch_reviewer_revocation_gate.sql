-- P10: out-of-order-safe revocation, serialized with local review and unused grant consumption.
create table loxada_merch.finance_review_revocation(
 delegation_id uuid primary key,revoked_at timestamptz not null,reason_hash text not null check(reason_hash ~ '^[a-f0-9]{64}$'),received_at timestamptz not null default clock_timestamp());
alter table loxada_merch.finance_review_revocation enable row level security;
revoke all on loxada_merch.finance_review_revocation from public,anon,authenticated,service_role;
create function loxada_link.receive_reviewer_revocation(p_peer text,p jsonb) returns jsonb language plpgsql set search_path=pg_catalog as $$
declare k uuid;stamp timestamptz;h text;r loxada_merch.finance_review_revocation;
begin
 if p_peer is distinct from 'hq-v3-classroom' or jsonb_typeof(p) is distinct from 'object' or (select count(*) from jsonb_object_keys(p))<>3 or not(p ?& array['delegation_id','revoked_at','reason_hash']) then raise exception 'invalid revocation';end if;
 k:=(p->>'delegation_id')::uuid;stamp:=(p->>'revoked_at')::timestamptz;h:=p->>'reason_hash';
 if k is null or stamp is null or stamp>clock_timestamp()+interval '15 seconds' or coalesce(h,'') !~ '^[a-f0-9]{64}$' then raise exception 'invalid revocation evidence';end if;
 perform pg_advisory_xact_lock(hashtextextended(k::text,971416));
 insert into loxada_merch.finance_review_revocation(delegation_id,revoked_at,reason_hash) values(k,stamp,h) on conflict do nothing;
 select * into strict r from loxada_merch.finance_review_revocation where delegation_id=k;
 if (r.revoked_at,r.reason_hash) is distinct from (stamp,h) then raise exception 'revocation conflict';end if;
 return jsonb_build_object('status','accepted','delegation_id',k,'revoked_at',stamp,'reason_hash',h);
end$$;
create function loxada_merch.lock_reviewer_delegation(p_id uuid) returns boolean language plpgsql set search_path=pg_catalog as $$
begin
 perform pg_advisory_xact_lock(hashtextextended(p_id::text,971416));
 return exists(select 1 from loxada_merch.finance_review_delegation d join loxada_merch.account a on a.id=d.staff_id where d.id=p_id and d.valid_until>clock_timestamp() and a.active and a.role='administrator' and not exists(select 1 from loxada_merch.finance_review_revocation r where r.delegation_id=d.id));
end$$;
revoke all on function loxada_link.receive_reviewer_revocation(text,jsonb),loxada_merch.lock_reviewer_delegation(uuid) from public,anon,authenticated,service_role;
update loxada_link.peer_key set capabilities=array_append(capabilities,'refund.revoke_delegation') where peer='hq-v3-classroom' and direction='receive' and enabled and not('refund.revoke_delegation'=any(capabilities));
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
 select * into strict d from loxada_merch.finance_review_delegation where staff_id=a.id and valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=finance_review_delegation.id) order by valid_until desc,id limit 1;
 if not loxada_merch.lock_reviewer_delegation(d.id) then raise exception 'reviewer qualification no longer current' using errcode='42501';end if;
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
 select * into strict r from loxada_merch.refund_assessment where proposal_id=pr.id;
 if g.terminal is not null or (g.expires_at>clock_timestamp() and loxada_merch.lock_reviewer_delegation(r.delegation_id)) then raise exception 'authority still current or already consumed';end if;
 update loxada_merch.refund_authority set terminal='never_consumed' where id=g.id;
 update loxada_merch.refund_proposal set state='withdrawn' where id=pr.id;
 perform loxada_link.enqueue('hq-v3-classroom','refund.terminal',g.id::text,jsonb_build_object('authority_id',g.id,'proposal_id',pr.id,'evidence_hash',g.evidence_hash,'amount_minor',g.amount_minor::text,'currency','PHP','disposition','never_consumed','operation_id',null));
 return g.id;
 elsif p_action='initiate_refund' then
 select * into op from loxada_merch.refund_operation where proposal_id=pr.id;
 if found then return op.id;end if;
 select * into strict r from loxada_merch.refund_assessment where proposal_id=pr.id;
 if not loxada_merch.lock_reviewer_delegation(r.delegation_id) then raise exception 'reviewer qualification no longer current' using errcode='42501';end if;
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
CREATE OR REPLACE FUNCTION public.merch_finance_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 return jsonb_build_object('staff_key',a.id,'qualified',exists(select 1 from loxada_merch.finance_review_delegation where staff_id=a.id and valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=finance_review_delegation.id)),'rows',coalesce((select jsonb_agg(to_jsonb(x) order by x.proposed_at desc) from (select pr.id,s.name,pr.case_id,pr.amount_minor,pr.evidence,pr.state,pr.proposed_at,pr.proposed_by=a.id own_proposal,ass.decision,ass.findings,ass.evidence_hash,g.id authority_id,g.expires_at,g.terminal,op.state operation_state,op.id operation_id,co.confirmed_at,case when g.id is not null then g.expires_at>clock_timestamp() and exists(select 1 from loxada_merch.finance_review_delegation d join loxada_merch.account reviewer on reviewer.id=d.staff_id where d.id=ass.delegation_id and d.valid_until>clock_timestamp() and reviewer.active and reviewer.role='administrator' and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=d.id)) else false end authority_current from loxada_merch.refund_proposal pr join loxada_merch.order_line ol on ol.id=pr.order_line_id join loxada_merch.sku s on s.id=ol.sku_id left join loxada_merch.refund_assessment ass on ass.proposal_id=pr.id left join loxada_merch.refund_authority g on g.proposal_id=pr.id left join loxada_merch.refund_operation op on op.proposal_id=pr.id left join loxada_merch.refund_confirmation co on co.operation_id=op.id order by pr.proposed_at desc limit 100) x),'[]'));
end$function$;
CREATE OR REPLACE FUNCTION loxada_link.dispatch(p_peer text, p_operation text, p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
begin
 if p_operation='ping' and p_payload='{}'::jsonb then return jsonb_build_object('status','accepted','peer',loxada_link.identity());end if;
 if p_peer='hq-v3-classroom' and p_operation='authority.grant' then return loxada_link.receive_grant(p_peer,p_payload);end if;
 if p_peer='hq-v3-classroom' and p_operation='refund.delegation' then return loxada_link.receive_refund_delegation(p_peer,p_payload);end if;
 if p_peer='hq-v3-classroom' and p_operation='refund.grant' then return loxada_link.receive_refund_grant(p_peer,p_payload);end if;
 if p_peer='hq-v3-classroom' and p_operation='refund.revoke_delegation' then return loxada_link.receive_reviewer_revocation(p_peer,p_payload);end if;
 raise exception 'operation unavailable' using errcode='22023';
end $function$;
CREATE OR REPLACE FUNCTION loxada_link.receive_refund_delegation(p_peer text, p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare k uuid;staff uuid;d loxada_merch.finance_review_delegation;expiry timestamptz;
begin
 if p_peer<>'hq-v3-classroom' or jsonb_typeof(p) is distinct from 'object' or (select count(*) from jsonb_object_keys(p))<>4 or not(p ?& array['delegation_id','staff_key','valid_until','evidence_hash']) or coalesce(p->>'evidence_hash','') !~ '^[a-f0-9]{64}$' then raise exception 'invalid delegation';end if;
 k:=(p->>'delegation_id')::uuid;staff:=(p->>'staff_key')::uuid;expiry:=(p->>'valid_until')::timestamptz;
 perform pg_advisory_xact_lock(hashtextextended(k::text,971416));
 select * into d from loxada_merch.finance_review_delegation where id=k;
 if found then if (d.staff_id,d.valid_until,d.evidence_hash) is distinct from (staff,expiry,p->>'evidence_hash') then raise exception 'delegation conflict';end if;
 else
 if expiry is null or expiry<=clock_timestamp() or not exists(select 1 from loxada_merch.account where id=staff and active and role='administrator') then raise exception 'current eligible staff required';end if;
 insert into loxada_merch.finance_review_delegation(id,staff_id,valid_until,evidence_hash) values(k,staff,expiry,p->>'evidence_hash');
 end if;
 return jsonb_build_object('status','accepted','delegation_id',k);
end$function$;;
