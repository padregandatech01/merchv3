begin;
do $$
declare adm record;d date;rid uuid:=gen_random_uuid();r loxada_merch.period_revision;blocked boolean:=false;
begin
 select ac.auth_id,ss.id sid into strict adm from loxada_merch.account ac join lateral(select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='administrator';
 d:=(clock_timestamp() at time zone 'Asia/Manila')::date-10;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',adm.auth_id,'session_id',adm.sid,'role','authenticated')::text,true);
 begin
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload,occurred_at,recorded_at) values('stock.movement.recorded','stock_movement',gen_random_uuid(),'rollback-orphan:'||gen_random_uuid(),jsonb_build_object('currency','PHP','movement_kind','receipt','quantity','5','sku_id',gen_random_uuid()::text,'source_record_key',gen_random_uuid()::text,'unit','each'),d::timestamp at time zone 'Asia/Manila',d::timestamp at time zone 'Asia/Manila');
 perform public.merch_capture_period(d,d+1,rid);
 exception when check_violation then blocked:=true;
 end;
 if not blocked or exists(select 1 from loxada_merch.period_revision where id=rid) then raise exception 'orphan snapshot not rejected';end if;
 if (public.merch_source_evidence_status()->>'complete')::boolean is distinct from true then raise exception 'unexpected source mismatch';end if;
 perform public.merch_capture_period(d,d+1,rid);
 select * into strict r from loxada_merch.period_revision where id=rid;
 if r.manifest->>'event_count'<>'0' or public.merch_capture_period(d,d+1,rid)<>rid or not exists(select 1 from loxada_link.job j where j.id=r.job_id and j.operation='warehouse.period' and j.payload=r.manifest) then raise exception 'clean period or replay mismatch';end if;
end$$;
select 'passed: orphan prevents snapshot; clean completed empty interval captured and replayed' result;
rollback;