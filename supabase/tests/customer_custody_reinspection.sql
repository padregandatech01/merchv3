-- Rollback-only relational fixtures, including reviewed terms/media evidence; not live authorization or real upload.
begin;
do $test$
declare ad uuid;bu uuid;pr uuid;sk uuid;off uuid;qt uuid;o uuid;ln uuid;sh uuid;sl uuid;cs uuid;rt uuid;rs uuid;ob uuid;k uuid;k2 uuid;p jsonb;j jsonb;denied boolean;mode text;snap jsonb:='{"recipient":"Rollback fixture","address":"Rollback fixture","postal_code":"4023"}';
begin
 perform loxada_link.receive_customer_terms('hq-v3-classroom',fixture.payload||jsonb_build_object('terms_hash',encode(sha256(convert_to(fixture.payload::text,'UTF8')),'hex'))) from (select jsonb_build_object('terms_id',gen_random_uuid(),'revision',1,'sections',jsonb_build_object('cancellation','Rollback cancellation','returns','Rollback returns','replacements','Rollback replacements','refunds','Rollback refunds','delivery','Rollback delivery','warranty','Rollback warranty'),'routine_cancel_window',null,'sales_allowed',true) payload) fixture;
 select id into strict ad from loxada_merch.account where role='administrator' and active limit 1;
 select id into strict bu from loxada_merch.account where role='buyer' and active limit 1;
 foreach mode in array array['return','recovery'] loop
  insert into loxada_merch.product(name,category,created_by) values('Rollback custody','Fixture',ad) returning id into pr;
  insert into loxada_merch.sku(product_id,code,name,variant_label,category,rights_reference) values(pr,'rollback-'||gen_random_uuid(),'Rollback item','Standard','Fixture','Fixture') returning id into sk;
  insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sk,'Rollback fixture','Rollback evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',ad);
  insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at) select mid,sk,sk::text||'/'||mid::text||'.png','SQL fixture','image/png','Rollback media fixture',ad,clock_timestamp() from (select gen_random_uuid() mid) f;
  insert into loxada_merch.stock(sku_id,on_hand) values(sk,4);
  insert into loxada_merch.inventory_cost_pool(sku_id,quantity,value_minor) values(sk,4,32003);
  perform loxada_merch.record_product_specification(ad,jsonb_build_object('id',sk,'key',gen_random_uuid(),'specifications','Rollback exact item specification','evidence','Rollback review'));
  insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(sk,12500,'PHP',now()-interval '1 day') returning id into off;
  insert into loxada_merch.quote(buyer_id,offer_id,quantity,unit_minor,shipping_minor,delivery_snapshot,expires_at) values(bu,off,4,12500,0,snap,now()+interval '1 day') returning id into qt;
  insert into loxada_merch.customer_order(quote_id,buyer_id,operation_key,expires_at,shipping_minor,total_minor,currency,delivery_snapshot,state,customer_terms_id) values(qt,bu,gen_random_uuid()::text,now()+interval '1 day',0,50000,'PHP',snap,case when mode='return' then 'delivered' else 'partially_delivered' end,loxada_merch.current_customer_terms()) returning id into o;
  insert into loxada_merch.order_line(order_id,sku_id,offer_id,quantity,unit_minor) values(o,sk,off,4,12500) returning id into ln;
  insert into loxada_merch.shipment(order_id,dispatch_evidence,dispatched_by,delivered_at,delivered_by,delivery_evidence) values(o,'Rollback dispatch',ad,case when mode='return' then now() end,case when mode='return' then ad end,case when mode='return' then 'Rollback delivery' end) returning id into sh;
  insert into loxada_merch.shipment_line(shipment_id,order_line_id,quantity) values(sh,ln,4) returning id into sl;
  update loxada_merch.stock set on_hand=0 where sku_id=sk;
  insert into loxada_merch.stock_movement(sku_id,shipment_id,delta) values(sk,sh,-4);
  cs:=gen_random_uuid();insert into loxada_merch.customer_case(id,order_id,buyer_id,reason,description) values(cs,o,bu,case when mode='return' then 'damaged' else 'missing' end,'Rollback case');
  k:=gen_random_uuid();k2:=gen_random_uuid();
  if mode='return' then
   rt:=gen_random_uuid();
   insert into loxada_merch.customer_return(id,case_id,order_line_id,buyer_id,requested_quantity,request_reason,state,decision_by,decision_at,policy_evidence,received_quantity,received_by,received_at,receipt_evidence,eligible_quantity,inspected_by,inspected_at,inspection_evidence) values(rt,cs,ln,bu,4,'Rollback return','inspected',ad,now(),'Fixture',4,ad,now(),'Fixture',3,ad,now(),'Fixture');
   insert into loxada_merch.return_disposition(return_id,sellable_quantity,quarantined_quantity,disposed_quantity,evidence,recorded_by) values(rt,1,3,0,'Rollback initial condition',ad);
   update loxada_merch.stock set on_hand=1 where sku_id=sk;
   insert into loxada_merch.stock_movement(sku_id,return_id,delta) values(sk,rt,1);
   p:=jsonb_build_object('reason','return','id',rt,'key',k,'quantity','1','disposition','restocked_after_reinspection','evidence','Rollback verified eligibility and condition');
  else
   ob:=gen_random_uuid();insert into loxada_merch.delivery_observation(id,shipment_line_id,received_quantity,evidence,recorded_by) values(ob,sl,1,'Rollback observation',ad);
   insert into loxada_merch.delivery_shortfall(order_id,case_id,recorded_by,evidence,completed_at,final_evidence) values(o,cs,ad,'Rollback shortfall',now(),'Rollback terminal-state fixture');
   insert into loxada_merch.delivery_shortfall_line(shipment_line_id,order_id,observation_id,received_quantity,missing_quantity,received_minor,missing_minor,received_cost_minor,missing_cost_minor) values(sl,o,ob,1,3,12500,37500,8000,24003);
   rs:=gen_random_uuid();insert into loxada_merch.recovered_stock(id,shipment_line_id,received_quantity,sellable_quantity,quarantined_quantity,disposed_quantity,evidence,recorded_by) values(rs,sl,3,1,2,0,'Rollback recovered goods',ad);
   update loxada_merch.stock set on_hand=1 where sku_id=sk;
   insert into loxada_merch.stock_movement(sku_id,recovery_id,delta) values(sk,rs,1);
   p:=jsonb_build_object('reason','recovery','id',rs,'key',k,'quantity','1','disposition','restocked_after_reinspection','evidence','Rollback verified condition');
  end if;
  if loxada_merch.customer_custody_restock_limit(mode,(p->>'id')::uuid)<>2 then raise exception 'incorrect initial eligibility';end if;
  denied:=false;begin perform loxada_merch.restock_customer_custody(bu,p);exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'buyer restocked';end if;
  denied:=false;begin perform loxada_merch.restock_customer_custody(ad,p||jsonb_build_object('quantity','3'));exception when raise_exception then if sqlerrm='quantity exceeds verified eligible customer custody' then denied:=true;else raise;end if;end;if not denied then raise exception 'excess restock allowed';end if;
  if loxada_merch.restock_customer_custody(ad,p)<>k or loxada_merch.restock_customer_custody(ad,p)<>k then raise exception 'replay mismatch';end if;
  denied:=false;begin perform loxada_merch.restock_customer_custody(ad,p||jsonb_build_object('evidence','Changed evidence'));exception when raise_exception then if sqlerrm='release replay conflict' then denied:=true;else raise;end if;end;if not denied then raise exception 'changed replay accepted';end if;
  perform loxada_merch.restock_customer_custody(ad,p||jsonb_build_object('key',k2));
  if loxada_merch.customer_custody_restock_limit(mode,(p->>'id')::uuid)<>0 or (select on_hand from loxada_merch.stock where sku_id=sk)<>3 or (select value_minor from loxada_merch.inventory_cost_pool where sku_id=sk)<>(case when mode='return' then 24002 else 24003 end) then raise exception 'stock/cost conservation mismatch for %',mode;end if;
  if (select count(*) from loxada_merch.stock_movement where quarantine_restock_id in(k,k2))<>2 or (select count(*) from loxada_merch.outbox where event_type='stock.movement.recorded' and payload->>'source_record_key' in(k::text,k2::text) and payload->>'movement_kind'=mode)<>2 then raise exception 'movement evidence missing';end if;
  if (select count(*) from loxada_merch.outbox e join loxada_merch.stock_movement sm on e.entity_id=sm.id where sm.quarantine_restock_id in(k,k2) and e.event_type='sale.cost.recorded')<>(case when mode='return' then 2 else 0 end) then raise exception 'sale cost evidence mismatch';end if;
  if exists(select 1 from loxada_merch.money_event where order_id=o) or exists(select 1 from loxada_merch.refund_operation) then raise exception 'restock changed financial state';end if;
  j:=loxada_merch.source_evidence_audit();if j->>'missing_cost' is distinct from '0' or exists(select 1 from jsonb_array_elements(j->'families') f where f->>'family'='stock.movement.recorded' and (f->>'missing_count'<>'0' or f->>'mismatch_count'<>'0' or f->>'orphan_count'<>'0')) then raise exception 'stock source audit mismatch: %',j;end if;
 end loop;
end $test$;
select 'passed: customer return and recovered custody reinspection, exact historical cost, cumulative limit, role denial, replay, distinct source events and no financial effect' result;
rollback;