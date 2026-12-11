begin;
do $$
declare adm record;b record;s record;pid uuid;sku uuid;path_value text;denied boolean:=false;
begin
 select ac.auth_id,ss.id sid into strict adm from loxada_merch.account ac join lateral(select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='administrator';
 select ac.auth_id,ss.id sid into strict b from loxada_merch.account ac join lateral(select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='buyer';
 select ac.auth_id,ss.id sid into strict s from loxada_merch.account ac join lateral(select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='wholesale_supplier';
 perform set_config('request.jwt.claims',jsonb_build_object('sub',adm.auth_id,'session_id',adm.sid,'role','authenticated')::text,true);
 pid:=public.merch_command('create_product','{"name":"Rollback photo fixture","category":"Art"}');
 sku:=public.merch_command('create_sku',jsonb_build_object('id',pid,'code','rollback-'||gen_random_uuid(),'variant_label','Standard','rights','fixture'));
 path_value:=sku::text||'/'||gen_random_uuid()::text||'.png';
 if not loxada_merch.media_allowed(path_value,true) or loxada_merch.media_allowed(path_value||'.svg',true) then raise exception 'admin path gate';end if;
 begin perform public.merch_media_command('attach',jsonb_build_object('id',gen_random_uuid(),'sku',sku,'path',path_value,'mime','image/png','alt','fixture','evidence','fixture'));exception when no_data_found then denied:=true;end;
 if not denied then raise exception 'nonexistent storage object accepted';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 if loxada_merch.media_allowed(path_value,true) or loxada_merch.media_allowed(path_value,false) then raise exception 'buyer draft access';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',s.auth_id,'session_id',s.sid,'role','authenticated')::text,true);
 if loxada_merch.media_allowed(path_value,true) or loxada_merch.media_allowed(path_value,false) then raise exception 'supplier media access';end if;
 if not exists(select 1 from storage.buckets where id='merch-product-media' and not public and file_size_limit=768000) then raise exception 'bucket configuration';end if;
end$$;
select 'passed: private bucket, authorized upload path, nonexistent asset rejection, buyer draft and supplier denial' result;
rollback;