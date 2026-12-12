-- FR-PH06 / FR-BI23 / CMD32 / I24 / L30: preserve verified report and human nonbinding procurement decision.
do $guard$ begin if md5(pg_get_functiondef('merch_analytics_inputs()'::regprocedure)) <> '0460720fa726f2b802ee0b655425ffc4' then raise exception 'concurrent definition change';end if;
if md5(pg_get_functiondef('loxada_merch.replenishment_options(numeric,integer,bigint,bigint,bigint,integer,bigint,bigint,jsonb)'::regprocedure)) <> '46bae433cb96234e03bd6b924411e170' then raise exception 'concurrent definition change';end if;
if md5(pg_get_functiondef('merch_analytics_finish(uuid,uuid,text,text)'::regprocedure)) <> '3744b5260ecdc8b2d2db7f5f09128038' then raise exception 'concurrent definition change';end if;
if md5(pg_get_functiondef('loxada_merch.replenishment_from_verified_report(jsonb,jsonb)'::regprocedure)) <> '70b329f6e839d21b46dafa3871636b17' then raise exception 'concurrent definition change';end if; end $guard$;
CREATE OR REPLACE FUNCTION loxada_merch.replenishment_options(p_weekly numeric, p_lead integer, p_safety bigint, p_available bigint, p_incoming bigint, p_pack integer, p_quote_qty bigint, p_unit_cost bigint, p_budgets jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare gap bigint;target bigint;options jsonb;
begin
 if p_weekly is null or p_weekly<0 or p_lead is null or p_lead<1 or p_safety is null or p_safety<0 or p_available is null or p_available<0 or p_incoming is null or p_incoming<0 or p_pack is null or p_pack<1 or p_quote_qty is null or p_quote_qty<1 or p_unit_cost is null or p_unit_cost<1 then raise exception 'invalid replenishment inputs';end if;
 target:=ceil(p_weekly*p_lead/7)::bigint+p_safety;gap:=greatest(0,target-p_available-p_incoming);
 select coalesce(jsonb_agg(jsonb_build_object('budget_id',b->>'id','budget_label',b->>'label','available_minor',b->>'available_minor','quantity',q.qty,'cost_minor',(q.qty::numeric*p_unit_cost)::text,'unmet_units',greatest(0,gap-q.qty),'excess_units',greatest(0,q.qty-gap)) order by b->>'id'),'[]') into options
 from jsonb_array_elements(p_budgets) b cross join lateral (select (least(ceil(gap::numeric/p_pack),floor(p_quote_qty::numeric/p_pack),greatest(0,floor((b->>'available_minor')::numeric/(p_unit_cost::numeric*p_pack))))*p_pack)::bigint qty) q;
 return jsonb_build_object('target_units',target,'gap_units',gap,'available_units',p_available,'incoming_units',p_incoming,'lead_days',p_lead,'safety_units',p_safety,'pack_size',p_pack,'quote_quantity',p_quote_qty,'unit_cost_minor',p_unit_cost,'options',options);
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.replenishment_from_verified_report(p_query jsonb, p_report jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare q loxada_merch.supplier_quote;policy loxada_merch.replenishment_policy;available bigint;incoming bigint;uncertain bigint;later_units bigint;stock_revision bigint;now_stamp timestamptz:=clock_timestamp();sku uuid;result jsonb;
begin
 if p_report->>'coverage' is distinct from 'reconciled_snapshot' or p_report->'details'->>'forecast_units' is null then return p_report;end if;
 if (now_stamp at time zone 'Asia/Manila')::date not between (p_report->'details'->>'forecast_start')::date and (p_report->'details'->>'forecast_end')::date then return p_report||jsonb_build_object('limitation','Use a sixteen-week revision ending before the current Monday–Sunday week to produce a current replenishment recommendation.');end if;
 sku:=(p_query->>'sku')::uuid;
 select * into q from loxada_merch.supplier_quote where id=(p_query->>'quote_id')::uuid and sku_id=sku and exists(select 1 from loxada_merch.quote_version_status v where v.quote_id=supplier_quote.id and v.reviewable);
 if q.fixed_fee_minor is not null then return p_report||jsonb_build_object('limitation','This quotation fixes the total for its exact quantity. A different quantity requires a revised quotation; no per-unit recommendation is calculated.');end if;
 select * into policy from loxada_merch.replenishment_policy where sku_id=sku;
 if q.id is null or policy.sku_id is null or not exists(select 1 from loxada_merch.supplier_relationship where supplier_id=q.supplier_id and active) or not loxada_merch.has_right(sku,'distribution') or (exists(select 1 from loxada_merch.account where id=q.supplier_id and role='commission_supplier') and not loxada_merch.has_right(sku,'manufacture')) then return p_report||jsonb_build_object('limitation','A current eligible supplier quotation, rights and recorded safety-stock policy are required.');end if;
 if loxada_merch.stock_count_hold(sku) then return p_report||jsonb_build_object('limitation','Resolve the verified inventory discrepancy before preparing a replenishment proposal.');end if;
 select coalesce((select on_hand-reserved-allocated from loxada_merch.stock where sku_id=sku),0), (select revision from loxada_merch.stock where sku_id=sku) into available,stock_revision;
 with remaining as (select loxada_merch.outstanding_supply_quantity(c.id) qty,case when sq.lead_days>0 then c.bound_at+make_interval(days=>sq.lead_days) end due_at from loxada_merch.supplier_commitment c left join loxada_merch.procurement_intent i on i.commitment_id=c.id left join loxada_merch.supplier_quote sq on sq.intent_id=i.id where c.sku_id=sku)
 select coalesce(sum(qty) filter(where due_at>=now_stamp and due_at<=now_stamp+make_interval(days=>q.lead_days)),0),coalesce(sum(qty) filter(where due_at is null or due_at<now_stamp),0),coalesce(sum(qty) filter(where due_at>now_stamp+make_interval(days=>q.lead_days)),0) into incoming,uncertain,later_units from remaining;
 result:=loxada_merch.replenishment_options((p_report->'details'->>'forecast_units')::numeric,q.lead_days,policy.safety_units,available,incoming,q.pack_size,q.quantity,q.unit_cost_minor,p_report->'budgets');
 return p_report||jsonb_build_object('recommendation',result||jsonb_build_object('uncertain_incoming_units',uncertain,'later_incoming_units',later_units,'stock_revision',stock_revision,'policy_recorded_at',policy.recorded_at),'inventory_observed_at',now_stamp,'quote_id',q.id,'policy_evidence',policy.evidence,'recommendation_notice','Nonbinding alternatives; incoming is outstanding binding supply within expected lead time, not verified arrival. Demand rate is held constant across lead days; a different suggested quantity requires new supplier terms. HQ must authorize the exact new commitment.');
end$function$;
create table loxada_merch.replenishment_review(
 request_id uuid primary key references loxada_merch.analytics_request(id),sku_id uuid not null references loxada_merch.sku(id),
 source_quote_id uuid not null references loxada_merch.supplier_quote(id),snapshot jsonb not null check(jsonb_typeof(snapshot)='object'),
 issued_at timestamptz not null default clock_timestamp(),
 decision text check(decision in('accepted','rejected','deferred')),rationale text,selected_option jsonb,
 supply_request_id uuid references loxada_merch.supply_request(id),decision_input jsonb,decided_by uuid references loxada_merch.account(id),decided_at timestamptz,
 check((decision is null and rationale is null and selected_option is null and supply_request_id is null and decision_input is null and decided_by is null and decided_at is null) or (decision is not null and length(btrim(rationale)) between 1 and 2000 and decision_input is not null and decided_by is not null and decided_at is not null and ((decision='accepted' and selected_option is not null and supply_request_id is not null) or (decision in('rejected','deferred') and selected_option is null and supply_request_id is null))))
);
alter table loxada_merch.replenishment_review enable row level security;
revoke all on loxada_merch.replenishment_review from public,anon,authenticated,service_role;
create function loxada_merch.issue_replenishment_review(p_actor uuid,p_request uuid) returns jsonb language plpgsql set search_path=pg_catalog as $$
declare r loxada_merch.analytics_request;x loxada_merch.replenishment_review;j jsonb;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict r from loxada_merch.analytics_request where id=p_request and actor_id=p_actor and grant_revision=(select session_valid_after from loxada_merch.account where id=p_actor) for update;
 if r.query->>'analysis' is distinct from 'prescriptive' or r.completed_at is null or r.report is null or not exists(select 1 from loxada_link.job where id=r.job_id and operation='analytics.query' and state='done') then raise exception 'verified recommendation required';end if;
 select * into x from loxada_merch.replenishment_review where request_id=p_request;
 if found then return x.snapshot||jsonb_build_object('review_id',p_request,'recorded_decision',x.decision);end if;
 j:=loxada_merch.replenishment_from_verified_report(r.query,r.report);
 if j->'recommendation' is null then return j;end if;
 insert into loxada_merch.replenishment_review(request_id,sku_id,source_quote_id,snapshot) values(p_request,(r.query->>'sku')::uuid,(r.query->>'quote_id')::uuid,j);
 return j||jsonb_build_object('review_id',p_request);
end $$;
create function loxada_merch.decide_replenishment(p_actor uuid,p jsonb) returns uuid language plpgsql set search_path=pg_catalog as $$
declare x loxada_merch.replenishment_review;r loxada_merch.analytics_request;q loxada_merch.supplier_quote;choice text;why text;opt jsonb;fresh jsonb;rq uuid;qty bigint;terms text;due date;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 if jsonb_typeof(p) is distinct from 'object' or length(p::text)>10000 then raise exception 'invalid replenishment decision';end if;
 choice:=p->>'decision';why:=btrim(p->>'rationale');
 if choice is null or choice not in('accepted','rejected','deferred') or coalesce(length(why),0) not between 1 and 2000 then raise exception 'decision and rationale required';end if;
 select * into strict r from loxada_merch.analytics_request where id=(p->>'id')::uuid and actor_id=p_actor and grant_revision=(select session_valid_after from loxada_merch.account where id=p_actor) for update;
 select * into strict x from loxada_merch.replenishment_review where request_id=r.id for update;
 if x.decision is not null then if x.decision_input is distinct from p or x.decided_by<>p_actor then raise exception 'replenishment decision already recorded';end if;return x.request_id;end if;
 if choice='accepted' then
  perform 1 from loxada_merch.sku where id=x.sku_id for update;
  select * into strict q from loxada_merch.supplier_quote where id=x.source_quote_id for share;
  fresh:=loxada_merch.replenishment_from_verified_report(r.query,r.report);
  if fresh->'recommendation' is null or fresh->'recommendation' is distinct from x.snapshot->'recommendation' or fresh->>'policy_evidence' is distinct from x.snapshot->>'policy_evidence' then raise exception 'replenishment inputs changed; analyze again';end if;
  select value into opt from jsonb_array_elements(x.snapshot->'recommendation'->'options') where value->>'budget_id'=p->>'budget_id';
  qty:=(opt->>'quantity')::bigint;
  if qty is null or qty<=0 then raise exception 'choose a positive replenishment alternative';end if;
  if qty=q.quantity then
   rq:=q.request_id;
  else
   terms:=btrim(p->>'terms');due:=(p->>'required_by')::date;
   if coalesce(length(terms),0) not between 1 and 2000 or due is null or due<(clock_timestamp() at time zone 'Asia/Manila')::date then raise exception 'new quantity requires actual supply requirements and delivery date';end if;
   rq:=loxada_merch.business_command(p_actor,'create_supply_request',jsonb_build_object('id',q.supplier_id,'key',x.request_id,'sku',x.sku_id,'quantity',qty,'terms',terms,'required_by',due));
  end if;
 end if;
 update loxada_merch.replenishment_review set decision=choice,rationale=why,selected_option=opt,supply_request_id=rq,decision_input=p,decided_by=p_actor,decided_at=clock_timestamp() where request_id=x.request_id;
 return x.request_id;
end $$;
revoke all on function loxada_merch.issue_replenishment_review(uuid,uuid),loxada_merch.decide_replenishment(uuid,jsonb) from public,anon,authenticated,service_role;
create function public.merch_decide_replenishment(p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;begin a:=loxada_merch.workspace_actor();return loxada_merch.decide_replenishment(a.id,p_data);end $$;
revoke all on function public.merch_decide_replenishment(jsonb) from public,anon,authenticated,service_role;
grant execute on function public.merch_decide_replenishment(jsonb) to authenticated;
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
 return jsonb_build_object('status','accepted','report',case when r.query->>'analysis'='prescriptive' then loxada_merch.issue_replenishment_review(a.id,r.id) else r.report end);
end$function$;
CREATE OR REPLACE FUNCTION public.merch_analytics_inputs()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare actor loxada_merch.account;
begin
 actor:=loxada_merch.workspace_actor();if actor.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 return jsonb_build_object('skus',coalesce((select jsonb_agg(to_jsonb(x) order by x.name,x.id) from (select s.id,s.name,s.code,r.safety_units,r.evidence policy_evidence from loxada_merch.sku s left join loxada_merch.replenishment_policy r on r.sku_id=s.id order by s.name,s.id limit 500) x),'[]'),'quotes',coalesce((select jsonb_agg(to_jsonb(x) order by x.valid_until,x.id) from (select q.id,q.sku_id,a.display_name supplier,q.quantity,q.unit_cost_minor,q.lead_days,q.pack_size,q.valid_until from loxada_merch.supplier_quote q join loxada_merch.account a on a.id=q.supplier_id and a.active join loxada_merch.supplier_relationship r on r.supplier_id=a.id and r.active where q.intent_id is null and q.declined_at is null and q.valid_until>clock_timestamp() order by q.valid_until,q.id limit 500) x),'[]'),'revisions',public.merch_period_revisions(),'decisions',coalesce((select jsonb_agg(to_jsonb(x) order by x.decided_at desc) from (select r.request_id,r.decision,r.rationale,r.selected_option,r.supply_request_id,r.decided_at,s.name sku_name,r.source_quote_id from loxada_merch.replenishment_review r join loxada_merch.sku s on s.id=r.sku_id where r.decision is not null order by r.decided_at desc limit 30)x),'[]'::jsonb));
end$function$;