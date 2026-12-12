begin;
do $$
declare a record; b record; sku uuid; offer uuid; sku2 uuid; offer2 uuid; q uuid:=gen_random_uuid(); o uuid; m uuid;
begin
 -- Rollback-only validated customer terms fixture; no commercial policy created.
 perform loxada_link.receive_customer_terms('hq-v3-classroom',p||jsonb_build_object('terms_hash',encode(sha256(convert_to(p::text,'UTF8')),'hex'))) from (select jsonb_build_object('terms_id',gen_random_uuid(),'revision',1,'sections',jsonb_build_object('cancellation','Rollback cancellation','returns','Rollback returns','replacements','Rollback replacements','refunds','Rollback refunds','delivery','Rollback delivery','warranty','Rollback warranty'),'routine_cancel_window',null,'sales_allowed',true) p) fixture;
 select ac.auth_id,ss.id sid into strict a from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='administrator';
 select ac.auth_id,ss.id sid into strict b from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='buyer';
 -- Rollback-only stock fixture, not a real receipt or supplier commitment.
 with pp as (insert into loxada_merch.product(name,category,description,created_by) values('Original art print','Art prints',null,(select id from loxada_merch.account where role='administrator' limit 1)) returning id) insert into loxada_merch.sku(product_id,variant_label,code,name,category,description,rights_reference) select id,'Standard','rollback-'||gen_random_uuid(),'Original art print','Art prints',null,'test fixture' from pp returning id into sku;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sku,'Rollback fixture only','Rollback-only rights evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',(select id from loxada_merch.account where role='administrator' limit 1));
 insert into loxada_merch.stock(sku_id,on_hand) values(sku,2);
 with pp as (insert into loxada_merch.product(name,category,description,created_by) values('Original stand','Stands',null,(select id from loxada_merch.account where role='administrator' limit 1)) returning id) insert into loxada_merch.sku(product_id,variant_label,code,name,category,description,rights_reference) select id,'Standard','rollback-'||gen_random_uuid(),'Original stand','Stands',null,'test fixture' from pp returning id into sku2;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sku2,'Rollback fixture only','Rollback-only rights evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',(select id from loxada_merch.account where role='administrator' limit 1));
 insert into loxada_merch.stock(sku_id,on_hand) values(sku2,1);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 -- SQL-only reviewed media fixture; rolled back; not a real upload or storage-byte assertion.
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at)
 select mid,sku,sku::text||'/'||mid::text||'.png','SQL fixture','image/png','Rollback-only media readiness fixture',(select id from loxada_merch.account where role='administrator' limit 1),clock_timestamp() from (select gen_random_uuid() mid) f;
 perform public.merch_command('record_product_specification',jsonb_build_object('id',sku,'key',gen_random_uuid(),'specifications','Rollback reviewed variant specification','measurements','20 x 30 cm','evidence','Rollback review of exact variant'));
 offer:=public.merch_command('publish_offer',jsonb_build_object('id',sku,'cost',12500));
 -- SQL-only reviewed media fixture; rolled back; not a real upload or storage-byte assertion.
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at)
 select mid,sku2,sku2::text||'/'||mid::text||'.png','SQL fixture','image/png','Rollback-only media readiness fixture',(select id from loxada_merch.account where role='administrator' limit 1),clock_timestamp() from (select gen_random_uuid() mid) f;
 perform public.merch_command('record_product_specification',jsonb_build_object('id',sku2,'key',gen_random_uuid(),'specifications','Rollback reviewed variant specification','measurements','20 x 30 cm','evidence','Rollback review of exact variant'));
 offer2:=public.merch_command('publish_offer',jsonb_build_object('id',sku2,'cost',20000));
 perform public.merch_checkout_command('set_shipping','{"postal_code":"4023","cost":5000}');
 perform public.merch_checkout_command('configure_checkout','{"enabled":true,"reservation_minutes":15,"quote_minutes":10}');
 if public.merch_checkout_view()->>'enabled'<>'true' then raise exception 'configuration missing';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 perform public.merch_cart_command('set_cart',jsonb_build_object('id',offer,'quantity',2));
 perform public.merch_cart_command('set_cart',jsonb_build_object('id',offer2,'quantity',1));
 if jsonb_array_length(public.merch_checkout_view()->'cart')<>2 then raise exception 'cart mismatch';end if;
 perform public.merch_cart_command('quote_cart',jsonb_build_object('key',q,'postal_code','4023','recipient','Classroom buyer','address','Classroom address fixture'));
 if exists(select 1 from loxada_merch.stock where sku_id in(sku,sku2) and reserved<>0) then raise exception 'quote reserved stock';end if;
 if not exists(select 1 from jsonb_array_elements(public.merch_checkout_view()->'quotes') x where x->>'id'=q::text and x->>'total_minor'='50000') then raise exception 'quote total incorrect';end if;
 o:=public.merch_checkout_command('place_order',jsonb_build_object('id',q,'terms_id',loxada_merch.current_customer_terms()));
 if public.merch_checkout_command('place_order',jsonb_build_object('id',q,'terms_id',loxada_merch.current_customer_terms()))<>o then raise exception 'checkout replay';end if;
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=2 and reserved=2 and allocated=0) then raise exception 'stock reservation';end if;
 if (select count(*) from loxada_merch.order_line where order_id=o)<>2 or (select count(*) from loxada_merch.stock_claim where order_id=o and state='reserved')<>2 or (select count(*) from loxada_merch.obligation where order_id=o)<>3 then raise exception 'order cardinality';end if;
 if jsonb_array_length(public.merch_checkout_view()->'cart')<>0 then raise exception 'cart not cleared';end if;

 if public.merch_checkout_command('cancel_unpaid',jsonb_build_object('id',o))<>o or public.merch_checkout_command('cancel_unpaid',jsonb_build_object('id',o))<>o then raise exception 'cancel replay';end if;
 if not exists(select 1 from loxada_merch.customer_order where id=o and state='cancelled' and expires_at>clock_timestamp()) or not exists(select 1 from loxada_merch.order_cancellation where order_id=o) then raise exception 'cancellation truth';end if;
 if exists(select 1 from loxada_merch.stock_claim where order_id=o and state<>'released') or exists(select 1 from loxada_merch.stock where sku_id in(sku,sku2) and reserved<>0) or exists(select 1 from loxada_merch.money_event where order_id=o) or not exists(select 1 from loxada_merch.payment_operation where order_id=o and state='cancelled') then raise exception 'cancellation stock/payment mismatch';end if;
end $$;
select 'passed: distinct unpaid cancellation, preserved expiry, released both claims, no cash, replay' result;
rollback;