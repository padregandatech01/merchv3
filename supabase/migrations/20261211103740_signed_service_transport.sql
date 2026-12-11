-- V3 signed application-envelope RPC protocol, not RFC 9421 wire-format compliance.
-- No pg_net, no Vercel bypass, no service_role credential. Owner provisions keys in Vault.
create schema loxada_link;
revoke all on schema loxada_link from public,anon,authenticated,service_role;
grant usage on schema loxada_link to anon,authenticated;
create table loxada_link.local_identity (
 singleton boolean primary key default true check(singleton), namespace text not null unique, environment text not null check(environment='classroom')
);
insert into loxada_link.local_identity(namespace,environment) values('merch-v3-classroom','classroom');
create table loxada_link.peer_key (
 key_id uuid primary key default gen_random_uuid(), peer text not null, direction text not null check(direction in ('send','receive')),
 secret_id uuid not null, capabilities text[] not null check(cardinality(capabilities)>0), enabled boolean not null default false,
 valid_from timestamptz not null default clock_timestamp(), valid_until timestamptz not null,
 check(peer in ('hq-v3-classroom','manga-v3-classroom','anime-v3-classroom','merch-v3-classroom')),check(valid_until>valid_from)
);
create table loxada_link.receipt (
 peer text not null, nonce uuid not null, key_id uuid not null references loxada_link.peer_key, operation text not null,
 request_hash bytea not null, received_at timestamptz not null default clock_timestamp(), outcome text not null default 'processing',
 primary key(peer,nonce)
);
create table loxada_link.job (
 id uuid primary key default gen_random_uuid(),peer text not null,operation text not null,effect_key text not null,payload jsonb not null,
 state text not null default 'pending' check(state in ('pending','inflight','done','review')),
 attempts integer not null default 0 check(attempts>=0),next_at timestamptz not null default clock_timestamp(),lease_until timestamptz,
 created_at timestamptz not null default clock_timestamp(),finished_at timestamptz,last_status text,
 unique(peer,operation,effect_key),check(jsonb_typeof(payload)='object'),check(octet_length(payload::text)<=32768)
);
create index pending_job on loxada_link.job(next_at,id) where state in ('pending','inflight');
create table loxada_link.attempt (
 id uuid primary key default gen_random_uuid(),job_id uuid not null references loxada_link.job,
 key_id uuid not null references loxada_link.peer_key,nonce uuid not null unique,request_hash bytea not null,
 created_at timestamptz not null default clock_timestamp(),expires_at timestamptz not null,
 response_hash bytea,completed_at timestamptz
);
create table loxada_link.rejection (
 id bigint generated always as identity primary key,peer text not null,operation text not null,nonce uuid not null,
 reason text not null,recorded_at timestamptz not null default clock_timestamp()
);
create function loxada_link.identity() returns text language sql stable security invoker set search_path=pg_catalog as $$select namespace from loxada_link.local_identity$$;
create function loxada_link.secret(p_id uuid) returns bytea language sql stable security invoker set search_path=pg_catalog as $$
 select decode(decrypted_secret,'hex') from vault.decrypted_secrets where id=p_id and decrypted_secret ~ '^[0-9a-f]{64}$'
$$;
create function loxada_link.mac(p_key bytea,p_kind text,p_raw text) returns text language sql immutable strict security invoker set search_path=pg_catalog as $$
 select encode(extensions.hmac(convert_to('loxada-exchange-v1:'||p_kind||':'||p_raw,'UTF8'),p_key,'sha256'),'hex')
$$;
-- Blind both MACs using a fresh random key to avoid comparing an attacker-controlled prefix directly.
create function loxada_link.matches(p_key bytea,p_kind text,p_raw text,p_mac text) returns boolean
language plpgsql volatile security invoker set search_path=pg_catalog as $$
declare blind bytea:=extensions.gen_random_bytes(32); expected text;
begin
 if p_key is null or p_mac is null or p_mac !~ '^[0-9a-f]{64}$' then return false; end if;
 expected:=loxada_link.mac(p_key,p_kind,p_raw);
 return extensions.hmac(convert_to(expected,'UTF8'),blind,'sha256')=extensions.hmac(convert_to(p_mac,'UTF8'),blind,'sha256');
end $$;
create function loxada_link.require_operator() returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a uuid;
begin
 select id into a from loxada_merch.account where auth_id=loxada_enrollment.subject() and active and role='administrator' for update;
 if a is null then raise exception 'not authorized' using errcode='42501'; end if;
 return a;
