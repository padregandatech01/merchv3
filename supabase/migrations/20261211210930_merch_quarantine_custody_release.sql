-- P08/FR-PH01,03,05/I17: separate unsellable physical custody from eligible stock.
-- A release here records actual return/disposal only; no money, stock, or accepted receipt is created.
create table loxada_merch.quarantine_release (
 id uuid primary key,
 supply_delivery_id uuid references loxada_merch.supply_delivery(id),
 customer_return_id uuid references loxada_merch.customer_return(id),
 recovered_stock_id uuid references loxada_merch.recovered_stock(id),
 quantity bigint not null check(quantity>0),
 disposition text not null check(disposition in ('disposed','returned_to_supplier')),
 evidence text not null check(length(btrim(evidence)) between 1 and 500),
 recorded_by uuid not null references loxada_merch.account(id),
 recorded_at timestamptz not null default clock_timestamp(),
 check(num_nonnulls(supply_delivery_id,customer_return_id,recovered_stock_id)=1),
 check(disposition<>'returned_to_supplier' or supply_delivery_id is not null)
);
create index on loxada_merch.quarantine_release(supply_delivery_id) where supply_delivery_id is not null;
create index on loxada_merch.quarantine_release(customer_return_id) where customer_return_id is not null;
create index on loxada_merch.quarantine_release(recovered_stock_id) where recovered_stock_id is not null;
alter table loxada_merch.quarantine_release enable row level security;
revoke all on loxada_merch.quarantine_release from public,anon,authenticated,service_role;
create view loxada_merch.quarantine_custody as
with origins as (
 select 'supply'::text source_kind,d.id source_id,c.sku_id,d.observed_quantity-d.accepted_quantity initial_quantity,d.inspected_at originated_at,d.rejection_reason source_evidence
 from loxada_merch.supply_delivery d join loxada_merch.supplier_commitment c on c.id=d.commitment_id
 where d.inspected_at is not null and d.rejected_disposition='quarantined' and d.observed_quantity>d.accepted_quantity
 union all
 select 'return',r.return_id,l.sku_id,r.quarantined_quantity,r.recorded_at,r.evidence
 from loxada_merch.return_disposition r join loxada_merch.customer_return t on t.id=r.return_id join loxada_merch.order_line l on l.id=t.order_line_id
 where r.quarantined_quantity>0
 union all
 select 'recovery',r.id,l.sku_id,r.quarantined_quantity,r.recorded_at,r.evidence
 from loxada_merch.recovered_stock r join loxada_merch.shipment_line s on s.id=r.shipment_line_id join loxada_merch.order_line l on l.id=s.order_line_id
 where r.quarantined_quantity>0
)
select o.*,o.initial_quantity-coalesce(x.released,0) remaining_quantity,coalesce(x.released,0) released_quantity
from origins o left join lateral(select sum(r.quantity)::bigint released from loxada_merch.quarantine_release r
 where (o.source_kind='supply' and r.supply_delivery_id=o.source_id) or (o.source_kind='return' and r.customer_return_id=o.source_id) or (o.source_kind='recovery' and r.recovered_stock_id=o.source_id)) x on true;
revoke all on loxada_merch.quarantine_custody from public,anon,authenticated,service_role;
create function public.merch_quarantine_command(p_data jsonb) returns uuid
language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account; src uuid;k uuid;kind text;qty bigint;disp text;ev text;lot record;replay loxada_merch.quarantine_release;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 then raise exception 'invalid quarantine request';end if;
 src:=(p_data->>'id')::uuid;k:=(p_data->>'key')::uuid;kind:=p_data->>'reason';qty:=(p_data->>'quantity')::bigint;disp:=p_data->>'disposition';ev:=btrim(p_data->>'evidence');
 if src is null or k is null or qty is null or qty<=0 or kind is null or kind not in('supply','return','recovery') or disp is null or disp not in('disposed','returned_to_supplier') or (disp='returned_to_supplier' and kind<>'supply') or coalesce(length(ev),0) not between 1 and 500 then raise exception 'exact custody and removal evidence required';end if;
 if kind='supply' then perform 1 from loxada_merch.supply_delivery where id=src for update;
 elsif kind='return' then perform 1 from loxada_merch.return_disposition where return_id=src for update;
 else perform 1 from loxada_merch.recovered_stock where id=src for update;end if;
 select * into replay from loxada_merch.quarantine_release where id=k;
 if replay.id is not null then
 if (replay.supply_delivery_id,replay.customer_return_id,replay.recovered_stock_id,replay.quantity,replay.disposition,replay.evidence,replay.recorded_by) is distinct from (case when kind='supply' then src end,case when kind='return' then src end,case when kind='recovery' then src end,qty,disp,ev,a.id) then raise exception 'release replay conflict';end if;return k;end if;
 select * into lot from loxada_merch.quarantine_custody where source_kind=kind and source_id=src;
 if not found or qty>lot.remaining_quantity then raise exception 'quantity exceeds current quarantined custody';end if;
 insert into loxada_merch.quarantine_release(id,supply_delivery_id,customer_return_id,recovered_stock_id,quantity,disposition,evidence,recorded_by)
 values(k,case when kind='supply' then src end,case when kind='return' then src end,case when kind='recovery' then src end,qty,disp,ev,a.id);
 return k;
end $$;
create function public.merch_quarantine_workspace(p_closed boolean default false,p_after text default '') returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;result jsonb;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if p_closed is null or p_after is null or length(p_after)>60 then raise exception 'invalid query';end if;
 with page as(
 select q.*,s.name,s.code,q.source_kind||':'||q.source_id::text cursor
 from loxada_merch.quarantine_custody q join loxada_merch.sku s on s.id=q.sku_id
 where ((q.remaining_quantity=0)=p_closed) and (q.source_kind||':'||q.source_id::text)>p_after
 order by q.source_kind||':'||q.source_id::text limit 101
 ), visible as(select * from page order by cursor limit 100)
 select jsonb_build_object('rows',coalesce(jsonb_agg(to_jsonb(v)||jsonb_build_object('history',coalesce((select jsonb_agg(to_jsonb(h) order by h.recorded_at desc) from (select r.id,r.quantity,r.disposition,r.evidence,r.recorded_at from loxada_merch.quarantine_release r where (v.source_kind='supply' and r.supply_delivery_id=v.source_id) or (v.source_kind='return' and r.customer_return_id=v.source_id) or (v.source_kind='recovery' and r.recovered_stock_id=v.source_id) order by recorded_at desc,id desc limit 20)h),'[]'::jsonb)) order by cursor),'[]'::jsonb),'next',case when (select count(*) from page)>100 then max(cursor) else null end) into result from visible v;
 return result;
end $$;
revoke all on function public.merch_quarantine_command(jsonb),public.merch_quarantine_workspace(boolean,text) from public,anon,authenticated,service_role;
grant execute on function public.merch_quarantine_command(jsonb),public.merch_quarantine_workspace(boolean,text) to authenticated;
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
 union all select 3,'quarantine','Review goods in quarantine',count(*) from loxada_merch.quarantine_custody where remaining_quantity>0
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