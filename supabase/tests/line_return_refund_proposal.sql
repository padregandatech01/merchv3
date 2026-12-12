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
 perform public.merch_prepare_fulfillment('record_pick',jsonb_build_object('id',o,'line',l.id,'quantity',l.quantity,'evidence','Rollback picked')) from loxada_merch.order_line l where l.order_id=o;
 perform public.merch_prepare_fulfillment('record_pack',jsonb_build_object('id',o,'line',l.id,'quantity',l.quantity,'evidence','Rollback packed')) from loxada_merch.order_line l where l.order_id=o;
 perform public.merch_command('dispatch',jsonb_build_object('id',o,'evidence','rollback-only carrier reference'));
 perform public.merch_command('deliver',jsonb_build_object('id',o,'evidence','rollback-only delivery confirmation'));
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=0 and reserved=0 and allocated=0) then raise exception 'stock not conserved';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 if not exists(select 1 from jsonb_array_elements(public.merch_workspace('orders')) x where x->>'id'=o::text and x->>'state'='delivered') then raise exception 'buyer delivery not visible';end if;
 perform public.merch_case_command('open_case',jsonb_build_object('key',cs,'id',o,'reason','damaged','description','Rollback-only case fixture'));
 if not exists(select 1 from jsonb_array_elements(public.merch_cases()) x where x->>'id'=cs::text and x->>'state'='open') then raise exception 'buyer case absent';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 select id into strict line_key from loxada_merch.order_line where order_id=o;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 perform public.merch_remedy_command('request_return',jsonb_build_object('key',ret,'id',cs,'line',line_key,'quantity',1,'evidence','One damaged item'));
 if public.merch_remedy_command('request_return',jsonb_build_object('key',ret,'id',cs,'line',line_key,'quantity',1,'evidence','One damaged item'))<>ret then raise exception 'return replay';end if;
 blocked:=false;begin perform public.merch_remedy_command('request_return',jsonb_build_object('key',gen_random_uuid(),'id',cs,'line',line_key,'quantity',2,'evidence','too many'));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'return quantity exceeded';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 perform public.merch_remedy_command('authorize_return',jsonb_build_object('id',ret,'evidence','Rollback policy reference'));
 perform public.merch_remedy_command('receive_return',jsonb_build_object('id',ret,'quantity',1,'evidence','Rollback physical receipt'));
 perform public.merch_remedy_command('inspect_return',jsonb_build_object('id',ret,'quantity',1,'evidence','Rollback inspection; segregated'));
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=0) then raise exception 'return automatically restocked';end if;
 blocked:=false;begin perform public.merch_remedy_command('propose_refund',jsonb_build_object('key',gen_random_uuid(),'id',cs,'line',line_key,'return_id',ret,'cost',12501,'evidence','Excess'));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'inspected quantity cap not applied';end if;
 perform public.merch_remedy_command('propose_refund',jsonb_build_object('key',proposal,'id',cs,'line',line_key,'return_id',ret,'cost',12500,'evidence','Rollback assessment request'));
 if (select count(*) from loxada_merch.money_event where order_id=o)<>1 or not exists(select 1 from loxada_merch.refund_proposal where id=proposal and state='awaiting_independent_review') then raise exception 'proposal created cash';end if;
 if not exists(select 1 from jsonb_array_elements(public.merch_cases()) c where c->>'id'=cs::text and jsonb_array_length(c->'returns')=1 and jsonb_array_length(c->'refund_proposals')=1 and c->>'state'='escalated') then raise exception 'context missing';end if;
 blocked:=false;
 begin perform public.merch_case_command('update_case',jsonb_build_object('key',gen_random_uuid(),'id',cs,'state','resolved','message','Premature close'));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'financial/physical remedy bypass';end if;
 if (public.merch_operating_summary((now() at time zone 'Asia/Manila')::date,(now() at time zone 'Asia/Manila')::date)->>'verified_cash_minor')::bigint<30000 then raise exception 'cash summary missing';end if;
 if (public.merch_operating_summary((now() at time zone 'Asia/Manila')::date,(now() at time zone 'Asia/Manila')::date)->>'fulfilled_items_minor')::bigint<25000 then raise exception 'fulfilled item value missing';end if;
end $$;
select 'passed: exact delivered line return, over-return rejection, receipt and inspection, capped refund proposal, no automatic money/restock' result;
rollback;