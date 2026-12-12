begin;
do $$
declare a record; b record; sku uuid; offer uuid; q uuid:=gen_random_uuid(); o uuid; m uuid; cs uuid:=gen_random_uuid(); blocked boolean:=false;line_key uuid;ret uuid:=gen_random_uuid();proposal uuid:=gen_random_uuid();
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
 select id into strict line_key from loxada_merch.order_line where order_id=o;

 blocked:=false;begin perform public.merch_command('dispatch',jsonb_build_object('id',o,'evidence','Rollback dispatch'));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'dispatch without packing accepted';end if;
 blocked:=false;begin perform public.merch_prepare_fulfillment('record_pack',jsonb_build_object('id',o,'line',line_key,'quantity',2,'evidence','Rollback packed'));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'pack before pick accepted';end if;
 blocked:=false;begin perform public.merch_prepare_fulfillment('record_pick',jsonb_build_object('id',o,'line',line_key,'quantity',1,'evidence','Rollback wrong quantity'));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'wrong qty accepted';end if;
 perform public.merch_prepare_fulfillment('record_pick',jsonb_build_object('id',o,'line',line_key,'quantity',2,'evidence','Rollback picked'));
 if loxada_merch.preparation_complete(o) then raise exception 'pick treated as pack';end if;
 perform public.merch_prepare_fulfillment('record_pack',jsonb_build_object('id',o,'line',line_key,'quantity',2,'evidence','Rollback packed'));
 perform public.merch_prepare_fulfillment('record_pack',jsonb_build_object('id',o,'line',line_key,'quantity',2,'evidence','Rollback packed'));
 if not loxada_merch.preparation_complete(o) or not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=2 and allocated=2) then raise exception 'preparation altered stock';end if;
 if not exists(select 1 from jsonb_array_elements(public.merch_work_queue()) x where x->>'name'='Dispatch packed orders') then raise exception 'queue mismatch';end if;
 perform public.merch_command('dispatch',jsonb_build_object('id',o,'evidence','Rollback dispatch'));
 perform public.merch_command('deliver',jsonb_build_object('id',o,'evidence','Rollback delivery'));
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=0 and allocated=0) then raise exception 'dispatch stock mismatch';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 perform public.merch_case_command('open_case',jsonb_build_object('key',cs,'id',o,'reason','payment','description','Rollback-only payment question'));
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 perform public.merch_nonfinancial_resolution('propose_nonfinancial_resolution',jsonb_build_object('id',cs,'key','11111111-1111-4111-8111-111111111111','decision','no_refund_owed','message','Rollback verified original payment only','evidence','Rollback verified charge and applicable terms'));
 blocked:=false;begin perform public.merch_nonfinancial_resolution('acknowledge_nonfinancial_resolution',jsonb_build_object('id',cs,'line','11111111-1111-4111-8111-111111111111'));exception when insufficient_privilege then blocked:=true;end;
 if not blocked then raise exception 'admin impersonated buyer';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 perform public.merch_case_command('reply_case',jsonb_build_object('id',cs,'key',gen_random_uuid(),'message','Rollback buyer requests clarification'));
 blocked:=false;begin perform public.merch_nonfinancial_resolution('acknowledge_nonfinancial_resolution',jsonb_build_object('id',cs,'line','11111111-1111-4111-8111-111111111111'));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'superseded proposal accepted';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 perform public.merch_nonfinancial_resolution('propose_nonfinancial_resolution',jsonb_build_object('id',cs,'key','22222222-2222-4222-8222-222222222222','decision','no_refund_owed','message','Rollback clarified verified payment','evidence','Rollback verified charge and terms'));
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 perform public.merch_nonfinancial_resolution('acknowledge_nonfinancial_resolution',jsonb_build_object('id',cs,'line','22222222-2222-4222-8222-222222222222'));
 perform public.merch_nonfinancial_resolution('acknowledge_nonfinancial_resolution',jsonb_build_object('id',cs,'line','22222222-2222-4222-8222-222222222222'));

 if not exists(select 1 from loxada_merch.customer_case where id=cs and state='resolved') or exists(select 1 from loxada_merch.refund_proposal where case_id=cs) then raise exception 'nonfinancial closure incorrect';end if;
end $$;
select 'passed: exact pick and pack, premature dispatch denial, stock conservation, acknowledged no-refund resolution and replay' result;
rollback;