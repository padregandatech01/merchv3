begin;
do $$
declare a record; b record; sku uuid; offer uuid; q uuid:=gen_random_uuid(); o uuid; m uuid; cs uuid:=gen_random_uuid(); blocked boolean:=false;line_key uuid;ret uuid:=gen_random_uuid();proposal uuid:=gen_random_uuid();rec_key uuid:=gen_random_uuid();sl_key uuid;
begin
 -- Rollback-only validated customer terms fixture; no commercial policy created.
 perform loxada_link.receive_customer_terms('hq-v3-classroom',p||jsonb_build_object('terms_hash',encode(sha256(convert_to(p::text,'UTF8')),'hex'))) from (select jsonb_build_object('terms_id',gen_random_uuid(),'revision',1,'sections',jsonb_build_object('cancellation','Rollback cancellation','returns','Rollback returns','replacements','Rollback replacements','refunds','Rollback refunds','delivery','Rollback delivery','warranty','Rollback warranty'),'routine_cancel_window',null,'sales_allowed',true) p) fixture;
 select ac.auth_id,ss.id sid into strict a from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='administrator';
 select ac.auth_id,ss.id sid into strict b from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='buyer';
 -- Rollback-only stock fixture, not a real receipt or supplier commitment.
 with pp as (insert into loxada_merch.product(name,category,description,created_by) values('Original art print','Art prints',null,(select id from loxada_merch.account where role='administrator' limit 1)) returning id) insert into loxada_merch.sku(product_id,variant_label,code,name,category,description,rights_reference) select id,'Standard','rollback-'||gen_random_uuid(),'Original art print','Art prints',null,'test fixture' from pp returning id into sku;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sku,'Rollback fixture only','Rollback-only rights evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',(select id from loxada_merch.account where role='administrator' limit 1));
 insert into loxada_merch.stock(sku_id,on_hand) values(sku,2);
 insert into loxada_merch.inventory_cost_pool(sku_id,quantity,value_minor) values(sku,2,16000);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 -- SQL-only reviewed media fixture; rolled back; not a real upload or storage-byte assertion.
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at)
 select mid,sku,sku::text||'/'||mid::text||'.png','SQL fixture','image/png','Rollback-only media readiness fixture',(select id from loxada_merch.account where role='administrator' limit 1),clock_timestamp() from (select gen_random_uuid() mid) f;
 perform public.merch_command('record_product_specification',jsonb_build_object('id',sku,'key',gen_random_uuid(),'specifications','Rollback reviewed variant specification','measurements','20 x 30 cm','evidence','Rollback review of exact variant'));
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
 perform public.merch_prepare_fulfillment('record_pick',jsonb_build_object('id',o,'line',l.id,'quantity',l.quantity,'evidence','Rollback picked')) from loxada_merch.order_line l where l.order_id=o;
 perform public.merch_prepare_fulfillment('record_pack',jsonb_build_object('id',o,'line',l.id,'quantity',l.quantity,'evidence','Rollback packed')) from loxada_merch.order_line l where l.order_id=o;
 perform public.merch_command('dispatch',jsonb_build_object('id',o,'evidence','rollback-only carrier reference'));
 select id into strict line_key from loxada_merch.order_line where order_id=o;
 perform public.merch_record_delivery_observation(jsonb_build_object('id',o,'key',ret,'line',line_key,'quantity',1,'evidence','Rollback physical partial receipt'));
 if not loxada_merch.has_delivery_discrepancy(o) then raise exception 'missing discrepancy';end if;
 blocked:=false;begin perform public.merch_command('deliver',jsonb_build_object('id',o,'evidence','Premature full receipt'));exception when raise_exception then blocked:=true;end;
 if not blocked or exists(select 1 from loxada_merch.outbox e join loxada_merch.shipment_line sl on sl.id=e.entity_id where sl.order_line_id=line_key and e.event_type='sale.line.fulfilled') then raise exception 'false full sale';end if;
 if not exists(select 1 from jsonb_array_elements(public.merch_workspace('orders')) x where x->>'id'=o::text and x->>'delivery_discrepancy'='true') then raise exception 'missing order observation';end if;
 perform public.merch_shortfall_command('record_permanent_shortfall',jsonb_build_object('id',o,'key',cs,'evidence','Rollback-only carrier discrepancy evidence and approved remedy policy'));
 if not exists(select 1 from loxada_merch.delivery_shortfall_line where order_id=o and received_quantity=1 and missing_quantity=1 and received_minor=12500 and missing_minor=12500 and received_cost_minor=8000 and missing_cost_minor=8000) then raise exception 'shortfall allocation mismatch';end if;
 blocked:=false;begin perform public.merch_record_delivery_observation(jsonb_build_object('id',o,'key',proposal,'line',line_key,'quantity',2,'evidence','changed outcome'));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'frozen receipt changed';end if;

 select shipment_line_id into strict sl_key from loxada_merch.delivery_shortfall_line where order_id=o;
 blocked:=false;begin perform public.merch_recover_stock(jsonb_build_object('id',o,'line',sl_key,'key',rec_key,'quantity',1,'sellable',1,'quarantined',0,'disposed',0,'evidence','Rollback recovery'));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'unreconciled shortfall recovered';end if;
 -- Isolated rollback terminal-state fixture ONLY for testing recovery. Does not assert an actual refund, approval or completed business cycle.
 update loxada_merch.delivery_shortfall set completed_at=clock_timestamp(),final_evidence='Rollback terminal-state fixture' where order_id=o;
 perform public.merch_recover_stock(jsonb_build_object('id',o,'line',sl_key,'key',rec_key,'quantity',1,'sellable',1,'quarantined',0,'disposed',0,'evidence','Rollback verified recovery'));
 perform public.merch_recover_stock(jsonb_build_object('id',o,'line',sl_key,'key',rec_key,'quantity',1,'sellable',1,'quarantined',0,'disposed',0,'evidence','Rollback verified recovery'));
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=1) or not exists(select 1 from loxada_merch.inventory_cost_pool where sku_id=sku and quantity=1 and value_minor=8000) or (select count(*) from loxada_merch.stock_movement where recovery_id=rec_key)<>1 then raise exception 'recovery quantity or cost conservation';end if;
 blocked:=false;begin perform public.merch_recover_stock(jsonb_build_object('id',o,'line',sl_key,'key',gen_random_uuid(),'quantity',1,'sellable',1,'quarantined',0,'disposed',0,'evidence','Rollback excess recovery'));exception when raise_exception then blocked:=true;end;
 if not blocked or exists(select 1 from loxada_merch.refund_operation) or (select count(*) from loxada_merch.money_event where order_id=o)<>1 then raise exception 'recovery exceeded missing or changed financial state';end if;
 if not exists(select 1 from loxada_merch.outbox where event_type='stock.movement.recorded' and payload->>'movement_kind'='recovery' and payload->>'quantity'='1') then raise exception 'recovery event missing';end if;
end$$;
select 'passed: unreconciled denial, bounded recovered stock, original cost restoration, replay, no new financial effects; terminal-state fixture only' result;
rollback;