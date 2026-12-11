-- FR-PH01/03, FR-15, I07/I14/I17: reinspection of actual supplier custody, with immutable original inspection and exact accepted receipt.
alter table loxada_merch.quarantine_release add column accepted_receipt_id uuid unique references loxada_merch.receipt(id);
alter table loxada_merch.quarantine_release drop constraint quarantine_release_disposition_check,add constraint quarantine_release_disposition_check check(disposition in('disposed','returned_to_supplier','accepted_after_reinspection')),add constraint quarantine_release_acceptance_scope check((disposition='accepted_after_reinspection')=(accepted_receipt_id is not null) and (accepted_receipt_id is null or supply_delivery_id is not null));
create function loxada_merch.supply_uncommitted_quantity(p_commitment uuid) returns bigint language sql stable set search_path=pg_catalog as $$
select (c.quantity::numeric-coalesce((select sum(r.quantity) from loxada_merch.receipt r where r.commitment_id=c.id),0)-coalesce((select sum(d.quantity) from loxada_merch.supply_delivery d where d.commitment_id=c.id and d.inspected_at is null),0))::bigint from loxada_merch.supplier_commitment c where c.id=p_commitment
$$;
create function loxada_merch.accept_quarantined_supply(p_actor uuid,p_data jsonb) returns uuid language plpgsql set search_path=pg_catalog as $$
declare d loxada_merch.supply_delivery;c loxada_merch.supplier_commitment;q loxada_merch.supplier_quote;z loxada_merch.quarantine_release;src uuid;k uuid;qty bigint;ev text;remaining bigint;rc uuid;cost bigint;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 or p_data->>'reason' is distinct from 'supply' or p_data->>'disposition' is distinct from 'accepted_after_reinspection' then raise exception 'supplier custody required';end if;
 src:=(p_data->>'id')::uuid;k:=(p_data->>'key')::uuid;qty:=(p_data->>'quantity')::bigint;ev:=btrim(p_data->>'evidence');
 if src is null or k is null or qty is null or qty<=0 or coalesce(length(ev),0) not between 1 and 500 then raise exception 'exact reinspection evidence required';end if;
 select * into strict d from loxada_merch.supply_delivery where id=src for update;
 select * into strict c from loxada_merch.supplier_commitment where id=d.commitment_id for update;
 select * into z from loxada_merch.quarantine_release where id=k;
 if found then
  if (z.supply_delivery_id,z.quantity,z.disposition,z.evidence,z.recorded_by) is distinct from (src,qty,'accepted_after_reinspection'::text,ev,p_actor) then raise exception 'release replay conflict';end if;return z.id;
 end if;
 if d.inspected_at is null then raise exception 'original inspection required';end if;
 select remaining_quantity into remaining from loxada_merch.quarantine_custody where source_kind='supply' and source_id=d.id;
 if remaining is null or qty>remaining then raise exception 'quantity exceeds current quarantined custody';end if;
 if qty>loxada_merch.supply_uncommitted_quantity(c.id) then raise exception 'reinspection exceeds remaining uncommitted supply';end if;
 select sq.* into strict q from loxada_merch.supplier_quote sq join loxada_merch.procurement_intent i on i.id=sq.intent_id where i.commitment_id=c.id and i.state='bound' and sq.supplier_decision='accepted';
 rc:=loxada_merch.accept_receipt(p_actor,c.id,'reinspection:'||k,qty);
 select acquisition_minor into strict cost from loxada_merch.receipt where id=rc;
 if cost>0 then insert into loxada_merch.supplier_payable(receipt_id,commitment_id,supplier_id,amount_minor,currency,due_on) values(rc,c.id,c.supplier_id,cost,'PHP',(clock_timestamp() at time zone 'Asia/Manila')::date+q.payment_due_days);end if;
 insert into loxada_merch.quarantine_release(id,supply_delivery_id,quantity,disposition,evidence,recorded_by,accepted_receipt_id) values(k,src,qty,'accepted_after_reinspection',ev,p_actor,rc);
 return k;
