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
 insert into loxada_merch.inventory_cost_pool(sku_id,quantity,value_minor) values(sku,2,16000),(sku2,1,12000);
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
 if not exists(select 1 from loxada_merch.payment_operation where order_id=o and requested_minor=50000 and state='requested' and money_event_id is null) then raise exception 'payment intent not atomic';end if;
 m:=public.merch_checkout_command('classroom_payment',jsonb_build_object('id',o));
 if public.merch_checkout_command('classroom_payment',jsonb_build_object('id',o))<>m then raise exception 'payment replay';end if;
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=2 and reserved=0 and allocated=2) then raise exception 'stock allocation';end if;
 if not exists(select 1 from loxada_merch.payment_operation where order_id=o and state='confirmed' and money_event_id=m) or (select count(*) from loxada_merch.payment_attempt pa join loxada_merch.payment_operation po on po.id=pa.operation_id where po.order_id=o)<>1 then raise exception 'sandbox confirmation/replay';end if;
 if (select sum(amount_minor) from loxada_merch.money_allocation where event_id=m)<>50000 then raise exception 'allocation mismatch';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 if not exists(select 1 from jsonb_array_elements(public.merch_work_queue()) w where w->>'name'='Pick and pack paid orders' and (w->>'quantity')::int>=1) then raise exception 'paid order absent from work queue';end if;
 perform public.merch_prepare_fulfillment('record_pick',jsonb_build_object('id',o,'line',l.id,'quantity',l.quantity,'evidence','Rollback picked')) from loxada_merch.order_line l where l.order_id=o;
 perform public.merch_prepare_fulfillment('record_pack',jsonb_build_object('id',o,'line',l.id,'quantity',l.quantity,'evidence','Rollback packed')) from loxada_merch.order_line l where l.order_id=o;
 if not exists(select 1 from jsonb_array_elements(public.merch_work_queue()) w where w->>'name'='Dispatch packed orders' and (w->>'quantity')::int>=1) then raise exception 'packed order absent from dispatch queue';end if;
 perform public.merch_command('dispatch',jsonb_build_object('id',o,'evidence','rollback-only carrier reference'));
 if not exists(select 1 from jsonb_array_elements(public.merch_work_queue()) w where w->>'name'='Confirm dispatched deliveries' and (w->>'quantity')::int>=1) then raise exception 'dispatch absent from queue';end if;
 perform public.merch_command('deliver',jsonb_build_object('id',o,'evidence','rollback-only delivery confirmation'));
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=0 and reserved=0 and allocated=0) then raise exception 'stock not conserved';end if;
 if not exists(select 1 from loxada_merch.stock where sku_id=sku2 and on_hand=0 and reserved=0 and allocated=0) then raise exception 'second SKU not conserved';end if;
 if (select count(*) from loxada_merch.shipment_line sl join loxada_merch.shipment s on s.id=sl.shipment_id where s.order_id=o)<>2 then raise exception 'shipment line grain';end if;
 if (select count(*) from loxada_merch.outbox e where e.event_type='stock.movement.recorded' and e.payload->>'sku_id' in (sku::text,sku2::text) and e.payload->>'movement_kind'='dispatch')<>2 then raise exception 'stock outbox grain';end if;
 if (select count(*) from loxada_merch.money_allocation where event_id=m)<>3 then raise exception 'allocation grain';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 if not exists(select 1 from jsonb_array_elements(public.merch_workspace('orders')) x where x->>'id'=o::text and x->>'state'='delivered' and jsonb_array_length(x->'lines')=2) then raise exception 'buyer delivery not visible';end if;
end $$;
select 'passed: multi-line checkout, durable payment, actual action queue and stock conservation' result;
rollback;