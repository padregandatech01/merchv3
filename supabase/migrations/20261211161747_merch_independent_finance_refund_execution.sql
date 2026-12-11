-- P10: current independent qualified staff, exact signed authority, durable sandbox refund intent.
create table loxada_merch.finance_review_delegation(id uuid primary key,staff_id uuid not null references loxada_merch.account(id),valid_until timestamptz not null,evidence_hash text not null,received_at timestamptz not null default clock_timestamp());
create table loxada_merch.refund_assessment(proposal_id uuid primary key references loxada_merch.refund_proposal(id),reviewer_id uuid not null references loxada_merch.account(id),delegation_id uuid not null references loxada_merch.finance_review_delegation(id),findings text not null check(length(trim(findings)) between 1 and 2000),decision text not null check(decision in('recommend','reject')),evidence_hash text not null,assessed_at timestamptz not null default clock_timestamp());
create table loxada_merch.refund_authority(id uuid primary key,proposal_id uuid not null unique references loxada_merch.refund_assessment(proposal_id),evidence_hash text not null,amount_minor bigint not null check(amount_minor>0),expires_at timestamptz not null,received_at timestamptz not null default clock_timestamp(),terminal text check(terminal in('consumed','never_consumed')));
create table loxada_merch.refund_operation(id uuid primary key default gen_random_uuid(),proposal_id uuid not null unique references loxada_merch.refund_proposal(id),authority_id uuid not null unique references loxada_merch.refund_authority(id),actor_id uuid not null references loxada_merch.account(id),original_charge_id uuid not null references loxada_merch.money_event(id),obligation_id uuid not null references loxada_merch.obligation(id),amount_minor bigint not null check(amount_minor>0),provider_effect_key text not null unique,state text not null default 'requested' check(state in('requested','confirmed','reconciliation_required')),created_at timestamptz not null default clock_timestamp());
create table loxada_merch.refund_confirmation(operation_id uuid primary key references loxada_merch.refund_operation(id),provider_effect_key text not null unique,amount_minor bigint not null check(amount_minor>0),currency text not null check(currency='PHP'),provider_account_key text not null check(provider_account_key='classroom-sandbox'),confirmed_at timestamptz not null default clock_timestamp());
alter table loxada_merch.finance_review_delegation enable row level security;
alter table loxada_merch.refund_assessment enable row level security;
alter table loxada_merch.refund_authority enable row level security;
alter table loxada_merch.refund_operation enable row level security;
alter table loxada_merch.refund_confirmation enable row level security;
revoke all on loxada_merch.finance_review_delegation,loxada_merch.refund_assessment,loxada_merch.refund_authority,loxada_merch.refund_operation,loxada_merch.refund_confirmation from public,anon,authenticated,service_role;
create function loxada_link.receive_refund_delegation(p_peer text,p jsonb) returns jsonb language plpgsql set search_path=pg_catalog as $$
declare k uuid;staff uuid;d loxada_merch.finance_review_delegation;expiry timestamptz;
begin
 if p_peer<>'hq-v3-classroom' or jsonb_typeof(p) is distinct from 'object' or (select count(*) from jsonb_object_keys(p))<>4 or not(p ?& array['delegation_id','staff_key','valid_until','evidence_hash']) or coalesce(p->>'evidence_hash','') !~ '^[a-f0-9]{64}$' then raise exception 'invalid delegation';end if;
 k:=(p->>'delegation_id')::uuid;staff:=(p->>'staff_key')::uuid;expiry:=(p->>'valid_until')::timestamptz;
 select * into d from loxada_merch.finance_review_delegation where id=k;
 if found then if (d.staff_id,d.valid_until,d.evidence_hash) is distinct from (staff,expiry,p->>'evidence_hash') then raise exception 'delegation conflict';end if;
 else
 if expiry is null or expiry<=clock_timestamp() or not exists(select 1 from loxada_merch.account where id=staff and active and role='administrator') then raise exception 'current eligible staff required';end if;
 insert into loxada_merch.finance_review_delegation(id,staff_id,valid_until,evidence_hash) values(k,staff,expiry,p->>'evidence_hash');
 end if;
 return jsonb_build_object('status','accepted','delegation_id',k);
end$$;
create function loxada_link.receive_refund_grant(p_peer text,p jsonb) returns jsonb language plpgsql set search_path=pg_catalog as $$
declare k uuid;pr loxada_merch.refund_proposal;r loxada_merch.refund_assessment;g loxada_merch.refund_authority;expiry timestamptz;
begin
 if p_peer<>'hq-v3-classroom' or jsonb_typeof(p) is distinct from 'object' or (select count(*) from jsonb_object_keys(p))<>6 or not(p ?& array['authority_id','proposal_id','evidence_hash','amount_minor','currency','expires_at']) or p->>'currency' is distinct from 'PHP' then raise exception 'invalid grant';end if;
 k:=(p->>'authority_id')::uuid;expiry:=(p->>'expires_at')::timestamptz;
 select * into strict pr from loxada_merch.refund_proposal where id=(p->>'proposal_id')::uuid for update;
 select * into strict r from loxada_merch.refund_assessment where proposal_id=pr.id and decision='recommend';
 if (r.evidence_hash,pr.amount_minor::text) is distinct from (p->>'evidence_hash',p->>'amount_minor') or expiry is null then raise exception 'grant scope mismatch';end if;
 select * into g from loxada_merch.refund_authority where proposal_id=pr.id;
 if found then if (g.id,g.expires_at,g.evidence_hash,g.amount_minor) is distinct from (k,expiry,r.evidence_hash,pr.amount_minor) then raise exception 'grant conflict';end if;
 else insert into loxada_merch.refund_authority(id,proposal_id,evidence_hash,amount_minor,expires_at) values(k,pr.id,r.evidence_hash,pr.amount_minor,expiry);end if;
 return jsonb_build_object('status','accepted','authority_id',k);
end$$;
create function public.merch_finance_command(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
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
 perform loxada_link.enqueue('hq-v3-classroom','refund.request',pr.id::text,jsonb_build_object('proposal_id',pr.id,'case_id',pr.case_id,'line_id',pr.order_line_id,'charge_id',pr.original_charge_id,'obligation_id',pr.obligation_id,'amount_minor',pr.amount_minor::text,'currency','PHP','evidence_hash',h,'proposer',pr.proposed_by,'reviewer',a.id,'delegation_id',d.id));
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
end$$;
revoke all on function loxada_link.receive_refund_delegation(text,jsonb),loxada_link.receive_refund_grant(text,jsonb),public.merch_finance_command(text,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.merch_finance_command(text,jsonb) to authenticated;
update loxada_link.peer_key set capabilities=capabilities||array['refund.request','refund.terminal'] where peer='hq-v3-classroom' and direction='send' and enabled;
update loxada_link.peer_key set capabilities=capabilities||array['refund.delegation','refund.grant'] where peer='hq-v3-classroom' and direction='receive' and enabled;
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
 raise exception 'operation unavailable' using errcode='22023';
end $function$
;;
