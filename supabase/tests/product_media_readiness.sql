begin;
do $$
declare a record; b record; sku uuid; offer uuid; q uuid:=gen_random_uuid(); o uuid; m uuid; cs uuid:=gen_random_uuid(); blocked boolean:=false;line_key uuid;ret uuid:=gen_random_uuid();proposal uuid:=gen_random_uuid();
begin
 select ac.auth_id,ss.id sid into strict a from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='administrator';
 select ac.auth_id,ss.id sid into strict b from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='buyer';
 -- Rollback-only stock fixture, not a real receipt or supplier commitment.
 with pp as (insert into loxada_merch.product(name,category,description,created_by) values('Original art print','Art prints',null,(select id from loxada_merch.account where role='administrator' limit 1)) returning id) insert into loxada_merch.sku(product_id,variant_label,code,name,category,description,rights_reference) select id,'Standard','rollback-'||gen_random_uuid(),'Original art print','Art prints',null,'test fixture' from pp returning id into sku;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sku,'Rollback fixture only','Rollback-only rights evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',(select id from loxada_merch.account where role='administrator' limit 1));
 insert into loxada_merch.stock(sku_id,on_hand) values(sku,2);
 insert into loxada_merch.inventory_cost_pool(sku_id,quantity,value_minor) values(sku,2,16000);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 perform public.merch_command('record_product_specification',jsonb_build_object('id',sku,'key',gen_random_uuid(),'specifications','Rollback reviewed variant specification','measurements','20 x 30 cm','evidence','Rollback review of exact variant'));
 blocked:=false;begin perform public.merch_command('publish_offer',jsonb_build_object('id',sku,'cost',12500));exception when raise_exception then blocked:=true;end;
 if not blocked or exists(select 1 from loxada_merch.offer where sku_id=sku) then raise exception 'missing image published';end if;
 -- Rollback-only simulated reviewed-media record. Not a storage upload or byte/rendering test.
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at)
 select mid,sku,sku::text||'/'||mid::text||'.png','SQL fixture only','image/png','Rollback-only application readiness fixture',(loxada_merch.workspace_actor()).id,clock_timestamp() from (select gen_random_uuid() mid) f;
 offer:=public.merch_command('publish_offer',jsonb_build_object('id',sku,'cost',12500));

 if not loxada_merch.product_media_ready(sku) then raise exception 'reviewed record not ready';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 if not exists(select 1 from jsonb_array_elements(public.merch_catalog_v2()->'rows') x where x->>'id'=sku::text) then raise exception 'ready offer hidden';end if;
 perform public.merch_cart_command('set_cart',jsonb_build_object('id',offer,'quantity',2));
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 perform public.merch_media_command('withdraw',jsonb_build_object('id',(select id from loxada_merch.product_media where sku_id=sku)));
 if loxada_merch.product_media_ready(sku) then raise exception 'withdrawn image ready';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 if exists(select 1 from jsonb_array_elements(public.merch_catalog_v2()->'rows') x where x->>'id'=sku::text) or exists(select 1 from jsonb_array_elements(public.merch_workspace('catalog')) x where x->>'id'=sku::text) then raise exception 'withdrawn media visible';end if;
 if exists(select 1 from jsonb_array_elements(public.merch_checkout_view()->'cart') x where x->>'id'=sku::text and x->>'available'='true') then raise exception 'cart still purchasable';end if;
 blocked:=false;begin perform public.merch_cart_command('set_cart',jsonb_build_object('id',offer,'quantity',1));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'withdrawn media cart change accepted';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 perform public.merch_command('withdraw_offer',jsonb_build_object('id',offer,'evidence','Rollback withdrawn'));
 perform public.merch_command('withdraw_offer',jsonb_build_object('id',offer,'evidence','Rollback withdrawn'));
 if not exists(select 1 from loxada_merch.offer off where off.id=offer and off.withdrawn_by=(loxada_merch.workspace_actor()).id and off.effective_to is not null) then raise exception 'offer withdrawal missing';end if;
end$$;
select 'passed: missing media blocks release, reviewed-record fixture eligible, withdrawn media hidden and cart blocked, exact offer withdrawal replay' result;
rollback;