end $$;
-- Concrete local dispatch only. Department and operation checked again in handlers.
create function loxada_link.dispatch(p_peer text,p_operation text,p_payload jsonb) returns jsonb
language plpgsql security invoker set search_path=pg_catalog as $$
begin
 if p_operation='ping' and p_payload='{}'::jsonb then return jsonb_build_object('status','accepted','peer',loxada_link.identity()); end if;
 raise exception 'operation unavailable' using errcode='22023';
end $$;
create function loxada_link.receive(p_raw text,p_mac text) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare e jsonb; k loxada_link.peer_key%rowtype; v_secret bytea; n uuid; created bigint; expires bigint; now_s bigint:=floor(extract(epoch from clock_timestamp())); v_outcome jsonb; response_raw text;
begin
 if p_raw is null or octet_length(p_raw)>65536 or p_mac is null or length(p_mac)<>64 then raise exception 'invalid service request' using errcode='42501'; end if;
 begin
  e:=p_raw::jsonb;
  if jsonb_typeof(e) is distinct from 'object' or (select count(*) from jsonb_object_keys(e))<>10 or not(e ?& array['v','environment','sender','audience','key_id','operation','nonce','created','expires','payload']) or e->'v' is distinct from '1'::jsonb or e->>'environment' is distinct from 'classroom' or e->>'audience' is distinct from loxada_link.identity() or jsonb_typeof(e->'payload') is distinct from 'object' then raise exception 'bad envelope'; end if;
  n:=(e->>'nonce')::uuid; created:=(e->>'created')::bigint; expires:=(e->>'expires')::bigint;
  if n is null or created is null or expires is null or expires-created<>90 or created>now_s+15 or expires<=now_s then raise exception 'bad timestamp'; end if;
  select * into strict k from loxada_link.peer_key where key_id=(e->>'key_id')::uuid and peer=e->>'sender' and peer<>loxada_link.identity() and direction='receive' and enabled and valid_from<=clock_timestamp() and valid_until>clock_timestamp() and e->>'operation'=any(capabilities) for share;
  v_secret:=loxada_link.secret(k.secret_id);
  if not coalesce(loxada_link.matches(v_secret,'request',p_raw,p_mac),false) then raise exception 'bad mac'; end if;
 exception when others then raise exception 'invalid service request' using errcode='42501';
 end;
 insert into loxada_link.receipt(peer,nonce,key_id,operation,request_hash) values(k.peer,n,k.key_id,e->>'operation',sha256(convert_to(p_raw,'UTF8'))) on conflict do nothing;
 if not found then raise exception 'replayed service request' using errcode='42501'; end if;
 begin
  v_outcome:=loxada_link.dispatch(k.peer,e->>'operation',e->'payload');
  if jsonb_typeof(v_outcome) is distinct from 'object' or coalesce(v_outcome->>'status','') not in ('accepted','staged','rejected') then raise exception 'invalid handler response'; end if;
 exception when others then
  -- Keep evidence but never expose SQL exception internals or raw personal data to peer.
  insert into loxada_link.rejection(peer,operation,nonce,reason) values(k.peer,e->>'operation',n,sqlstate);
  v_outcome:='{"status":"rejected"}'::jsonb;
 end;
 update loxada_link.receipt set outcome=v_outcome->>'status' where peer=k.peer and nonce=n;
 response_raw:=jsonb_build_object('v',1,'environment','classroom','sender',loxada_link.identity(),'audience',k.peer,'key_id',k.key_id,'nonce',n,'operation',e->>'operation','request_hash',encode(sha256(convert_to(p_raw,'UTF8')),'hex'),'result',v_outcome)::text;
 return jsonb_build_object('raw',response_raw,'mac',loxada_link.mac(v_secret,'response',response_raw));
end $$;
create function loxada_link.enqueue(p_peer text,p_operation text,p_effect text,p_payload jsonb) returns uuid
language plpgsql security invoker set search_path=pg_catalog as $$
declare j loxada_link.job%rowtype; jid uuid;
begin
 if not exists(select 1 from loxada_link.peer_key where peer=p_peer and direction='send' and enabled and valid_from<=clock_timestamp() and valid_until>clock_timestamp() and p_operation=any(capabilities)) then raise exception 'peer capability unavailable'; end if;
 insert into loxada_link.job(peer,operation,effect_key,payload) values(p_peer,p_operation,p_effect,p_payload) on conflict(peer,operation,effect_key) do nothing returning id into jid;
 if jid is not null then return jid; end if;
 select * into strict j from loxada_link.job where peer=p_peer and operation=p_operation and effect_key=p_effect;
 if j.payload is distinct from p_payload then raise exception 'job effect conflict'; end if;
 return j.id;
