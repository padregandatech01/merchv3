CREATE OR REPLACE FUNCTION public.merch_capture_period(p_start date, p_end_exclusive date, p_key uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;cap timestamptz:=date_trunc('milliseconds',clock_timestamp());n integer;fp text;members uuid[];manifest jsonb;jid uuid;r loxada_merch.period_revision;integrity_ok boolean;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if p_start is null or p_end_exclusive is null or p_key is null or p_end_exclusive<=p_start or p_end_exclusive-p_start>1097 or p_end_exclusive>(cap at time zone 'Asia/Manila')::date then raise exception 'select completed calendar days';end if;
 select * into r from loxada_merch.period_revision where id=p_key for update;
 if found then if (r.period_start,r.period_end) is distinct from (p_start,p_end_exclusive) then raise exception 'revision key conflict';end if;return r.id;end if;
 -- Snapshot all committed events in the source interval, including those not delivered or applied yet.
 select (loxada_merch.source_evidence_audit()->>'complete')::boolean,count(*)::integer,array_agg(event_id order by event_id),encode(sha256(convert_to(coalesce(string_agg(event_id::text||':'||event_type||':'||encode(sha256(convert_to(payload::text,'UTF8')),'hex')||':'||to_char(occurred_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')||':'||to_char(recorded_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),E'\n' order by event_id),''),'UTF8')),'hex') into integrity_ok,n,members,fp
 from (select * from loxada_merch.outbox where (occurred_at at time zone 'Asia/Manila')::date>=p_start and (occurred_at at time zone 'Asia/Manila')::date<p_end_exclusive and recorded_at<=cap order by event_id limit 10001) candidates;
 if integrity_ok is distinct from true then raise exception 'source evidence mismatch' using errcode='23514';end if;
 if n>10000 then raise exception 'narrow period to at most 10000 events';end if;
 manifest:=jsonb_build_object('revision_id',p_key,'start',p_start,'end_exclusive',p_end_exclusive,'captured_at',cap,'event_count',n,'fingerprint',fp);
 jid:=loxada_link.enqueue('hq-v3-classroom','warehouse.period',p_key::text,manifest);
 insert into loxada_merch.period_revision(id,period_start,period_end,captured_at,manifest,job_id) values(p_key,p_start,p_end_exclusive,cap,manifest,jid);
 insert into loxada_merch.period_revision_member select p_key,unnest(members);
 return p_key;
end$function$
;
