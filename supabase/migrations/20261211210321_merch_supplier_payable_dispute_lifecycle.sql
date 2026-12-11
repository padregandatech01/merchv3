-- FR-ME04/P06/I19: scoped payable concern and acknowledged response, not an adjustment or cash effect.
create table loxada_merch.supplier_payable_dispute_event (
 id uuid primary key, payable_id uuid not null references loxada_merch.supplier_payable(id),
 sequence bigint generated always as identity, actor_id uuid not null references loxada_merch.account(id),
 action text not null check(action in ('raise','respond','acknowledge')),
 evidence text not null check(length(btrim(evidence)) between 1 and 2000),
 recorded_at timestamptz not null default clock_timestamp(), unique(payable_id,sequence)
);
alter table loxada_merch.supplier_payable_dispute_event enable row level security;
revoke all on loxada_merch.supplier_payable_dispute_event from public,anon,authenticated,service_role;
create function public.merch_supplier_dispute_command(p_action text,p_data jsonb) returns uuid
language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account; p loxada_merch.supplier_payable; previous loxada_merch.supplier_payable_dispute_event; replay loxada_merch.supplier_payable_dispute_event; k uuid; target uuid; msg text;
begin
 a:=loxada_merch.workspace_actor();
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input'; end if;
 if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
 if p_action not in ('raise','respond','acknowledge') or p_action is null then raise exception 'invalid action'; end if;
 k:=(p_data->>'key')::uuid; target:=(p_data->>'id')::uuid; msg:=btrim(p_data->>'evidence');
 if k is null or target is null or coalesce(length(msg),0) not between 1 and 2000 then raise exception 'exact payable and concern evidence required'; end if;
 select * into p from loxada_merch.supplier_payable where id=target and (a.role='administrator' or supplier_id=a.id) for update;
 if p.id is null then raise exception 'not authorized' using errcode='42501'; end if;
 if (p_action='respond' and a.role<>'administrator') or (p_action in ('raise','acknowledge') and a.role='administrator') then raise exception 'not authorized' using errcode='42501'; end if;
 select * into replay from loxada_merch.supplier_payable_dispute_event where id=k;
 if replay.id is not null then
  if (replay.payable_id,replay.actor_id,replay.action,replay.evidence) is distinct from (target,a.id,p_action,msg) then raise exception 'operation conflict'; end if;
  return k;
 end if;
 select * into previous from loxada_merch.supplier_payable_dispute_event where payable_id=target order by sequence desc limit 1;
 if (p_data->>'revision') is distinct from coalesce(previous.id::text,'') then raise exception 'concern changed; reload'; end if;
 if p_action='raise' and previous.action='raise' then raise exception 'concern already awaiting response'; end if;
 if p_action='respond' and previous.action is distinct from 'raise' then raise exception 'no outstanding concern'; end if;
 if p_action='acknowledge' and previous.action is distinct from 'respond' then raise exception 'no response to acknowledge'; end if;
 insert into loxada_merch.supplier_payable_dispute_event(id,payable_id,actor_id,action,evidence) values(k,target,a.id,p_action,msg);
 return k;
end $$;
create function public.merch_supplier_disputes(p_payables uuid[]) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account; result jsonb;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
 if p_payables is null or cardinality(p_payables)>200 then raise exception 'invalid payable selection'; end if;
 select coalesce(jsonb_object_agg(p.id::text,jsonb_build_object('latest_id',e.id,'action',e.action,'history',h.events,'total',h.total)),'{}'::jsonb) into result
 from loxada_merch.supplier_payable p
 join lateral (select id,action from loxada_merch.supplier_payable_dispute_event where payable_id=p.id order by sequence desc limit 1) e on true
 join lateral (select jsonb_agg(jsonb_build_object('id',x.id,'action',x.action,'evidence',x.evidence,'recorded_at',x.recorded_at) order by x.sequence) events,max(x.total) total from (select id,action,evidence,recorded_at,sequence,count(*) over() total from loxada_merch.supplier_payable_dispute_event where payable_id=p.id order by sequence desc limit 20) x) h on true
 where p.id=any(p_payables) and (a.role='administrator' or p.supplier_id=a.id);
 return result;
end $$;
revoke all on function public.merch_supplier_dispute_command(text,jsonb),public.merch_supplier_disputes(uuid[]) from public,anon,authenticated,service_role;
grant execute on function public.merch_supplier_dispute_command(text,jsonb),public.merch_supplier_disputes(uuid[]) to authenticated;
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
 union all select 3,'catalog','Reconcile inventory counts',count(*) from loxada_merch.inventory_count where state='discrepancy'
 union all select 3,'supply','Inspect incoming shipments',count(*) from loxada_merch.supply_delivery where inspected_at is null
 union all select 4,'orders','Pick and pack paid orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is null and not loxada_merch.preparation_complete(id)
 union all select 4,'orders','Dispatch packed orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is null and loxada_merch.preparation_complete(id)
 union all select 4,'orders','Review held paid orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is not null
 union all select 5,'orders','Confirm dispatched deliveries',count(*) from loxada_merch.customer_order where state='dispatched' and not loxada_merch.has_delivery_discrepancy(id)
 union all select 5,'orders','Resolve delivery discrepancies',count(*) from loxada_merch.customer_order where state='dispatched' and loxada_merch.has_delivery_discrepancy(id)
 union all select 5,'cases','Prepare or deliver accepted replacements',count(*) from loxada_merch.replacement where state in('accepted','allocated','picked','packed','dispatched')
 union all select 6,'cases','Investigate unresolved cases',count(*) from loxada_merch.customer_case where state in('open','investigating','escalated')
 union all select 7,'supply','Confirm agreed supplier advances',count(*) from loxada_merch.supplier_advance where confirmed_at is null
 union all select 7,'settlement','Settle invoiced supplier payables',count(*) from loxada_merch.supplier_payable p join loxada_merch.supplier_invoice i on i.payable_id=p.id where p.due_on<=(clock_timestamp() at time zone 'Asia/Manila')::date and not exists(select 1 from loxada_merch.supplier_settlement s where s.payable_id=p.id) and not exists(select 1 from loxada_merch.supplier_balance b where b.payable_id=p.id)
 union all select 7,'settlement','Respond to supplier settlement concerns',count(*) from (select distinct on (payable_id) payable_id,action from loxada_merch.supplier_payable_dispute_event order by payable_id,sequence desc) x where x.action='raise'
 union all select 8,'finance','Confirm requested classroom refunds',count(*) from loxada_merch.refund_operation where state='requested' and exists(select 1 from loxada_merch.checkout_config where singleton and classroom_enabled)
 union all select 9,'finance','Assess exceptional refund requests',count(*) from loxada_merch.refund_proposal pr where pr.state='awaiting_independent_review' and pr.proposed_by<>a.id and not exists(select 1 from loxada_merch.refund_assessment r where r.proposal_id=pr.id) and exists(select 1 from loxada_merch.finance_review_delegation d where d.staff_id=a.id and d.valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=d.id))
 ) w where quantity>0;
 return result;
end$function$;