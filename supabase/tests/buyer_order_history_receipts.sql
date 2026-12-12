begin;
do $$
<<fixture>>
declare ad uuid;bu uuid; sku uuid; old_offer uuid; sku2 uuid; offer2 uuid; q uuid:=gen_random_uuid(); o uuid; m uuid; q2 uuid:=gen_random_uuid();q3 uuid:=gen_random_uuid();q4 uuid:=gen_random_uuid();new_offer uuid;denied boolean;payload jsonb;j jsonb;k uuid:=gen_random_uuid();k2 uuid:=gen_random_uuid();
begin
 -- Rollback-only validated customer terms fixture; no commercial policy created.
 perform loxada_link.receive_customer_terms('hq-v3-classroom',p||jsonb_build_object('terms_hash',encode(sha256(convert_to(p::text,'UTF8')),'hex'))) from (select jsonb_build_object('terms_id',gen_random_uuid(),'revision',1,'sections',jsonb_build_object('cancellation','Rollback cancellation','returns','Rollback returns','replacements','Rollback replacements','refunds','Rollback refunds','delivery','Rollback delivery','warranty','Rollback warranty'),'routine_cancel_window',null,'sales_allowed',true) p) fixture;
 select id into strict ad from loxada_merch.account where role='administrator' and active limit 1;
 select id into strict bu from loxada_merch.account where role='buyer' and active limit 1;
 -- Rollback-only stock fixture, not a real receipt or supplier commitment.
 with pp as (insert into loxada_merch.product(name,category,description,created_by) values('Original art print','Art prints',null,(select id from loxada_merch.account where role='administrator' limit 1)) returning id) insert into loxada_merch.sku(product_id,variant_label,code,name,category,description,rights_reference) select id,'Standard','rollback-'||gen_random_uuid(),'Original art print','Art prints',null,'test fixture' from pp returning id into sku;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sku,'Rollback fixture only','Rollback-only rights evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',(select id from loxada_merch.account where role='administrator' limit 1));
 insert into loxada_merch.stock(sku_id,on_hand) values(sku,2);
 with pp as (insert into loxada_merch.product(name,category,description,created_by) values('Original stand','Stands',null,(select id from loxada_merch.account where role='administrator' limit 1)) returning id) insert into loxada_merch.sku(product_id,variant_label,code,name,category,description,rights_reference) select id,'Standard','rollback-'||gen_random_uuid(),'Original stand','Stands',null,'test fixture' from pp returning id into sku2;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sku2,'Rollback fixture only','Rollback-only rights evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',(select id from loxada_merch.account where role='administrator' limit 1));
 insert into loxada_merch.stock(sku_id,on_hand) values(sku2,1);

 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at) select mid,sk,sk::text||'/'||mid::text||'.png','SQL fixture','image/png','Rollback media fixture',ad,clock_timestamp() from (select gen_random_uuid() mid,sku sk union all select gen_random_uuid(),sku2) f;
 perform loxada_merch.record_product_specification(ad,jsonb_build_object('id',sku,'key',k,'specifications','Original print material','measurements','20 x 30 cm','evidence','Private fixture'));
 perform loxada_merch.record_product_specification(ad,jsonb_build_object('id',sku2,'key',gen_random_uuid(),'specifications','Rollback stand specification','evidence','Rollback review'));
 insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(sku,12500,'PHP',clock_timestamp()-interval '1 minute') returning id into old_offer;
 insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(sku2,20000,'PHP',clock_timestamp()-interval '1 minute') returning id into offer2;
 insert into loxada_merch.shipping_rate(postal_code,amount_minor,enabled) values('4023',5000,true) on conflict(postal_code) do update set amount_minor=5000,enabled=true;
 update loxada_merch.checkout_config set classroom_enabled=true,reservation_minutes=15,quote_minutes=10 where singleton;
 perform loxada_merch.cart_command(bu,'set_cart',jsonb_build_object('id',old_offer,'quantity',2));
 perform loxada_merch.cart_command(bu,'set_cart',jsonb_build_object('id',offer2,'quantity',1));
 payload:=jsonb_build_object('key',q,'postal_code','4023','recipient','Rollback buyer','address','Rollback original address');
 perform loxada_merch.cart_command(bu,'quote_cart',payload);
 if loxada_merch.cart_quote_issue(q) is not null or not loxada_merch.cart_quote_matches(bu,q) then raise exception 'valid quote rejected';end if;
 perform loxada_merch.cart_command(bu,'set_cart',jsonb_build_object('id',old_offer,'quantity',2));
 if loxada_merch.cart_quote_issue(q) is not null then raise exception 'unchanged cart invalidated';end if;
 perform loxada_merch.cart_command(bu,'set_cart',jsonb_build_object('id',old_offer,'quantity',1));
 denied:=false;begin perform loxada_merch.accept_checkout(bu,q,'rollback-stale');exception when raise_exception then if sqlerrm='cart quote superseded' then denied:=true;else raise;end if;end;if not denied then raise exception 'stale cart ordered';end if;
 perform loxada_merch.cart_command(bu,'set_cart',jsonb_build_object('id',old_offer,'quantity',2));
 perform loxada_merch.cart_command(bu,'quote_cart',payload||jsonb_build_object('key',q2));
 perform loxada_merch.cart_command(bu,'quote_cart',payload||jsonb_build_object('key',q3,'address','Rollback revised address'));
 if loxada_merch.cart_quote_issue(q2) is distinct from 'quote_expired' or loxada_merch.cart_quote_issue(q3) is not null then raise exception 'latest delivery review not exclusive';end if;
 denied:=false;begin perform loxada_merch.accept_checkout(bu,q2,'rollback-address');exception when raise_exception then if sqlerrm='cart quote superseded' then denied:=true;else raise;end if;end;if not denied then raise exception 'old address ordered';end if;
 update loxada_merch.shipping_rate set amount_minor=5100 where postal_code='4023';
 if loxada_merch.cart_quote_issue(q3) is distinct from 'delivery_changed' then raise exception 'changed shipping not projected';end if;
 denied:=false;begin perform loxada_merch.accept_checkout(bu,q3,'rollback-shipping');exception when raise_exception then if sqlerrm='delivery terms changed' then denied:=true;else raise;end if;end;if not denied then raise exception 'old shipping ordered';end if;
 update loxada_merch.offer set effective_to=clock_timestamp() where id=old_offer;
 insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(sku,13000,'PHP',clock_timestamp()) returning id into new_offer;
 if loxada_merch.cart_current_offer(sku)->>'id' is distinct from new_offer::text or (select offer_id from loxada_merch.cart_line where buyer_id=bu and sku_id=sku) is distinct from old_offer then raise exception 'current offer not separate from cart';end if;
 perform loxada_merch.cart_command(bu,'set_cart',jsonb_build_object('id',new_offer,'quantity',2));
 perform loxada_merch.cart_command(bu,'quote_cart',payload||jsonb_build_object('key',q4,'address','Rollback revised address'));
 if loxada_merch.cart_quote_issue(q4) is not null then raise exception 'valid refreshed quote rejected';end if;
 if exists(select 1 from loxada_merch.stock where sku_id in(sku,sku2) and reserved<>0) then raise exception 'review reserved stock';end if;
 denied:=false;begin perform loxada_merch.cart_command(ad,'remove_cart',jsonb_build_object('id',sku));exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'administrator cart allowed';end if;
 o:=loxada_merch.accept_checkout(bu,q4,'rollback-current');
 j:=loxada_merch.buyer_order_detail(bu,o);
 if j->'payment_receipt' is distinct from 'null'::jsonb or j->>'state' is distinct from 'awaiting_payment' then raise exception 'unpaid order receipt exposed';end if;
 if jsonb_array_length(loxada_merch.buyer_order_history(bu,null,null)->'rows')<>1 then raise exception 'history missing order';end if;
 if loxada_merch.buyer_order_detail(bu,gen_random_uuid()) is not null then raise exception 'unknown order exposed';end if;
 denied:=false;begin perform loxada_merch.buyer_order_detail(ad,o);exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'nonbuyer detail allowed';end if;

 if loxada_merch.accept_checkout(bu,q4,'rollback-current')<>o or (select total_minor from loxada_merch.customer_order where id=o)<>51100 or (select delivery_snapshot->>'address' from loxada_merch.customer_order where id=o)<>'Rollback revised address' or (select count(*) from loxada_merch.order_line where order_id=o)<>2 then raise exception 'exact order snapshot or replay mismatch';end if;
 if exists(select 1 from loxada_merch.cart_line where buyer_id=bu) or (select count(*) from loxada_merch.customer_order where buyer_id=bu)<>1 then raise exception 'cart or duplicate order mismatch';end if;
 m:=loxada_merch.confirm_sandbox_charge(o,'classroom-order:'||o,51100);
 if loxada_merch.confirm_sandbox_charge(o,'classroom-order:'||o,51100)<>m or (select sum(amount_minor) from loxada_merch.money_allocation where event_id=m)<>51100 then raise exception 'payment replay or allocation mismatch';end if;
 perform loxada_merch.record_product_specification(ad,jsonb_build_object('id',sku,'key',k2,'revision',k,'specifications','Revised print material','measurements','25 x 35 cm','evidence','Private revised fixture'));
 update loxada_merch.sku s set name='Renamed art print' where s.id=fixture.sku;
 j:=loxada_merch.buyer_order_detail(bu,o);
 if j->'payment_receipt'->>'amount_minor' is distinct from '51100' or j->'payment_receipt'->>'id' is distinct from m::text or j->'payment_receipt'->>'method' is distinct from 'classroom' or jsonb_array_length(j->'payment_receipt'->'allocations')<>3 or j->>'name' not like '%Original art print%' or j::text like '%Renamed art print%' or j::text like '%Revised print material%' or j::text like '%Private fixture%' or not exists(select 1 from jsonb_array_elements(j->'lines') z where z->'accepted_item'->'specification'->>'measurements'='20 x 30 cm') then raise exception 'historical snapshot or receipt mismatch: %',j;end if;
 if loxada_merch.buyer_order_history(bu,null,null)->'rows'->0->>'name' not like '%Original art print%' then raise exception 'history name changed';end if;
 denied:=false;begin update loxada_merch.order_line set accepted_item='{}'::jsonb where order_id=o;exception when raise_exception then if sqlerrm='accepted item snapshot immutable' then denied:=true;else raise;end if;end;if not denied then raise exception 'accepted snapshot overwritten';end if;
 if jsonb_array_length(j->'confirmed_refunds')<>0 then raise exception 'unconfirmed refund shown';end if;
 if jsonb_array_length(loxada_merch.buyer_order_history(bu,(j->>'accepted_at')::timestamptz,o)->'rows')<>0 then raise exception 'history cursor repeated current order';end if;
end $$;
select 'passed: historical accepted product snapshot, unpaid receipt denial, scoped history and verified payment receipt after catalog changes, immutable snapshot, cursor boundary and no unconfirmed refund' result;
rollback;