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
 select * into q from loxada_merch.supplier_quote where id=(p_query->>'quote_id')::uuid and sku_id=sku and valid_until>now_stamp and declined_at is null and intent_id is null;
 select * into policy from loxada_merch.replenishment_policy where sku_id=sku;
 if q.id is null or policy.sku_id is null or not exists(select 1 from loxada_merch.supplier_relationship where supplier_id=q.supplier_id and active) or not loxada_merch.has_right(sku,'distribution') or (exists(select 1 from loxada_merch.account where id=q.supplier_id and role='commission_supplier') and not loxada_merch.has_right(sku,'manufacture')) then return p_report||jsonb_build_object('limitation','A current eligible supplier quotation, rights and recorded safety-stock policy are required.');end if;
 select coalesce((select on_hand-reserved-allocated from loxada_merch.stock where sku_id=sku),0) into available;
 select coalesce(sum(greatest(0,c.quantity-coalesce((select sum(r.quantity) from loxada_merch.receipt r where r.commitment_id=c.id),0))),0) into incoming
 from loxada_merch.supplier_commitment c join loxada_merch.procurement_intent i on i.commitment_id=c.id join loxada_merch.supplier_quote sq on sq.intent_id=i.id
 where c.sku_id=sku and c.bound_at+make_interval(days=>sq.lead_days)>=now_stamp and c.bound_at+make_interval(days=>sq.lead_days)<=now_stamp+make_interval(days=>q.lead_days);
 result:=loxada_merch.replenishment_options((p_report->'details'->>'forecast_units')::numeric,q.lead_days,policy.safety_units,available,incoming,q.pack_size,q.quantity,q.unit_cost_minor,p_report->'budgets');
 return p_report||jsonb_build_object('recommendation',result,'inventory_observed_at',now_stamp,'quote_id',q.id,'policy_evidence',policy.evidence,'recommendation_notice','Nonbinding alternatives; incoming is outstanding binding supply within expected lead time, not verified arrival. Demand rate is held constant across lead days; a different suggested quantity requires new supplier terms. HQ must authorize the exact new commitment.');
end$function$
;
