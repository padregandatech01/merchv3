-- FR-PH06 / FR-ME01 / P08 / I24: use the same reviewable quote state as the recommendation engine.
-- Preserve existing workspace actor and administrator guard, return contract and privileges.
CREATE OR REPLACE FUNCTION public.merch_analytics_inputs()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare actor loxada_merch.account;
begin
 actor:=loxada_merch.workspace_actor();if actor.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 return jsonb_build_object('skus',coalesce((select jsonb_agg(to_jsonb(x) order by x.name,x.id) from (select s.id,s.name,s.code,r.safety_units,r.evidence policy_evidence from loxada_merch.sku s left join loxada_merch.replenishment_policy r on r.sku_id=s.id order by s.name,s.id limit 500) x),'[]'),'quotes',coalesce((select jsonb_agg(to_jsonb(x) order by x.valid_until,x.id) from (select q.id,q.sku_id,a.display_name supplier,q.quantity,q.unit_cost_minor,q.lead_days,q.pack_size,q.valid_until from loxada_merch.supplier_quote q join loxada_merch.account a on a.id=q.supplier_id and a.active join loxada_merch.supplier_relationship r on r.supplier_id=a.id and r.active where exists (select 1 from loxada_merch.quote_version_status v where v.quote_id=q.id and v.reviewable) order by q.valid_until,q.id limit 500) x),'[]'),'revisions',public.merch_period_revisions(),'decisions',coalesce((select jsonb_agg(to_jsonb(x) order by x.decided_at desc) from (select r.request_id,r.decision,r.rationale,r.selected_option,r.supply_request_id,r.decided_at,s.name sku_name,r.source_quote_id from loxada_merch.replenishment_review r join loxada_merch.sku s on s.id=r.sku_id where r.decision is not null order by r.decided_at desc limit 30)x),'[]'::jsonb));
end$function$;
