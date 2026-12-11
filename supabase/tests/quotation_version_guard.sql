-- Structural rollback fixture only: no session impersonation, actual authority, signed transfer, payment or external effect.
begin;
do $test$
declare admin_id uuid; supplier_id uuid; product_key uuid; sku_key uuid; req uuid:=gen_random_uuid(); other_req uuid:=gen_random_uuid(); q1 uuid:=gen_random_uuid();q2 uuid:=gen_random_uuid();q3 uuid:=gen_random_uuid();e1 uuid:=gen_random_uuid();e2 uuid:=gen_random_uuid();intent_key uuid; rejected boolean;
begin
 select id into strict admin_id from loxada_merch.account where role='administrator' and active limit 1;
 select id into strict supplier_id from loxada_merch.account where role='wholesale_supplier' and active limit 1;
 insert into loxada_merch.supplier_relationship(supplier_id,active,evidence,reviewed_by) values(supplier_id,true,'Rollback-only relationship fixture',admin_id) on conflict do nothing;
 insert into loxada_merch.product(name,category,created_by) values('Rollback quotation test','Rollback fixture',admin_id) returning id into product_key;
 insert into loxada_merch.sku(product_id,code,name,variant_label,category,rights_reference) values(product_key,'rollback-'||gen_random_uuid(),'Rollback variant','Standard','Rollback fixture','No actual commercial rights asserted') returning id into sku_key;
 insert into loxada_merch.supply_request(id,supplier_id,sku_id,quantity,specifications,required_by,created_by) values(req,supplier_id,sku_key,12,'Rollback specification',current_date+30,admin_id),(other_req,supplier_id,sku_key,12,'Separate rollback request',current_date+30,admin_id);
 insert into loxada_merch.supplier_quote(id,request_id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,lead_days,pack_size,rights_terms,payment_due_days,advance_minor) values(q1,req,supplier_id,sku_key,12,10000,'Original quotation',now()+interval '7 days',7,1,'Rollback evidence',15,60000);
 if not exists(select 1 from loxada_merch.quote_version_status where quote_id=q1 and reviewable and revisable and not superseded) then raise exception 'initial version not reviewable';end if;
 rejected:=false;begin
 insert into loxada_merch.supplier_quote(request_id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,lead_days,pack_size,rights_terms,payment_due_days) values(req,supplier_id,sku_key,12,9900,'Unlinked quote',now()+interval '7 days',7,1,'Rollback evidence',15);
 exception when raise_exception then if sqlerrm='quotation revision changed or not permitted' then rejected:=true;else raise;end if;end;
 if not rejected then raise exception 'unlinked second root accepted';end if;
 insert into loxada_merch.quote_negotiation_event(id,quote_id,action,evidence,actor_id) values(e1,q1,'counter_quote','Review proposed price and advance',admin_id);
 if not exists(select 1 from loxada_merch.quote_version_status where quote_id=q1 and not reviewable and quote_state='revision_requested' and event_id=e1) then raise exception 'counter did not suspend authorization';end if;
 rejected:=false;begin
 insert into loxada_merch.supplier_quote(id,request_id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,lead_days,pack_size,rights_terms,payment_due_days,revision_of) values(q2,req,supplier_id,sku_key,12,9000,'Stale revision',now()+interval '7 days',7,1,'Rollback evidence',15,q1);
 exception when raise_exception then if sqlerrm='quotation revision changed or not permitted' then rejected:=true;else raise;end if;end;
 if not rejected then raise exception 'revision without current evidence accepted';end if;
 insert into loxada_merch.supplier_quote(id,request_id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,lead_days,pack_size,rights_terms,payment_due_days,advance_minor,revision_of,revision_event_id) values(q2,req,supplier_id,sku_key,12,9000,'Revised price and advance',now()+interval '7 days',7,1,'Rollback evidence',15,30000,q1,e1);
 if not exists(select 1 from loxada_merch.quote_version_status where quote_id=q1 and superseded and not reviewable and not revisable) or not exists(select 1 from loxada_merch.quote_version_status where quote_id=q2 and reviewable) then raise exception 'version chain incorrect';end if;
 if not exists(select 1 from loxada_merch.supplier_quote where id=q1 and unit_cost_minor=10000 and advance_minor=60000) then raise exception 'prior price mutated';end if;
 rejected:=false;begin
 update loxada_merch.supplier_quote set intent_id=gen_random_uuid() where id=q1;
 exception when raise_exception then if sqlerrm='quotation no longer current' then rejected:=true;else raise;end if;end;
 if not rejected then raise exception 'superseded authorization accepted';end if;
 insert into loxada_merch.quote_negotiation_event(id,quote_id,action,evidence,actor_id) values(e2,q2,'withdraw_quote','Withdrawal fixture',supplier_id);
 if not exists(select 1 from loxada_merch.quote_version_status where quote_id=q2 and quote_state='withdrawn' and not reviewable) then raise exception 'withdrawal failed';end if;
 rejected:=false;begin
 insert into loxada_merch.supplier_quote(request_id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,lead_days,pack_size,rights_terms,payment_due_days,revision_of,revision_event_id) values(other_req,supplier_id,sku_key,12,9000,'Cross-request invalid',now()+interval '7 days',7,1,'Rollback evidence',15,q2,e2);
 exception when raise_exception then if sqlerrm='invalid initial quotation revision' then rejected:=true;else raise;end if;end;
 if not rejected then raise exception 'cross-request lineage accepted';end if;
 insert into loxada_merch.supplier_quote(id,request_id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,lead_days,pack_size,rights_terms,payment_due_days,revision_of,revision_event_id) values(q3,req,supplier_id,sku_key,12,9500,'Reoffered',now()+interval '7 days',7,1,'Rollback evidence',15,q2,e2);
 insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,evidence_hash,created_by) values(supplier_id,sku_key,12,9500,repeat('a',64),admin_id) returning id into intent_key;
 update loxada_merch.supplier_quote set intent_id=intent_key where id=q3;
 if not exists(select 1 from loxada_merch.quote_version_status where quote_id=q3 and not reviewable and not revisable and intent_state='draft') then raise exception 'active authority did not freeze revision';end if;
 rejected:=false;begin
 insert into loxada_merch.supplier_quote(request_id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,lead_days,pack_size,rights_terms,payment_due_days,revision_of) values(req,supplier_id,sku_key,12,9400,'Attempt under active intent',now()+interval '7 days',7,1,'Rollback evidence',15,q3);
 exception when raise_exception then if sqlerrm='quotation revision changed or not permitted' then rejected:=true;else raise;end if;end;
 if not rejected then raise exception 'revision allowed under active intent';end if;
end $test$;
select 'passed: version lineage, counter evidence, superseded authority denial, withdrawal, cross-request denial, active-intent freeze, preserved prices' result;
rollback;