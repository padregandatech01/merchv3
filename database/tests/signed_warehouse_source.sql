-- All fixtures rolled back; no real accounts, payment, shipment or persistent seed.
begin;
do $$
declare
 au uuid:=gen_random_uuid(); bu uuid:=gen_random_uuid(); su uuid:=gen_random_uuid();
 a uuid; b uuid; s uuid; sku uuid; prod uuid; media_id uuid:=gen_random_uuid(); line_id uuid; authz uuid:=gen_random_uuid(); c uuid; r uuid; offer uuid; q uuid; q2 uuid; o uuid; m uuid; sh uuid; n int;
begin
 insert into auth.users(id,aud,role,email) values(au,'authenticated','authenticated','staff-'||au||'@example.invalid'),(bu,'authenticated','authenticated','buyer-'||bu||'@example.invalid'),(su,'authenticated','authenticated','supplier-'||su||'@example.invalid');
 insert into loxada_merch.account(auth_id,role,display_name) values(au,'administrator','Lina Mercado') returning id into a;
 insert into loxada_merch.account(auth_id,role,display_name) values(bu,'buyer','Rafael Santos') returning id into b;
 insert into loxada_merch.account(auth_id,role,display_name) values(su,'wholesale_supplier','North Pier Studio') returning id into s;
 insert into loxada_merch.customer_terms(id,revision,sections,routine_cancel_window,sales_allowed,terms_hash,received_at) values(gen_random_uuid(),1,jsonb_build_object('checkout','Rollback-only customer terms','cancellation','Test-only'),60,true,encode(sha256(convert_to('rollback-customer-terms','UTF8')),'hex'),clock_timestamp());
 insert into loxada_merch.routine_cancel_policy(id,window_minutes,per_order_minor,limit_minor,public_terms,valid_from,valid_until,approval_hash,received_at) values(gen_random_uuid(),60,100000,200000,'Rollback-only policy',clock_timestamp()-interval '1 hour',clock_timestamp()+interval '1 day',encode(sha256(convert_to('rollback-cancel-policy','UTF8')),'hex'),clock_timestamp());
 insert into loxada_merch.product(name,category,description,created_by) values('North Pier A4 Art Print','Art prints',null,a) returning id into prod;
 insert into loxada_merch.sku(product_id,variant_label,code,name,category,description,rights_reference) values(prod,'Standard','NP-PRINT-A4','North Pier A4 Art Print','Art prints',null,'Rollback-only rights fixture') returning id into sku;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sku,'Rollback-only rights holder','Rollback-only rights evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',a);
 insert into loxada_merch.sku_specification(id,sku_id,version,specifications,measurements,evidence,reviewed_by) values(gen_random_uuid(),sku,1,'Rollback-only specification','A4 size','Rollback-only reviewed specification',a);
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at) values(media_id,sku,sku::text||'/'||media_id::text||'.png','Rollback-only print preview','image/png','Rollback-only reviewed media fixture',a,clock_timestamp());
 -- Authority fixture only, authenticated HQ issuance pending.
 insert into loxada_merch.authority_evidence values(authz,s,sku,2,4000,8000,'PHP',repeat('a',64),now()+interval '1 hour');
 c:=loxada_merch.bind_commitment(a,authz,sku,2,4000);
 if loxada_merch.bind_commitment(a,authz,sku,2,4000)<>c then raise exception 'commitment replay'; end if;
 r:=loxada_merch.accept_receipt(a,c,'receipt-1',2);
 if loxada_merch.accept_receipt(a,c,'receipt-1',2)<>r then raise exception 'receipt replay'; end if;
 begin perform loxada_merch.accept_receipt(a,c,'receipt-extra',1); raise exception 'overreceipt accepted' using errcode='ZX001'; exception when sqlstate 'P0001' then null; end;
 insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(sku,12500,'PHP',now()-interval '1 hour') returning id into offer;
 insert into loxada_merch.quote(buyer_id,offer_id,quantity,unit_minor,shipping_minor,delivery_snapshot,expires_at)
 values(b,offer,2,12500,5000,'{"recipient":"Rafael Santos","address":"14 Sampaguita Street, San Pedro, Laguna","postal_code":"4023"}',now()+interval '10 minutes') returning id into q;
 insert into loxada_merch.quote(buyer_id,offer_id,quantity,unit_minor,shipping_minor,delivery_snapshot,expires_at)
 select buyer_id,offer_id,1,unit_minor,shipping_minor,delivery_snapshot,expires_at from loxada_merch.quote where id=q returning id into q2;
 begin perform loxada_merch.accept_checkout(a,q,'wrong-role'); raise exception 'wrong role accepted' using errcode='ZX001'; exception when insufficient_privilege then null; end;
 o:=loxada_merch.accept_checkout(b,q,'checkout-1');
 if loxada_merch.accept_checkout(b,q,'checkout-1')<>o then raise exception 'checkout replay'; end if;
 begin perform loxada_merch.accept_checkout(b,q2,'checkout-2'); raise exception 'oversold' using errcode='ZX001'; exception when sqlstate 'P0001' then null; end;
 begin perform loxada_merch.dispatch(a,o,'dispatch-before-paid'); raise exception 'unpaid dispatch accepted' using errcode='ZX001'; exception when sqlstate 'P0001' then null; end;
 begin perform loxada_merch.confirm_sandbox_charge(o,'classroom-order:'||o::text,29999); raise exception 'wrong amount accepted' using errcode='ZX001'; exception when sqlstate 'P0001' then null; end;
 m:=loxada_merch.confirm_sandbox_charge(o,'classroom-order:'||o::text,30000);
 if loxada_merch.confirm_sandbox_charge(o,'classroom-order:'||o::text,30000)<>m then raise exception 'payment replay'; end if;
 select id into strict line_id from loxada_merch.order_line where order_id=o;
 perform loxada_merch.prepare_fulfillment(a,'record_pick',jsonb_build_object('id',o,'line',line_id,'quantity',2,'evidence','Rollback-only exact quantity picked'));
 perform loxada_merch.prepare_fulfillment(a,'record_pack',jsonb_build_object('id',o,'line',line_id,'quantity',2,'evidence','Rollback-only exact quantity packed'));
 if (select count(*) from loxada_merch.money_allocation where event_id=m)<>2 or (select sum(amount_minor) from loxada_merch.money_allocation where event_id=m)<>30000 then raise exception 'wrong allocation'; end if;
 sh:=loxada_merch.dispatch(a,o,'dispatch-1');
 if loxada_merch.dispatch(a,o,'dispatch-1')<>sh then raise exception 'dispatch replay'; end if;
 if loxada_merch.confirm_delivery(a,o,'delivery-1')<>sh or loxada_merch.confirm_delivery(a,o,'delivery-1')<>sh then raise exception 'delivery replay'; end if;
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=0 and reserved=0 and allocated=0) then raise exception 'stock conservation'; end if;
 if (select sum(delta) from loxada_merch.stock_movement where sku_id=sku)<>0 then raise exception 'ledger mismatch'; end if;
 if (select count(*) from loxada_merch.outbox where event_type='order.line.accepted' and entity_id in (select id from loxada_merch.order_line where order_id=o))<>1 then raise exception 'accepted line event missing';end if;
 if (select count(*) from loxada_merch.outbox where event_type='money.verified' and entity_id=m)<>1 then raise exception 'verified payment event missing';end if;
 if (select count(*) from loxada_merch.outbox where event_type='sale.line.fulfilled' and payload->>'order_line_id'=(select id::text from loxada_merch.order_line where order_id=o))<>1 then raise exception 'fulfilled line event missing';end if;
 if (select count(*) from loxada_merch.outbox where event_type='sale.cost.recorded' and payload->>'fulfillment_line_id'=(select id::text from loxada_merch.shipment_line where shipment_id=sh))<>1 then raise exception 'sale cost event missing';end if;
 if (select count(*) from loxada_merch.outbox where event_type='stock.movement.recorded' and payload->>'sku_id'=sku::text and payload->>'movement_kind' in ('receipt','dispatch'))<>2 then raise exception 'stock movement events missing';end if;
 if (select state from loxada_merch.customer_order where id=o)<>'delivered' then raise exception 'not delivered'; end if;
end $$;
-- Private rollback test: no live business data or secret keys are returned.
select loxada_link.queue_outbox(12);
create temporary table signed_test_packets(packet jsonb) on commit drop;
do $$declare packet jsonb;begin
 for i in 1..3 loop
  packet:=loxada_link.prepare_one();
  if packet is null or (packet->>'raw')::jsonb->>'operation'<>'warehouse.event' then raise exception 'unexpected queued job';end if;
  insert into signed_test_packets values(packet);
 end loop;
 -- Simulate lost acknowledgment for a delivered line; retry with new nonce, identical event.
 update loxada_link.job set lease_until=clock_timestamp()-interval '1 second',next_at=clock_timestamp()-interval '1 second'
 where operation='warehouse.event' and payload->>'event_type'='sale.line.fulfilled';
 packet:=loxada_link.prepare_one();
 if packet is null or (packet->>'raw')::jsonb#>>'{payload,event_type}'<>'sale.line.fulfilled' then raise exception 'unexpected retry';end if;
 insert into signed_test_packets values(packet);
end $$;
select jsonb_agg(packet) as packets from signed_test_packets;
rollback;