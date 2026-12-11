-- P09/P10: standing authority only for deterministic full cancellation of paid, unshipped orders.
create table loxada_merch.routine_cancel_policy(
 id uuid primary key,window_minutes integer not null check(window_minutes>0),per_order_minor bigint not null check(per_order_minor>0),
 limit_minor bigint not null check(limit_minor>=per_order_minor),public_terms text not null check(length(trim(public_terms)) between 1 and 4000),
 valid_from timestamptz not null,valid_until timestamptz not null,approval_hash text not null check(approval_hash ~ '^[0-9a-f]{64}$'),received_at timestamptz not null default clock_timestamp(),check(valid_until>valid_from));
create table loxada_merch.routine_cancel_revocation(policy_id uuid primary key,revoked_at timestamptz not null,reason_hash text not null check(reason_hash ~ '^[0-9a-f]{64}$'),received_at timestamptz not null default clock_timestamp());
alter table loxada_merch.routine_cancel_policy enable row level security;
alter table loxada_merch.routine_cancel_revocation enable row level security;
revoke all on loxada_merch.routine_cancel_policy,loxada_merch.routine_cancel_revocation from public,anon,authenticated,service_role;
alter table loxada_merch.quote add column routine_cancel_policy_id uuid references loxada_merch.routine_cancel_policy(id);
alter table loxada_merch.customer_order add column routine_cancel_policy_id uuid references loxada_merch.routine_cancel_policy(id);
create table loxada_merch.routine_cancel_use(order_id uuid primary key references loxada_merch.customer_order(id),policy_id uuid not null references loxada_merch.routine_cancel_policy(id),amount_minor bigint not null check(amount_minor>0),charge_id uuid not null references loxada_merch.money_event(id),actor_id uuid not null references loxada_merch.account(id),used_at timestamptz not null default clock_timestamp());
alter table loxada_merch.routine_cancel_use enable row level security;
revoke all on loxada_merch.routine_cancel_use from public,anon,authenticated,service_role;
alter table loxada_merch.refund_operation alter column authority_id drop not null,add column routine_cancel_order_id uuid references loxada_merch.routine_cancel_use(order_id),add check((authority_id is null)<>(routine_cancel_order_id is null));
alter table loxada_merch.refund_proposal drop constraint refund_proposal_state_check,add check(state in('awaiting_independent_review','routine_authorized','withdrawn'));

create function loxada_link.receive_routine_cancel_policy(p_peer text,p jsonb) returns jsonb language plpgsql set search_path=pg_catalog as $$
declare k uuid;v loxada_merch.routine_cancel_policy;w integer;per_order bigint;lim bigint;terms text;vf timestamptz;vu timestamptz;h text;
begin
 if p_peer<>'hq-v3-classroom' or jsonb_typeof(p) is distinct from 'object' or (select count(*) from jsonb_object_keys(p))<>8 or not(p ?& array['policy_id','window_minutes','per_order_minor','limit_minor','public_terms','valid_from','valid_until','approval_hash']) then raise exception 'invalid routine policy';end if;
 k:=(p->>'policy_id')::uuid;w:=(p->>'window_minutes')::integer;per_order:=(p->>'per_order_minor')::bigint;lim:=(p->>'limit_minor')::bigint;terms:=p->>'public_terms';vf:=(p->>'valid_from')::timestamptz;vu:=(p->>'valid_until')::timestamptz;h:=p->>'approval_hash';
 if k is null or w is null or w<=0 or per_order is null or per_order<=0 or lim is null or lim<per_order or coalesce(length(trim(terms)),0) not between 1 and 4000 or vf is null or vu is null or vu<=vf or vf>clock_timestamp()+interval '15 seconds' or coalesce(h,'')!~'^[0-9a-f]{64}$' then raise exception 'invalid routine policy scope';end if;
 perform pg_advisory_xact_lock(80451330);
 select * into v from loxada_merch.routine_cancel_policy where id=k;
 if found then
 if (v.window_minutes,v.per_order_minor,v.limit_minor,v.public_terms,v.valid_from,v.valid_until,v.approval_hash) is distinct from (w,per_order,lim,terms,vf,vu,h) then raise exception 'policy replay conflict';end if;
 else
 if not exists(select 1 from loxada_merch.routine_cancel_revocation where policy_id=k) and exists(select 1 from loxada_merch.routine_cancel_policy x where x.valid_until>clock_timestamp() and x.valid_from<vu and x.valid_until>vf and not exists(select 1 from loxada_merch.routine_cancel_revocation r where r.policy_id=x.id)) then raise exception 'overlapping current policy';end if;
 insert into loxada_merch.routine_cancel_policy(id,window_minutes,per_order_minor,limit_minor,public_terms,valid_from,valid_until,approval_hash) values(k,w,per_order,lim,terms,vf,vu,h);
 end if;
 return jsonb_build_object('status','accepted','policy_id',k,'approval_hash',h);
