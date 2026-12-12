begin;
do $$
declare admin record; buyer record;pid uuid;s1 uuid;s2 uuid;res jsonb;
begin
 select ac.id,ac.auth_id,ss.id sid into strict admin from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='administrator';
 select ac.id,ac.auth_id,ss.id sid into strict buyer from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='buyer';
 perform set_config('request.jwt.claims',jsonb_build_object('sub',admin.auth_id,'session_id',admin.sid,'role','authenticated')::text,true);
 pid:=public.merch_command('create_product',jsonb_build_object('name','Original shirt','category','Clothing','franchise','Original universe'));
 s1:=public.merch_command('create_sku',jsonb_build_object('id',pid,'code','rollback-'||gen_random_uuid(),'variant_label','Small black','size_label','S','rights','fixture'));
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),s1,'Rollback fixture only','Rollback-only rights evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',(select id from loxada_merch.account where role='administrator' limit 1));
 s2:=public.merch_command('create_sku',jsonb_build_object('id',pid,'code','rollback-'||gen_random_uuid(),'variant_label','Medium black','size_label','M','rights','fixture'));
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),s2,'Rollback fixture only','Rollback-only rights evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',(select id from loxada_merch.account where role='administrator' limit 1));
 insert into loxada_merch.stock(sku_id,on_hand) values(s1,2),(s2,2);
 -- SQL-only reviewed media fixture; rolled back; not a real upload or storage-byte assertion.
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at)
 select mid,s1,s1::text||'/'||mid::text||'.png','SQL fixture','image/png','Rollback-only media readiness fixture',(select id from loxada_merch.account where role='administrator' limit 1),clock_timestamp() from (select gen_random_uuid() mid) f;
 perform public.merch_command('record_product_specification',jsonb_build_object('id',s1,'key',gen_random_uuid(),'specifications','Rollback reviewed variant specification','measurements','20 x 30 cm','evidence','Rollback review of exact variant'));
 perform public.merch_command('publish_offer',jsonb_build_object('id',s1,'cost',10000));
 -- SQL-only reviewed media fixture; rolled back; not a real upload or storage-byte assertion.
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at)
 select mid,s2,s2::text||'/'||mid::text||'.png','SQL fixture','image/png','Rollback-only media readiness fixture',(select id from loxada_merch.account where role='administrator' limit 1),clock_timestamp() from (select gen_random_uuid() mid) f;
 perform public.merch_command('record_product_specification',jsonb_build_object('id',s2,'key',gen_random_uuid(),'specifications','Rollback reviewed variant specification','measurements','20 x 30 cm','evidence','Rollback review of exact variant'));
 perform public.merch_command('publish_offer',jsonb_build_object('id',s2,'cost',20000));
 perform set_config('request.jwt.claims',jsonb_build_object('sub',buyer.auth_id,'session_id',buyer.sid,'role','authenticated')::text,true);
 res:=public.merch_catalog_v2('','Clothing',null,15000,null,'Original universe','M');
 if jsonb_array_length(res->'rows')<>0 then raise exception 'cheap S incorrectly matched M price';end if;
 res:=public.merch_catalog_v2('','Clothing',null,20000,null,'Original universe','M');
 if jsonb_array_length(res->'rows')<>1 or res->'rows'->0->>'id'<>s2::text then raise exception 'exact variant filtering failed';end if;
end$$;
select 'passed: stable product with distinct SKU variants and exact same-variant price and size predicates' result;
rollback;