end $$;
create function loxada_link.prepare_one() returns jsonb
language plpgsql security invoker set search_path=pg_catalog as $$
declare j loxada_link.job%rowtype;k loxada_link.peer_key%rowtype; v_secret bytea; n uuid:=gen_random_uuid(); aid uuid; created bigint:=floor(extract(epoch from clock_timestamp())); raw text;
begin
 update loxada_link.job set state='review',last_status='retry_limit',lease_until=null where state in ('pending','inflight') and attempts>=8 and (lease_until is null or lease_until<=clock_timestamp());
 select * into j from loxada_link.job where state in ('pending','inflight') and next_at<=clock_timestamp() and (lease_until is null or lease_until<=clock_timestamp()) and attempts<8 order by next_at,id for update skip locked limit 1;
 if not found then return null; end if;
 select * into k from loxada_link.peer_key where direction='send' and peer=j.peer and enabled and valid_from<=clock_timestamp() and valid_until>clock_timestamp()+interval '90 seconds' and j.operation=any(capabilities) order by valid_from desc,key_id limit 1 for share;
 if not found then update loxada_link.job set state='review',last_status='key_unavailable',lease_until=null where id=j.id;return null;end if;
 v_secret:=loxada_link.secret(k.secret_id);
 if v_secret is null then raise exception 'secret unavailable'; end if;
 raw:=jsonb_build_object('v',1,'environment','classroom','sender',loxada_link.identity(),'audience',j.peer,'key_id',k.key_id,'operation',j.operation,'nonce',n,'created',created,'expires',created+90,'payload',j.payload)::text;
 insert into loxada_link.attempt(job_id,key_id,nonce,request_hash,expires_at) values(j.id,k.key_id,n,sha256(convert_to(raw,'UTF8')),to_timestamp(created+90)) returning id into aid;
 update loxada_link.job set state='inflight',attempts=attempts+1,lease_until=clock_timestamp()+interval '100 seconds',next_at=clock_timestamp()+interval '100 seconds' where id=j.id;
 return jsonb_build_object('attempt_id',aid,'peer',j.peer,'raw',raw,'mac',loxada_link.mac(v_secret,'request',raw));
end $$;
create function loxada_link.on_result(p_job loxada_link.job,p_result jsonb) returns void language plpgsql security invoker set search_path=pg_catalog as $$
begin
 if p_job.operation='ping' and p_result->>'status'='accepted' and p_result->>'peer' is distinct from p_job.peer then raise exception 'peer response mismatch'; end if;
end $$;
create function loxada_link.finish_one(p_attempt uuid,p_raw text,p_mac text) returns text
language plpgsql security invoker set search_path=pg_catalog as $$
declare a loxada_link.attempt%rowtype;j loxada_link.job%rowtype;k loxada_link.peer_key%rowtype;e jsonb;r jsonb;v_status text;
begin
 if p_raw is null or octet_length(p_raw)>65536 then raise exception 'bad response'; end if;
 select * into strict a from loxada_link.attempt where id=p_attempt for update;
 select * into strict j from loxada_link.job where id=a.job_id for update;
 select * into strict k from loxada_link.peer_key where key_id=a.key_id and direction='send' and enabled and valid_until>clock_timestamp();
 if not coalesce(loxada_link.matches(loxada_link.secret(k.secret_id),'response',p_raw,p_mac),false) then raise exception 'bad response signature'; end if;
 e:=p_raw::jsonb;
 if jsonb_typeof(e) is distinct from 'object' or (select count(*) from jsonb_object_keys(e))<>10 or e->'v' is distinct from '1'::jsonb or e->>'environment' is distinct from 'classroom' or e->>'sender' is distinct from j.peer or e->>'audience' is distinct from loxada_link.identity() or e->>'key_id' is distinct from k.key_id::text or e->>'nonce' is distinct from a.nonce::text or e->>'operation' is distinct from j.operation or e->>'request_hash' is distinct from encode(a.request_hash,'hex') then raise exception 'response scope mismatch'; end if;
 if a.completed_at is not null then if a.response_hash is distinct from sha256(convert_to(p_raw,'UTF8')) then raise exception 'conflicting response replay'; end if; return j.state; end if;
 if j.state<>'inflight' or j.lease_until<=clock_timestamp() or a.expires_at+interval '10 seconds'<=clock_timestamp() or exists(select 1 from loxada_link.attempt x where x.job_id=j.id and x.created_at>a.created_at) then raise exception 'stale attempt'; end if;
 r:=e->'result';v_status:=r->>'status';
 if coalesce(v_status,'') not in ('accepted','staged','rejected') then raise exception 'invalid response result'; end if;
 perform loxada_link.on_result(j,r);
 update loxada_link.attempt set response_hash=sha256(convert_to(p_raw,'UTF8')),completed_at=clock_timestamp() where id=a.id;
 update loxada_link.job set state=case when v_status='accepted' then 'done' when v_status='rejected' then 'review' else 'pending' end,
 last_status=v_status,lease_until=null,next_at=clock_timestamp()+make_interval(secs=>least(300,5*(2^least(j.attempts,6))::int)),finished_at=case when v_status in ('accepted','rejected') then clock_timestamp() end where id=j.id returning state into v_status;
 return v_status;
