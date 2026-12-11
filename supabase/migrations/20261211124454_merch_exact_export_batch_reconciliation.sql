create table loxada_merch.export_batch(id uuid primary key,manifest jsonb not null,fingerprint text not null,job_id uuid not null unique references loxada_link.job(id),captured_at timestamptz not null, reconciled_at timestamptz);
create table loxada_merch.export_batch_member(batch_id uuid not null references loxada_merch.export_batch(id),event_id uuid primary key references loxada_merch.outbox(event_id));
alter table loxada_merch.export_batch enable row level security;
alter table loxada_merch.export_batch_member enable row level security;
revoke all on loxada_merch.export_batch,loxada_merch.export_batch_member from public,anon,authenticated,service_role;
update loxada_link.peer_key set capabilities=array_append(capabilities,'warehouse.manifest') where peer='hq-v3-classroom' and direction='send' and enabled and not ('warehouse.manifest'=any(capabilities));
create function loxada_link.queue_manifest() returns uuid language plpgsql set search_path=pg_catalog as $$
declare bid uuid:=gen_random_uuid(); members jsonb;manifest jsonb;captured timestamptz:=clock_timestamp();jid uuid;
begin
 -- Serialize only capture; domain writes remain independent. Select exact committed membership in one snapshot.
 perform pg_advisory_xact_lock(327184,911);
 select jsonb_agg(jsonb_build_object('event_id',o.event_id,'event_type',o.event_type,'payload_hash',encode(sha256(convert_to(o.payload::text,'UTF8')),'hex')) order by o.event_id) into members
 from (select x.* from loxada_merch.outbox x join loxada_merch.outbox_disposition d on d.event_id=x.event_id and d.consumer='hq_dw' and d.state='applied' where not exists(select 1 from loxada_merch.export_batch_member m where m.event_id=x.event_id) order by x.recorded_at,x.event_id limit 50) o;
 if members is null then return null;end if;
 manifest:=jsonb_build_object('batch_id',bid,'captured_at',captured,'members',members);
 jid:=loxada_link.enqueue('hq-v3-classroom','warehouse.manifest',bid::text,manifest);
 insert into loxada_merch.export_batch(id,manifest,fingerprint,job_id,captured_at) values(bid,manifest,encode(sha256(convert_to(manifest::text,'UTF8')),'hex'),jid,captured);
 insert into loxada_merch.export_batch_member select bid,(m->>'event_id')::uuid from jsonb_array_elements(members) m;
 return bid;
end$$;
revoke all on function loxada_link.queue_manifest() from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION loxada_link.operator_prepare()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
begin perform loxada_link.require_operator();perform loxada_link.queue_outbox(12);perform loxada_link.queue_manifest();return loxada_link.prepare_one();end $function$;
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
 if p_job.operation='warehouse.event' then
  if p_result->>'event_id' is distinct from p_job.payload->>'event_id' or coalesce(p_result->>'receipt_key','')='' then raise exception 'event response mismatch';end if;
  v_disposition:=case when v_status='accepted' then 'applied' when v_status='staged' then 'staged' else 'quarantined' end;
  insert into loxada_merch.outbox_disposition(event_id,consumer,state,receipt_key) values((p_job.payload->>'event_id')::uuid,'hq_dw',v_disposition,p_result->>'receipt_key') on conflict(event_id,consumer) do update set state=excluded.state,receipt_key=excluded.receipt_key,updated_at=clock_timestamp() where loxada_merch.outbox_disposition.state<>'applied';
 end if;
end $function$;;
