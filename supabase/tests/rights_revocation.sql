begin;
do $$
declare adm record;b record;pid uuid;sku uuid;offer uuid;rid uuid:=gen_random_uuid();q uuid:=gen_random_uuid();blocked boolean:=false;
begin
 -- Rollback-only validated customer terms fixture; no commercial policy created.
 perform loxada_link.receive_customer_terms('hq-v3-classroom',p||jsonb_build_object('terms_hash',encode(sha256(convert_to(p::text,'UTF8')),'hex'))) from (select jsonb_build_object('terms_id',gen_random_uuid(),'revision',1,'sections',jsonb_build_object('cancellation','Rollback cancellation','returns','Rollback returns','replacements','Rollback replacements','refunds','Rollback refunds','delivery','Rollback delivery','warranty','Rollback warranty'),'routine_cancel_window',null,'sales_allowed',true) p) fixture;
 select ac.id,ac.auth_id,ss.id sid into strict adm from loxada_merch.account ac join lateral(select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='administrator';
 select ac.auth_id,ss.id sid into strict b from loxada_merch.account ac join lateral(select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='buyer';
 perform set_config('request.jwt.claims',jsonb_build_object('sub',adm.auth_id,'session_id',adm.sid,'role','authenticated')::text,true);
 pid:=public.merch_command('create_product','{"name":"Rollback original item","category":"Art"}');
 sku:=public.merch_command('create_sku',jsonb_build_object('id',pid,'code','rollback-'||gen_random_uuid(),'variant_label','Standard','rights','reference alone'));
 insert into loxada_merch.stock(sku_id,on_hand) values(sku,3);
 perform public.merch_command('record_product_specification',jsonb_build_object('id',sku,'key',gen_random_uuid(),'specifications','Rollback reviewed variant specification','measurements','20 x 30 cm','evidence','Rollback review of exact variant'));
 begin perform public.merch_command('publish_offer',jsonb_build_object('id',sku,'cost',10000));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'reference-only offer accepted';end if;
 perform public.merch_rights_command('record_rights',jsonb_build_object('key',rid,'id',sku,'holder','Rollback fixture','evidence','Rollback-only evidence','covered_version','Test edition','distribution',true,'manufacture',false,'promotion',true,'restrictions','Test only','valid_from',clock_timestamp()-interval '1 day','valid_to',clock_timestamp()+interval '1 day'));
 -- SQL-only reviewed media fixture; rolled back; not a real upload or storage-byte assertion.
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at)
 select mid,sku,sku::text||'/'||mid::text||'.png','SQL fixture','image/png','Rollback-only media readiness fixture',(select id from loxada_merch.account where role='administrator' limit 1),clock_timestamp() from (select gen_random_uuid() mid) f;
 offer:=public.merch_command('publish_offer',jsonb_build_object('id',sku,'cost',10000));
 perform public.merch_checkout_command('set_shipping','{"postal_code":"4023","cost":5000}');
 perform public.merch_checkout_command('configure_checkout','{"enabled":true,"reservation_minutes":15,"quote_minutes":10}');
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 if not exists(select 1 from jsonb_array_elements(public.merch_catalog_v2('Rollback original item')->'rows') x where x->>'id'=sku::text) then raise exception 'eligible SKU absent';end if;
 perform public.merch_cart_command('set_cart',jsonb_build_object('id',offer,'quantity',1));
 perform public.merch_cart_command('quote_cart',jsonb_build_object('key',q,'postal_code','4023','recipient','Rollback','address','Rollback fixture'));
 perform set_config('request.jwt.claims',jsonb_build_object('sub',adm.auth_id,'session_id',adm.sid,'role','authenticated')::text,true);
 perform public.merch_rights_command('revoke_rights',jsonb_build_object('id',rid,'evidence','Rollback revocation'));
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 if exists(select 1 from jsonb_array_elements(public.merch_catalog_v2('Rollback original item')->'rows') x where x->>'id'=sku::text) then raise exception 'revoked SKU visible';end if;
 blocked:=false;begin perform public.merch_checkout_command('place_order',jsonb_build_object('id',q,'terms_id',loxada_merch.current_customer_terms()));exception when raise_exception then blocked:=true;end;
 if not blocked or exists(select 1 from loxada_merch.customer_order where quote_id=q) or exists(select 1 from loxada_merch.stock where sku_id=sku and reserved<>0) then raise exception 'revoked quote accepted';end if;
end$$;
select 'passed: reference alone rejected, reviewed scope enables offer, revoke hides catalog and rejects existing quote' result;
rollback;