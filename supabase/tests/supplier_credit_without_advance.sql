-- Rollback-only relational authority fixture. Private helpers exercised with existing scoped account rows; no authentication or actual authorization, no live payment or network.
begin;
do $test$
declare ad loxada_merch.account;su loxada_merch.account;buyer loxada_merch.account;pr uuid;sk uuid;req uuid:=gen_random_uuid();qt uuid:=gen_random_uuid();it uuid;h uuid:=gen_random_uuid();c uuid;hash text;rc uuid;py uuid;inv uuid;note_key uuid;old_note uuid;balance_key uuid;n integer;gross bigint;credit bigint;denied boolean;payload jsonb;j jsonb;note_data jsonb;grant_payload jsonb;grant_time timestamptz:=clock_timestamp();
begin
 select * into strict ad from loxada_merch.account where role='administrator' and active limit 1;
 select * into strict su from loxada_merch.account where role='wholesale_supplier' and active limit 1;
 select * into strict buyer from loxada_merch.account where role='buyer' and active limit 1;
 insert into loxada_merch.supplier_relationship(supplier_id,active,evidence,reviewed_by) values(su.id,true,'Rollback fixture',ad.id) on conflict do nothing;
 insert into loxada_merch.product(name,category,created_by) values('Rollback credit','Rollback fixture',ad.id) returning id into pr;
 insert into loxada_merch.sku(product_id,code,name,variant_label,category,rights_reference) values(pr,'rollback-'||gen_random_uuid(),'Rollback item','Standard','Rollback fixture','Fixture only') returning id into sk;
 insert into loxada_merch.supply_request(id,supplier_id,sku_id,quantity,specifications,required_by,created_by) values(req,su.id,sk,12,'Rollback specification',current_date+30,ad.id);
 insert into loxada_merch.supplier_quote(id,request_id,supplier_id,sku_id,quantity,unit_cost_minor,fixed_fee_minor,terms,valid_until,lead_days,pack_size,rights_terms,payment_due_days,advance_minor,credit_limit_minor,credit_terms) values(qt,req,su.id,sk,12,null,120001,'Rollback quotation',now()+interval '7 days',7,1,'Fixture only',15,0,50000,'Rollback credit note terms') returning credit_terms_hash into hash;
 insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,fixed_fee_minor,evidence_hash,created_by,advance_minor,credit_limit_minor,credit_terms_hash) values(su.id,sk,12,null,120001,repeat('a',64),ad.id,0,50000,hash) returning id into it;
 update loxada_merch.supplier_quote set intent_id=it where id=qt;
 update loxada_merch.procurement_intent set state='requested' where id=it;
 grant_payload:=jsonb_build_object('hold_id',h,'intent_id',it,'version',1,'supplier_id',su.id,'sku_id',sk,'quantity','12','unit_cost_minor',null::text,'fixed_fee_minor','120001','amount_minor','120001','currency','PHP','evidence_hash',repeat('a',64),'granted_at',grant_time,'expires_at',grant_time+interval '1 day','credit_limit_minor','50000','credit_terms_hash',hash);
 denied:=false;begin perform loxada_link.receive_grant('hq-v3-classroom',grant_payload||jsonb_build_object('credit_limit_minor','50001'));exception when raise_exception then if sqlerrm='grant credit scope mismatch' then denied:=true;else raise;end if;end;if not denied then raise exception 'mismatched credit grant accepted';end if;
 perform loxada_link.receive_grant('hq-v3-classroom',grant_payload);perform loxada_link.receive_grant('hq-v3-classroom',grant_payload);
 if not exists(select 1 from loxada_merch.authority_evidence where id=h and credit_limit_minor=50000 and credit_terms_hash=hash) then raise exception 'exact credit grant evidence missing';end if;
 update loxada_merch.supplier_quote set supplier_decision='accepted',supplier_decided_at=now() where id=qt;
 insert into loxada_merch.supplier_commitment(supplier_id,sku_id,authority_id,quantity,unit_cost_minor,fixed_fee_minor) values(su.id,sk,h,12,null,120001) returning id into c;
 update loxada_merch.procurement_intent set state='bound',terminal_key=gen_random_uuid(),terminal_at=now(),commitment_id=c where id=it;
 -- Explicit rollback classroom configuration; actual provider never called.
 update loxada_merch.checkout_config set supplier_sandbox_enabled=true where singleton;
 for n in select unnest(array[4,8]) loop
  gross:=case when n=4 then 40000 else 80001 end;credit:=case when n=4 then 40000 else 10000 end;
  rc:=loxada_merch.accept_receipt(ad.id,c,'rollback-receipt:'||gen_random_uuid(),n);
  insert into loxada_merch.supply_delivery(commitment_id,operation_key,quantity,evidence,receipt_id,inspected_at,accepted_quantity,observed_quantity,observation_evidence,observed_at,observed_by) values(c,gen_random_uuid(),n,'Rollback delivery',rc,now(),n,n,'Rollback observation',now(),ad.id);
  insert into loxada_merch.supplier_payable(receipt_id,commitment_id,supplier_id,amount_minor,currency,due_on) values(rc,c,su.id,gross,'PHP',current_date) returning id into py;
  insert into loxada_merch.supplier_invoice(id,payable_id,supplier_id,invoice_ref,amount_minor) values(gen_random_uuid(),py,su.id,'rollback-invoice:'||py,gross) returning id into inv;
  note_key:=gen_random_uuid();note_data:=jsonb_build_object('id',py,'key',note_key,'cost',credit::text,'invoice_ref','rollback-credit:'||note_key,'evidence','Rollback eligibility evidence');
  denied:=false;begin perform loxada_merch.manage_supplier_credit(buyer,'issue_supplier_credit',note_data);exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'buyer issued credit';end if;
  if n=8 then
   denied:=false;begin perform loxada_merch.manage_supplier_credit(su,'issue_supplier_credit',note_data||jsonb_build_object('cost','10001'));exception when raise_exception then if sqlerrm='credit exceeds agreed scope' then denied:=true;else raise;end if;end;if not denied then raise exception 'cumulative credit cap not enforced';end if;
  end if;
  if loxada_merch.manage_supplier_credit(su,'issue_supplier_credit',note_data)<>note_key or loxada_merch.manage_supplier_credit(su,'issue_supplier_credit',note_data)<>note_key then raise exception 'credit issue/replay failed';end if;
  if n=4 then
   old_note:=note_key;perform loxada_merch.manage_supplier_credit(su,'withdraw_supplier_credit',jsonb_build_object('id',py,'revision',old_note,'evidence','Correction fixture'));
   note_key:=gen_random_uuid();note_data:=note_data||jsonb_build_object('key',note_key,'invoice_ref','rollback-credit:'||note_key);
   perform loxada_merch.manage_supplier_credit(su,'issue_supplier_credit',note_data);
   denied:=false;begin perform loxada_merch.manage_supplier_credit(ad,'settle_supplier_credit',jsonb_build_object('id',py,'revision',old_note,'decision','reviewed'));exception when raise_exception then if sqlerrm='credit note changed' then denied:=true;else raise;end if;end;if not denied then raise exception 'withdrawn note applied';end if;
  end if;
  if exists(select 1 from loxada_merch.supplier_balance where payable_id=py) then raise exception 'credit note created financial effect before review';end if;
  denied:=false;begin perform loxada_merch.manage_supplier_credit(su,'settle_supplier_credit',jsonb_build_object('id',py,'revision',note_key,'decision','reviewed'));exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'supplier self-applied credit';end if;
  payload:=jsonb_build_object('id',py,'revision',note_key,'decision','reviewed');
  balance_key:=loxada_merch.manage_supplier_credit(ad,'settle_supplier_credit',payload);
  if loxada_merch.manage_supplier_credit(ad,'settle_supplier_credit',payload)<>balance_key then raise exception 'credit closure replay duplicated';end if;
  if not exists(select 1 from loxada_merch.supplier_balance where id=balance_key and credit_minor=credit and advance_minor=0 and advance_id is null and cash_minor=case when n=4 then 0 else 70001 end and (provider_effect_key is not null)=(n=8)) then raise exception 'credit, advance, residual cash mismatch';end if;
 end loop;
 j:=loxada_merch.supplier_completion(c);
 if j->>'state' is distinct from 'supply_finance_reconciled' or j->>'credit_applied_minor' is distinct from '50000' or j->>'applied_advance_minor' is distinct from '0' or j->>'residual_cash_minor' is distinct from '70001' or j->>'gross_payable_minor' is distinct from '120001' then raise exception 'completion mismatch: %',j;end if;
 if (select quantity from loxada_merch.inventory_cost_pool where sku_id=sk)<>12 or (select value_minor from loxada_merch.inventory_cost_pool where sku_id=sk)<>120001 then raise exception 'credit mutated acquisition or stock';end if;
 j:=loxada_merch.source_evidence_audit();if j->>'complete' is distinct from 'true' then raise exception 'source evidence mismatch: %',j;end if;
end $test$;
select 'passed: exact credit grant replay and mismatch denial, full noncash credit without advance, partial credit and cash, source evidence' result;
rollback;