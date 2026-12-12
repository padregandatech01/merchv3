-- FR-BI22, FR-BI23, P12, I24/L30: immutable, revision-specific realized forecast error.
-- Compare only the existing delivered-unit measure; do not infer unconstrained demand.
create table loxada_merch.forecast_evaluation (
 forecast_request_id uuid not null references loxada_merch.analytics_request(id),
 actual_revision_id uuid not null references loxada_merch.period_revision(id),
 actual_request_id uuid not null references loxada_merch.analytics_request(id),
 forecast_units numeric(24,2) not null check(forecast_units>=0),
 delivered_units bigint not null check(delivered_units>=0),
 signed_error numeric(24,2) generated always as (delivered_units-forecast_units) stored,
 absolute_error numeric(24,2) generated always as (abs(delivered_units-forecast_units)) stored,
 recorded_by uuid not null references loxada_merch.account(id),
 recorded_at timestamptz not null default clock_timestamp(),
 primary key(forecast_request_id,actual_revision_id)
);
alter table loxada_merch.forecast_evaluation enable row level security;
revoke all on loxada_merch.forecast_evaluation from public,anon,authenticated;
create function loxada_merch.forecast_evaluation_query(p_forecast uuid,p_revision uuid) returns jsonb
language plpgsql stable set search_path=pg_catalog as $$
declare f loxada_merch.analytics_request; v loxada_merch.period_revision; st date; en date; sku uuid; predicted numeric;
begin
 select * into f from loxada_merch.analytics_request where id=p_forecast and completed_at is not null;
 if f.id is null or f.query->>'analysis' not in ('predictive','prescriptive') or f.report->>'coverage' is distinct from 'reconciled_snapshot'
 or f.report->>'measure' is distinct from 'fulfilled_units' or f.report->'details'->>'forecast_units' is null
 or f.report->>'revision_id' is null or not exists(select 1 from loxada_link.job j where j.id=f.job_id and j.state='done') then raise exception 'verified forecast required';end if;
 st:=(f.report->'details'->>'forecast_start')::date;en:=(f.report->'details'->>'forecast_end')::date;sku:=(f.query->>'sku')::uuid;predicted:=(f.report->'details'->>'forecast_units')::numeric;
 if st is null or en is null or en-st<>6 or sku is null or predicted<0 or predicted::text in ('NaN','Infinity','-Infinity')
 or (f.query->>'end')::date is distinct from st-1 or (f.report->>'end')::date is distinct from st-1
 or (f.report->>'captured_at')::timestamptz is null or (f.report->>'captured_at')::timestamptz>f.completed_at
 or (f.completed_at at time zone 'Asia/Manila')::date>en then raise exception 'forecast horizon or issue time invalid';end if;
 select * into v from loxada_merch.period_revision where id=p_revision and period_start=st and period_end=en+1 and reconciled_at is not null;
 if v.id is null or (v.captured_at at time zone 'Asia/Manila')::date<=en or (clock_timestamp() at time zone 'Asia/Manila')::date<=en then raise exception 'reconciled completed forecast period required';end if;
 return jsonb_build_object('analysis','descriptive','measure','fulfilled_units','row','none','column','none','rank','none','sku',sku,'start',st,'end',en,'revision_id',v.id);
end$$;
revoke all on function loxada_merch.forecast_evaluation_query(uuid,uuid) from public,anon,authenticated;
create function loxada_merch.record_forecast_evaluation(p_actor uuid,p_forecast uuid,p_revision uuid,p_actual uuid) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare a loxada_merch.analytics_request; f loxada_merch.analytics_request; expected jsonb; cells jsonb; actual bigint; predicted numeric; e loxada_merch.forecast_evaluation;
begin
 if not exists(select 1 from loxada_merch.account where id=p_actor and active and role='administrator') then raise exception 'not authorized' using errcode='42501';end if;
 expected:=loxada_merch.forecast_evaluation_query(p_forecast,p_revision);
 select * into f from loxada_merch.analytics_request where id=p_forecast;
 select * into a from loxada_merch.analytics_request r where r.id=p_actual and r.actor_id=p_actor and r.completed_at is not null and exists(select 1 from loxada_link.job j where j.id=r.job_id and j.state='done');
 if a.id is null or a.query is distinct from expected or a.report->>'coverage' is distinct from 'reconciled_snapshot' or a.report->>'measure' is distinct from 'fulfilled_units'
 or a.report->>'row' is distinct from 'none' or a.report->>'column' is distinct from 'none'
 or a.report->>'revision_id' is distinct from p_revision::text or a.report->>'start' is distinct from expected->>'start' or a.report->>'end' is distinct from expected->>'end'
 or a.report->>'limitation' is not null or a.report->>'fact_count' is null then raise exception 'verified matching actual report required';end if;
 cells:=a.report->'cells';
 if jsonb_typeof(cells) is distinct from 'array' or jsonb_array_length(cells)>1 then raise exception 'invalid actual report grain';end if;
 if jsonb_array_length(cells)=0 then
  if (a.report->>'fact_count')::bigint<>0 then raise exception 'actual coverage mismatch';end if;
  actual:=0;
 else
  if cells->0->>'row' is distinct from 'Total' or cells->0->>'column' is distinct from 'Total' or cells->0->>'value' is null or cells->0->>'facts' is null or (cells->0->>'facts')::bigint<=0 or (cells->0->>'facts')::bigint is distinct from (a.report->>'fact_count')::bigint or (cells->0->>'value') !~ '^[0-9]+(\\.0+)?$' then raise exception 'actual coverage mismatch';end if;
  actual:=(cells->0->>'value')::numeric::bigint;
 end if;
 predicted:=(f.report->'details'->>'forecast_units')::numeric;
 insert into loxada_merch.forecast_evaluation(forecast_request_id,actual_revision_id,actual_request_id,forecast_units,delivered_units,recorded_by)
 values(p_forecast,p_revision,p_actual,predicted,actual,p_actor) on conflict(forecast_request_id,actual_revision_id) do nothing;
 select * into strict e from loxada_merch.forecast_evaluation where forecast_request_id=p_forecast and actual_revision_id=p_revision;
 if e.forecast_units is distinct from predicted or e.delivered_units is distinct from actual then raise exception 'evaluation revision conflict';end if;
 return jsonb_build_object('forecast_units',e.forecast_units,'delivered_units',e.delivered_units,'signed_error',e.signed_error,'absolute_error',e.absolute_error,'actual_revision_id',e.actual_revision_id,'recorded_at',e.recorded_at);
end$$;
revoke all on function loxada_merch.record_forecast_evaluation(uuid,uuid,uuid,uuid) from public,anon,authenticated;
create function public.merch_prepare_forecast_evaluation(p_forecast uuid,p_revision uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 return public.merch_analytics_prepare(loxada_merch.forecast_evaluation_query(p_forecast,p_revision));
end$$;
create function public.merch_record_forecast_evaluation(p_forecast uuid,p_revision uuid,p_actual uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 return loxada_merch.record_forecast_evaluation(a.id,p_forecast,p_revision,p_actual);
end$$;
revoke all on function public.merch_prepare_forecast_evaluation(uuid,uuid),public.merch_record_forecast_evaluation(uuid,uuid,uuid) from public,anon,authenticated;
grant execute on function public.merch_prepare_forecast_evaluation(uuid,uuid),public.merch_record_forecast_evaluation(uuid,uuid,uuid) to authenticated;
