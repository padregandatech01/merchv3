-- Rollback-only replenishment scenario. Completed HQ report is synthetic test evidence; no signed network exchange or actual authority.
begin;
do $test$
declare ad uuid;su uuid;bu uuid;pr uuid;sk uuid;req uuid:=gen_random_uuid();qt uuid:=gen_random_uuid();it uuid;c uuid;dl uuid;rc uuid;py uuid;inv uuid:=gen_random_uuid();settled uuid;ofr uuid;mid uuid:=gen_random_uuid();spec uuid:=gen_random_uuid();spec2 uuid:=gen_random_uuid();q1 uuid:=gen_random_uuid();q2 uuid:=gen_random_uuid();o uuid;m uuid;ln uuid;sh uuid;h uuid:=gen_random_uuid();terminal uuid;completion uuid:=gen_random_uuid();recorded uuid;j jsonb;p jsonb;grant_payload jsonb;denied boolean;v text;rid uuid;job_id0 uuid;query0 jsonb;report0 jsonb;review0 jsonb;decision0 jsonb;wk date;budget_key uuid:=gen_random_uuid();quote_payload jsonb;ids uuid[]:=array[]::uuid[];n integer;new_quote uuid:=gen_random_uuid();
begin
 select id into strict ad from loxada_merch.account where role='administrator' and active limit 1;
 select id into strict su from loxada_merch.account where role='wholesale_supplier' and active limit 1;
 select id into strict bu from loxada_merch.account where role='buyer' and active limit 1;
 perform loxada_merch.business_command(ad,'review_supplier',jsonb_build_object('id',su,'enabled',true,'evidence','Rollback relationship review'));
 pr:=loxada_merch.business_command(ad,'create_product',jsonb_build_object('name','Rollback core print','category','Art prints','description','Rollback actual item'));
 sk:=loxada_merch.business_command(ad,'create_sku',jsonb_build_object('id',pr,'code','rollback-'||gen_random_uuid(),'variant_label','Standard','rights','Rollback rights fixture'));
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sk,'Rollback fixture','Rollback rights','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',ad);
 perform loxada_merch.business_command(ad,'create_supply_request',jsonb_build_object('id',su,'key',req,'sku',sk,'quantity',10,'terms','Rollback exact print requirements','required_by',current_date+30));
 p:=jsonb_build_object('id',req,'key',qt,'quantity',10,'cost',8000,'terms','Rollback accepted unit terms','valid_until',clock_timestamp()+interval '2 days','lead_days',7,'pack_size',1,'rights_terms','Rollback verified scope','payment_due_days',15);
 denied:=false;begin perform loxada_merch.business_command(bu,'submit_quote',p);exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'buyer quoted supply';end if;
 if loxada_merch.business_command(su,'submit_quote',p)<>qt or loxada_merch.business_command(su,'submit_quote',p)<>qt then raise exception 'quotation replay';end if;

 quote_payload:=p;
 insert into loxada_merch.replenishment_policy(sku_id,safety_units,evidence,recorded_by) values(sk,0,'Rollback reviewed safety buffer',ad);
 wk:=date_trunc('week',clock_timestamp() at time zone 'Asia/Manila')::date;
 query0:=jsonb_build_object('analysis','prescriptive','sku',sk,'quote_id',qt);
 report0:=jsonb_build_object('coverage','reconciled_snapshot','details',jsonb_build_object('forecast_units',6,'forecast_start',wk,'forecast_end',wk+6),'budgets',jsonb_build_array(jsonb_build_object('id',budget_key,'label','Rollback budget','available_minor','80000'),jsonb_build_object('id',gen_random_uuid(),'label','Overcommitted','available_minor','-100')));
 -- Completed response records are deliberately synthetic and confined to this rollback test.
 for n in 1..4 loop
  rid:=gen_random_uuid();ids:=array_append(ids,rid);
  job_id0:=loxada_link.enqueue('hq-v3-classroom','analytics.query',rid::text,jsonb_build_object('request_id',rid));
  update loxada_link.job set state='done' where id=job_id0;
  insert into loxada_merch.analytics_request(id,actor_id,grant_revision,job_id,query,query_hash,expires_at,report,completed_at) select rid,ad,session_valid_after,job_id0,query0,encode(sha256(convert_to(query0::text,'UTF8')),'hex'),clock_timestamp()+interval '90 seconds',report0,clock_timestamp() from loxada_merch.account where id=ad;
  review0:=loxada_merch.issue_replenishment_review(ad,rid);
  if review0->>'review_id' is distinct from rid::text or review0->'recommendation'->>'gap_units' is distinct from '6' or not exists(select 1 from jsonb_array_elements(review0->'recommendation'->'options') a where a->>'budget_id'=budget_key::text and a->>'quantity'='6') or exists(select 1 from jsonb_array_elements(review0->'recommendation'->'options') a where (a->>'quantity')::bigint<0) then raise exception 'recommendation mismatch: %',review0;end if;
 end loop;
 perform set_config('request.jwt.claims',(select jsonb_build_object('sub',a.auth_id,'session_id',s.id,'role','authenticated','is_anonymous',false)::text from loxada_merch.account a join auth.sessions s on s.user_id=a.auth_id where a.id=ad and s.created_at>=a.session_valid_after and (s.not_after is null or s.not_after>statement_timestamp()) order by s.created_at desc limit 1),true);
 if not exists(select 1 from jsonb_array_elements(public.merch_analytics_inputs()->'quotes') x where x->>'id'=qt::text) then raise exception 'current quote absent from analytics inputs';end if;
 decision0:=jsonb_build_object('id',ids[1],'decision','accepted','rationale','Rollback demand and cost review','budget_id',budget_key,'terms','Rollback request revised exact quantity');
 denied:=false;begin perform loxada_merch.decide_replenishment(bu,decision0);exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'buyer can decide';end if;
 update loxada_merch.replenishment_policy set safety_units=1 where sku_id=sk;
 denied:=false;begin perform loxada_merch.decide_replenishment(ad,decision0);exception when raise_exception then if sqlerrm='replenishment inputs changed; analyze again' then denied:=true;else raise;end if;end;if not denied then raise exception 'stale policy accepted';end if;
 update loxada_merch.replenishment_policy set safety_units=0 where sku_id=sk;
 perform loxada_merch.decide_replenishment(ad,jsonb_build_object('id',ids[2],'decision','deferred','rationale','Rollback defer'));
 perform loxada_merch.decide_replenishment(ad,jsonb_build_object('id',ids[3],'decision','rejected','rationale','Rollback reject'));
 if loxada_merch.decide_replenishment(ad,decision0)<>ids[1] or loxada_merch.decide_replenishment(ad,decision0)<>ids[1] then raise exception 'decision replay mismatch';end if;
 if not exists(select 1 from loxada_merch.replenishment_review r where r.request_id=ids[1] and r.supply_request_id=req and r.selected_option->>'quantity'='6' and r.decision='accepted') or not exists(select 1 from loxada_merch.quote_negotiation_event e where e.id=ids[1] and e.quote_id=qt and e.action='counter_quote' and e.evidence like 'Requested quantity: 6 units.%') or exists(select 1 from loxada_merch.quote_version_status where quote_id=qt and reviewable) then raise exception 'revision linkage missing';end if;
 denied:=false;begin perform loxada_merch.decide_replenishment(ad,decision0||jsonb_build_object('rationale','changed'));exception when raise_exception then if sqlerrm='replenishment decision already recorded' then denied:=true;else raise;end if;end;if not denied then raise exception 'decision rewritten';end if;
 denied:=false;begin perform loxada_merch.decide_replenishment(ad,decision0||jsonb_build_object('id',ids[4]));exception when raise_exception then if sqlerrm='quotation already linked to a replenishment decision' then denied:=true;else raise;end if;end;if not denied then raise exception 'duplicate quote decision';end if;
 if exists(select 1 from jsonb_array_elements(public.merch_analytics_inputs()->'quotes') x where x->>'id'=qt::text) then raise exception 'countered quote is selectable in analytics';end if;
 perform loxada_merch.business_command(su,'submit_quote',quote_payload||jsonb_build_object('key',new_quote,'quantity',6,'revision',qt,'revision_event',ids[1]));
 if not exists(select 1 from jsonb_array_elements(public.merch_analytics_inputs()->'quotes') x where x->>'id'=new_quote::text) or exists(select 1 from jsonb_array_elements(public.merch_analytics_inputs()->'quotes') x where x->>'id'=qt::text) then raise exception 'revised/current quote projection mismatch';end if;
 perform set_config('request.jwt.claims',(select jsonb_build_object('sub',a.auth_id,'session_id',s.id,'role','authenticated','is_anonymous',false)::text from loxada_merch.account a join auth.sessions s on s.user_id=a.auth_id where a.id=bu and s.created_at>=a.session_valid_after and (s.not_after is null or s.not_after>statement_timestamp()) order by s.created_at desc limit 1),true);
 denied:=false;begin perform public.merch_analytics_inputs();exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'buyer can read admin analytics inputs';end if;
 perform set_config('request.jwt.claims',(select jsonb_build_object('sub',a.auth_id,'session_id',s.id,'role','authenticated','is_anonymous',false)::text from loxada_merch.account a join auth.sessions s on s.user_id=a.auth_id where a.id=ad and s.created_at>=a.session_valid_after and (s.not_after is null or s.not_after>statement_timestamp()) order by s.created_at desc limit 1),true);

 if not exists(select 1 from loxada_merch.quote_version_status where quote_id=new_quote and reviewable) then raise exception 'supplier revision not reviewable';end if;
 query0:=query0||jsonb_build_object('quote_id',new_quote);
 rid:=gen_random_uuid();
 job_id0:=loxada_link.enqueue('hq-v3-classroom','analytics.query',rid::text,jsonb_build_object('request_id',rid));
 update loxada_link.job set state='done' where id=job_id0;
 insert into loxada_merch.analytics_request(id,actor_id,grant_revision,job_id,query,query_hash,expires_at,report,completed_at) select rid,ad,session_valid_after,job_id0,query0,encode(sha256(convert_to(query0::text,'UTF8')),'hex'),clock_timestamp()+interval '90 seconds',report0,clock_timestamp() from loxada_merch.account where id=ad;
 perform loxada_merch.issue_replenishment_review(ad,rid);
 perform loxada_merch.decide_replenishment(ad,jsonb_build_object('id',rid,'decision','accepted','rationale','Rollback exact revised quote','budget_id',budget_key));
 if not exists(select 1 from loxada_merch.replenishment_review r where r.request_id=rid and r.source_quote_id=new_quote and r.supply_request_id=req and r.selected_option->>'quantity'='6') or not exists(select 1 from loxada_merch.quote_version_status where quote_id=new_quote and reviewable) then raise exception 'exact quote decision changed supplier terms';end if;
 if exists(select 1 from loxada_merch.procurement_intent where sku_id=sk)
    or exists(select 1 from loxada_merch.supplier_commitment where sku_id=sk)
    or (select count(*) from loxada_merch.supply_request where sku_id=sk)<>1
    or exists(select 1 from loxada_link.job where operation='authority.intent' and payload->>'sku_id'=sk::text) then
  raise exception 'replenishment decision created purchasing or authority before explicit review';
 end if;

 if loxada_merch.replenishment_outcome(ids[1])->>'status' is distinct from 'revision_submitted_for_review'
    or loxada_merch.replenishment_outcome(ids[1])->>'current_quote_id' is distinct from new_quote::text
    or loxada_merch.replenishment_outcome(ids[1])->>'commitment_id' is not null then
  raise exception 'revision-request decision incorrectly claimed a later procurement';
 end if;
 if loxada_merch.replenishment_outcome(rid)->>'status' is distinct from 'awaiting_supplier_response' then
  raise exception 'exact-quantity decision did not point to its exact quote';
 end if;
 if has_function_privilege('anon','loxada_merch.replenishment_outcome(uuid)','EXECUTE')
    or has_function_privilege('authenticated','loxada_merch.replenishment_outcome(uuid)','EXECUTE')
    or has_function_privilege('service_role','loxada_merch.replenishment_outcome(uuid)','EXECUTE') then
  raise exception 'private replenishment outcome helper is externally executable';
 end if;

 -- The new review is the explicit human decision that permits this exact
 -- revised quotation to enter the existing HQ-authorized procurement path.
 it:=loxada_merch.business_command(ad,'request_quote',jsonb_build_object('id',new_quote));
 if not exists(select 1 from loxada_link.job where operation='authority.intent' and payload->>'intent_id'=it::text) then
  raise exception 'replenishment authority request event missing';
 end if;
 if loxada_merch.replenishment_outcome(rid)->>'status' is distinct from 'awaiting_headquarters_authority' then
  raise exception 'authority request not linked to exact replenishment decision';
 end if;

 h:=gen_random_uuid();
 select jsonb_build_object(
   'hold_id',h,'intent_id',i.id,'version',i.version,
   'supplier_id',i.supplier_id,'sku_id',i.sku_id,
   'quantity',i.quantity::text,'unit_cost_minor',i.unit_cost_minor::text,
   'amount_minor',i.amount_minor::text,'currency',i.currency,
   'evidence_hash',i.evidence_hash,'granted_at',clock_timestamp(),
   'expires_at',clock_timestamp()+interval '1 hour'
 ) into grant_payload
 from loxada_merch.procurement_intent i where i.id=it;
 perform loxada_link.receive_grant('hq-v3-classroom',grant_payload);
 if loxada_merch.replenishment_outcome(rid)->>'status' is distinct from 'awaiting_supplier_acceptance' then
  raise exception 'HQ grant state not reflected';
 end if;

 perform loxada_merch.business_command(su,'supplier_accept_order',jsonb_build_object('id',new_quote));
 if loxada_merch.replenishment_outcome(rid)->>'status' is distinct from 'ready_to_bind' then
  raise exception 'supplier acceptance state not reflected';
 end if;

 terminal:=loxada_merch.business_command(ad,'bind_intent',jsonb_build_object('id',it));
 if loxada_merch.business_command(ad,'bind_intent',jsonb_build_object('id',it))<>terminal then
  raise exception 'replenishment binding replay mismatch';
 end if;
 select commitment_id into strict c
 from loxada_merch.procurement_intent where id=it and state='bound';
 if not exists(select 1 from loxada_link.job where operation='authority.terminal' and payload->>'commitment_id'=c::text) then
  raise exception 'replenishment terminal outcome event missing';
 end if;
 if loxada_merch.replenishment_outcome(rid)->>'status' is distinct from 'supply_outstanding'
    or loxada_merch.replenishment_outcome(rid)->>'commitment_id' is distinct from c::text
    or loxada_merch.replenishment_outcome(rid)->>'commitment_quantity' is distinct from '6'
    or loxada_merch.replenishment_outcome(rid)->>'commitment_amount_minor' is distinct from '48000' then
  raise exception 'bound commitment does not match accepted replenishment quote';
 end if;

 p:=jsonb_build_object('id',c,'key',gen_random_uuid(),'quantity',6,'evidence','Rollback actual replenishment shipment');
 dl:=loxada_merch.business_command(su,'submit_delivery',p);
 if loxada_merch.business_command(su,'submit_delivery',p)<>dl then
  raise exception 'replenishment delivery replay mismatch';
 end if;
 perform loxada_merch.business_command(ad,'observe_delivery',jsonb_build_object('id',dl,'quantity',6,'evidence','Rollback observed replenishment quantity'));
 p:=jsonb_build_object('id',dl,'quantity',6,'evidence','Rollback accepted replenishment inspection','quarantined',0,'returned_to_supplier',0);
 rc:=loxada_merch.business_command(ad,'receive_delivery',p);
 if loxada_merch.business_command(ad,'receive_delivery',p)<>rc then
  raise exception 'replenishment receipt replay mismatch';
 end if;
 select id into strict py from loxada_merch.supplier_payable
 where receipt_id=rc and commitment_id=c and amount_minor=48000;
 if loxada_merch.replenishment_outcome(rid)->>'status' is distinct from 'finance_outstanding'
    or loxada_merch.replenishment_outcome(rid)->'completion'->>'accepted_quantity' is distinct from '6'
    or loxada_merch.replenishment_outcome(rid)->'completion'->>'gross_payable_minor' is distinct from '48000'
    or loxada_merch.replenishment_outcome(rid)->'completion'->>'outstanding_payable_minor' is distinct from '48000' then
  raise exception 'accepted receipts/payable not linked to replenishment decision';
 end if;

 perform loxada_merch.business_command(su,'submit_invoice',jsonb_build_object('id',py,'key',inv,'invoice_ref','rollback-replenishment-'||inv,'cost',48000));
 perform loxada_merch.business_command(ad,'configure_supplier_sandbox',jsonb_build_object('enabled',true));
 settled:=loxada_merch.business_command(ad,'settle_supplier',jsonb_build_object('id',py));
 if loxada_merch.business_command(ad,'settle_supplier',jsonb_build_object('id',py))<>settled
    or not exists(select 1 from loxada_merch.supplier_settlement where id=settled and payable_id=py and amount_minor=48000) then
  raise exception 'replenishment supplier settlement not conserved';
 end if;
 if loxada_merch.replenishment_outcome(rid)->>'status' is distinct from 'completion_record_pending'
    or loxada_merch.replenishment_outcome(rid)->'completion'->>'outstanding_payable_minor' is distinct from '0'
    or loxada_merch.replenishment_outcome(rid)->'completion'->>'residual_cash_minor' is distinct from '48000' then
  raise exception 'settlement not linked or not reconciled';
 end if;

 v:=loxada_merch.supplier_completion_revision(c);
 recorded:=loxada_merch.record_supplier_completion(ad,jsonb_build_object('id',c,'key',completion,'revision',v,'evidence','Rollback replenishment supply and finance reconciled'));
 if loxada_merch.record_supplier_completion(ad,jsonb_build_object('id',c,'key',completion,'revision',v,'evidence','Rollback replenishment supply and finance reconciled'))<>recorded then
  raise exception 'completion record replay mismatch';
 end if;
 j:=loxada_merch.supplier_completion_with_record(c);
 if j->>'record_current' is distinct from 'true' then
  raise exception 'replenishment completion record absent';
 end if;
 if loxada_merch.replenishment_outcome(rid)->>'status' is distinct from 'completed'
    or loxada_merch.replenishment_outcome(rid)->'completion'->>'record_current' is distinct from 'true' then
  raise exception 'terminal replenishment outcome not completed';
 end if;

 if not exists(
   select 1 from jsonb_array_elements(public.merch_analytics_inputs()->'decisions') d
   where d->>'request_id'=ids[1]::text
     and d->'outcome'->>'status'='revision_submitted_for_review'
     and d->'outcome'->>'current_quote_id'=new_quote::text
     and d->'outcome'->>'commitment_id' is null
 ) then raise exception 'analytics projection attached later commitment to the earlier revision request';end if;
 if not exists(
   select 1 from jsonb_array_elements(public.merch_analytics_inputs()->'decisions') d
   where d->>'request_id'=rid::text
     and d->'outcome'->>'status'='completed'
     and d->'outcome'->>'current_quote_id'=new_quote::text
     and d->'outcome'->>'commitment_id'=c::text
     and d->'outcome'->'completion'->>'gross_payable_minor'='48000'
 ) then raise exception 'administrator decision projection missing completed supply/finance outcome';end if;
 if not exists(
   select 1 from jsonb_array_elements(public.merch_analytics_inputs()->'decisions') d
   where d->>'request_id'=ids[2]::text and d->'outcome'->>'status'='not_advanced'
 ) then raise exception 'deferred decision incorrectly advanced';end if;

end $test$;
select 'passed: replenishment decision-to-exact-revision lineage; separate fresh decision; HQ authority; supplier acceptance; binding commitment; delivery; accepted receipt; payable; invoice; settlement; completion record; replay; ACL and no-automatic-purchase boundaries' result;
rollback;