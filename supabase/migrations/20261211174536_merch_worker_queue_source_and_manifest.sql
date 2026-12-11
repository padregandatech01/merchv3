CREATE OR REPLACE PROCEDURE loxada_link.run_peer_worker()
 LANGUAGE plpgsql
AS $procedure$
declare p jsonb;r loxada_http_private.http_response;receipt jsonb;k text;result_state text;err text;aid uuid;i integer;target constant text:='hq-v3-classroom';url constant text:='https://zoaubnvmlsqkbtuzpuci.supabase.co/rest/v1/rpc/loxada_exchange_v1';
begin
 perform pg_catalog.set_config('search_path','pg_catalog',false);
 if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') or loxada_link.identity()<>'merch-v3-classroom' then raise exception 'wrong source environment';end if;
 if pg_catalog.has_schema_privilege('anon','loxada_http_private','USAGE') or pg_catalog.has_schema_privilege('authenticated','loxada_http_private','USAGE') or pg_catalog.has_schema_privilege('service_role','loxada_http_private','USAGE') then raise exception 'network schema not private';end if;
 select publishable_key into k from loxada_link.worker_peer_config where peer=target and enabled;
 if k is null then return;end if;
 perform loxada_http_private.http_reset_curlopt();
 if not loxada_http_private.http_set_curlopt('CURLOPT_TIMEOUT_MS','6000') or not loxada_http_private.http_set_curlopt('CURLOPT_CONNECTTIMEOUT_MS','3000') or not loxada_http_private.http_set_curlopt('CURLOPT_SSL_VERIFYPEER','1') or not loxada_http_private.http_set_curlopt('CURLOPT_SSL_VERIFYHOST','2') then raise exception 'HTTP transport settings unavailable';end if;
 perform loxada_link.queue_outbox(12);
 perform loxada_link.queue_manifest();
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
end$procedure$;;