end$$;
create function loxada_link.receive_routine_cancel_revocation(p_peer text,p jsonb) returns jsonb language plpgsql set search_path=pg_catalog as $$
declare k uuid;stamp timestamptz;h text;r loxada_merch.routine_cancel_revocation;
begin
 if p_peer<>'hq-v3-classroom' or jsonb_typeof(p) is distinct from 'object' or (select count(*) from jsonb_object_keys(p))<>3 or not(p ?& array['policy_id','revoked_at','reason_hash']) then raise exception 'invalid revocation';end if;
 k:=(p->>'policy_id')::uuid;stamp:=(p->>'revoked_at')::timestamptz;h:=p->>'reason_hash';
 if k is null or stamp is null or stamp>clock_timestamp()+interval '15 seconds' or coalesce(h,'')!~'^[0-9a-f]{64}$' then raise exception 'invalid revocation evidence';end if;
 perform pg_advisory_xact_lock(80451330);
 perform 1 from loxada_merch.routine_cancel_policy where id=k for update;
 select * into r from loxada_merch.routine_cancel_revocation where policy_id=k;
 if found then if (r.revoked_at,r.reason_hash) is distinct from (stamp,h) then raise exception 'revocation conflict';end if;
 else insert into loxada_merch.routine_cancel_revocation(policy_id,revoked_at,reason_hash) values(k,stamp,h);end if;
 return jsonb_build_object('status','accepted','policy_id',k,'revoked_at',stamp,'reason_hash',h);
end$$;
revoke all on function loxada_link.receive_routine_cancel_policy(text,jsonb),loxada_link.receive_routine_cancel_revocation(text,jsonb) from public,anon,authenticated,service_role;
create function loxada_merch.current_routine_cancel_policy() returns uuid language sql stable set search_path=pg_catalog as $$
 select case when count(*)=1 then min(id::text)::uuid end from loxada_merch.routine_cancel_policy p where p.valid_from<=clock_timestamp() and p.valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.routine_cancel_revocation r where r.policy_id=p.id)
$$;
create function loxada_merch.routine_cancel_terms(p_id uuid) returns jsonb language sql stable set search_path=pg_catalog as $$
 select jsonb_build_object('window_minutes',window_minutes,'public_terms',public_terms) from loxada_merch.routine_cancel_policy where id=p_id