end $$;
revoke all on function loxada_merch.supply_uncommitted_quantity(uuid),loxada_merch.accept_quarantined_supply(uuid,jsonb) from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.merch_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; q loxada_merch.supplier_quote; c loxada_merch.supplier_commitment; d loxada_merch.supply_delivery; k uuid; result uuid; qty bigint; cost bigint; at_time timestamptz; ref text; req loxada_merch.supply_request; lead integer; pack integer; accepted text; product_row loxada_merch.product; due_days integer; observed bigint; disp text; pay loxada_merch.supplier_payable; inv loxada_merch.supplier_invoice; settled loxada_merch.supplier_settlement;target_offer loxada_merch.offer;advance_amount bigint;adv loxada_merch.supplier_advance;bal loxada_merch.supplier_balance;offset_amount bigint;cash_amount bigint;
revision_key uuid;revision_event_key uuid;fixed_fee bigint;receipt_cost bigint;credit_limit bigint;credit_terms text;recover_unused boolean;
begin
 a:=loxada_merch.workspace_actor();
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 if p_action in('submit_advance_recovery','withdraw_advance_recovery','decline_advance_recovery','confirm_advance_recovery') then return loxada_merch.manage_advance_recovery(a,p_action,p_data);
 elsif p_action in('issue_supplier_credit','withdraw_supplier_credit','decline_supplier_credit','settle_supplier_credit') then return loxada_merch.manage_supplier_credit(a,p_action,p_data);
 elsif p_action in('counter_quote','withdraw_quote') then return loxada_merch.record_quote_negotiation(a,p_action,p_data);
 elsif p_action in('request_supplier_advance','confirm_supplier_advance') then return loxada_merch.manage_supplier_advance(a,p_action,p_data);
 elsif p_action='submit_quote' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  perform loxada_merch.require_supplier_relationship(a.id);
  select * into strict req from loxada_merch.supply_request where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  revision_key:=nullif(p_data->>'revision','')::uuid;revision_event_key:=nullif(p_data->>'revision_event','')::uuid;
  due_days:=(p_data->>'payment_due_days')::integer;
  k:=req.sku_id;lead:=(p_data->>'lead_days')::integer;pack:=(p_data->>'pack_size')::integer; qty:=(p_data->>'quantity')::bigint;cost:=nullif(p_data->>'cost','')::bigint;fixed_fee:=nullif(p_data->>'fixed_fee_minor','')::bigint;
  if coalesce(p_data->>'compensation_method','accepted_unit') not in('accepted_unit','fixed_fee_allocated') or ((p_data->>'compensation_method'='fixed_fee_allocated') is true) is distinct from (fixed_fee is not null) or (cost is null) is distinct from (fixed_fee is not null) then raise exception 'choose exact compensation terms';end if;
  if qty is null or pack is null or pack<1 or qty%pack<>0 or qty>req.quantity then raise exception 'invalid quoted units';end if;
  advance_amount:=coalesce(nullif(p_data->>'advance_minor','')::bigint,0);
  if advance_amount<0 or advance_amount::numeric>coalesce(fixed_fee::numeric,qty::numeric*cost) then raise exception 'advance exceeds quotation';end if;
  credit_limit:=coalesce(nullif(p_data->>'credit_limit_minor','')::bigint,0);credit_terms:=nullif(btrim(p_data->>'credit_terms'),'');
  if credit_limit<0 or credit_limit::numeric>coalesce(fixed_fee::numeric,qty::numeric*cost) or (credit_limit>0) is distinct from (credit_terms is not null) or coalesce(length(credit_terms),0)>2000 then raise exception 'invalid contractual credit scope';end if;
  recover_unused:=coalesce((p_data->>'recover_unused_advance')::boolean,false);if recover_unused and advance_amount<=0 then raise exception 'recovery term requires agreed advance';end if;
  at_time:=(p_data->>'valid_until')::timestamptz;
  select * into q from loxada_merch.supplier_quote where id=(p_data->>'key')::uuid;
  if found then
   if (q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,q.terms,q.valid_until,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.advance_minor,q.revision_of,q.revision_event_id,q.fixed_fee_minor,q.credit_limit_minor,q.credit_terms,q.recover_unused_advance) is distinct from (a.id,k,qty,cost,p_data->>'terms',at_time,req.id,lead,pack,p_data->>'rights_terms',due_days,advance_amount,revision_key,revision_event_key,fixed_fee,credit_limit,credit_terms,recover_unused) then raise exception 'quote key conflict';end if;return q.id;
  end if;
  if at_time is null or at_time<=clock_timestamp() or at_time>clock_timestamp()+interval '366 days' then raise exception 'invalid validity';end if;
  insert into loxada_merch.supplier_quote(id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,request_id,lead_days,pack_size,rights_terms,payment_due_days,advance_minor,revision_of,revision_event_id,fixed_fee_minor,credit_limit_minor,credit_terms,recover_unused_advance) values((p_data->>'key')::uuid,a.id,k,qty,cost,p_data->>'terms',at_time,req.id,lead,pack,p_data->>'rights_terms',due_days,advance_amount,revision_key,revision_event_key,fixed_fee,credit_limit,credit_terms,recover_unused) returning id into result;
  return result;
 elsif p_action='supplier_accept_order' or p_action='supplier_decline_order' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  perform loxada_merch.require_supplier_relationship(a.id);
  select * into strict q from loxada_merch.supplier_quote where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  accepted:=case when p_action='supplier_accept_order' then 'accepted' else 'declined' end;
  if q.supplier_decision is not null then if q.supplier_decision<>accepted then raise exception 'decision conflict';end if;return q.id;end if;
  if q.valid_until<=clock_timestamp() or not exists(select 1 from loxada_merch.procurement_intent i join loxada_merch.authority_evidence e on e.id=i.hold_id where i.id=q.intent_id and i.state='granted' and e.expires_at>clock_timestamp()) then raise exception 'current authorized order required';end if;
  update loxada_merch.supplier_quote set supplier_decision=accepted,supplier_decided_at=clock_timestamp() where id=q.id;return q.id;
 elsif p_action='submit_invoice' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select * into strict pay from loxada_merch.supplier_payable where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  k:=(p_data->>'key')::uuid;ref:=trim(p_data->>'invoice_ref');cost:=(p_data->>'cost')::bigint;
  perform 1 from loxada_merch.account where id=a.id for update;
  if exists(select 1 from loxada_merch.supplier_advance where supplier_id=a.id and invoice_ref=ref) then raise exception 'invoice already used';end if;
  if cost is distinct from pay.amount_minor then raise exception 'invoice amount mismatch';end if;
  select * into inv from loxada_merch.supplier_invoice where payable_id=pay.id;
  if found then if (inv.id,inv.supplier_id,inv.invoice_ref,inv.amount_minor) is distinct from (k,a.id,ref,cost) then raise exception 'invoice conflict';end if;return inv.id;end if;
  insert into loxada_merch.supplier_invoice(id,payable_id,supplier_id,invoice_ref,amount_minor) values(k,pay.id,a.id,ref,cost);return k;
 elsif p_action='submit_delivery' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select * into strict c from loxada_merch.supplier_commitment where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  qty:=(p_data->>'quantity')::bigint;k:=(p_data->>'key')::uuid;
  select * into d from loxada_merch.supply_delivery where operation_key=k;
  if found then if (d.commitment_id,d.quantity,d.evidence) is distinct from (c.id,qty,p_data->>'evidence') then raise exception 'delivery key conflict';end if;return d.id;end if;
  if loxada_merch.contract_advance(c.id)>0 and not exists(select 1 from loxada_merch.supplier_advance where commitment_id=c.id and confirmed_at is not null) then raise exception 'agreed advance remains outstanding';end if;
  if qty<=0 or qty>loxada_merch.supply_uncommitted_quantity(c.id) then raise exception 'quantity exceeds commitment';end if;
  insert into loxada_merch.supply_delivery(commitment_id,operation_key,quantity,evidence) values(c.id,k,qty,p_data->>'evidence') returning id into result;return result;
 end if;
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 case p_action
 when 'review_supplier' then
  k:=(p_data->>'id')::uuid;ref:=trim(p_data->>'evidence');
  if not exists(select 1 from loxada_merch.account where id=k and active and role in ('wholesale_supplier','commission_supplier')) or coalesce(length(ref),0) not between 1 and 500 then raise exception 'supplier review evidence required';end if;
  insert into loxada_merch.supplier_relationship(supplier_id,active,evidence,reviewed_by) values(k,(p_data->>'enabled')::boolean,ref,a.id) on conflict(supplier_id) do update set active=excluded.active,evidence=excluded.evidence,reviewed_by=excluded.reviewed_by,reviewed_at=clock_timestamp();
  insert into loxada_merch.supplier_relationship_event(supplier_id,active,evidence,reviewed_by) values(k,(p_data->>'enabled')::boolean,ref,a.id);
  result:=k;
 when 'create_supply_request' then
  k:=(p_data->>'id')::uuid;perform loxada_merch.require_supplier_relationship(k);
  if (p_data->>'required_by')::date<(clock_timestamp() at time zone 'Asia/Manila')::date then raise exception 'delivery date already past';end if;
  insert into loxada_merch.supply_request(id,supplier_id,sku_id,quantity,specifications,required_by,created_by) values((p_data->>'key')::uuid,k,(p_data->>'sku')::uuid,(p_data->>'quantity')::bigint,p_data->>'terms',(p_data->>'required_by')::date,a.id) on conflict(id) do nothing returning id into result;
  if result is null then select id into result from loxada_merch.supply_request where id=(p_data->>'key')::uuid and supplier_id=k and sku_id=(p_data->>'sku')::uuid and quantity=(p_data->>'quantity')::bigint and specifications=p_data->>'terms' and required_by=(p_data->>'required_by')::date and created_by=a.id; if result is null then raise exception 'request key conflict';end if;end if;
 when 'create_product' then
  insert into loxada_merch.product(name,category,franchise,description,created_by) values(trim(p_data->>'name'),trim(p_data->>'category'),nullif(trim(p_data->>'franchise'),''),nullif(trim(p_data->>'description'),''),a.id) returning id into result;
 when 'create_sku' then
  if coalesce(length(trim(p_data->>'code')),0) not between 1 and 80 or coalesce(length(trim(p_data->>'rights')),0) not between 1 and 500 then raise exception 'required SKU details';end if;
  select * into strict product_row from loxada_merch.product where id=(p_data->>'id')::uuid for share;
  insert into loxada_merch.sku(product_id,code,name,category,description,rights_reference,variant_label,size_label) values(product_row.id,trim(p_data->>'code'),product_row.name||' — '||trim(p_data->>'variant_label'),product_row.category,product_row.description,trim(p_data->>'rights'),trim(p_data->>'variant_label'),nullif(trim(p_data->>'size_label'),'')) returning id into result;
 when 'request_quote' then
  select * into strict q from loxada_merch.supplier_quote where id=(p_data->>'id')::uuid;
  if q.intent_id is not null then return q.intent_id;end if;
  perform loxada_merch.require_supplier_relationship(q.supplier_id);
  perform 1 from loxada_merch.supply_request where id=q.request_id for update;
  select * into strict q from loxada_merch.supplier_quote where id=q.id for update;
  if q.intent_id is not null then return q.intent_id;end if;
  if not exists(select 1 from loxada_merch.quote_version_status v where v.quote_id=q.id and v.reviewable) then raise exception 'quotation no longer current';end if;
  if exists(select 1 from loxada_merch.supplier_quote other join loxada_merch.procurement_intent pi on pi.id=other.intent_id where other.request_id=q.request_id and other.id<>q.id and pi.state<>'never_bound') then raise exception 'another quotation already under authority';end if;
  if q.valid_until<=clock_timestamp() or q.declined_at is not null then raise exception 'quote not valid';end if;
  insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,evidence_hash,created_by,advance_minor,fixed_fee_minor,credit_limit_minor,credit_terms_hash,recover_unused_advance) values(q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,encode(sha256(convert_to((jsonb_build_object('quote',q.id,'supplier',q.supplier_id,'sku',q.sku_id,'quantity',q.quantity,'cost',q.unit_cost_minor,'terms',q.terms,'valid_until',q.valid_until,'request',q.request_id,'lead_days',q.lead_days,'pack_size',q.pack_size,'rights_terms',q.rights_terms,'payment_due_days',q.payment_due_days,'advance_minor',q.advance_minor,'revision_of',q.revision_of,'revision_event_id',q.revision_event_id)||case when q.fixed_fee_minor is not null then jsonb_build_object('fixed_fee_minor',q.fixed_fee_minor,'trigger','allocated_on_acceptance') else '{}'::jsonb end||case when q.credit_limit_minor>0 then jsonb_build_object('credit_limit_minor',q.credit_limit_minor,'credit_terms',q.credit_terms) else '{}'::jsonb end||case when q.recover_unused_advance then jsonb_build_object('recover_unused_advance',true) else '{}'::jsonb end)::text,'UTF8')),'hex'),a.id,q.advance_minor,q.fixed_fee_minor,q.credit_limit_minor,q.credit_terms_hash,q.recover_unused_advance) returning id into result;
  update loxada_merch.supplier_quote set intent_id=result where id=q.id;
  perform loxada_link.request_intent(result,a.id);
 when 'decline_quote' then
  select * into strict q from loxada_merch.supplier_quote where id=(p_data->>'id')::uuid;
  perform 1 from loxada_merch.supply_request where id=q.request_id for update;
  select * into strict q from loxada_merch.supplier_quote where id=q.id for update;
  if q.declined_at is not null then return q.id;end if;
  if not exists(select 1 from loxada_merch.quote_version_status v where v.quote_id=q.id and v.reviewable) then raise exception 'quotation no longer current';end if;
  update loxada_merch.supplier_quote set declined_at=clock_timestamp() where id=q.id returning id into result;
 when 'bind_intent','release_intent' then
  select * into strict q from loxada_merch.supplier_quote where intent_id=(p_data->>'id')::uuid;
  if p_action='bind_intent' then perform loxada_merch.require_supplier_relationship(q.supplier_id);end if;
  perform 1 from loxada_merch.supply_request where id=q.request_id for update;
  select * into strict q from loxada_merch.supplier_quote where id=q.id for update;
  if p_action='bind_intent' then if exists(select 1 from loxada_merch.quote_version_status v where v.quote_id=q.id and v.superseded) then raise exception 'quotation no longer current';end if;if q.valid_until<=clock_timestamp() or q.supplier_decision is distinct from 'accepted' then raise exception 'current mutual acceptance required';end if;end if;
  result:=loxada_link.resolve_intent(q.intent_id,a.id,p_action='bind_intent');
 when 'configure_supplier_sandbox' then
  if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'classroom only';end if;
  update loxada_merch.checkout_config set supplier_sandbox_enabled=(p_data->>'enabled')::boolean where singleton;result:=a.id;
 when 'settle_supplier' then
  select * into strict pay from loxada_merch.supplier_payable where id=(p_data->>'id')::uuid for update;
  select * into settled from loxada_merch.supplier_settlement where payable_id=pay.id;
  if found then return settled.id;end if;
  select * into bal from loxada_merch.supplier_balance where payable_id=pay.id;
  if found then return bal.id;end if;
  if exists(select 1 from loxada_merch.supplier_credit_note where payable_id=pay.id and cancelled_at is null) then raise exception 'supplier credit requires review before settlement';end if;
  if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') or not exists(select 1 from loxada_merch.checkout_config where singleton and supplier_sandbox_enabled) then raise exception 'supplier sandbox unavailable';end if;
  select * into strict inv from loxada_merch.supplier_invoice where payable_id=pay.id and supplier_id=pay.supplier_id and amount_minor=pay.amount_minor;
  if loxada_merch.contract_advance(pay.commitment_id)>0 then
   select * into strict adv from loxada_merch.supplier_advance where commitment_id=pay.commitment_id and confirmed_at is not null for update;
   offset_amount:=least(pay.amount_minor,loxada_merch.advance_remaining(pay.commitment_id));
   cash_amount:=pay.amount_minor-offset_amount;
   if offset_amount>0 then
    insert into loxada_merch.supplier_balance(payable_id,invoice_id,advance_id,gross_minor,advance_minor,cash_minor,approved_by,provider_effect_key) values(pay.id,inv.id,adv.id,pay.amount_minor,offset_amount,cash_amount,a.id,case when cash_amount>0 then 'supplier-balance:'||pay.id end) returning id into result;
    insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('supplier.balance.closed','supplier_balance',result,'supplier-balance:'||result,jsonb_build_object('advance_key',adv.id::text,'advance_minor',offset_amount::text,'cash_minor',cash_amount::text,'currency','PHP','gross_minor',pay.amount_minor::text,'payable_key',pay.id::text,'provider_effect_key',case when cash_amount>0 then 'supplier-balance:'||pay.id else 'none' end,'supplier_key',pay.supplier_id::text));
    return result;
   end if;
  end if;
  -- Deterministic classroom-only simulated provider. No external transfer.
  insert into loxada_merch.supplier_settlement(payable_id,invoice_id,approved_by,amount_minor,currency,provider_account_key,provider_effect_key) values(pay.id,inv.id,a.id,pay.amount_minor,'PHP','classroom-supplier-sandbox','supplier-payable:'||pay.id) returning id into result;
 when 'observe_delivery' then
  select * into strict d from loxada_merch.supply_delivery where id=(p_data->>'id')::uuid for update;
  observed:=(p_data->>'quantity')::bigint;ref:=trim(p_data->>'evidence');
  if observed is null or observed<0 or observed>d.quantity or coalesce(length(ref),0) not between 1 and 500 then raise exception 'invalid actual receipt';end if;
  if d.observed_at is not null then if (d.observed_quantity,d.observation_evidence) is distinct from (observed,ref) then raise exception 'receipt observation conflict';end if;return d.id;end if;
  update loxada_merch.supply_delivery set observed_quantity=observed,observation_evidence=ref,observed_at=clock_timestamp(),observed_by=a.id where id=d.id;result:=d.id;
 when 'receive_delivery' then
  result:=loxada_merch.inspect_supplier_delivery(a.id,p_data);
 when 'withdraw_offer' then
  k:=(p_data->>'id')::uuid;ref:=trim(p_data->>'evidence');
  if coalesce(length(ref),0) not between 1 and 500 then raise exception 'withdrawal reason required';end if;
  select * into strict target_offer from loxada_merch.offer where id=k;
  perform 1 from loxada_merch.sku where id=target_offer.sku_id for update;
  select * into strict target_offer from loxada_merch.offer where id=k for update;
  if target_offer.withdrawn_by is not null then
   if (target_offer.withdrawn_by,target_offer.withdrawal_evidence) is distinct from (a.id,ref) then raise exception 'withdrawal replay conflict';end if;
   return k;
  end if;
  at_time:=clock_timestamp();
  if target_offer.effective_from>=at_time or (target_offer.effective_to is not null and target_offer.effective_to<=at_time) then raise exception 'offer no longer current';end if;
  update loxada_merch.offer set effective_to=at_time,withdrawn_by=a.id,withdrawal_evidence=ref where id=k returning id into result;
 when 'publish_offer' then
  k:=(p_data->>'id')::uuid;cost:=(p_data->>'cost')::bigint;
  if cost not between 1 and 1000000000 then raise exception 'invalid price';end if;
  perform 1 from loxada_merch.sku where id=k and length(trim(rights_reference))>0 for update;
  if not found then raise exception 'rights evidence missing';end if;
  perform 1 from loxada_merch.stock where sku_id=k and on_hand>0;
  if not found then raise exception 'received stock required';end if;
  at_time:=clock_timestamp();
  update loxada_merch.offer set effective_to=at_time where sku_id=k and effective_from<at_time and (effective_to is null or effective_to>at_time);
  insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(k,cost,'PHP',at_time) returning id into result;
 when 'dispatch','deliver' then
  ref:=trim(p_data->>'evidence');if coalesce(length(ref),0) not between 1 and 500 then raise exception 'evidence required';end if;
  if p_action='dispatch' then result:=loxada_merch.dispatch(a.id,(p_data->>'id')::uuid,ref);else result:=loxada_merch.confirm_delivery(a.id,(p_data->>'id')::uuid,ref);end if;
 else raise exception 'invalid action';
 end case;
 return result;
