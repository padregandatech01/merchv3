-- Rollback structural fixture for the read-only completion projection.
-- No actual role authentication, external authorization, stock processing, provider or signed transfer.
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
 insert into loxada_merch.supplier_quote(id,request_id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,lead_days,pack_size,rights_terms,payment_due_days,advance_minor) values(qt,req,su,sk,12,10000,'Rollback quotation',now()+interval '7 days',7,1,'Fixture only',15,60000);
 insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,evidence_hash,created_by,advance_minor) values(su,sk,12,10000,repeat('a',64),ad,60000) returning id into it;
 update loxada_merch.supplier_quote set intent_id=it where id=qt;
 -- Synthetic relational fixture records only, never an actual authorization.
 insert into loxada_merch.authority_evidence(id,supplier_id,sku_id,quantity,unit_cost_minor,amount_minor,currency,evidence_hash,expires_at) values(hold_key,su,sk,12,10000,120000,'PHP',repeat('a',64),now()+interval '1 day');
 update loxada_merch.procurement_intent set state='granted',hold_id=hold_key,granted_at=now() where id=it;
 update loxada_merch.supplier_quote set supplier_decision='accepted',supplier_decided_at=now() where id=qt;
 insert into loxada_merch.supplier_commitment(supplier_id,sku_id,authority_id,quantity,unit_cost_minor) values(su,sk,hold_key,12,10000) returning id into c;
 update loxada_merch.procurement_intent set state='bound',terminal_key=gen_random_uuid(),terminal_at=now(),commitment_id=c where id=it;
 j:=loxada_merch.supplier_completion(c);
 if j->>'state' is distinct from 'supply_outstanding' or j->>'outstanding_quantity' is distinct from '12' or j->>'recognized_finance_complete' is distinct from 'false' then raise exception 'initial state incorrect: %',j;end if;
 if loxada_merch.supplier_completion_with_record(c)->>'completion_revision' is not null then raise exception 'unfinished order offered completion revision';end if;
 insert into loxada_merch.supplier_advance(id,commitment_id,supplier_id,amount_minor,invoice_ref,confirmed_by,confirmed_at,provider_effect_key) values(adv,c,su,60000,'rollback-advance-'||adv,ad,now(),'rollback-advance:'||adv);
 for n in select unnest(array[4,8]) loop
  gross:=n*10000;offset_minor:=case when n=4 then 40000 else 20000 end;cash:=gross-offset_minor;
  insert into loxada_merch.receipt(commitment_id,operation_key,quantity,accepted_by) values(c,'rollback-receipt:'||gen_random_uuid(),n,ad) returning id into rc;
  insert into loxada_merch.supply_delivery(commitment_id,operation_key,quantity,evidence,receipt_id,inspected_at,accepted_quantity,rejection_reason,observed_quantity,observation_evidence,observed_at,observed_by,rejected_disposition)
  values(c,gen_random_uuid(),n+case when n=4 then 1 else 0 end,'Rollback shipment',rc,now(),n,case when n=4 then 'One rejected unit' end,n+case when n=4 then 1 else 0 end,'Rollback observation',now(),ad,case when n=4 then 'quarantined' end) returning id into dl;
  if n=4 then quarantine_key:=dl;end if;
  insert into loxada_merch.supplier_payable(receipt_id,commitment_id,supplier_id,amount_minor,currency,due_on) values(rc,c,su,gross,'PHP',current_date) returning id into py;
  insert into loxada_merch.supplier_invoice(id,payable_id,supplier_id,invoice_ref,amount_minor) values(gen_random_uuid(),py,su,'rollback-invoice:'||py,gross) returning id into inv;
  if n=8 then
   j:=loxada_merch.supplier_completion(c);
   if j->>'state' is distinct from 'supply_outstanding' or j->>'outstanding_quantity' is distinct from '0' or j->>'quarantined_quantity' is distinct from '1' or j->>'outstanding_payable_minor' is distinct from '80000' then raise exception 'quarantine and payable incorrectly combined: %',j;end if;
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
 if j->>'state' is distinct from 'supply_finance_reconciled' or j->>'gross_payable_minor' is distinct from '120000' or j->>'applied_advance_minor' is distinct from '60000' or j->>'residual_cash_minor' is distinct from '60000' or j->>'unapplied_advance_minor' is distinct from '0' then raise exception 'completed conservation mismatch: %',j;end if;
 first_revision:=loxada_merch.supplier_completion_revision(c);
 if first_revision is null or length(first_revision)<>64 then raise exception 'completion evidence digest missing';end if;
 perform set_config('TimeZone','Asia/Manila',true);
 if loxada_merch.supplier_completion_revision(c) is distinct from first_revision then raise exception 'timezone changed evidence digest';end if;
 perform set_config('TimeZone','UTC',true);
 insert into loxada_merch.supplier_completion_record(id,commitment_id,evidence_hash,reconciliation,review_evidence,recorded_by) values(first_record,c,first_revision,j,'Rollback-only completed scope fixture',ad);
 if loxada_merch.supplier_completion_with_record(c)->>'record_current' is distinct from 'true' then raise exception 'record not current';end if;
 insert into loxada_merch.supplier_payable_dispute_event(id,payable_id,actor_id,action,evidence) values(gen_random_uuid(),py,su,'raise','Rollback concern');
 if loxada_merch.supplier_completion_with_record(c)->>'record_current' is distinct from 'false' or loxada_merch.supplier_completion_with_record(c)->'completion_record'->>'id' is distinct from first_record::text then raise exception 'later concern did not supersede previous record';end if;
 if loxada_merch.supplier_completion(c)->>'state' is distinct from 'concern_outstanding' then raise exception 'unresolved concern not visible';end if;
 insert into loxada_merch.supplier_payable_dispute_event(id,payable_id,actor_id,action,evidence) values(gen_random_uuid(),py,ad,'respond','Rollback response');
 if loxada_merch.supplier_completion(c)->>'state' is distinct from 'concern_outstanding' then raise exception 'unacknowledged response counted as resolution';end if;
 insert into loxada_merch.supplier_payable_dispute_event(id,payable_id,actor_id,action,evidence) values(gen_random_uuid(),py,su,'acknowledge','Rollback acknowledgement');
 if loxada_merch.supplier_completion(c)->>'state' is distinct from 'supply_finance_reconciled' then raise exception 'acknowledged concern still open';end if;
 j:=loxada_merch.supplier_completion(c);second_revision:=loxada_merch.supplier_completion_revision(c);
 if second_revision is null or second_revision=first_revision or loxada_merch.supplier_completion_with_record(c)->>'record_current' is distinct from 'false' then raise exception 'new concern history incorrectly restored prior completion';end if;
 insert into loxada_merch.supplier_completion_record(id,commitment_id,evidence_hash,reconciliation,review_evidence,recorded_by) values(second_record,c,second_revision,j,'Rollback-only renewed review fixture',ad);
 if loxada_merch.supplier_completion_with_record(c)->>'record_current' is distinct from 'true' or (select count(*) from loxada_merch.supplier_completion_record where commitment_id=c)<>2 then raise exception 'completion history lost';end if;
end $test$;
select 'passed: completion record evidence digest, timezone invariance, later dispute supersession, renewed completion and immutable history' result;
rollback;