-- Rollback-only fixed-fee contract fixture; tests local receipt function and source evidence, not genuine role authentication, external authority or provider. Advance/balance are direct relational fixtures; missing source events must be detected.
begin;
do $test$
declare ad uuid; su uuid; pr uuid; sk uuid; req uuid:=gen_random_uuid(); qt uuid:=gen_random_uuid(); it uuid; hold_key uuid:=gen_random_uuid(); c uuid; adv uuid:=gen_random_uuid(); rc uuid; dl uuid; quarantine_key uuid; py uuid; inv uuid; n integer; gross bigint; offset_minor bigint; cash bigint; j jsonb; first_revision text; second_revision text; first_record uuid:=gen_random_uuid(); second_record uuid:=gen_random_uuid();
begin
 select id into strict ad from loxada_merch.account where role='administrator' and active limit 1;
 select id into strict su from loxada_merch.account where role='wholesale_supplier' and active limit 1;
 insert into loxada_merch.supplier_relationship(supplier_id,active,evidence,reviewed_by) values(su,true,'Rollback fixture',ad) on conflict do nothing;
 insert into loxada_merch.product(name,category,created_by) values('Rollback supplier completion','Rollback fixture',ad) returning id into pr;
 insert into loxada_merch.sku(product_id,code,name,variant_label,category,rights_reference) values(pr,'rollback-'||gen_random_uuid(),'Rollback item','Standard','Rollback fixture','Fixture only') returning id into sk;
 insert into loxada_merch.supply_request(id,supplier_id,sku_id,quantity,specifications,required_by,created_by) values(req,su,sk,12,'Rollback specification',current_date+30,ad);
 insert into loxada_merch.supplier_quote(id,request_id,supplier_id,sku_id,quantity,unit_cost_minor,fixed_fee_minor,terms,valid_until,lead_days,pack_size,rights_terms,payment_due_days,advance_minor) values(qt,req,su,sk,12,null,120001,'Rollback quotation',now()+interval '7 days',7,1,'Fixture only',15,60000);
 insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,fixed_fee_minor,evidence_hash,created_by,advance_minor) values(su,sk,12,null,120001,repeat('a',64),ad,60000) returning id into it;
 update loxada_merch.supplier_quote set intent_id=it where id=qt;
 -- Synthetic relational fixture records only, never an actual authorization.
 insert into loxada_merch.authority_evidence(id,supplier_id,sku_id,quantity,unit_cost_minor,fixed_fee_minor,amount_minor,currency,evidence_hash,expires_at) values(hold_key,su,sk,12,null,120001,120001,'PHP',repeat('a',64),now()+interval '1 day');
 update loxada_merch.procurement_intent set state='granted',hold_id=hold_key,granted_at=now() where id=it;
 update loxada_merch.supplier_quote set supplier_decision='accepted',supplier_decided_at=now() where id=qt;
 insert into loxada_merch.supplier_commitment(supplier_id,sku_id,authority_id,quantity,unit_cost_minor,fixed_fee_minor) values(su,sk,hold_key,12,null,120001) returning id into c;
 update loxada_merch.procurement_intent set state='bound',terminal_key=gen_random_uuid(),terminal_at=now(),commitment_id=c where id=it;
 j:=loxada_merch.supplier_completion(c);
 if j->>'state' is distinct from 'supply_outstanding' or j->>'outstanding_quantity' is distinct from '12' or j->>'recognized_finance_complete' is distinct from 'false' then raise exception 'initial state incorrect: %',j;end if;
 if loxada_merch.supplier_completion_with_record(c)->>'completion_revision' is not null then raise exception 'unfinished order offered completion revision';end if;
 insert into loxada_merch.supplier_advance(id,commitment_id,supplier_id,amount_minor,invoice_ref,confirmed_by,confirmed_at,provider_effect_key) values(adv,c,su,60000,'rollback-advance-'||adv,ad,now(),'rollback-advance:'||adv);
 for n in select unnest(array[4,8]) loop
  gross:=case when n=4 then 40000 else 80001 end;offset_minor:=case when n=4 then 40000 else 20000 end;cash:=gross-offset_minor;
  rc:=loxada_merch.accept_receipt(ad,c,'rollback-receipt:'||gen_random_uuid(),n);
  insert into loxada_merch.supply_delivery(commitment_id,operation_key,quantity,evidence,receipt_id,inspected_at,accepted_quantity,rejection_reason,observed_quantity,observation_evidence,observed_at,observed_by,rejected_disposition)
  values(c,gen_random_uuid(),n+case when n=4 then 1 else 0 end,'Rollback shipment',rc,now(),n,case when n=4 then 'One rejected unit' end,n+case when n=4 then 1 else 0 end,'Rollback observation',now(),ad,case when n=4 then 'quarantined' end) returning id into dl;
  if n=4 then quarantine_key:=dl;end if;
  insert into loxada_merch.supplier_payable(receipt_id,commitment_id,supplier_id,amount_minor,currency,due_on) values(rc,c,su,gross,'PHP',current_date) returning id into py;
  insert into loxada_merch.supplier_invoice(id,payable_id,supplier_id,invoice_ref,amount_minor) values(gen_random_uuid(),py,su,'rollback-invoice:'||py,gross) returning id into inv;
  if n=8 then
   j:=loxada_merch.supplier_completion(c);
   if j->>'state' is distinct from 'supply_outstanding' or j->>'outstanding_quantity' is distinct from '0' or j->>'quarantined_quantity' is distinct from '1' or j->>'outstanding_payable_minor' is distinct from '80001' then raise exception 'quarantine and payable incorrectly combined: %',j;end if;
   insert into loxada_merch.quarantine_release(id,supply_delivery_id,quantity,disposition,evidence,recorded_by) values(gen_random_uuid(),quarantine_key,1,'returned_to_supplier','Rollback removal evidence',ad);
   j:=loxada_merch.supplier_completion(c);
   if j->>'state' is distinct from 'finance_outstanding' or j->>'supply_complete' is distinct from 'true' then raise exception 'physical and financial status conflated: %',j;end if;
  end if;
  insert into loxada_merch.supplier_balance(payable_id,invoice_id,advance_id,gross_minor,advance_minor,cash_minor,approved_by,provider_effect_key) values(py,inv,adv,gross,offset_minor,cash,ad,case when cash>0 then 'rollback-balance:'||py end);
  if n=4 then
   j:=loxada_merch.supplier_completion(c);
   if j->>'state' is distinct from 'supply_outstanding' or j->>'outstanding_quantity' is distinct from '8' or j->>'applied_advance_minor' is distinct from '40000' or j->>'unapplied_advance_minor' is distinct from '20000' then raise exception 'partial receipt/advance mismatch: %',j;end if;
  end if;
 end loop;
 j:=loxada_merch.supplier_completion(c);
 if j->>'state' is distinct from 'supply_finance_reconciled' or j->>'gross_payable_minor' is distinct from '120001' or j->>'applied_advance_minor' is distinct from '60000' or j->>'residual_cash_minor' is distinct from '60001' or j->>'unapplied_advance_minor' is distinct from '0' then raise exception 'completed conservation mismatch: %',j;end if;
 if (select sum(acquisition_minor) from loxada_merch.receipt where commitment_id=c)<>120001 or (select value_minor from loxada_merch.inventory_cost_pool where sku_id=sk)<>120001 or (select quantity from loxada_merch.inventory_cost_pool where sku_id=sk)<>12 then raise exception 'fixed fee inventory conservation failed';end if;
 if (select count(*) from loxada_merch.outbox where event_type='supplier.payable.recognized' and payload->>'commitment_key'=c::text and payload->>'fixed_fee_minor'='120001')<>2 then raise exception 'fixed fee payload evidence missing';end if;
 j:=loxada_merch.source_evidence_audit();
 if j->>'missing_cost' is distinct from '0' or j->>'missing_payable' is distinct from '0' or (select count(*) from jsonb_array_elements(j->'families') f where f->>'family' in('supplier.payable.recognized','stock.movement.recorded') and f->>'actual_count'='2' and f->>'expected_count'='2' and f->>'missing_count'='0' and f->>'mismatch_count'='0' and f->>'orphan_count'='0')<>2 then raise exception 'receipt/payable source evidence does not reconcile: %',j;end if;
 -- Direct advance/balance fixtures intentionally lack those outbox events. The audit must detect them.
 if j->>'complete' is distinct from 'false' or not exists(select 1 from jsonb_array_elements(j->'families') f where f->>'family'='supplier.advance.confirmed' and f->>'missing_count'='1') or not exists(select 1 from jsonb_array_elements(j->'families') f where f->>'family'='supplier.balance.closed' and f->>'missing_count'='2') then raise exception 'missing synthetic financial source events not detected: %',j;end if;
 if loxada_merch.allocated_receipt_cost(3,null,1,0,1)<>0 or loxada_merch.allocated_receipt_cost(3,null,1,2,1)<>1 then raise exception 'zero intermediate amount / remainder mismatch';end if;
end $test$;
select 'passed: exact fixed fee, actual receipt cost effects, advance residual, receipt/payable source evidence and centavo remainder' result;
rollback;