-- ME-AD work queue derived from current actionable states, not an independent status table.
create function public.merch_work_queue() returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account; result jsonb;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(w) order by priority),'[]') into result from (
 select 1 priority,'quotes' section,'Review supplier quotations' name,count(*) quantity from loxada_merch.supplier_quote q where q.intent_id is null and q.declined_at is null and q.valid_until>clock_timestamp()
 union all select 2,'quotes','Bind accepted authorized commitments',count(*) from loxada_merch.supplier_quote q join loxada_merch.procurement_intent i on i.id=q.intent_id join loxada_merch.authority_evidence e on e.id=i.hold_id where i.state='granted' and q.supplier_decision='accepted' and q.valid_until>clock_timestamp() and e.expires_at>clock_timestamp()
 union all select 3,'supply','Inspect incoming shipments',count(*) from loxada_merch.supply_delivery where inspected_at is null
 union all select 4,'orders','Dispatch paid orders',count(*) from loxada_merch.customer_order where state='paid'
 union all select 5,'orders','Confirm dispatched deliveries',count(*) from loxada_merch.customer_order where state='dispatched'
 union all select 6,'cases','Investigate unresolved cases',count(*) from loxada_merch.customer_case where state in('open','investigating','escalated')
 union all select 7,'orders','Release expired unpaid reservations',count(*) from loxada_merch.customer_order where state='awaiting_payment' and expires_at<=clock_timestamp()
 ) w where quantity>0;
 return result;
end$$;
revoke all on function public.merch_work_queue() from public,anon,service_role;
grant execute on function public.merch_work_queue() to authenticated;;
