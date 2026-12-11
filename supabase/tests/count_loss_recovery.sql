-- Rollback-only opening stock and prior count evidence fixtures. Private recovery helper exercised.
begin;
do $test$
declare ad uuid;bu uuid;pr uuid;sk uuid;other_sku uuid;loss_count uuid:=gen_random_uuid();loss_id uuid;k uuid;k2 uuid;k3 uuid;p jsonb;j jsonb;denied boolean;v bigint;
begin
 select id into strict ad from loxada_merch.account where role='administrator' and active limit 1;
 select id into strict bu from loxada_merch.account where role='buyer' and active limit 1;
 insert into loxada_merch.product(name,category,created_by) values('Rollback stock count','Fixture',ad) returning id into pr;
 insert into loxada_merch.sku(product_id,code,name,variant_label,category) values(pr,'rollback-'||gen_random_uuid(),'Rollback item','Standard','Fixture') returning id into sk;
 insert into loxada_merch.sku(product_id,code,name,variant_label,category) values(pr,'rollback-'||gen_random_uuid(),'Rollback other','Other','Fixture') returning id into other_sku;
 insert into loxada_merch.stock(sku_id,on_hand) values(sk,4),(other_sku,0);
 insert into loxada_merch.inventory_cost_pool(sku_id,quantity,value_minor) values(sk,4,13335),(other_sku,0,0);
 insert into loxada_merch.inventory_count(id,sku_id,stock_revision,expected_on_hand,expected_reserved,expected_allocated,observed_on_hand,count_evidence,counted_by,state,resolved_by,resolved_at,resolution_evidence) select loss_count,sk,revision,4,0,0,1,'Rollback original physical loss',ad,'loss_reconciled',ad,clock_timestamp(),'Rollback verified loss' from loxada_merch.stock where sku_id=sk;
 update loxada_merch.stock set on_hand=1 where sku_id=sk;
 insert into loxada_merch.stock_movement(sku_id,count_id,delta) values(sk,loss_count,-3) returning id into loss_id;
 if (select value_minor from loxada_merch.inventory_cost_pool where sku_id=sk)<>3334 then raise exception 'original loss cost mismatch';end if;
 k:=gen_random_uuid();
 insert into loxada_merch.inventory_count(id,sku_id,stock_revision,expected_on_hand,expected_reserved,expected_allocated,observed_on_hand,count_evidence,counted_by,state) select k,sk,revision,on_hand,reserved,allocated,2,'Rollback recovered count',ad,'discrepancy' from loxada_merch.stock where sku_id=sk;
 p:=jsonb_build_object('id',k,'line',loss_id,'evidence','Rollback verified original lost unit and eligible condition');
 if not loxada_merch.stock_count_hold(sk) or jsonb_array_length(loxada_merch.count_recovery_options(sk,1))<>1 then raise exception 'count hold/options missing';end if;
 denied:=false;begin perform loxada_merch.reconcile_count_recovery(bu,p);exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'buyer recovery allowed';end if;
 denied:=false;begin perform loxada_merch.reconcile_count_recovery(ad,p||jsonb_build_object('line',gen_random_uuid()));exception when raise_exception then if sqlerrm='verified original count loss required' then denied:=true;else raise;end if;end;if not denied then raise exception 'unexplained surplus accepted';end if;
 if loxada_merch.reconcile_count_recovery(ad,p)<>k or loxada_merch.reconcile_count_recovery(ad,p)<>k then raise exception 'recovery replay mismatch';end if;
 denied:=false;begin perform loxada_merch.reconcile_count_recovery(ad,p||jsonb_build_object('evidence','Changed evidence'));exception when raise_exception then if sqlerrm='reconciliation replay conflict' then denied:=true;else raise;end if;end;if not denied then raise exception 'changed replay allowed';end if;
 if loxada_merch.stock_count_hold(sk) or (select value_minor from loxada_merch.inventory_cost_pool where sku_id=sk)<>6667 then raise exception 'partial cost recovery mismatch';end if;
 k2:=gen_random_uuid();
 insert into loxada_merch.inventory_count(id,sku_id,stock_revision,expected_on_hand,expected_reserved,expected_allocated,observed_on_hand,count_evidence,counted_by,state) select k2,sk,revision,on_hand,reserved,allocated,4,'Rollback final recovered count',ad,'discrepancy' from loxada_merch.stock where sku_id=sk;
 perform loxada_merch.reconcile_count_recovery(ad,p||jsonb_build_object('id',k2));
 if (select on_hand from loxada_merch.stock where sku_id=sk)<>4 or (select value_minor from loxada_merch.inventory_cost_pool where sku_id=sk)<>13335 or jsonb_array_length(loxada_merch.count_recovery_options(sk,1))<>0 then raise exception 'full cost recovery mismatch';end if;
 if not exists(select 1 from loxada_merch.inventory_count where id=loss_count and state='loss_reconciled') then raise exception 'original loss overwritten';end if;
 k3:=gen_random_uuid();insert into loxada_merch.inventory_count(id,sku_id,stock_revision,expected_on_hand,expected_reserved,expected_allocated,observed_on_hand,count_evidence,counted_by,state) select k3,sk,revision,on_hand,reserved,allocated,5,'Rollback excess count',ad,'discrepancy' from loxada_merch.stock where sku_id=sk;
 denied:=false;begin perform loxada_merch.reconcile_count_recovery(ad,p||jsonb_build_object('id',k3));exception when raise_exception then if sqlerrm='recovery exceeds original count loss' then denied:=true;else raise;end if;end;if not denied or not loxada_merch.stock_count_hold(sk) then raise exception 'excess recovery allowed';end if;
 k3:=gen_random_uuid();insert into loxada_merch.inventory_count(id,sku_id,stock_revision,expected_on_hand,expected_reserved,expected_allocated,observed_on_hand,count_evidence,counted_by,state) select k3,other_sku,revision,on_hand,reserved,allocated,1,'Rollback different SKU count',ad,'discrepancy' from loxada_merch.stock where sku_id=other_sku;
 denied:=false;begin perform loxada_merch.reconcile_count_recovery(ad,p||jsonb_build_object('id',k3));exception when raise_exception then if sqlerrm='verified original count loss required' then denied:=true;else raise;end if;end;if not denied then raise exception 'cross SKU recovery allowed';end if;
 if (select sum((payload->>'quantity')::bigint) from loxada_merch.outbox where event_type='stock.movement.recorded' and payload->>'movement_kind'='count_recovery' and payload->>'loss_movement_id'=loss_id::text)<>3 then raise exception 'source recovery evidence mismatch';end if;
 j:=loxada_merch.source_evidence_audit();if j->>'complete' is distinct from 'true' then raise exception 'source audit mismatch: %',j;end if;
end $test$;
select 'passed: exact count loss recovery, partial centavo allocation, role/provenance/cross-SKU/excess denial, replay, stock hold and source audit' result;
rollback;