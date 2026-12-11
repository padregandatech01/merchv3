create table loxada_merch.replenishment_policy(sku_id uuid primary key references loxada_merch.sku(id),safety_units bigint not null check(safety_units between 0 and 1000000),evidence text not null check(length(trim(evidence)) between 1 and 1000),recorded_by uuid not null references loxada_merch.account(id),recorded_at timestamptz not null default clock_timestamp());
alter table loxada_merch.replenishment_policy enable row level security;
revoke all on loxada_merch.replenishment_policy from public,anon,authenticated,service_role;
create function public.merch_replenishment_policy(p_sku uuid,p_units bigint,p_evidence text) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 insert into loxada_merch.replenishment_policy(sku_id,safety_units,evidence,recorded_by) values(p_sku,p_units,trim(p_evidence),a.id) on conflict(sku_id) do update set safety_units=excluded.safety_units,evidence=excluded.evidence,recorded_by=a.id,recorded_at=clock_timestamp();
 return p_sku;
end$$;
revoke all on function public.merch_replenishment_policy(uuid,bigint,text) from public,anon,service_role;
grant execute on function public.merch_replenishment_policy(uuid,bigint,text) to authenticated;
create function loxada_merch.replenishment_options(p_weekly numeric,p_lead int,p_safety bigint,p_available bigint,p_incoming bigint,p_pack int,p_quote_qty bigint,p_unit_cost bigint,p_budgets jsonb) returns jsonb language plpgsql set search_path=pg_catalog as $$
declare gap bigint;target bigint;options jsonb;
begin
 if p_weekly is null or p_weekly<0 or p_lead is null or p_lead<1 or p_safety is null or p_safety<0 or p_available is null or p_available<0 or p_incoming is null or p_incoming<0 or p_pack is null or p_pack<1 or p_quote_qty is null or p_quote_qty<1 or p_unit_cost is null or p_unit_cost<1 then raise exception 'invalid replenishment inputs';end if;
 target:=ceil(p_weekly*p_lead/7)::bigint+p_safety;gap:=greatest(0,target-p_available-p_incoming);
 select coalesce(jsonb_agg(jsonb_build_object('budget_id',b->>'id','budget_label',b->>'label','available_minor',b->>'available_minor','quantity',q.qty,'cost_minor',(q.qty::numeric*p_unit_cost)::text,'unmet_units',greatest(0,gap-q.qty),'excess_units',greatest(0,q.qty-gap)) order by b->>'id'),'[]') into options
 from jsonb_array_elements(p_budgets) b cross join lateral (select (least(ceil(gap::numeric/p_pack),floor(p_quote_qty::numeric/p_pack),floor((b->>'available_minor')::numeric/(p_unit_cost::numeric*p_pack)))*p_pack)::bigint qty) q;
 return jsonb_build_object('target_units',target,'gap_units',gap,'available_units',p_available,'incoming_units',p_incoming,'lead_days',p_lead,'safety_units',p_safety,'pack_size',p_pack,'quote_quantity',p_quote_qty,'unit_cost_minor',p_unit_cost,'options',options);
end$$;
create function loxada_merch.replenishment_from_verified_report(p_query jsonb,p_report jsonb) returns jsonb language plpgsql set search_path=pg_catalog as $$
declare q loxada_merch.supplier_quote;policy loxada_merch.replenishment_policy;available bigint;incoming bigint;now_stamp timestamptz:=clock_timestamp();sku uuid;result jsonb;
begin
 if p_report->>'coverage'<>'reconciled_snapshot' or p_report->'details'->>'forecast_units' is null then return p_report;end if;
 if (p_report->'details'->>'forecast_start')::date<>(now_stamp at time zone 'Asia/Manila')::date then return p_report||jsonb_build_object('limitation','Use a sixteen-week revision ending yesterday to produce a current replenishment recommendation.');end if;
 sku:=(p_query->>'sku')::uuid;
 select * into q from loxada_merch.supplier_quote where id=(p_query->>'quote_id')::uuid and sku_id=sku and valid_until>now_stamp and declined_at is null and intent_id is null;
 select * into policy from loxada_merch.replenishment_policy where sku_id=sku;
 if q.id is null or policy.sku_id is null or not exists(select 1 from loxada_merch.supplier_relationship where supplier_id=q.supplier_id and active) or not loxada_merch.has_right(sku,'distribution') then return p_report||jsonb_build_object('limitation','A current eligible supplier quotation, rights and recorded safety-stock policy are required.');end if;
 select coalesce((select on_hand-reserved-allocated from loxada_merch.stock where sku_id=sku),0) into available;
 select coalesce(sum(greatest(0,c.quantity-coalesce((select sum(r.quantity) from loxada_merch.receipt r where r.commitment_id=c.id),0))),0) into incoming
 from loxada_merch.supplier_commitment c join loxada_merch.procurement_intent i on i.commitment_id=c.id join loxada_merch.supplier_quote sq on sq.intent_id=i.id
 where c.sku_id=sku and c.bound_at+make_interval(days=>sq.lead_days)>=now_stamp and c.bound_at+make_interval(days=>sq.lead_days)<=now_stamp+make_interval(days=>q.lead_days);
 result:=loxada_merch.replenishment_options((p_report->'details'->>'forecast_units')::numeric,q.lead_days,policy.safety_units,available,incoming,q.pack_size,q.quantity,q.unit_cost_minor,p_report->'budgets');
 return p_report||jsonb_build_object('recommendation',result,'inventory_observed_at',now_stamp,'quote_id',q.id,'policy_evidence',policy.evidence,'recommendation_notice','Nonbinding alternatives; incoming is outstanding binding supply within expected lead time, not verified arrival. HQ must authorize the exact new commitment.');
end$$;
revoke all on function loxada_merch.replenishment_options(numeric,int,bigint,bigint,bigint,int,bigint,bigint,jsonb),loxada_merch.replenishment_from_verified_report(jsonb,jsonb) from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.merch_analytics_finish(p_request uuid, p_attempt uuid, p_raw text, p_mac text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;r loxada_merch.analytics_request;result_status text;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select * into strict r from loxada_merch.analytics_request where id=p_request and actor_id=a.id and grant_revision=a.session_valid_after for update;
 if r.expires_at<=clock_timestamp() or not exists(select 1 from loxada_link.attempt where id=p_attempt and job_id=r.job_id) then raise exception 'analytics assertion expired';end if;
 result_status:=loxada_link.finish_one(p_attempt,p_raw,p_mac);
 if result_status<>'done' then return jsonb_build_object('status','unavailable');end if;
 select * into strict r from loxada_merch.analytics_request where id=p_request;
 return jsonb_build_object('status','accepted','report',case when r.query->>'analysis'='prescriptive' then loxada_merch.replenishment_from_verified_report(r.query,r.report) else r.report end);
end$function$;;