$$;
create function loxada_merch.snapshot_routine_cancel_policy() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 perform pg_advisory_xact_lock(80451330);new.routine_cancel_policy_id:=loxada_merch.current_routine_cancel_policy();return new;
end$$;
create trigger quote_routine_cancel_policy before insert on loxada_merch.quote for each row execute function loxada_merch.snapshot_routine_cancel_policy();
revoke all on function loxada_merch.current_routine_cancel_policy(),loxada_merch.routine_cancel_terms(uuid),loxada_merch.snapshot_routine_cancel_policy() from public,anon,authenticated,service_role;
create function loxada_merch.routine_cancel_eligible(p_order uuid) returns boolean language sql stable set search_path=pg_catalog as $$
 select exists(select 1 from loxada_merch.customer_order o join loxada_merch.paid_cancellation c on c.order_id=o.id and c.state='requested' join loxada_merch.routine_cancel_policy p on p.id=o.routine_cancel_policy_id join loxada_merch.payment_operation po on po.order_id=o.id and po.state='confirmed' and po.provider_account_key='classroom-sandbox' join loxada_merch.money_event m on m.id=po.money_event_id and m.order_id=o.id and m.provider_account_key='classroom-sandbox' and m.signed_minor=o.total_minor and m.currency='PHP'
 where o.id=p_order and o.state='paid' and c.requested_at>=o.accepted_at and c.requested_at<=o.accepted_at+make_interval(mins=>p.window_minutes) and o.accepted_at>=greatest(p.valid_from,p.received_at) and o.accepted_at<p.valid_until and p.valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.routine_cancel_revocation r where r.policy_id=p.id) and o.total_minor<=p.per_order_minor and o.total_minor+coalesce((select sum(u.amount_minor) from loxada_merch.routine_cancel_use u where u.policy_id=p.id),0)<=p.limit_minor
 and exists(select 1 from loxada_merch.checkout_config where singleton and classroom_enabled) and exists(select 1 from loxada_link.local_identity where singleton and environment='classroom')
 and not exists(select 1 from loxada_merch.shipment s where s.order_id=o.id)
 and not exists(select 1 from loxada_merch.refund_proposal pr join loxada_merch.customer_case cs on cs.id=pr.case_id where cs.order_id=o.id and (pr.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=pr.id)))
 and (select coalesce(sum(b.amount_minor),0) from loxada_merch.obligation b where b.order_id=o.id)=o.total_minor
 and not exists(select 1 from loxada_merch.obligation b where b.order_id=o.id and not exists(select 1 from loxada_merch.money_allocation ma where ma.obligation_id=b.id and ma.event_id=m.id and ma.amount_minor=b.amount_minor)))
$$;
revoke all on function loxada_merch.routine_cancel_eligible(uuid) from public,anon,authenticated,service_role;
create function public.merch_process_routine_cancel(p_order uuid) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;o loxada_merch.customer_order;c loxada_merch.paid_cancellation;p loxada_merch.routine_cancel_policy;u loxada_merch.routine_cancel_use;b loxada_merch.obligation;ch uuid;pr uuid;ev text;hash text;stamp timestamptz:=clock_timestamp();
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select * into strict o from loxada_merch.customer_order where id=p_order for update;
 select * into u from loxada_merch.routine_cancel_use where order_id=o.id;if found then return o.id;end if;
 select * into strict p from loxada_merch.routine_cancel_policy where id=o.routine_cancel_policy_id for update;
 if not loxada_merch.routine_cancel_eligible(o.id) then raise exception 'standing cancellation unavailable; review applicable remedy and authority';end if;
 select * into strict c from loxada_merch.paid_cancellation where order_id=o.id for update;
 select money_event_id into strict ch from loxada_merch.payment_operation where order_id=o.id and state='confirmed' and provider_account_key='classroom-sandbox';
 ev:='Full paid cancellation under accepted policy '||p.id::text;
 insert into loxada_merch.routine_cancel_use(order_id,policy_id,amount_minor,charge_id,actor_id,used_at) values(o.id,p.id,o.total_minor,ch,a.id,stamp);
 for b in select * from loxada_merch.obligation where order_id=o.id order by id for update loop
  pr:=gen_random_uuid();hash:=encode(sha256(convert_to(jsonb_build_object('case',c.case_id,'line',b.order_line_id,'return',null,'charge',ch,'obligation',b.id,'amount_minor',b.amount_minor,'currency','PHP','evidence',ev)::text,'UTF8')),'hex');
  insert into loxada_merch.refund_proposal(id,case_id,order_line_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by,state) values(pr,c.case_id,b.order_line_id,ch,b.id,b.amount_minor,'PHP',ev,hash,a.id,'routine_authorized');
  insert into loxada_merch.refund_operation(proposal_id,routine_cancel_order_id,actor_id,original_charge_id,obligation_id,amount_minor,provider_effect_key) values(pr,o.id,a.id,ch,b.id,b.amount_minor,'classroom-refund:'||pr);
 end loop;
 update loxada_merch.paid_cancellation set state='approved',decision_by=a.id,decision_evidence=ev,decided_at=stamp where order_id=o.id;
 perform loxada_link.enqueue('hq-v3-classroom','refund.routine_used',o.id::text,jsonb_build_object('policy_id',p.id,'order_id',o.id,'amount_minor',o.total_minor::text,'currency','PHP','approval_hash',p.approval_hash,'used_at',stamp));
 return o.id;
