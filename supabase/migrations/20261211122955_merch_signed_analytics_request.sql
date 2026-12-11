create table loxada_merch.analytics_request(id uuid primary key,actor_id uuid not null references loxada_merch.account(id),grant_revision timestamptz not null,job_id uuid not null unique references loxada_link.job(id),query jsonb not null,query_hash text not null,created_at timestamptz not null default clock_timestamp(),expires_at timestamptz not null,report jsonb,completed_at timestamptz,check((report is null)=(completed_at is null)));
alter table loxada_merch.analytics_request enable row level security;
revoke all on loxada_merch.analytics_request from public,anon,authenticated,service_role;
update loxada_link.peer_key set capabilities=array_append(capabilities,'analytics.query') where peer='hq-v3-classroom' and direction='send' and enabled and not ('analytics.query'=any(capabilities));
create function public.merch_analytics_prepare(p_query jsonb) returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;k loxada_link.peer_key;jid uuid;rid uuid:=gen_random_uuid();n uuid:=gen_random_uuid();aid uuid;created bigint:=floor(extract(epoch from clock_timestamp()));raw text;payload jsonb;secret_value bytea;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_query) is distinct from 'object' or length(p_query::text)>4000 then raise exception 'invalid query';end if;
 if (select count(*) from loxada_merch.analytics_request where actor_id=a.id and created_at>clock_timestamp()-interval '1 minute')>=10 then raise exception 'query rate limit';end if;
 select * into strict k from loxada_link.peer_key where peer='hq-v3-classroom' and direction='send' and enabled and valid_from<=clock_timestamp() and valid_until>clock_timestamp()+interval '90 seconds' and 'analytics.query'=any(capabilities) order by valid_from desc,key_id limit 1 for share;
 secret_value:=loxada_link.secret(k.secret_id);if secret_value is null then raise exception 'peer unavailable';end if;
 payload:=jsonb_build_object('request_id',rid,'actor_id',a.id,'role','administrator','department','merchandise','grant_revision',a.session_valid_after,'issued',created,'expires',created+90,'query',p_query);
 jid:=loxada_link.enqueue('hq-v3-classroom','analytics.query',rid::text,payload);
 insert into loxada_merch.analytics_request(id,actor_id,grant_revision,job_id,query,query_hash,expires_at) values(rid,a.id,a.session_valid_after,jid,p_query,encode(sha256(convert_to(p_query::text,'UTF8')),'hex'),to_timestamp(created+90));
 raw:=jsonb_build_object('v',1,'environment','classroom','sender',loxada_link.identity(),'audience','hq-v3-classroom','key_id',k.key_id,'operation','analytics.query','nonce',n,'created',created,'expires',created+90,'payload',payload)::text;
 insert into loxada_link.attempt(job_id,key_id,nonce,request_hash,expires_at) values(jid,k.key_id,n,sha256(convert_to(raw,'UTF8')),to_timestamp(created+90)) returning id into aid;
 update loxada_link.job set state='inflight',attempts=1,lease_until=clock_timestamp()+interval '100 seconds',next_at=clock_timestamp()+interval '100 seconds' where id=jid;
 return jsonb_build_object('request_id',rid,'attempt_id',aid,'peer','hq-v3-classroom','raw',raw,'mac',loxada_link.mac(secret_value,'request',raw));
end$$;
create function public.merch_analytics_finish(p_request uuid,p_attempt uuid,p_raw text,p_mac text) returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;r loxada_merch.analytics_request;result_status text;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select * into strict r from loxada_merch.analytics_request where id=p_request and actor_id=a.id and grant_revision=a.session_valid_after for update;
 if r.expires_at<=clock_timestamp() or not exists(select 1 from loxada_link.attempt where id=p_attempt and job_id=r.job_id) then raise exception 'analytics assertion expired';end if;
 result_status:=loxada_link.finish_one(p_attempt,p_raw,p_mac);
 if result_status<>'done' then return jsonb_build_object('status','unavailable');end if;
 select * into strict r from loxada_merch.analytics_request where id=p_request;
 return jsonb_build_object('status','accepted','report',r.report);
end$$;
revoke all on function public.merch_analytics_prepare(jsonb),public.merch_analytics_finish(uuid,uuid,text,text) from public,anon,service_role;
grant execute on function public.merch_analytics_prepare(jsonb),public.merch_analytics_finish(uuid,uuid,text,text) to authenticated;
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
 if p_job.operation='warehouse.event' then
  if p_result->>'event_id' is distinct from p_job.payload->>'event_id' or coalesce(p_result->>'receipt_key','')='' then raise exception 'event response mismatch';end if;
  v_disposition:=case when v_status='accepted' then 'applied' when v_status='staged' then 'staged' else 'quarantined' end;
  insert into loxada_merch.outbox_disposition(event_id,consumer,state,receipt_key) values((p_job.payload->>'event_id')::uuid,'hq_dw',v_disposition,p_result->>'receipt_key') on conflict(event_id,consumer) do update set state=excluded.state,receipt_key=excluded.receipt_key,updated_at=clock_timestamp() where loxada_merch.outbox_disposition.state<>'applied';
 end if;
end $function$;
CREATE OR REPLACE FUNCTION loxada_link.prepare_one()
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare j loxada_link.job%rowtype;k loxada_link.peer_key%rowtype; v_secret bytea; n uuid:=gen_random_uuid(); aid uuid; created bigint:=floor(extract(epoch from clock_timestamp())); raw text;
begin
 update loxada_link.job set state='review',last_status='retry_limit',lease_until=null where state in ('pending','inflight') and attempts>=8 and (lease_until is null or lease_until<=clock_timestamp());
 update loxada_link.job set state='review',last_status='query_expired',lease_until=null where operation='analytics.query' and state in ('pending','inflight') and (lease_until is null or lease_until<=clock_timestamp());
 select * into j from loxada_link.job where operation<>'analytics.query' and state in ('pending','inflight') and next_at<=clock_timestamp() and (lease_until is null or lease_until<=clock_timestamp()) and attempts<8 order by next_at,id for update skip locked limit 1;
 if not found then return null; end if;
 select * into k from loxada_link.peer_key where direction='send' and peer=j.peer and enabled and valid_from<=clock_timestamp() and valid_until>clock_timestamp()+interval '90 seconds' and j.operation=any(capabilities) order by valid_from desc,key_id limit 1 for share;
 if not found then update loxada_link.job set state='review',last_status='key_unavailable',lease_until=null where id=j.id;return null;end if;
 v_secret:=loxada_link.secret(k.secret_id);
 if v_secret is null then raise exception 'secret unavailable'; end if;
 raw:=jsonb_build_object('v',1,'environment','classroom','sender',loxada_link.identity(),'audience',j.peer,'key_id',k.key_id,'operation',j.operation,'nonce',n,'created',created,'expires',created+90,'payload',j.payload)::text;
 insert into loxada_link.attempt(job_id,key_id,nonce,request_hash,expires_at) values(j.id,k.key_id,n,sha256(convert_to(raw,'UTF8')),to_timestamp(created+90)) returning id into aid;
 update loxada_link.job set state='inflight',attempts=attempts+1,lease_until=clock_timestamp()+interval '100 seconds',next_at=clock_timestamp()+interval '100 seconds' where id=j.id;
 return jsonb_build_object('attempt_id',aid,'peer',j.peer,'raw',raw,'mac',loxada_link.mac(v_secret,'request',raw));
end $function$;;
