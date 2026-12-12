-- Preserve originally committed quantities and as-of due scope; exclude terminated units from current outstanding supply.
create function loxada_merch.outstanding_supply_quantity(p_commitment uuid) returns bigint language sql stable set search_path=pg_catalog as $$
select case when exists(select 1 from loxada_merch.supplier_termination t where t.commitment_id=c.id and t.state='terminated') then 0 else greatest(0,c.quantity-coalesce((select sum(r.quantity) from loxada_merch.receipt r where r.commitment_id=c.id),0))::bigint end from loxada_merch.supplier_commitment c where c.id=p_commitment
$$;
revoke all on function loxada_merch.outstanding_supply_quantity(uuid) from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.merch_operating_summary(p_start date, p_end date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;from_at timestamptz;until_at timestamptz;result jsonb;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
 if p_start is null or p_end is null or p_end<p_start or p_end-p_start>1096 then raise exception 'invalid period';end if;
 from_at:=p_start::timestamp at time zone 'Asia/Manila';until_at:=(p_end+1)::timestamp at time zone 'Asia/Manila';
 if a.role='administrator' then
  select jsonb_build_object(
   'orders_accepted',(select count(*) from loxada_merch.customer_order where accepted_at>=from_at and accepted_at<until_at),
   'verified_cash_minor',(select coalesce(sum(signed_minor),0) from loxada_merch.money_event where verified_at>=from_at and verified_at<until_at),
   'fulfilled_items_minor',(select coalesce(sum(l.net_minor),0) from loxada_merch.order_line l join loxada_merch.shipment sh on sh.order_id=l.order_id where sh.delivered_at>=from_at and sh.delivered_at<until_at),
   'units_fulfilled',(select coalesce(sum(l.quantity),0) from loxada_merch.order_line l join loxada_merch.shipment sh on sh.order_id=l.order_id where sh.delivered_at>=from_at and sh.delivered_at<until_at),
   'accepted_supply_value_minor',(select coalesce(sum(r.acquisition_minor),0) from loxada_merch.receipt r join loxada_merch.supplier_commitment c on c.id=r.commitment_id where r.received_at>=from_at and r.received_at<until_at),
   'open_cases',(select count(*) from loxada_merch.customer_case where state<>'resolved'),
   'inventory_available_now',(select coalesce(sum(on_hand-reserved-allocated),0) from loxada_merch.stock)
  ) into result;
 else
  select jsonb_build_object(
   'units_accepted',(select coalesce(sum(r.quantity),0) from loxada_merch.receipt r join loxada_merch.supplier_commitment c on c.id=r.commitment_id where c.supplier_id=a.id and r.received_at>=from_at and r.received_at<until_at),
   'accepted_supply_value_minor',(select coalesce(sum(r.acquisition_minor),0) from loxada_merch.receipt r join loxada_merch.supplier_commitment c on c.id=r.commitment_id where c.supplier_id=a.id and r.received_at>=from_at and r.received_at<until_at),
   'units_outstanding_now',(select coalesce(sum(loxada_merch.outstanding_supply_quantity(c.id)),0) from loxada_merch.supplier_commitment c where c.supplier_id=a.id)
  ) into result;
 end if;return result;
end $function$;
CREATE OR REPLACE FUNCTION public.merch_supplier_performance(p_start date, p_end date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare actor loxada_merch.account;from_at timestamptz;until_at timestamptz;now_at timestamptz:=clock_timestamp();mid_at timestamptz;days int;data jsonb;
begin
 actor:=loxada_merch.workspace_actor();
 if actor.role not in('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
 if p_start is null or p_end is null or p_end<p_start or p_end-p_start>1096 or p_end>(now_at at time zone 'Asia/Manila')::date then raise exception 'invalid period';end if;
 from_at:=p_start::timestamp at time zone 'Asia/Manila';until_at:=(p_end+1)::timestamp at time zone 'Asia/Manila';days:=p_end-p_start+1;
 if days>=14 and days%2=0 and until_at<=now_at then mid_at:=(p_start+days/2)::timestamp at time zone 'Asia/Manila';end if;
 with commitments as (
 select c.id,c.sku_id,c.quantity,c.bound_at,coalesce((select c.quantity-t.accepted_quantity from loxada_merch.supplier_termination t where t.commitment_id=c.id and t.state='terminated'),0) cancelled_quantity,(select t.outcome_at from loxada_merch.supplier_termination t where t.commitment_id=c.id and t.state='terminated') cancelled_at,case when q.lead_days>0 then c.bound_at+make_interval(days=>q.lead_days) end due_at
 from loxada_merch.supplier_commitment c left join loxada_merch.procurement_intent i on i.commitment_id=c.id left join loxada_merch.supplier_quote q on q.intent_id=i.id where c.supplier_id=actor.id
 ), fulfillment as (
 select c.*,coalesce(sum(r.quantity) filter(where r.received_at<=now_at),0) accepted_now,
 coalesce(sum(r.quantity) filter(where r.received_at>=from_at and r.received_at<until_at),0) accepted_period,
 coalesce(sum(r.quantity) filter(where r.received_at<=c.due_at),0) accepted_by_due,
 coalesce(sum(r.quantity) filter(where r.received_at>=from_at and r.received_at<mid_at),0) earlier,
 coalesce(sum(r.quantity) filter(where r.received_at>=mid_at and r.received_at<until_at),0) later
 from commitments c left join loxada_merch.receipt r on r.commitment_id=c.id group by c.id,c.sku_id,c.quantity,c.bound_at,c.due_at,c.cancelled_quantity,c.cancelled_at
 ), skus as (
 select f.sku_id,s.code,s.name,
 coalesce(sum(f.quantity) filter(where f.bound_at>=from_at and f.bound_at<until_at),0) committed_units,sum(f.accepted_period) accepted_units,coalesce(sum(f.cancelled_quantity) filter(where f.cancelled_at>=from_at and f.cancelled_at<until_at),0) cancelled_units,
 coalesce(sum(f.quantity-case when f.cancelled_at<=f.due_at then f.cancelled_quantity else 0 end) filter(where f.due_at>=from_at and f.due_at<until_at and f.due_at<=now_at),0) due_units,
 coalesce(sum(f.accepted_by_due) filter(where f.due_at>=from_at and f.due_at<until_at and f.due_at<=now_at),0) on_time_units,
 count(*) filter(where f.due_at is null) unknown_due_commitments,
 sum(greatest(0,f.quantity-f.cancelled_quantity-f.accepted_now)) outstanding_units,
 coalesce(sum(greatest(0,f.quantity-f.cancelled_quantity-f.accepted_now)) filter(where f.due_at<=now_at),0) overdue_units,
 case when mid_at is not null then sum(f.earlier) end earlier_units,case when mid_at is not null then sum(f.later) end later_units
 from fulfillment f join loxada_merch.sku s on s.id=f.sku_id group by f.sku_id,s.code,s.name
 ), pay as (
 select b.id,b.amount_minor,b.recognized_at,b.due_on,coalesce(st.confirmed_at,bl.confirmed_at) confirmed_at,coalesce(bl.cash_minor,st.amount_minor,0) cash_minor,coalesce(bl.advance_minor,0) applied_advance_minor,coalesce(bl.credit_minor,0) applied_credit_minor,inv.id invoice_id
 from loxada_merch.supplier_payable b left join loxada_merch.supplier_settlement st on st.payable_id=b.id left join loxada_merch.supplier_balance bl on bl.payable_id=b.id left join loxada_merch.supplier_invoice inv on inv.payable_id=b.id where b.supplier_id=actor.id
 )
 select jsonb_build_object('scope','own supplier operational records','start',p_start,'end',p_end,'observed_at',now_at,'comparison_midpoint',mid_at,
 'skus',coalesce((select jsonb_agg(to_jsonb(s) order by name,sku_id) from (select * from skus order by name,sku_id limit 501)s),'[]'),
 'settlement',(select jsonb_build_object('recognized_minor',coalesce(sum(amount_minor) filter(where recognized_at>=from_at and recognized_at<until_at),0),'settled_minor',coalesce(sum(amount_minor) filter(where confirmed_at>=from_at and confirmed_at<until_at),0),'residual_cash_minor',coalesce(sum(cash_minor) filter(where confirmed_at>=from_at and confirmed_at<until_at),0),'advance_applied_minor',coalesce(sum(applied_advance_minor) filter(where confirmed_at>=from_at and confirmed_at<until_at),0),'credit_applied_minor',coalesce(sum(applied_credit_minor) filter(where confirmed_at>=from_at and confirmed_at<until_at),0),'advance_paid_minor',(select coalesce(sum(sa.amount_minor),0) from loxada_merch.supplier_advance sa where sa.supplier_id=actor.id and sa.confirmed_at>=from_at and sa.confirmed_at<until_at),'advance_recovered_minor',(select coalesce(sum(r.amount_minor),0) from loxada_merch.supplier_advance_recovery r join loxada_merch.supplier_advance sa on sa.id=r.advance_id where sa.supplier_id=actor.id and r.confirmed_at>=from_at and r.confirmed_at<until_at),'advance_unapplied_minor',(select coalesce(sum(loxada_merch.advance_remaining(sa.commitment_id)),0) from loxada_merch.supplier_advance sa where sa.supplier_id=actor.id and sa.confirmed_at is not null),'unsettled_minor',coalesce(sum(amount_minor) filter(where confirmed_at is null),0),'overdue_minor',coalesce(sum(amount_minor) filter(where confirmed_at is null and due_on<(now_at at time zone 'Asia/Manila')::date),0),'awaiting_invoice_count',count(*) filter(where confirmed_at is null and invoice_id is null)) from pay)) into data;
 if jsonb_array_length(data->'skus')>500 then raise exception 'supplier scope too large for one report';end if;
 return data;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_supplier_plan(p_sku uuid, p_start date, p_end date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;series numeric[];report jsonb;next_end timestamptz;stamp timestamptz:=clock_timestamp();today date;due_qty bigint;overdue bigint;unknown_qty bigint;forecast numeric;
begin
 a:=loxada_merch.workspace_actor();if a.role not in('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
 if not exists(select 1 from loxada_merch.supplier_commitment c where c.supplier_id=a.id and c.sku_id=p_sku) then raise exception 'not authorized' using errcode='42501';end if;
 today:=(stamp at time zone 'Asia/Manila')::date;
 if p_start is null or p_end is null or p_end-p_start<>111 or extract(isodow from p_start)<>1 or p_end>=today then return jsonb_build_object('limitation','Choose 16 complete Monday–Sunday weeks.');end if;
 if not exists(select 1 from loxada_merch.supplier_commitment c where c.supplier_id=a.id and c.sku_id=p_sku and c.bound_at<=p_start::timestamp at time zone 'Asia/Manila') then return jsonb_build_object('limitation','No binding supply history at the beginning of the selected interval.');end if;
 select array_agg(qty order by w) into series from (select w,coalesce(sum(r.quantity),0)::numeric qty from generate_series(0,15) w left join (select r.quantity,r.received_at from loxada_merch.receipt r join loxada_merch.supplier_commitment c on c.id=r.commitment_id where c.supplier_id=a.id and c.sku_id=p_sku)r on r.received_at>=(p_start+w*7)::timestamp at time zone 'Asia/Manila' and r.received_at<(p_start+(w+1)*7)::timestamp at time zone 'Asia/Manila' group by w)x;
 report:=loxada_merch.supplier_output_baseline(series)||jsonb_build_object('series',to_jsonb(series),'forecast_start',p_end+1,'forecast_end',p_end+7,'scope','own observed accepted output; not proven production capacity','observed_at',stamp);
 if report->>'forecast_units' is null then return report;end if;
 if today not between p_end+1 and p_end+7 then return report||jsonb_build_object('plan_limitation','Use the 16 weeks immediately before the current week for a current plan.');end if;
 next_end:=(p_end+8)::timestamp at time zone 'Asia/Manila';
 with remaining as (select loxada_merch.outstanding_supply_quantity(c.id) qty,case when q.lead_days>0 then c.bound_at+make_interval(days=>q.lead_days) end due_at from loxada_merch.supplier_commitment c left join loxada_merch.procurement_intent i on i.commitment_id=c.id left join loxada_merch.supplier_quote q on q.intent_id=i.id where c.supplier_id=a.id and c.sku_id=p_sku)
 select coalesce(sum(qty) filter(where due_at<next_end),0),coalesce(sum(qty) filter(where due_at<stamp),0),coalesce(sum(qty) filter(where due_at is null),0) into due_qty,overdue,unknown_qty from remaining;
 forecast:=(report->>'forecast_units')::numeric;
 return report||jsonb_build_object('plan',jsonb_build_object('due_units',due_qty,'overdue_units',overdue,'unknown_due_units',unknown_qty,'indicative_gap',greatest(0,due_qty-floor(forecast)),'action',case when overdue>0 or due_qty>forecast then 'Review outstanding commitments and agree a feasible delivery correction with Merchandise.' when unknown_qty>0 then 'Confirm missing contractual lead times before relying on the delivery plan.' else 'Review the current delivery schedule; no additional commitment is implied.' end,'limitation','Forecast covers a whole week, while outstanding quantity is current; it is an indicative review signal, not a capacity promise or binding reschedule.'));
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.replenishment_from_verified_report(p_query jsonb, p_report jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare q loxada_merch.supplier_quote;policy loxada_merch.replenishment_policy;available bigint;incoming bigint;now_stamp timestamptz:=clock_timestamp();sku uuid;result jsonb;
begin
 if p_report->>'coverage' is distinct from 'reconciled_snapshot' or p_report->'details'->>'forecast_units' is null then return p_report;end if;
 if (now_stamp at time zone 'Asia/Manila')::date not between (p_report->'details'->>'forecast_start')::date and (p_report->'details'->>'forecast_end')::date then return p_report||jsonb_build_object('limitation','Use a sixteen-week revision ending before the current Monday–Sunday week to produce a current replenishment recommendation.');end if;
 sku:=(p_query->>'sku')::uuid;
 select * into q from loxada_merch.supplier_quote where id=(p_query->>'quote_id')::uuid and sku_id=sku and exists(select 1 from loxada_merch.quote_version_status v where v.quote_id=supplier_quote.id and v.reviewable);
 if q.fixed_fee_minor is not null then return p_report||jsonb_build_object('limitation','This quotation fixes the total for its exact quantity. A different quantity requires a revised quotation; no per-unit recommendation is calculated.');end if;
 select * into policy from loxada_merch.replenishment_policy where sku_id=sku;
 if q.id is null or policy.sku_id is null or not exists(select 1 from loxada_merch.supplier_relationship where supplier_id=q.supplier_id and active) or not loxada_merch.has_right(sku,'distribution') or (exists(select 1 from loxada_merch.account where id=q.supplier_id and role='commission_supplier') and not loxada_merch.has_right(sku,'manufacture')) then return p_report||jsonb_build_object('limitation','A current eligible supplier quotation, rights and recorded safety-stock policy are required.');end if;
 select coalesce((select on_hand-reserved-allocated from loxada_merch.stock where sku_id=sku),0) into available;
 select coalesce(sum(loxada_merch.outstanding_supply_quantity(c.id)),0) into incoming
 from loxada_merch.supplier_commitment c join loxada_merch.procurement_intent i on i.commitment_id=c.id join loxada_merch.supplier_quote sq on sq.intent_id=i.id
 where c.sku_id=sku and c.bound_at+make_interval(days=>sq.lead_days)>=now_stamp and c.bound_at+make_interval(days=>sq.lead_days)<=now_stamp+make_interval(days=>q.lead_days);
 result:=loxada_merch.replenishment_options((p_report->'details'->>'forecast_units')::numeric,q.lead_days,policy.safety_units,available,incoming,q.pack_size,q.quantity,q.unit_cost_minor,p_report->'budgets');
 return p_report||jsonb_build_object('recommendation',result,'inventory_observed_at',now_stamp,'quote_id',q.id,'policy_evidence',policy.evidence,'recommendation_notice','Nonbinding alternatives; incoming is outstanding binding supply within expected lead time, not verified arrival. Demand rate is held constant across lead days; a different suggested quantity requires new supplier terms. HQ must authorize the exact new commitment.');
end$function$;