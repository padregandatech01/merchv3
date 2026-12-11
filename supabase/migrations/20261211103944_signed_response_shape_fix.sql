create or replace function loxada_link.finish_one(p_attempt uuid,p_raw text,p_mac text) returns text
language plpgsql security invoker set search_path=pg_catalog as $$
declare a loxada_link.attempt%rowtype;j loxada_link.job%rowtype;k loxada_link.peer_key%rowtype;e jsonb;r jsonb;v_status text;
begin
 if p_raw is null or octet_length(p_raw)>65536 then raise exception 'bad response'; end if;
 select * into strict a from loxada_link.attempt where id=p_attempt for update;
 select * into strict j from loxada_link.job where id=a.job_id for update;
 select * into strict k from loxada_link.peer_key where key_id=a.key_id and direction='send' and enabled and valid_until>clock_timestamp();
 if not coalesce(loxada_link.matches(loxada_link.secret(k.secret_id),'response',p_raw,p_mac),false) then raise exception 'bad response signature'; end if;
 e:=p_raw::jsonb;
 if jsonb_typeof(e) is distinct from 'object' or (select count(*) from jsonb_object_keys(e))<>9 or e->'v' is distinct from '1'::jsonb or e->>'environment' is distinct from 'classroom' or e->>'sender' is distinct from j.peer or e->>'audience' is distinct from loxada_link.identity() or e->>'key_id' is distinct from k.key_id::text or e->>'nonce' is distinct from a.nonce::text or e->>'operation' is distinct from j.operation or e->>'request_hash' is distinct from encode(a.request_hash,'hex') then raise exception 'response scope mismatch'; end if;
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
