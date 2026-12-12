-- All fixtures rolled back; no real accounts, payment, shipment or persistent seed.
begin;
do $$
declare
 au uuid:=gen_random_uuid(); bu uuid:=gen_random_uuid(); su uuid:=gen_random_uuid();
 a uuid; b uuid; s uuid; pr uuid; sku uuid; authz uuid:=gen_random_uuid(); c uuid; r uuid; offer uuid; q uuid; q2 uuid; o uuid; m uuid; sh uuid; media_id uuid; n int;
begin
 insert into auth.users(id,aud,role,email) values(au,'authenticated','authenticated','staff-'||au||'@example.invalid'),(bu,'authenticated','authenticated','buyer-'||bu||'@example.invalid'),(su,'authenticated','authenticated','supplier-'||su||'@example.invalid');
 insert into loxada_merch.account(auth_id,role,display_name) values(au,'administrator','Lina Mercado') returning id into a;
 insert into loxada_merch.account(auth_id,role,display_name) values(bu,'buyer','Rafael Santos') returning id into b;
 insert into loxada_merch.account(auth_id,role,display_name) values(su,'wholesale_supplier','North Pier Studio') returning id into s;
 insert into loxada_merch.product(name,category,description,created_by) values('North Pier A4 Art Print','Art prints','Rollback warehouse source fixture',a) returning id into pr;
 insert into loxada_merch.sku(product_id,code,name,variant_label) values(pr,'NP-PRINT-A4','North Pier A4 Art Print','A4') returning id into sku;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by)
 values(gen_random_uuid(),sku,'North Pier Studio','Rollback rights evidence','A4','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',a);
 insert into loxada_merch.sku_specification(id,sku_id,version,specifications,measurements,evidence,reviewed_by)
 values(gen_random_uuid(),sku,1,'A4 archival art print','210 x 297 mm','Rollback reviewed specification',a);
 media_id:=gen_random_uuid();
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at)
 values(media_id,sku,sku::text||'/'||media_id::text||'.png','Rollback reviewed art print','image/png','Rollback reviewed media evidence',a,clock_timestamp());
 -- Authority fixture only, authenticated HQ issuance pending.
 insert into loxada_merch.authority_evidence values(authz,s,sku,2,4000,8000,'PHP',repeat('a',64),now()+interval '1 hour');
 c:=loxada_merch.bind_commitment(a,authz,sku,2,4000);
 if loxada_merch.bind_commitment(a,authz,sku,2,4000)<>c then raise exception 'commitment replay'; end if;
 r:=loxada_merch.accept_receipt(a,c,'receipt-1',2);
 if loxada_merch.accept_receipt(a,c,'receipt-1',2)<>r then raise exception 'receipt replay'; end if;
 begin perform loxada_merch.accept_receipt(a,c,'receipt-extra',1); raise exception 'overreceipt accepted' using errcode='ZX001'; exception when sqlstate 'P0001' then null; end;
 insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(sku,12500,'PHP',now()-interval '1 hour') returning id into offer;
 perform loxada_link.receive_customer_terms('hq-v3-classroom',p0||jsonb_build_object('terms_hash',encode(sha256(convert_to(p0::text,'UTF8')),'hex')))
 from (select jsonb_build_object('terms_id',gen_random_uuid(),'revision',1,'sections',jsonb_build_object('cancellation','Rollback cancellation','returns','Rollback returns','replacements','Rollback replacements','refunds','Rollback refunds','delivery','Rollback delivery','warranty','Rollback warranty'),'routine_cancel_window',null,'sales_allowed',true) p0) fixture;
 insert into loxada_merch.quote(buyer_id,offer_id,quantity,unit_minor,shipping_minor,delivery_snapshot,expires_at)
 values(b,offer,2,12500,5000,'{"recipient":"Rafael Santos","address":"14 Sampaguita Street, San Pedro, Laguna","postal_code":"4023"}',now()+interval '10 minutes') returning id into q;
 insert into loxada_merch.quote(buyer_id,offer_id,quantity,unit_minor,shipping_minor,delivery_snapshot,expires_at)
 select buyer_id,offer_id,1,unit_minor,shipping_minor,delivery_snapshot,expires_at from loxada_merch.quote where id=q returning id into q2;
 begin perform loxada_merch.accept_checkout(a,q,'wrong-role'); raise exception 'wrong role accepted' using errcode='ZX001'; exception when insufficient_privilege then null; end;
 o:=loxada_merch.accept_checkout(b,q,'checkout-1');
 if loxada_merch.accept_checkout(b,q,'checkout-1')<>o then raise exception 'checkout replay'; end if;
 begin perform loxada_merch.accept_checkout(b,q2,'checkout-2'); raise exception 'oversold' using errcode='ZX001'; exception when sqlstate 'P0001' then null; end;
 begin perform loxada_merch.dispatch(a,o,'dispatch-before-paid'); raise exception 'unpaid dispatch accepted' using errcode='ZX001'; exception when sqlstate 'P0001' then null; end;
 begin perform loxada_merch.confirm_sandbox_charge(o,'bad-amount',29999); raise exception 'wrong amount accepted' using errcode='ZX001'; exception when sqlstate 'P0001' then null; end;
 m:=loxada_merch.confirm_sandbox_charge(o,'charge-1',30000);
 if loxada_merch.confirm_sandbox_charge(o,'charge-1',30000)<>m then raise exception 'payment replay'; end if;
 if (select count(*) from loxada_merch.money_allocation where event_id=m)<>2 or (select sum(amount_minor) from loxada_merch.money_allocation where event_id=m)<>30000 then raise exception 'wrong allocation'; end if;
 sh:=loxada_merch.dispatch(a,o,'dispatch-1');
 if loxada_merch.dispatch(a,o,'dispatch-1')<>sh then raise exception 'dispatch replay'; end if;
 if loxada_merch.confirm_delivery(a,o,'delivery-1')<>sh or loxada_merch.confirm_delivery(a,o,'delivery-1')<>sh then raise exception 'delivery replay'; end if;
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=0 and reserved=0 and allocated=0) then raise exception 'stock conservation'; end if;
 if (select sum(delta) from loxada_merch.stock_movement where sku_id=sku)<>0 then raise exception 'ledger mismatch'; end if;
 if (select count(*) from loxada_merch.outbox where entity_id in (select id from loxada_merch.order_line where order_id=o) or entity_id in(m,sh))<>3 then raise exception 'outbox count mismatch'; end if;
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