end $$;
create function loxada_link.operator_ping(p_peer text) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
begin perform loxada_link.require_operator();return loxada_link.enqueue(p_peer,'ping',gen_random_uuid()::text,'{}');end $$;
create function loxada_link.operator_prepare() returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
begin perform loxada_link.require_operator();return loxada_link.prepare_one();end $$;
create function loxada_link.operator_finish(p_attempt uuid,p_raw text,p_mac text) returns text language plpgsql security definer set search_path=pg_catalog as $$
begin perform loxada_link.require_operator();return loxada_link.finish_one(p_attempt,p_raw,p_mac);end $$;
create function loxada_link.operator_status() returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
begin
 perform loxada_link.require_operator();
 return jsonb_build_object('peers',coalesce((select jsonb_agg(to_jsonb(t) order by peer) from (select distinct peer from loxada_link.peer_key where direction='send' and enabled and valid_from<=clock_timestamp() and valid_until>clock_timestamp())t),'[]'::jsonb),'jobs',coalesce((select jsonb_agg(to_jsonb(t) order by created_at desc) from (select id,peer,operation,state,attempts,last_status,created_at,next_at from loxada_link.job order by created_at desc limit 30)t),'[]'::jsonb));
end $$;
create function public.loxada_exchange_v1(p_raw text,p_mac text) returns jsonb language sql security invoker set search_path=pg_catalog as $$select loxada_link.receive(p_raw,p_mac)$$;
create function public.integration_ping(p_peer text) returns uuid language sql security invoker set search_path=pg_catalog as $$select loxada_link.operator_ping(p_peer)$$;
create function public.integration_prepare() returns jsonb language sql security invoker set search_path=pg_catalog as $$select loxada_link.operator_prepare()$$;
create function public.integration_finish(p_attempt uuid,p_raw text,p_mac text) returns text language sql security invoker set search_path=pg_catalog as $$select loxada_link.operator_finish(p_attempt,p_raw,p_mac)$$;
create function public.integration_status() returns jsonb language sql security invoker set search_path=pg_catalog as $$select loxada_link.operator_status()$$;
do $$ declare t record;begin for t in select tablename from pg_tables where schemaname='loxada_link' loop execute format('alter table loxada_link.%I enable row level security',t.tablename);end loop;end $$;
revoke all on all tables in schema loxada_link from public,anon,authenticated,service_role;
revoke all on all sequences in schema loxada_link from public,anon,authenticated,service_role;
revoke all on all functions in schema loxada_link from public,anon,authenticated,service_role;
revoke all on function public.loxada_exchange_v1(text,text),public.integration_ping(text),public.integration_prepare(),public.integration_finish(uuid,text,text),public.integration_status() from public,anon,authenticated,service_role;
grant execute on function loxada_link.receive(text,text),public.loxada_exchange_v1(text,text) to anon;
grant execute on function loxada_link.operator_ping(text),loxada_link.operator_prepare(),loxada_link.operator_finish(uuid,text,text),loxada_link.operator_status(),public.integration_ping(text),public.integration_prepare(),public.integration_finish(uuid,text,text),public.integration_status() to authenticated;
notify pgrst,'reload schema';
