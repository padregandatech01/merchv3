CREATE OR REPLACE FUNCTION public.merch_analytics_inputs()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare actor loxada_merch.account;
begin
 actor:=loxada_merch.workspace_actor();if actor.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 return jsonb_build_object('skus',coalesce((select jsonb_agg(to_jsonb(x) order by x.name,x.id) from (select s.id,s.name,s.code,r.safety_units,r.evidence policy_evidence from loxada_merch.sku s left join loxada_merch.replenishment_policy r on r.sku_id=s.id order by s.name,s.id limit 500) x),'[]'),'quotes',coalesce((select jsonb_agg(to_jsonb(x) order by x.valid_until,x.id) from (select q.id,q.sku_id,a.display_name supplier,q.quantity,q.unit_cost_minor,q.lead_days,q.pack_size,q.valid_until from loxada_merch.supplier_quote q join loxada_merch.account a on a.id=q.supplier_id and a.active join loxada_merch.supplier_relationship r on r.supplier_id=a.id and r.active where q.intent_id is null and q.declined_at is null and q.valid_until>clock_timestamp() order by q.valid_until,q.id limit 500) x),'[]'),'revisions',public.merch_period_revisions());
end$function$
;
