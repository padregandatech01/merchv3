-- Rollback-only relational authority and delivery fixtures; private inspection helper exercised, no actual sign-in or network.
begin;
do $test$
declare ad uuid; su uuid; pr uuid; sk uuid; req uuid:=gen_random_uuid(); qt uuid:=gen_random_uuid(); it uuid; hold_key uuid:=gen_random_uuid(); c uuid; rc uuid; dl uuid; dl2 uuid; zero_delivery uuid; denied boolean; payload jsonb; j jsonb; k uuid:=gen_random_uuid(); blocked uuid;
begin
 select id into strict ad from loxada_merch.account where role='administrator' and active limit 1;
 select id into strict su from loxada_merch.account where role='wholesale_supplier' and active limit 1;
 insert into loxada_merch.supplier_relationship(supplier_id,active,evidence,reviewed_by) values(su,true,'Rollback fixture',ad) on conflict do nothing;
 insert into loxada_merch.product(name,category,created_by) values('Rollback supplier completion','Rollback fixture',ad) returning id into pr;
 insert into loxada_merch.sku(product_id,code,name,variant_label,category,rights_reference) values(pr,'rollback-'||gen_random_uuid(),'Rollback item','Standard','Rollback fixture','Fixture only') returning id into sk;
 insert into loxada_merch.supply_request(id,supplier_id,sku_id,quantity,specifications,required_by,created_by) values(req,su,sk,100,'Rollback specification',current_date+30,ad);
 insert into loxada_merch.supplier_quote(id,request_id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,lead_days,pack_size,rights_terms,payment_due_days,advance_minor) values(qt,req,su,sk,100,10000,'Rollback quotation',now()+interval '7 days',7,1,'Fixture only',15,0);
 insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,evidence_hash,created_by,advance_minor) values(su,sk,100,10000,repeat('a',64),ad,0) returning id into it;
 update loxada_merch.supplier_quote set intent_id=it where id=qt;
 -- Synthetic relational fixture records only, never an actual authorization.
 insert into loxada_merch.authority_evidence(id,supplier_id,sku_id,quantity,unit_cost_minor,amount_minor,currency,evidence_hash,expires_at) values(hold_key,su,sk,100,10000,1000000,'PHP',repeat('a',64),now()+interval '1 day');
 update loxada_merch.procurement_intent set state='granted',hold_id=hold_key,granted_at=now() where id=it;
 update loxada_merch.supplier_quote set supplier_decision='accepted',supplier_decided_at=now() where id=qt;
 insert into loxada_merch.supplier_commitment(supplier_id,sku_id,authority_id,quantity,unit_cost_minor) values(su,sk,hold_key,100,10000) returning id into c;
 update loxada_merch.procurement_intent set state='bound',terminal_key=gen_random_uuid(),terminal_at=now(),commitment_id=c where id=it;
 insert into loxada_merch.supply_delivery(commitment_id,operation_key,quantity,evidence,observed_quantity,observation_evidence,observed_at,observed_by)
 values(c,gen_random_uuid(),100,'Rollback shipment',80,'Rollback actual receipt',now(),ad) returning id into dl;
 payload:=jsonb_build_object('id',dl,'quantity','70','quarantined','6','returned_to_supplier','4','evidence','Rollback: 20 missing, six held, four returned');
 denied:=false;begin perform loxada_merch.inspect_supplier_delivery(su,payload);exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'supplier inspection allowed';end if;
 denied:=false;begin perform loxada_merch.inspect_supplier_delivery(ad,payload||jsonb_build_object('quarantined','7'));exception when raise_exception then if sqlerrm='inspection quantities must match actual receipt' then denied:=true;else raise;end if;end;if not denied then raise exception 'overallocated disposition accepted';end if;
 if exists(select 1 from loxada_merch.receipt where commitment_id=c) then raise exception 'invalid inspection created stock';end if;
 rc:=loxada_merch.inspect_supplier_delivery(ad,payload);
 if loxada_merch.inspect_supplier_delivery(ad,payload)<>rc then raise exception 'inspection replay mismatch';end if;
 denied:=false;begin perform loxada_merch.inspect_supplier_delivery(ad,payload||jsonb_build_object('quarantined','5','returned_to_supplier','5'));exception when raise_exception then if sqlerrm='inspection conflict' then denied:=true;else raise;end if;end;if not denied then raise exception 'conflicting replay accepted';end if;
 if not exists(select 1 from loxada_merch.supply_delivery where id=dl and inspected_by=ad and rejected_disposition='mixed' and accepted_quantity=70 and quarantined_quantity=6 and returned_to_supplier_quantity=4) then raise exception 'inspection evidence mismatch';end if;
 if (select on_hand from loxada_merch.stock where sku_id=sk) is distinct from 70::bigint or (select sum(amount_minor) from loxada_merch.supplier_payable where commitment_id=c) is distinct from 700000::numeric or (select remaining_quantity from loxada_merch.quarantine_custody where source_kind='supply' and source_id=dl) is distinct from 6::bigint then raise exception 'stock/payable/custody mismatch';end if;
 j:=loxada_merch.supplier_completion(c);if j->>'outstanding_quantity' is distinct from '30' or j->>'quarantined_quantity' is distinct from '6' or j->>'evidence_issue' is distinct from 'false' then raise exception 'completion evidence mismatch: %',j;end if;
 payload:=jsonb_build_object('id',dl,'key',k,'reason','supply','disposition','accepted_after_reinspection','quantity','4','evidence','Rollback corrected actual units');
 denied:=false;begin perform loxada_merch.accept_quarantined_supply(su,payload);exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'supplier reinspection allowed';end if;
 insert into loxada_merch.supply_delivery(commitment_id,operation_key,quantity,evidence) values(c,gen_random_uuid(),30,'Rollback incoming replacement') returning id into blocked;
 denied:=false;begin perform loxada_merch.accept_quarantined_supply(ad,payload);exception when raise_exception then if sqlerrm='reinspection exceeds remaining uncommitted supply' then denied:=true;else raise;end if;end;if not denied then raise exception 'incoming overlap accepted';end if;
 delete from loxada_merch.supply_delivery where id=blocked;
 denied:=false;begin perform loxada_merch.accept_quarantined_supply(ad,payload||jsonb_build_object('quantity','7'));exception when raise_exception then if sqlerrm='quantity exceeds current quarantined custody' then denied:=true;else raise;end if;end;if not denied then raise exception 'excess custody accepted';end if;
 if loxada_merch.accept_quarantined_supply(ad,payload)<>k or loxada_merch.accept_quarantined_supply(ad,payload)<>k then raise exception 'reinspection replay mismatch';end if;
 denied:=false;begin perform loxada_merch.accept_quarantined_supply(ad,payload||jsonb_build_object('quantity','3'));exception when raise_exception then if sqlerrm='release replay conflict' then denied:=true;else raise;end if;end;if not denied then raise exception 'conflicting replay accepted';end if;
 if (select on_hand from loxada_merch.stock where sku_id=sk)<>74 or (select sum(amount_minor) from loxada_merch.supplier_payable where commitment_id=c)<>740000 or loxada_merch.supply_uncommitted_quantity(c)<>26 or (select remaining_quantity from loxada_merch.quarantine_custody where source_kind='supply' and source_id=dl)<>2 then raise exception 'reinspection conservation mismatch';end if;
 if not exists(select 1 from loxada_merch.supply_delivery where id=dl and accepted_quantity=70 and quarantined_quantity=6) then raise exception 'original inspection overwritten';end if;
 j:=loxada_merch.supplier_completion(c);if j->>'outstanding_quantity' is distinct from '26' or j->>'evidence_issue' is distinct from 'false' then raise exception 'reinspection evidence mismatch: %',j;end if;
 insert into loxada_merch.quarantine_release(id,supply_delivery_id,quantity,disposition,evidence,recorded_by) values(gen_random_uuid(),dl,2,'returned_to_supplier','Rollback physical return',ad);
 insert into loxada_merch.supply_delivery(commitment_id,operation_key,quantity,evidence,observed_quantity,observation_evidence,observed_at,observed_by) values(c,gen_random_uuid(),26,'Rollback corrective shipment',26,'Rollback receipt',now(),ad) returning id into dl2;
 perform loxada_merch.inspect_supplier_delivery(ad,jsonb_build_object('id',dl2,'quantity','26','quarantined','0','returned_to_supplier','0'));
 if (select on_hand from loxada_merch.stock where sku_id=sk)<>100 or (select sum(amount_minor) from loxada_merch.supplier_payable where commitment_id=c)<>1000000 or loxada_merch.supplier_completion(c)->>'supply_complete' is distinct from 'true' then raise exception 'final conservation mismatch';end if;
 j:=loxada_merch.source_evidence_audit();if j->>'complete' is distinct from 'true' then raise exception 'source audit mismatch: %',j;end if;
end $test$;
select 'passed: corrected supplier custody, exact replay, role/custody/incoming overlap denial, immutable inspection, stock/payable conservation and complete source evidence' result;
rollback;