end $function$;
CREATE OR REPLACE FUNCTION public.merch_quarantine_command(p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; src uuid;k uuid;kind text;qty bigint;disp text;ev text;lot record;replay loxada_merch.quarantine_release;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 then raise exception 'invalid quarantine request';end if;
 src:=(p_data->>'id')::uuid;k:=(p_data->>'key')::uuid;kind:=p_data->>'reason';qty:=(p_data->>'quantity')::bigint;disp:=p_data->>'disposition';ev:=btrim(p_data->>'evidence');
 if disp='accepted_after_reinspection' then return loxada_merch.accept_quarantined_supply(a.id,p_data);end if;
 if src is null or k is null or qty is null or qty<=0 or kind is null or kind not in('supply','return','recovery') or disp is null or disp not in('disposed','returned_to_supplier') or (disp='returned_to_supplier' and kind<>'supply') or coalesce(length(ev),0) not between 1 and 500 then raise exception 'exact custody and removal evidence required';end if;
 if kind='supply' then perform 1 from loxada_merch.supply_delivery where id=src for update;
 elsif kind='return' then perform 1 from loxada_merch.return_disposition where return_id=src for update;
 else perform 1 from loxada_merch.recovered_stock where id=src for update;end if;
 select * into replay from loxada_merch.quarantine_release where id=k;
 if replay.id is not null then
 if (replay.supply_delivery_id,replay.customer_return_id,replay.recovered_stock_id,replay.quantity,replay.disposition,replay.evidence,replay.recorded_by) is distinct from (case when kind='supply' then src end,case when kind='return' then src end,case when kind='recovery' then src end,qty,disp,ev,a.id) then raise exception 'release replay conflict';end if;return k;end if;
 select * into lot from loxada_merch.quarantine_custody where source_kind=kind and source_id=src;
 if not found or qty>lot.remaining_quantity then raise exception 'quantity exceeds current quarantined custody';end if;
 insert into loxada_merch.quarantine_release(id,supply_delivery_id,customer_return_id,recovered_stock_id,quantity,disposition,evidence,recorded_by)
 values(k,case when kind='supply' then src end,case when kind='return' then src end,case when kind='recovery' then src end,qty,disp,ev,a.id);
 return k;
end $function$;
CREATE OR REPLACE FUNCTION loxada_merch.supplier_completion(p_commitment uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
with contract as (
 select c.*,i.id intent_id,i.advance_minor agreed_advance,i.credit_limit_minor agreed_credit_limit,i.recover_unused_advance agreed_recovery,
  (i.id is not null and q.id is not null and q.supplier_decision is not distinct from 'accepted'
   and (i.supplier_id,i.sku_id,i.quantity,i.unit_cost_minor,i.fixed_fee_minor,i.hold_id) is not distinct from
       (c.supplier_id,c.sku_id,c.quantity,c.unit_cost_minor,c.fixed_fee_minor,c.authority_id)
   and (q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,q.fixed_fee_minor,q.advance_minor,q.credit_limit_minor,q.credit_terms_hash,q.recover_unused_advance) is not distinct from
       (i.supplier_id,i.sku_id,i.quantity,i.unit_cost_minor,i.fixed_fee_minor,i.advance_minor,i.credit_limit_minor,i.credit_terms_hash,i.recover_unused_advance)) binding_evidence
 from loxada_merch.supplier_commitment c
 left join loxada_merch.procurement_intent i on i.commitment_id=c.id and i.state='bound'
 left join loxada_merch.supplier_quote q on q.intent_id=i.id
 where c.id=p_commitment
), receipt_totals as (
 select coalesce(sum(r.quantity),0)::bigint accepted,
 count(*) filter(where not ((d.id is not null and d.inspected_at is not null and d.accepted_quantity is not distinct from r.quantity and d.commitment_id is not distinct from c.id and z.id is null) or (d.id is null and z.id is not null and z.disposition='accepted_after_reinspection' and z.quantity is not distinct from r.quantity and zd.commitment_id is not distinct from c.id and zd.inspected_at is not null and z.recorded_by is not distinct from r.accepted_by))) receipt_evidence_errors,
 count(*) filter(where (r.acquisition_minor=0 and p.id is not null) or (r.acquisition_minor>0 and (p.id is null or p.commitment_id is distinct from c.id or p.supplier_id is distinct from c.supplier_id or p.amount_minor is distinct from r.acquisition_minor)) or r.acquisition_minor is distinct from loxada_merch.allocated_receipt_cost(c.quantity,c.unit_cost_minor,c.fixed_fee_minor,r.accepted_before,r.quantity)) payable_evidence_errors
 from contract c join loxada_merch.receipt r on r.commitment_id=c.id
 left join loxada_merch.supply_delivery d on d.receipt_id=r.id
 left join loxada_merch.quarantine_release z on z.accepted_receipt_id=r.id
 left join loxada_merch.supply_delivery zd on zd.id=z.supply_delivery_id
 left join loxada_merch.supplier_payable p on p.receipt_id=r.id
), delivery_totals as (
 select count(*) filter(where d.inspected_at is null) pending_inspections,
 coalesce(sum(q.remaining_quantity),0)::bigint quarantined,
 count(*) filter(where d.inspected_at is not null and d.accepted_quantity>0 and not exists(select 1 from loxada_merch.receipt r where r.id=d.receipt_id and r.commitment_id=c.id and r.quantity=d.accepted_quantity)) delivery_evidence_errors
 from contract c join loxada_merch.supply_delivery d on d.commitment_id=c.id
 left join loxada_merch.quarantine_custody q on q.source_kind='supply' and q.source_id=d.id
), payables as (
 select p.id,p.amount_minor,p.due_on, 
  case when s.id is not null and b.id is null and i.id=s.invoice_id and i.amount_minor=p.amount_minor and i.supplier_id=c.supplier_id and s.amount_minor=p.amount_minor and s.currency=p.currency then true
       when b.id is not null and s.id is null and i.id=b.invoice_id and i.amount_minor=p.amount_minor and i.supplier_id=c.supplier_id and b.gross_minor=p.amount_minor and b.advance_minor+b.cash_minor+b.credit_minor=p.amount_minor and (b.advance_minor=0 or (a.commitment_id=c.id and a.supplier_id=c.supplier_id and a.confirmed_at is not null)) and (b.credit_minor=0 or exists(select 1 from loxada_merch.supplier_credit_note n where n.id=b.credit_note_id and n.payable_id=p.id and n.amount_minor=b.credit_minor and n.cancelled_at is null)) then true
       else false end valid_closure,
  (s.id is not null or b.id is not null) closure_recorded,
  i.id is null awaiting_invoice,
  case when s.id is not null then s.amount_minor when b.id is not null then b.cash_minor else 0 end cash_minor,
  coalesce(b.advance_minor,0) applied_minor,coalesce(b.credit_minor,0) credit_minor,
  e.action dispute_action
 from contract c join loxada_merch.supplier_payable p on p.commitment_id=c.id
 left join loxada_merch.supplier_invoice i on i.payable_id=p.id
 left join loxada_merch.supplier_settlement s on s.payable_id=p.id
 left join loxada_merch.supplier_balance b on b.payable_id=p.id
 left join loxada_merch.supplier_advance a on a.id=b.advance_id
 left join lateral(select action from loxada_merch.supplier_payable_dispute_event where payable_id=p.id order by sequence desc limit 1)e on true
), finance as (
 select coalesce(sum(amount_minor),0) gross_minor,
 coalesce(sum(amount_minor) filter(where not valid_closure),0) outstanding_minor,
 coalesce(sum(amount_minor) filter(where not valid_closure and due_on<=(current_timestamp at time zone 'Asia/Manila')::date),0) due_minor,
 coalesce(sum(cash_minor) filter(where valid_closure),0) cash_minor,
 coalesce(sum(applied_minor) filter(where valid_closure),0) applied_minor,
 coalesce(sum(credit_minor) filter(where valid_closure),0) credit_applied_minor,count(*) filter(where awaiting_invoice) awaiting_invoice,
 count(*) filter(where closure_recorded and not valid_closure) closure_errors,
 count(*) filter(where dispute_action in('raise','respond')) unresolved_concerns
 from payables
), evidence as (
 select c.*,r.*,d.*,f.*,coalesce(a.amount_minor,0) requested_advance,
 case when a.confirmed_at is not null then a.amount_minor else 0 end confirmed_advance,
 coalesce((select sum(x.amount_minor) from loxada_merch.supplier_advance_recovery x where x.advance_id=a.id and x.confirmed_at is not null),0) recovered_minor,
 (a.id is not null and (a.amount_minor is distinct from c.agreed_advance or a.supplier_id is distinct from c.supplier_id)) advance_error
 from contract c cross join receipt_totals r cross join delivery_totals d cross join finance f
 left join loxada_merch.supplier_advance a on a.commitment_id=c.id
), checks as (
 select *,
  (not binding_evidence or accepted>quantity or receipt_evidence_errors>0 or delivery_evidence_errors>0 or payable_evidence_errors>0
   or gross_minor is distinct from (case when fixed_fee_minor is null then accepted::numeric*unit_cost_minor else floor(fixed_fee_minor::numeric*accepted/quantity) end) or closure_errors>0
   or credit_applied_minor>coalesce(agreed_credit_limit,0) or advance_error or applied_minor+recovered_minor>confirmed_advance or (recovered_minor>0 and agreed_recovery is distinct from true) or quarantined<0
   or confirmed_advance>coalesce(agreed_advance,0) or (accepted>0 and confirmed_advance<coalesce(agreed_advance,0))) evidence_issue,
  (accepted=quantity and pending_inspections=0 and quarantined=0) supply_complete,
  (outstanding_minor=0 and awaiting_invoice=0 and confirmed_advance=coalesce(agreed_advance,0) and applied_minor+recovered_minor=confirmed_advance) recognized_finance_complete
 from evidence
)
select jsonb_build_object(
 'accepted_quantity',accepted,'outstanding_quantity',greatest(quantity-accepted,0),'pending_inspections',pending_inspections,'quarantined_quantity',quarantined,
 'gross_payable_minor',gross_minor,'outstanding_payable_minor',outstanding_minor,'due_payable_minor',due_minor,
 'agreed_advance_minor',agreed_advance,'confirmed_advance_minor',confirmed_advance,'applied_advance_minor',applied_minor,'unapplied_advance_minor',confirmed_advance-applied_minor-recovered_minor,'recovered_advance_minor',recovered_minor,
 'residual_cash_minor',cash_minor,'credit_applied_minor',credit_applied_minor,'awaiting_invoice',awaiting_invoice,'unresolved_concerns',unresolved_concerns,
 'evidence_issue',evidence_issue,'supply_complete',supply_complete and not evidence_issue,
 'recognized_finance_complete',recognized_finance_complete and not evidence_issue,
 'state',case when evidence_issue then 'evidence_review'
 when not supply_complete then 'supply_outstanding'
 when not recognized_finance_complete then 'finance_outstanding'
 when unresolved_concerns>0 then 'concern_outstanding'
 else 'supply_finance_reconciled' end
)
from checks
$function$;
CREATE OR REPLACE FUNCTION public.merch_quarantine_workspace(p_closed boolean DEFAULT false, p_after text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;result jsonb;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if p_closed is null or p_after is null or length(p_after)>60 then raise exception 'invalid query';end if;
 with page as(
 select q.*,s.name,s.code,case when q.source_kind='supply' then greatest(0,least(q.remaining_quantity,loxada_merch.supply_uncommitted_quantity(d.commitment_id))) else 0 end reinspection_limit,q.source_kind||':'||q.source_id::text cursor
 from loxada_merch.quarantine_custody q join loxada_merch.sku s on s.id=q.sku_id left join loxada_merch.supply_delivery d on q.source_kind='supply' and d.id=q.source_id
 where ((q.remaining_quantity=0)=p_closed) and (q.source_kind||':'||q.source_id::text)>p_after
 order by q.source_kind||':'||q.source_id::text limit 101
 ), visible as(select * from page order by cursor limit 100)
 select jsonb_build_object('rows',coalesce(jsonb_agg(to_jsonb(v)||jsonb_build_object('history',coalesce((select jsonb_agg(to_jsonb(h) order by h.recorded_at desc) from (select r.id,r.quantity,r.disposition,r.evidence,r.recorded_at,r.accepted_receipt_id from loxada_merch.quarantine_release r where (v.source_kind='supply' and r.supply_delivery_id=v.source_id) or (v.source_kind='return' and r.customer_return_id=v.source_id) or (v.source_kind='recovery' and r.recovered_stock_id=v.source_id) order by recorded_at desc,id desc limit 20)h),'[]'::jsonb)) order by cursor),'[]'::jsonb),'next',case when (select count(*) from page)>100 then max(cursor) else null end) into result from visible v;
 return result;
end $function$;
CREATE OR REPLACE FUNCTION public.merch_workspace(p_section text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; j jsonb;
begin
 a:=loxada_merch.workspace_actor();
 case p_section
 when 'products' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select p.id,p.name,p.category,p.franchise,p.description,coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'code',s.code,'variant_label',s.variant_label,'size_label',s.size_label) order by s.variant_label) from loxada_merch.sku s where s.product_id=p.id),'[]') variants from loxada_merch.product p order by p.name,p.id limit 200) x;
 when 'catalog' then
  if a.role='buyer' then
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.name,s.category,s.description,o.id offer_id,o.unit_minor,(st.on_hand-st.reserved-st.allocated>0) available from loxada_merch.sku s join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id where loxada_merch.has_right(s.id,'distribution') and loxada_merch.product_media_ready(s.id) and not loxada_merch.stock_count_hold(s.id) and o.effective_from<=now() and (o.effective_to is null or o.effective_to>now()) and st.on_hand-st.reserved-st.allocated>0 order by s.name limit 200) x;
  elsif a.role='administrator' then
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.code,s.name,s.category,s.description,s.rights_reference,s.product_id,s.variant_label,s.size_label,loxada_merch.product_media_ready(s.id) media_ready,o.id offer_id,coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'alt',m.alt_text,'published',m.published_at is not null,'withdrawn',m.withdrawn_at is not null,'evidence',m.asset_evidence) order by m.created_at,m.id) from loxada_merch.product_media m where m.sku_id=s.id),'[]') media,(select value_minor from loxada_merch.inventory_cost_pool where sku_id=s.id) inventory_cost_minor,st.revision stock_revision,(select jsonb_build_object('id',ic.id,'state',ic.state,'expected_on_hand',ic.expected_on_hand,'observed_on_hand',ic.observed_on_hand,'counted_at',ic.counted_at,'stock_revision',ic.stock_revision) from loxada_merch.inventory_count ic where ic.sku_id=s.id order by ic.counted_at desc,ic.id desc limit 1) inventory_count,coalesce(st.on_hand,0) on_hand,coalesce(st.reserved,0) reserved,coalesce(st.allocated,0) allocated,o.unit_minor from loxada_merch.sku s left join loxada_merch.stock st on st.sku_id=s.id left join lateral (select id,unit_minor from loxada_merch.offer where sku_id=s.id and effective_from<=now() and (effective_to is null or effective_to>now()) order by effective_from desc limit 1) o on true order by s.name limit 200) x;
  else
   raise exception 'supplier catalog not available' using errcode='42501';
  end if;
 when 'requests' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select r.id,s.name,r.quantity,r.specifications,r.required_by,ac.display_name supplier,ac.role supplier_role,r.supplier_id,(select jsonb_build_object('quote_id',v.quote_id,'state',v.quote_state,'revision_event_id',v.event_id,'event_action',v.event_action,'event_evidence',v.event_evidence,'revisable',v.revisable,'quantity',sq.quantity,'unit_cost_minor',sq.unit_cost_minor,'fixed_fee_minor',sq.fixed_fee_minor,'advance_minor',sq.advance_minor,'recover_unused_advance',sq.recover_unused_advance,'credit_limit_minor',sq.credit_limit_minor,'credit_terms',sq.credit_terms,'lead_days',sq.lead_days,'pack_size',sq.pack_size,'payment_due_days',sq.payment_due_days,'terms',sq.terms,'rights_terms',sq.rights_terms,'valid_until',sq.valid_until) from loxada_merch.quote_version_status v join loxada_merch.supplier_quote sq on sq.id=v.quote_id where v.request_id=r.id and not v.superseded) current_quote from loxada_merch.supply_request r join loxada_merch.sku s on s.id=r.sku_id join loxada_merch.account ac on ac.id=r.supplier_id where a.role='administrator' or (r.supplier_id=a.id and exists(select 1 from loxada_merch.supplier_relationship where supplier_id=a.id and active)) order by r.created_at desc limit 200) x;
 when 'relationships' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select ac.id,ac.display_name name,ac.role,coalesce(r.active,false) eligible,r.evidence,r.reviewed_at from loxada_merch.account ac left join loxada_merch.supplier_relationship r on r.supplier_id=ac.id where ac.role in ('wholesale_supplier','commission_supplier') and ac.active order by ac.display_name limit 200) x;
 when 'quotes' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select q.id,q.quantity,q.unit_cost_minor,q.fixed_fee_minor,q.terms,q.valid_until,q.declined_at,q.intent_id,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.advance_minor,q.recover_unused_advance,q.credit_limit_minor,q.credit_terms,q.supplier_decision,s.name,ac.display_name supplier,i.state intent_state,v.quote_state,v.reviewable,v.withdrawable,v.event_id,v.event_action,v.event_evidence,v.superseded,q.revision_of,q.revision_event_id from loxada_merch.supplier_quote q join loxada_merch.sku s on s.id=q.sku_id join loxada_merch.account ac on ac.id=q.supplier_id left join loxada_merch.procurement_intent i on i.id=q.intent_id join loxada_merch.quote_version_status v on v.quote_id=q.id where a.role='administrator' or q.supplier_id=a.id order by q.created_at desc limit 200) x;
 when 'supply' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select c.id,s.name,ac.display_name supplier,c.quantity,c.unit_cost_minor,c.fixed_fee_minor,loxada_merch.supply_uncommitted_quantity(c.id) shipment_capacity,loxada_merch.contract_advance(c.id) advance_minor,loxada_merch.advance_remaining(c.id) advance_remaining_minor,loxada_merch.supplier_completion_with_record(c.id) completion,loxada_merch.advance_recovery_workspace(c.id) advance_recovery,(select jsonb_build_object('id',sa.id,'invoice_ref',sa.invoice_ref,'confirmed_at',sa.confirmed_at,'amount_minor',sa.amount_minor) from loxada_merch.supplier_advance sa where sa.commitment_id=c.id) advance_record,case when a.role='administrator' then (select supplier_sandbox_enabled from loxada_merch.checkout_config where singleton) else false end sandbox_enabled,coalesce((select sum(quantity) from loxada_merch.receipt where commitment_id=c.id),0) received,coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'quantity',d.quantity,'evidence',d.evidence,'inspected',d.inspected_at is not null,'accepted_quantity',d.accepted_quantity,'observed_quantity',d.observed_quantity,'observation_evidence',d.observation_evidence,'rejected_disposition',d.rejected_disposition,'rejection_reason',d.rejection_reason,'quarantined_quantity',d.quarantined_quantity,'returned_to_supplier_quantity',d.returned_to_supplier_quantity,'inspected_by',d.inspected_by,'reinspected_accepted',coalesce((select sum(z.quantity) from loxada_merch.quarantine_release z where z.supply_delivery_id=d.id and z.disposition='accepted_after_reinspection'),0)) order by d.submitted_at) from loxada_merch.supply_delivery d where d.commitment_id=c.id),'[]') deliveries from loxada_merch.supplier_commitment c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=c.supplier_id where a.role='administrator' or c.supplier_id=a.id order by c.bound_at desc limit 200) x;
 when 'settlement' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select p.id,s.name,ac.display_name supplier,p.amount_minor,p.due_on,r.quantity,i.invoice_ref,loxada_merch.credit_workspace(p.id) credit,coalesce(bl.credit_minor,0) applied_credit_minor,coalesce(ss.confirmed_at,bl.confirmed_at) confirmed_at,coalesce(bl.advance_minor,0) applied_advance_minor,case when bl.id is not null then bl.cash_minor when ss.id is not null then ss.amount_minor else null end confirmed_cash_minor,case when bl.id is null and ss.id is null then least(p.amount_minor-coalesce((select n.amount_minor from loxada_merch.supplier_credit_note n where n.payable_id=p.id and n.cancelled_at is null),0),loxada_merch.advance_remaining(p.commitment_id)) else null end available_advance_minor,case when ss.id is not null or bl.id is not null then 'settled' when i.id is not null then 'invoiced' else 'awaiting_invoice' end state,case when a.role='administrator' then cfg.supplier_sandbox_enabled else false end sandbox_enabled from loxada_merch.supplier_payable p join loxada_merch.receipt r on r.id=p.receipt_id join loxada_merch.supplier_commitment c on c.id=p.commitment_id join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=p.supplier_id cross join loxada_merch.checkout_config cfg left join loxada_merch.supplier_invoice i on i.payable_id=p.id left join loxada_merch.supplier_settlement ss on ss.payable_id=p.id left join loxada_merch.supplier_balance bl on bl.payable_id=p.id where a.role='administrator' or p.supplier_id=a.id order by p.due_on,p.id limit 200) x;
 when 'orders' then
  if a.role not in ('administrator','buyer') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when a.role='administrator' then loxada_merch.preparation_complete(o.id) else false end preparation_complete,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'shipping_minor',o.shipping_minor,'shipping_review',(select jsonb_build_object('amount_minor',ss.amount_minor,'evidence',ss.evidence,'confirmed',ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor)) from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal pr on pr.id=ss.proposal_id where ss.order_id=o.id and (ss.proposal_id is null or pr.state<>'withdrawn') order by ss.recorded_at desc limit 1),'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'recovered_quantity',coalesce((select sum(received_quantity) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),0),'recovery_records',coalesce((select jsonb_agg(jsonb_build_object('received_quantity',rs.received_quantity,'sellable_quantity',rs.sellable_quantity,'quarantined_quantity',rs.quarantined_quantity,'disposed_quantity',rs.disposed_quantity,'recorded_at',rs.recorded_at) order by rs.recorded_at) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),'[]'),'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,case when a.role='administrator' then loxada_merch.routine_cancel_eligible(o.id) else false end routine_cancel_eligible,loxada_merch.customer_terms_view(o.customer_terms_id) customer_terms,case when a.role='administrator' then loxada_merch.contractual_cancel_due(o.id) else false end contractual_cancel_due,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'preparation',case when a.role='administrator' then (select jsonb_build_object('picked_at',f.picked_at,'packed_at',f.packed_at) from loxada_merch.fulfillment_preparation f where f.order_line_id=l.id) end,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;