end$$;
revoke all on function public.merch_process_routine_cancel(uuid) from public,anon,service_role;
grant execute on function public.merch_process_routine_cancel(uuid) to authenticated;
update loxada_link.peer_key set capabilities=array(select distinct c from unnest(capabilities||array['refund.routine_policy','refund.revoke_routine_policy']) c) where peer='hq-v3-classroom' and direction='receive' and enabled;
update loxada_link.peer_key set capabilities=array(select distinct c from unnest(capabilities||array['refund.routine_used']) c) where peer='hq-v3-classroom' and direction='send' and enabled;
CREATE OR REPLACE FUNCTION loxada_merch.accept_checkout(p_actor uuid, p_quote uuid, p_key text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare q quote; existing customer_order; r record; result uuid; line_id uuid; net bigint; total bigint; duration integer;
begin
 perform loxada_merch.require_actor(p_actor,'buyer');
 if p_key is null or length(trim(p_key)) not between 1 and 128 then raise exception 'invalid operation key';end if;
 select * into strict q from quote where id=p_quote and buyer_id=p_actor for update;
 select * into existing from customer_order where buyer_id=p_actor and operation_key=p_key;
 if found then if existing.quote_id<>p_quote then raise exception 'checkout key conflict';end if;return existing.id;end if;
 perform pg_advisory_xact_lock(80451330);
 if q.routine_cancel_policy_id is distinct from loxada_merch.current_routine_cancel_policy() then raise exception 'cancellation terms changed; review a new quote';end if;
 if q.expires_at<=clock_timestamp() then raise exception 'quote expired';end if;
 select reservation_minutes into duration from checkout_config where singleton;
 if duration is null then raise exception 'reservation configuration required';end if;
 if q.offer_id is not null then
  insert into quote_line select q.id,o.sku_id,o.id,q.quantity,q.unit_minor from offer o where o.id=q.offer_id on conflict do nothing;
 end if;
 select sum(quantity*unit_minor) into total from quote_line where quote_id=q.id;
 if total is null then raise exception 'empty quote';end if;
 -- Acquire all offer and stock locks in deterministic SKU order, revalidate each line.
 for r in select ql.*,o.effective_from,o.effective_to,o.unit_minor current_price,o.sku_id current_sku from quote_line ql join offer o on o.id=ql.offer_id where ql.quote_id=q.id order by ql.sku_id for share of o loop
  perform loxada_merch.require_distribution(r.sku_id);
  if r.current_sku<>r.sku_id or r.current_price<>r.unit_minor or r.effective_from>clock_timestamp() or (r.effective_to is not null and r.effective_to<=clock_timestamp()) then raise exception 'offer changed';end if;
  update stock set reserved=reserved+r.quantity where sku_id=r.sku_id and on_hand-reserved-allocated>=r.quantity;
  if not found then raise exception 'insufficient stock';end if;
 end loop;
 insert into customer_order(quote_id,buyer_id,operation_key,expires_at,shipping_minor,total_minor,currency,delivery_snapshot,state,routine_cancel_policy_id)
 values(q.id,p_actor,p_key,clock_timestamp()+make_interval(mins=>duration),q.shipping_minor,total+q.shipping_minor,'PHP',q.delivery_snapshot,'awaiting_payment',q.routine_cancel_policy_id) returning id into result;
 insert into payment_operation(order_id,provider_account_key,effect_key,requested_minor,currency,state) values(result,'classroom-sandbox','classroom-order:'||result,total+q.shipping_minor,'PHP','requested');
 for r in select * from quote_line where quote_id=q.id order by sku_id loop
  net:=r.quantity*r.unit_minor;
  insert into order_line(order_id,sku_id,offer_id,quantity,unit_minor) values(result,r.sku_id,r.offer_id,r.quantity,r.unit_minor) returning id into line_id;
  insert into stock_claim values(result,r.sku_id,r.quantity,'reserved');
  insert into obligation(order_id,kind,amount_minor,order_line_id) values(result,'item',net,line_id);
  insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('order.line.accepted','order_line',line_id,'accept:'||line_id,jsonb_build_object('order_id',result::text,'customer_key',p_actor::text,'sku_id',r.sku_id::text,'offer_version_id',r.offer_id::text,'quantity',r.quantity::text,'unit','each','net_minor',net::text,'currency','PHP'));
 end loop;
 if q.shipping_minor>0 then insert into obligation(order_id,kind,amount_minor) values(result,'shipping',q.shipping_minor);end if;
 -- Remove only the accepted, unchanged cart quantities; other cart edits survive.
 delete from cart_line c using quote_line ql where ql.quote_id=q.id and c.buyer_id=p_actor and c.sku_id=ql.sku_id and c.offer_id=ql.offer_id and c.quantity=ql.quantity;
 return result;
end$function$;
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
 if p_action='confirm_classroom_refund' then
 select * into strict op from loxada_merch.refund_operation where proposal_id=pr.id for update;
 if op.state='confirmed' then return op.id;end if;
 if op.state<>'requested' or not exists(select 1 from loxada_merch.checkout_config where singleton and classroom_enabled) or not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'classroom refund unavailable';end if;
 insert into loxada_merch.refund_confirmation(operation_id,provider_effect_key,amount_minor,currency,provider_account_key) values(op.id,op.provider_effect_key,op.amount_minor,'PHP','classroom-sandbox');
 update loxada_merch.refund_operation set state='confirmed' where id=op.id;return op.id;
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
 perform 1 from loxada_merch.obligation where id=pr.obligation_id for update;
 select amount_minor into strict paid from loxada_merch.money_allocation where event_id=pr.original_charge_id and obligation_id=pr.obligation_id;
 if pr.amount_minor+coalesce((select sum(amount_minor) from loxada_merch.refund_operation where obligation_id=pr.obligation_id),0)>paid then raise exception 'refund exceeds paid allocation';end if;
 insert into loxada_merch.refund_operation(proposal_id,authority_id,actor_id,original_charge_id,obligation_id,amount_minor,provider_effect_key) values(pr.id,g.id,a.id,pr.original_charge_id,pr.obligation_id,pr.amount_minor,'classroom-refund:'||pr.id) returning id into k;
 update loxada_merch.refund_authority set terminal='consumed' where id=g.id;
 perform loxada_link.enqueue('hq-v3-classroom','refund.terminal',g.id::text,jsonb_build_object('authority_id',g.id,'proposal_id',pr.id,'evidence_hash',g.evidence_hash,'amount_minor',g.amount_minor::text,'currency','PHP','disposition','consumed','operation_id',k));
 return k;

 else raise exception 'invalid action';end if;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_remedy_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;c loxada_merch.customer_case;l loxada_merch.order_line;o loxada_merch.customer_order;rt loxada_merch.customer_return;pr loxada_merch.refund_proposal;k uuid;qty bigint;msg text;amount_value bigint;ob uuid;charge uuid;paid bigint;cap bigint;
begin
 a:=loxada_merch.workspace_actor();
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
CREATE OR REPLACE FUNCTION public.merch_finance_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 return jsonb_build_object('staff_key',a.id,'qualified',exists(select 1 from loxada_merch.finance_review_delegation where staff_id=a.id and valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=finance_review_delegation.id)),'rows',coalesce((select jsonb_agg(to_jsonb(x) order by x.proposed_at desc) from (select pr.id,coalesce(s.name,'Shipping charge') name,pr.case_id,pr.amount_minor,pr.evidence,pr.state,pr.proposed_at,pr.proposed_by=a.id own_proposal,ass.decision,ass.findings,ass.evidence_hash,g.id authority_id,g.expires_at,g.terminal,op.state operation_state,op.id operation_id,op.routine_cancel_order_id is not null routine_authorized,co.confirmed_at,sa.reduction_minor,sa.evidence classification_evidence,(coalesce(loxada_merch.recognized_quantity(pr.order_line_id),0)>0 and not exists(select 1 from loxada_merch.shortfall_refund_proposal sr where sr.proposal_id=pr.id)) has_recognized_sale,case when g.id is not null then g.expires_at>clock_timestamp() and exists(select 1 from loxada_merch.finance_review_delegation d join loxada_merch.account reviewer on reviewer.id=d.staff_id where d.id=ass.delegation_id and d.valid_until>clock_timestamp() and reviewer.active and reviewer.role='administrator' and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=d.id)) else false end authority_current from loxada_merch.refund_proposal pr left join loxada_merch.order_line ol on ol.id=pr.order_line_id left join loxada_merch.sku s on s.id=ol.sku_id left join loxada_merch.refund_assessment ass on ass.proposal_id=pr.id left join loxada_merch.refund_authority g on g.proposal_id=pr.id left join loxada_merch.refund_operation op on op.proposal_id=pr.id left join loxada_merch.refund_confirmation co on co.operation_id=op.id left join loxada_merch.sale_adjustment sa on sa.refund_operation_id=op.id order by pr.proposed_at desc limit 100) x),'[]'));
end$function$;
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
 select jsonb_build_object('enabled',cfg.classroom_enabled,'reservation_minutes',cfg.reservation_minutes,'quote_minutes',cfg.quote_minutes,'routine_cancel_terms',loxada_merch.routine_cancel_terms(loxada_merch.current_routine_cancel_policy()),'rates',coalesce(jsonb_agg(to_jsonb(r)),'[]')) into result from loxada_merch.shipping_rate r;
 elsif a.role='buyer' then
 select jsonb_build_object('enabled',cfg.classroom_enabled,'cart',coalesce((select jsonb_agg(jsonb_build_object('id',c.sku_id,'name',s.name,'quantity',c.quantity,'offer_id',c.offer_id,'unit_minor',o.unit_minor,'available',loxada_merch.has_right(c.sku_id,'distribution') and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and coalesce(st.on_hand-st.reserved-st.allocated,0)>=c.quantity) order by s.name) from loxada_merch.cart_line c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.offer o on o.id=c.offer_id left join loxada_merch.stock st on st.sku_id=c.sku_id where c.buyer_id=a.id),'[]'),'quotes',coalesce((select jsonb_agg(to_jsonb(x)) from (select q.id,coalesce((select string_agg(s.name,', ' order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id),(select s.name from loxada_merch.offer o join loxada_merch.sku s on s.id=o.sku_id where o.id=q.offer_id)) name,coalesce((select sum(quantity) from loxada_merch.quote_line where quote_id=q.id),q.quantity) quantity,q.unit_minor,q.shipping_minor,coalesce((select sum(quantity*unit_minor) from loxada_merch.quote_line where quote_id=q.id),q.quantity*q.unit_minor)+q.shipping_minor total_minor,q.expires_at,loxada_merch.routine_cancel_terms(q.routine_cancel_policy_id) routine_cancel_terms,(select jsonb_agg(jsonb_build_object('name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id) lines from loxada_merch.quote q where q.buyer_id=a.id and q.expires_at>clock_timestamp() and not exists(select 1 from loxada_merch.customer_order co where co.quote_id=q.id) order by q.expires_at desc limit 30) x),'[]')) into result;
 else raise exception 'not authorized' using errcode='42501';end if;return result;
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
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'shipping_minor',o.shipping_minor,'shipping_review',(select jsonb_build_object('amount_minor',ss.amount_minor,'evidence',ss.evidence,'confirmed',ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor)) from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal pr on pr.id=ss.proposal_id where ss.order_id=o.id and (ss.proposal_id is null or pr.state<>'withdrawn') order by ss.recorded_at desc limit 1),'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,case when a.role='administrator' then loxada_merch.routine_cancel_eligible(o.id) else false end routine_cancel_eligible,loxada_merch.routine_cancel_terms(o.routine_cancel_policy_id) routine_cancel_terms,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;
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
 if p_peer='hq-v3-classroom' and p_operation='refund.routine_policy' then return loxada_link.receive_routine_cancel_policy(p_peer,p_payload);end if;
 if p_peer='hq-v3-classroom' and p_operation='refund.revoke_routine_policy' then return loxada_link.receive_routine_cancel_revocation(p_peer,p_payload);end if;
 raise exception 'operation unavailable' using errcode='22023';
end $function$;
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
 if p_job.operation='refund.routine_used' and v_status='accepted' and (p_result->>'policy_id',p_result->>'order_id',p_result->>'amount_minor') is distinct from (p_job.payload->>'policy_id',p_job.payload->>'order_id',p_job.payload->>'amount_minor') then raise exception 'routine usage receipt mismatch';end if;
 if p_job.operation='refund.request' and v_status='accepted' and p_result->>'proposal_id' is distinct from p_job.payload->>'proposal_id' then raise exception 'refund request receipt mismatch';end if;
 if p_job.operation='refund.terminal' and v_status='accepted' and (p_result->>'authority_id',p_result->>'disposition') is distinct from (p_job.payload->>'authority_id',p_job.payload->>'disposition') then raise exception 'refund terminal receipt mismatch';end if;
 if p_job.operation='warehouse.period' and v_status='accepted' then
  if (p_result->>'revision_id',p_result->>'fingerprint',p_result->>'event_count') is distinct from (p_job.payload->>'revision_id',p_job.payload->>'fingerprint',p_job.payload->>'event_count') then raise exception 'period response mismatch';end if;
  update loxada_merch.period_revision set reconciled_at=coalesce(reconciled_at,clock_timestamp()) where job_id=p_job.id;
  if not found then raise exception 'period revision missing';end if;
 end if;
 if p_job.operation='warehouse.event' then
  if p_result->>'event_id' is distinct from p_job.payload->>'event_id' or coalesce(p_result->>'receipt_key','')='' then raise exception 'event response mismatch';end if;
  v_disposition:=case when v_status='accepted' then 'applied' when v_status='staged' then 'staged' else 'quarantined' end;
  insert into loxada_merch.outbox_disposition(event_id,consumer,state,receipt_key) values((p_job.payload->>'event_id')::uuid,'hq_dw',v_disposition,p_result->>'receipt_key') on conflict(event_id,consumer) do update set state=excluded.state,receipt_key=excluded.receipt_key,updated_at=clock_timestamp() where loxada_merch.outbox_disposition.state<>'applied';
 end if;
end $function$;;
