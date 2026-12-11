begin;
do $$
declare w record;c record;b record;d date:=(clock_timestamp() at time zone 'Asia/Manila')::date-1;v jsonb;blocked boolean:=false;
begin
 select ac.auth_id,ss.id sid into strict w from loxada_merch.account ac join lateral(select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='wholesale_supplier';
 select ac.auth_id,ss.id sid into strict c from loxada_merch.account ac join lateral(select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='commission_supplier';
 select ac.auth_id,ss.id sid into strict b from loxada_merch.account ac join lateral(select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='buyer';
 perform set_config('request.jwt.claims',jsonb_build_object('sub',w.auth_id,'session_id',w.sid,'role','authenticated')::text,true);
 v:=public.merch_supplier_performance(d-13,d);if v->>'scope'<>'own supplier operational records' or jsonb_typeof(v->'skus')<>'array' or v->>'comparison_midpoint' is null then raise exception 'wholesale report shape';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',c.auth_id,'session_id',c.sid,'role','authenticated')::text,true);
 v:=public.merch_supplier_performance(d-13,d);if v->>'scope'<>'own supplier operational records' or jsonb_typeof(v->'settlement')<>'object' then raise exception 'commission report shape';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 begin perform public.merch_supplier_performance(d-13,d);exception when insufficient_privilege then blocked:=true;end;
 if not blocked then raise exception 'buyer allowed';end if;
end$$;
select 'passed: both supplier report projections and buyer denial; no persistent test data' result;
rollback;