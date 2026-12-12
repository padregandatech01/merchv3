begin;
do $$
declare a record; b record; sku uuid; offer uuid; q uuid:=gen_random_uuid(); o uuid; m uuid; c uuid:=gen_random_uuid(); c2 uuid:=gen_random_uuid(); denied boolean;
begin
 -- Rollback-only validated customer terms fixture; no commercial policy created.
 perform loxada_link.receive_customer_terms('hq-v3-classroom',p||jsonb_build_object('terms_hash',encode(sha256(convert_to(p::text,'UTF8')),'hex'))) from (select jsonb_build_object('terms_id',gen_random_uuid(),'revision',1,'sections',jsonb_build_object('cancellation','Rollback cancellation','returns','Rollback returns','replacements','Rollback replacements','refunds','Rollback refunds','delivery','Rollback delivery','warranty','Rollback warranty'),'routine_cancel_window',null,'sales_allowed',true) p) fixture;
 select ac.auth_id,ss.id sid into strict a from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='administrator';
 select ac.auth_id,ss.id sid into strict b from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='buyer';
 -- Rollback-only stock fixture, not a real receipt or supplier commitment.
 with pp as (insert into loxada_merch.product(name,category,description,created_by) values('Original art print','Art prints',null,(select id from loxada_merch.account where role='administrator' limit 1)) returning id) insert into loxada_merch.sku(product_id,variant_label,code,name,category,description,rights_reference) select id,'Standard','rollback-'||gen_random_uuid(),'Original art print','Art prints',null,'test fixture' from pp returning id into sku;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sku,'Rollback fixture only','Rollback-only rights evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',(select id from loxada_merch.account where role='administrator' limit 1));
 insert into loxada_merch.stock(sku_id,on_hand) values(sku,3);
 insert into loxada_merch.inventory_cost_pool(sku_id,quantity,value_minor) values(sku,3,24000);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 -- SQL-only reviewed media fixture; rolled back; not a real upload or storage-byte assertion.
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at)
 select mid,sku,sku::text||'/'||mid::text||'.png','SQL fixture','image/png','Rollback-only media readiness fixture',(select id from loxada_merch.account where role='administrator' limit 1),clock_timestamp() from (select gen_random_uuid() mid) f;
 perform public.merch_inventory_count('record_count',jsonb_build_object('id',sku,'key',c,'revision',0,'quantity',2,'evidence','Rollback count evidence'));
 if not loxada_merch.stock_count_hold(sku) then raise exception 'count hold missing';end if;
 perform public.merch_command('record_product_specification',jsonb_build_object('id',sku,'key',gen_random_uuid(),'specifications','Rollback reviewed variant specification','measurements','20 x 30 cm','evidence','Rollback review of exact variant'));
 denied:=false;begin perform public.merch_command('publish_offer',jsonb_build_object('id',sku,'cost',12500));exception when raise_exception then denied:=true;end;if not denied then raise exception 'held stock offered';end if;
 perform public.merch_inventory_count('reconcile_count_loss',jsonb_build_object('id',c,'evidence','Rollback verified loss'));
 perform public.merch_inventory_count('reconcile_count_loss',jsonb_build_object('id',c,'evidence','Rollback verified loss'));
 if loxada_merch.stock_count_hold(sku) or not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=2 and revision=1) or not exists(select 1 from loxada_merch.inventory_cost_pool where sku_id=sku and quantity=2 and value_minor=16000) or (select count(*) from loxada_merch.stock_movement where count_id=c)<>1 then raise exception 'loss conservation failed';end if;
 if not exists(select 1 from loxada_merch.outbox where event_type='stock.movement.recorded' and payload->>'movement_kind'='count_loss' and payload->>'quantity'='-1') then raise exception 'loss evidence missing';end if;
 denied:=false;begin perform public.merch_inventory_count('record_count',jsonb_build_object('id',sku,'key',gen_random_uuid(),'revision',0,'quantity',2,'evidence','stale'));exception when raise_exception then denied:=true;end;if not denied then raise exception 'stale count allowed';end if;
 offer:=public.merch_command('publish_offer',jsonb_build_object('id',sku,'cost',12500));
 perform public.merch_checkout_command('set_shipping','{"postal_code":"4023","cost":5000}');
 perform public.merch_checkout_command('configure_checkout','{"enabled":true,"reservation_minutes":15,"quote_minutes":10}');
 if public.merch_checkout_view()->>'enabled'<>'true' then raise exception 'configuration missing';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 perform public.merch_checkout_command('prepare_quote',jsonb_build_object('key',q,'id',offer,'quantity',2,'postal_code','4023','recipient','Classroom buyer','address','Classroom address fixture'));
 if not exists(select 1 from jsonb_array_elements(public.merch_checkout_view()->'quotes') x where x->>'id'=q::text and x->>'total_minor'='30000') then raise exception 'quote total incorrect';end if;
 o:=public.merch_checkout_command('place_order',jsonb_build_object('id',q,'terms_id',loxada_merch.current_customer_terms()));
 if public.merch_checkout_command('place_order',jsonb_build_object('id',q,'terms_id',loxada_merch.current_customer_terms()))<>o then raise exception 'checkout replay';end if;
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=2 and reserved=2 and allocated=0) then raise exception 'stock reservation';end if;
 m:=public.merch_checkout_command('classroom_payment',jsonb_build_object('id',o));
 if public.merch_checkout_command('classroom_payment',jsonb_build_object('id',o))<>m then raise exception 'payment replay';end if;
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=2 and reserved=0 and allocated=2) then raise exception 'stock allocation';end if;
 if (select sum(amount_minor) from loxada_merch.money_allocation where event_id=m)<>30000 then raise exception 'allocation mismatch';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 perform public.merch_inventory_count('record_count',jsonb_build_object('id',sku,'key',c2,'revision',(select revision from loxada_merch.stock where sku_id=sku),'quantity',1,'evidence','Rollback shortage against claims'));
 denied:=false;begin perform public.merch_inventory_count('reconcile_count_loss',jsonb_build_object('id',c2,'evidence','Rollback blocked'));exception when raise_exception then denied:=true;end;if not denied or loxada_merch.dispatch_block_reason(o)<>'inventory_review' then raise exception 'claims not protected';end if;
 perform public.merch_inventory_count('record_count',jsonb_build_object('id',sku,'key',gen_random_uuid(),'revision',(select revision from loxada_merch.stock where sku_id=sku),'quantity',2,'evidence','Rollback verified recount'));
 if loxada_merch.stock_count_hold(sku) then raise exception 'recount did not clear hold';end if;
 perform public.merch_prepare_fulfillment('record_pick',jsonb_build_object('id',o,'line',l.id,'quantity',l.quantity,'evidence','Rollback picked')) from loxada_merch.order_line l where l.order_id=o;
 perform public.merch_prepare_fulfillment('record_pack',jsonb_build_object('id',o,'line',l.id,'quantity',l.quantity,'evidence','Rollback packed')) from loxada_merch.order_line l where l.order_id=o;
 perform public.merch_command('dispatch',jsonb_build_object('id',o,'evidence','rollback-only carrier reference'));
 perform public.merch_command('deliver',jsonb_build_object('id',o,'evidence','rollback-only delivery confirmation'));
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=0 and reserved=0 and allocated=0) then raise exception 'stock not conserved';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 if not exists(select 1 from jsonb_array_elements(public.merch_workspace('orders')) x where x->>'id'=o::text and x->>'state'='delivered') then raise exception 'buyer delivery not visible';end if;
end $$;
select 'passed: count loss, cost conservation, replay, stale cutoff denial, allocated claim protection and verified recount' result;
rollback;