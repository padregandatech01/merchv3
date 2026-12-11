create table loxada_merch.period_revision(id uuid primary key,period_start date not null,period_end date not null,captured_at timestamptz not null,manifest jsonb not null,job_id uuid not null unique references loxada_link.job(id),reconciled_at timestamptz);
create table loxada_merch.period_revision_member(revision_id uuid not null references loxada_merch.period_revision(id),event_id uuid not null references loxada_merch.outbox(event_id),primary key(revision_id,event_id));
alter table loxada_merch.period_revision enable row level security;
alter table loxada_merch.period_revision_member enable row level security;
revoke all on loxada_merch.period_revision,loxada_merch.period_revision_member from public,anon,authenticated,service_role;
update loxada_link.peer_key set capabilities=array_append(capabilities,'warehouse.period') where peer='hq-v3-classroom' and direction='send' and enabled and not('warehouse.period'=any(capabilities));
create function public.merch_capture_period(p_start date,p_end_exclusive date,p_key uuid) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;cap timestamptz:=date_trunc('milliseconds',clock_timestamp());n integer;fp text;members uuid[];manifest jsonb;jid uuid;r loxada_merch.period_revision;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if p_start is null or p_end_exclusive is null or p_key is null or p_end_exclusive<=p_start or p_end_exclusive-p_start>1097 or p_end_exclusive>(cap at time zone 'Asia/Manila')::date then raise exception 'select completed calendar days';end if;
 select * into r from loxada_merch.period_revision where id=p_key for update;
 if found then if (r.period_start,r.period_end) is distinct from (p_start,p_end_exclusive) then raise exception 'revision key conflict';end if;return r.id;end if;
 -- Snapshot all committed events in the source interval, including those not delivered or applied yet.
 select count(*)::integer,array_agg(event_id order by event_id),encode(sha256(convert_to(coalesce(string_agg(event_id::text||':'||event_type||':'||encode(sha256(convert_to(payload::text,'UTF8')),'hex')||':'||to_char(occurred_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')||':'||to_char(recorded_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),E'\n' order by event_id),''),'UTF8')),'hex') into n,members,fp
 from (select * from loxada_merch.outbox where (occurred_at at time zone 'Asia/Manila')::date>=p_start and (occurred_at at time zone 'Asia/Manila')::date<p_end_exclusive and recorded_at<=cap order by event_id limit 10001) candidates;
 if n>10000 then raise exception 'narrow period to at most 10000 events';end if;
 manifest:=jsonb_build_object('revision_id',p_key,'start',p_start,'end_exclusive',p_end_exclusive,'captured_at',cap,'event_count',n,'fingerprint',fp);
 jid:=loxada_link.enqueue('hq-v3-classroom','warehouse.period',p_key::text,manifest);
 insert into loxada_merch.period_revision(id,period_start,period_end,captured_at,manifest,job_id) values(p_key,p_start,p_end_exclusive,cap,manifest,jid);
 insert into loxada_merch.period_revision_member select p_key,unnest(members);
 return p_key;
end$$;
create function public.merch_period_revisions() returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 return coalesce((select jsonb_agg(to_jsonb(x) order by captured_at desc) from (select r.id,r.period_start,r.period_end,r.captured_at,r.manifest->>'event_count' event_count,r.reconciled_at,j.state transport_state from loxada_merch.period_revision r join loxada_link.job j on j.id=r.job_id order by r.captured_at desc limit 50) x),'[]');
end$$;
revoke all on function public.merch_capture_period(date,date,uuid),public.merch_period_revisions() from public,anon,service_role;
grant execute on function public.merch_capture_period(date,date,uuid),public.merch_period_revisions() to authenticated;
CREATE OR REPLACE FUNCTION loxada_link.on_result(p_job loxada_link.job, p_result jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare v_status text:=p_result->>'status'; v_disposition text; expected_disposition text;
begin
 if p_job.operation='ping' and v_status='accepted' and p_result->>'peer' is distinct from p_job.peer then raise exception 'peer response mismatch';end if;
 if p_job.operation='authority.intent' and v_status='accepted' then
  if p_result->>'intent_id' is distinct from p_job.payload->>'intent_id' then raise exception 'intent response mismatch';end if;
  update loxada_merch.procurement_intent set hq_intent_id=(p_result->>'hq_intent_id')::uuid where id=(p_job.payload->>'intent_id')::uuid and (hq_intent_id is null or hq_intent_id=(p_result->>'hq_intent_id')::uuid);
  if not found then raise exception 'intent receipt conflict';end if;
 end if;
 if p_job.operation='authority.terminal' and v_status='accepted' then
  expected_disposition:=case when p_job.payload->>'disposition'='bound' then 'bound' else 'released' end;
  if p_result->>'hold_id' is distinct from p_job.payload->>'hold_id' or p_result->>'disposition' is distinct from expected_disposition then raise exception 'terminal response mismatch';end if;
 end if;
 if p_job.operation='analytics.query' and v_status='accepted' then
  if p_result->>'request_id' is distinct from p_job.payload->>'request_id' or p_result->>'actor_id' is distinct from p_job.payload->>'actor_id' or p_result->>'query_hash' is distinct from encode(sha256(convert_to((p_job.payload->'query')::text,'UTF8')),'hex') or jsonb_typeof(p_result->'report') is distinct from 'object' or octet_length((p_result->'report')::text)>45000 then raise exception 'analytics response scope mismatch';end if;
  update loxada_merch.analytics_request set report=p_result->'report',completed_at=clock_timestamp() where job_id=p_job.id and actor_id=(p_job.payload->>'actor_id')::uuid and expires_at>clock_timestamp();
  if not found then raise exception 'analytics result expired';end if;
 end if;
 if p_job.operation='warehouse.manifest' and v_status='accepted' then
  if p_result->>'batch_id' is distinct from p_job.payload->>'batch_id' or p_result->>'fingerprint' is distinct from encode(sha256(convert_to(p_job.payload::text,'UTF8')),'hex') or (p_result->>'count')::integer is distinct from jsonb_array_length(p_job.payload->'members') then raise exception 'manifest response mismatch';end if;
  update loxada_merch.export_batch set reconciled_at=coalesce(reconciled_at,clock_timestamp()) where job_id=p_job.id and fingerprint=p_result->>'fingerprint';
  if not found then raise exception 'manifest missing';end if;
 end if;
 if p_job.operation='refund.request' and v_status='accepted' and p_result->>'proposal_id' is distinct from p_job.payload->>'proposal_id' then raise exception 'refund request receipt mismatch';end if;
 if p_job.operation='refund.terminal' and v_status='accepted' and (p_result->>'authority_id',p_result->>'disposition') is distinct from (p_job.payload->>'authority_id',p_job.payload->>'disposition') then raise exception 'refund terminal receipt mismatch';end if;
 if p_job.operation='warehouse.period' and v_status='accepted' then
  if (p_result->>'revision_id',p_result->>'fingerprint',p_result->>'event_count') is distinct from (p_job.payload->>'revision_id',p_job.payload->>'fingerprint',p_job.payload->>'event_count') then raise exception 'period response mismatch';end if;
  update loxada_merch.period_revision set reconciled_at=coalesce(reconciled_at,clock_timestamp()) where job_id=p_job.id;
  if not found then raise exception 'period revision missing';end if;
 end if;
 if p_job.operation='warehouse.event' then
  if p_result->>'event_id' is distinct from p_job.payload->>'event_id' or coalesce(p_result->>'receipt_key','')='' then raise exception 'event response mismatch';end if;
  v_disposition:=case when v_status='accepted' then 'applied' when v_status='staged' then 'staged' else 'quarantined' end;
  insert into loxada_merch.outbox_disposition(event_id,consumer,state,receipt_key) values((p_job.payload->>'event_id')::uuid,'hq_dw',v_disposition,p_result->>'receipt_key') on conflict(event_id,consumer) do update set state=excluded.state,receipt_key=excluded.receipt_key,updated_at=clock_timestamp() where loxada_merch.outbox_disposition.state<>'applied';
 end if;
end $function$;;
