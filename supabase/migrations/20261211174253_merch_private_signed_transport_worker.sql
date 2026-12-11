-- Owner-only transport worker for already authorized durable jobs. No business approvals are generated here.
create table loxada_link.worker_peer_config(peer text primary key check(peer='hq-v3-classroom'),publishable_key text not null check(publishable_key ~ '^sb_publishable_[A-Za-z0-9_-]+$'),enabled boolean not null default false,configured_at timestamptz not null default clock_timestamp());
create table loxada_link.worker_attempt(attempt_id uuid primary key references loxada_link.attempt(id),started_at timestamptz not null default clock_timestamp(),finished_at timestamptz,outcome text not null default 'prepared' check(outcome in('prepared','done','pending','review','transport_error')),error_state text);
alter table loxada_link.worker_peer_config enable row level security;
alter table loxada_link.worker_attempt enable row level security;
revoke all on loxada_link.worker_peer_config,loxada_link.worker_attempt from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION loxada_link.prepare_peer(p_peer text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare j loxada_link.job%rowtype;k loxada_link.peer_key%rowtype; v_secret bytea; n uuid:=gen_random_uuid(); aid uuid; created bigint:=floor(extract(epoch from clock_timestamp())); raw text;
begin
 update loxada_link.job set state='review',last_status='retry_limit',lease_until=null where peer=p_peer and state in ('pending','inflight') and attempts>=8 and (lease_until is null or lease_until<=clock_timestamp());
 update loxada_link.job set state='review',last_status='query_expired',lease_until=null where peer=p_peer and operation='analytics.query' and state in ('pending','inflight') and (lease_until is null or lease_until<=clock_timestamp());
 select * into j from loxada_link.job where peer=p_peer and operation<>'analytics.query' and state in ('pending','inflight') and next_at<=clock_timestamp() and (lease_until is null or lease_until<=clock_timestamp()) and attempts<8 order by next_at,id for update skip locked limit 1;
 if not found then return null; end if;
 select * into k from loxada_link.peer_key where direction='send' and peer=j.peer and enabled and valid_from<=clock_timestamp() and valid_until>clock_timestamp()+interval '90 seconds' and j.operation=any(capabilities) order by valid_from desc,key_id limit 1 for share;
 if not found then update loxada_link.job set state='review',last_status='key_unavailable',lease_until=null where id=j.id;return null;end if;
 v_secret:=loxada_link.secret(k.secret_id);
 if v_secret is null then raise exception 'secret unavailable'; end if;
 raw:=jsonb_build_object('v',1,'environment','classroom','sender',loxada_link.identity(),'audience',j.peer,'key_id',k.key_id,'operation',j.operation,'nonce',n,'created',created,'expires',created+90,'payload',j.payload)::text;
 insert into loxada_link.attempt(job_id,key_id,nonce,request_hash,expires_at) values(j.id,k.key_id,n,sha256(convert_to(raw,'UTF8')),to_timestamp(created+90)) returning id into aid;
 update loxada_link.job set state='inflight',attempts=attempts+1,lease_until=clock_timestamp()+interval '100 seconds',next_at=clock_timestamp()+interval '100 seconds' where id=j.id;
 return jsonb_build_object('attempt_id',aid,'peer',j.peer,'raw',raw,'mac',loxada_link.mac(v_secret,'request',raw));
end $function$;
revoke all on function loxada_link.prepare_peer(text) from public,anon,authenticated,service_role;
create procedure loxada_link.run_peer_worker()
language plpgsql
as $$
declare p jsonb;r loxada_http_private.http_response;receipt jsonb;k text;result_state text;err text;aid uuid;i integer;target constant text:='hq-v3-classroom';url constant text:='https://zoaubnvmlsqkbtuzpuci.supabase.co/rest/v1/rpc/loxada_exchange_v1';
begin
 perform pg_catalog.set_config('search_path','pg_catalog',false);
 if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') or loxada_link.identity()<>'merch-v3-classroom' then raise exception 'wrong source environment';end if;
 if pg_catalog.has_schema_privilege('anon','loxada_http_private','USAGE') or pg_catalog.has_schema_privilege('authenticated','loxada_http_private','USAGE') or pg_catalog.has_schema_privilege('service_role','loxada_http_private','USAGE') then raise exception 'network schema not private';end if;
 select publishable_key into k from loxada_link.worker_peer_config where peer=target and enabled;
 if k is null then return;end if;
 perform loxada_http_private.http_reset_curlopt();
 if not loxada_http_private.http_set_curlopt('CURLOPT_TIMEOUT_MS','6000') or not loxada_http_private.http_set_curlopt('CURLOPT_CONNECTTIMEOUT_MS','3000') or not loxada_http_private.http_set_curlopt('CURLOPT_SSL_VERIFYPEER','1') or not loxada_http_private.http_set_curlopt('CURLOPT_SSL_VERIFYHOST','2') then raise exception 'HTTP transport settings unavailable';end if;
 for i in 1..3 loop
  p:=loxada_link.prepare_peer(target);if p is null then exit;end if;
  aid:=(p->>'attempt_id')::uuid;
  insert into loxada_link.worker_attempt(attempt_id) values(aid);
  commit; -- no business/job row locks during HTTP
  result_state:='transport_error';err:=null;
  begin
   if p->>'peer' is distinct from target or pg_catalog.octet_length(p->>'raw')>65536 or coalesce(p->>'mac','') !~ '^[a-f0-9]{64}$' then raise exception 'invalid prepared packet';end if;
   select * into r from loxada_http_private.http(row('POST',url,array[loxada_http_private.http_header('apikey',k),loxada_http_private.http_header('Accept','application/json')],'application/json',pg_catalog.jsonb_build_object('p_raw',p->>'raw','p_mac',p->>'mac')::text)::loxada_http_private.http_request);
   if r.status<>200 or r.content is null or pg_catalog.octet_length(r.content)>150000 then raise exception 'invalid transport response';end if;
   receipt:=r.content::jsonb;
   if jsonb_typeof(receipt) is distinct from 'object' or pg_catalog.octet_length(receipt->>'raw')>65536 or coalesce(receipt->>'mac','') !~ '^[a-f0-9]{64}$' then raise exception 'invalid receipt';end if;
   result_state:=loxada_link.finish_one(aid,receipt->>'raw',receipt->>'mac');
  exception when others then
   get stacked diagnostics err=returned_sqlstate;
   result_state:='transport_error';
  end;
  update loxada_link.worker_attempt set finished_at=clock_timestamp(),outcome=result_state,error_state=err where attempt_id=aid;
  commit;
 end loop;
 -- Recover old telemetry without deleting durable integration jobs or attempts.
 delete from loxada_link.worker_attempt where attempt_id in(select attempt_id from loxada_link.worker_attempt where started_at<clock_timestamp()-interval '14 days' order by started_at limit 500);
end$$;
revoke all on procedure loxada_link.run_peer_worker() from public,anon,authenticated,service_role;;
