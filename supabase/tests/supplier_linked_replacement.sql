-- Rollback-only relational authority and delivery fixtures; private inspection helper exercised, no actual sign-in or network.
begin;
do $test$
declare ad uuid; su uuid; pr uuid; sk uuid; req uuid:=gen_random_uuid(); qt uuid:=gen_random_uuid(); it uuid; hold_key uuid:=gen_random_uuid(); c uuid; rc uuid; dl uuid; dl2 uuid; zero_delivery uuid; denied boolean; payload jsonb; j jsonb; aa loxada_merch.account;sa loxada_merch.account;buyer loxada_merch.account; k uuid;decision jsonb;response jsonb;hsh text;replacement uuid:=gen_random_uuid();replacement_quote uuid:=gen_random_uuid();replacement_intent uuid;rp jsonb;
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
 insert into loxada_merch.quarantine_release(id,supply_delivery_id,quantity,disposition,evidence,recorded_by) values(gen_random_uuid(),dl,6,'returned_to_supplier','Rollback actual custody removal',ad);
 
 select * into strict aa from loxada_merch.account where id=ad;
 select * into strict sa from loxada_merch.account where id=su;
 select * into strict buyer from loxada_merch.account where role='buyer' and active limit 1;
 rp:=jsonb_build_object('id',c,'key',replacement,'quantity','25','terms','Rollback revised specification','required_by',current_date+30);
 denied:=false;begin perform loxada_merch.create_replacement_request(ad,rp);exception when raise_exception then if sqlerrm='effective termination required' then denied:=true;else raise;end if;end;if not denied then raise exception 'replacement before termination';end if;
 k:=gen_random_uuid();payload:=jsonb_build_object('id',c,'key',k,'evidence','Rollback mutual termination of remaining 30 units','decision','no_additional_compensation');
 denied:=false;begin perform loxada_merch.manage_termination(buyer,'propose_termination',payload);exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'buyer proposed termination';end if;
 if loxada_merch.manage_termination(aa,'propose_termination',payload)<>k then raise exception 'proposal missing';end if;
 if loxada_merch.manage_termination(aa,'propose_termination',payload)<>k then raise exception 'proposal replay';end if;
 payload:=jsonb_build_object('id',c,'revision',k,'decision','no_additional_compensation','evidence','Rollback supplier explicitly agrees no additional compensation');
 if loxada_merch.manage_termination(sa,'accept_termination',payload)<>k then raise exception 'supplier acceptance failed';end if;
 if loxada_merch.supply_uncommitted_quantity(c)<>30 then raise exception 'premature termination';end if;
 select request_hash into strict hsh from loxada_merch.supplier_termination where id=k;
 decision:=jsonb_build_object('request_id',k,'request_hash',hsh,'decision','approved','evidence','Rollback executive decision fixture','decided_at',clock_timestamp(),'expires_at',clock_timestamp()+interval '1 hour');
 denied:=false;begin perform loxada_link.receive_termination_decision('hq-v3-classroom',decision||jsonb_build_object('request_hash',repeat('f',64)));exception when raise_exception then if sqlerrm='termination decision scope mismatch' then denied:=true;else raise;end if;end;if not denied then raise exception 'mismatched grant applied';end if;
 response:=loxada_link.receive_termination_decision('hq-v3-classroom',decision);
 if response->>'outcome' is distinct from 'terminated' or response is distinct from loxada_link.receive_termination_decision('hq-v3-classroom',decision) then raise exception 'termination or replay failed: %',response;end if;
 j:=loxada_merch.supplier_completion(c);
 if j->>'cancelled_quantity' is distinct from '30' or j->>'outstanding_quantity' is distinct from '0' or j->>'state' is distinct from 'finance_outstanding' or j->>'outstanding_payable_minor' is distinct from '700000' or j->>'supply_complete' is distinct from 'true' then raise exception 'surviving obligation mismatch: %',j;end if;
 if loxada_merch.supply_uncommitted_quantity(c)<>0 or (select quantity from loxada_merch.supplier_commitment where id=c)<>100 or (select on_hand from loxada_merch.stock where sku_id=sk)<>70 then raise exception 'termination modified history or stock';end if;
 denied:=false;begin perform loxada_merch.accept_receipt(ad,c,'rollback after termination',1);exception when raise_exception then if sqlerrm='remaining supply terminated' then denied:=true;else raise;end if;end;if not denied then raise exception 'receipt after termination';end if;
 if loxada_merch.source_evidence_audit()->>'complete' is distinct from 'true' then raise exception 'source audit mismatch';end if;

 denied:=false;begin perform loxada_merch.create_replacement_request(su,rp);exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'supplier creates replacement';end if;
 if loxada_merch.create_replacement_request(ad,rp)<>replacement or loxada_merch.create_replacement_request(ad,rp)<>replacement then raise exception 'replacement replay mismatch';end if;
 denied:=false;begin perform loxada_merch.create_replacement_request(ad,rp||jsonb_build_object('quantity','26'));exception when raise_exception then if sqlerrm='replacement request conflict' then denied:=true;else raise;end if;end;if not denied then raise exception 'changed replay allowed';end if;
 denied:=false;begin perform loxada_merch.create_replacement_request(ad,rp||jsonb_build_object('key',gen_random_uuid()));exception when raise_exception then if sqlerrm='replacement request already exists' then denied:=true;else raise;end if;end;if not denied then raise exception 'second replacement allowed';end if;
 if not exists(select 1 from loxada_merch.supply_request r where r.id=replacement and r.predecessor_termination_id=k and r.supplier_id=su and r.sku_id=sk and r.quantity=25) then raise exception 'lineage missing';end if;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sk,'Rollback fixture','Rollback evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',ad);
 insert into loxada_merch.supplier_quote(id,request_id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,lead_days,pack_size,rights_terms,payment_due_days,advance_minor) values(replacement_quote,replacement,su,sk,25,11000,'Rollback revised terms',now()+interval '7 days',7,1,'Fixture only',15,0);
 insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,evidence_hash,created_by,advance_minor) values(su,sk,25,11000,repeat('b',64),ad,0) returning id into replacement_intent;
 update loxada_merch.supplier_quote set intent_id=replacement_intent where id=replacement_quote;
 perform loxada_link.request_intent(replacement_intent,ad);
 if not exists(select 1 from loxada_link.job j0 where j0.operation='authority.intent' and j0.payload->>'intent_id'=replacement_intent::text and j0.payload->>'predecessor_termination_id'=k::text and j0.payload->>'quantity'='25' and j0.payload->>'unit_cost_minor'='11000') then raise exception 'replacement authority lineage missing';end if;
 if loxada_merch.supply_uncommitted_quantity(c)<>0 or (select on_hand from loxada_merch.stock where sku_id=sk)<>70 or (select sum(amount_minor) from loxada_merch.supplier_payable where commitment_id=c)<>700000 then raise exception 'original obligation altered';end if;
end $test$;
select 'passed: linked replacement request, pretermination and role denial, exact replay, one successor request, signed intent lineage, original obligation preserved' result;
rollback;