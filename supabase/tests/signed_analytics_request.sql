begin;
do $$
declare adm record; buyer record; packet jsonb; raw jsonb; q jsonb;blocked boolean:=false;
begin
 select ac.id,ac.auth_id,ac.session_valid_after,ss.id sid into strict adm from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='administrator';
 select ac.auth_id,ss.id sid into strict buyer from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='buyer';
 q:=jsonb_build_object('measure','fulfilled_minor','row','month','column','none','start',current_date-30,'end',current_date,'rank','none','n',10);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',buyer.auth_id,'session_id',buyer.sid,'role','authenticated')::text,true);
 begin perform public.merch_analytics_prepare(q);exception when insufficient_privilege then blocked:=true;end;
 if not blocked then raise exception 'buyer acquired analytics authority';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',adm.auth_id,'session_id',adm.sid,'role','authenticated')::text,true);
 packet:=public.merch_analytics_prepare(q);raw:=(packet->>'raw')::jsonb;
 if raw->>'operation'<>'analytics.query' or raw->>'audience'<>'hq-v3-classroom' or raw->'payload'->>'actor_id'<>adm.id::text or raw->'payload'->'query' is distinct from q or raw->'payload'->>'role'<>'administrator' or (raw->>'expires')::bigint-(raw->>'created')::bigint<>90 then raise exception 'incorrect signed request scope';end if;
 if not exists(select 1 from loxada_merch.analytics_request where id=(packet->>'request_id')::uuid and actor_id=adm.id and query=q and report is null) then raise exception 'request evidence missing';end if;
end$$;
select 'passed: current administrator scope, buyer denial, exact signed request and durable request evidence' result;
rollback;