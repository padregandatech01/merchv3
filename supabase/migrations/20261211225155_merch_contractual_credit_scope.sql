-- P06/P10: exact mutually accepted credit terms and authorized maximum; no cash or stock effect.
alter table loxada_merch.supplier_quote add column credit_limit_minor bigint not null default 0, add column credit_terms text,add column credit_terms_hash text;
alter table loxada_merch.supplier_quote add check(credit_limit_minor between 0 and coalesce(fixed_fee_minor,quantity*unit_cost_minor) and ((credit_limit_minor>0)=(credit_terms is not null)) and ((credit_terms is not null)=(credit_terms_hash is not null)) and (credit_terms is null or length(btrim(credit_terms)) between 1 and 2000) and (credit_terms_hash is null or credit_terms_hash ~ '^[a-f0-9]{64}$'));
create function loxada_merch.hash_quote_credit_terms() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 new.credit_terms_hash:=case when new.credit_terms is null then null else encode(sha256(convert_to(new.credit_terms,'UTF8')),'hex') end;return new;
end $$;
create trigger hash_quote_credit_terms before insert or update of credit_terms,credit_terms_hash on loxada_merch.supplier_quote for each row execute function loxada_merch.hash_quote_credit_terms();
revoke all on function loxada_merch.hash_quote_credit_terms() from public,anon,authenticated,service_role;
alter table loxada_merch.procurement_intent add column credit_limit_minor bigint not null default 0,add column credit_terms_hash text,add check(credit_limit_minor between 0 and amount_minor and (credit_limit_minor>0)=(credit_terms_hash is not null) and (credit_terms_hash is null or credit_terms_hash ~ '^[a-f0-9]{64}$'));
alter table loxada_merch.authority_evidence add column credit_limit_minor bigint not null default 0,add column credit_terms_hash text,add check(credit_limit_minor between 0 and amount_minor and (credit_limit_minor>0)=(credit_terms_hash is not null) and (credit_terms_hash is null or credit_terms_hash ~ '^[a-f0-9]{64}$'));
CREATE OR REPLACE FUNCTION public.merch_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; q loxada_merch.supplier_quote; c loxada_merch.supplier_commitment; d loxada_merch.supply_delivery; k uuid; result uuid; qty bigint; cost bigint; at_time timestamptz; ref text; req loxada_merch.supply_request; lead integer; pack integer; accepted text; product_row loxada_merch.product; due_days integer; observed bigint; disp text; pay loxada_merch.supplier_payable; inv loxada_merch.supplier_invoice; settled loxada_merch.supplier_settlement;target_offer loxada_merch.offer;advance_amount bigint;adv loxada_merch.supplier_advance;bal loxada_merch.supplier_balance;offset_amount bigint;cash_amount bigint;
revision_key uuid;revision_event_key uuid;fixed_fee bigint;receipt_cost bigint;credit_limit bigint;credit_terms text;
begin
 a:=loxada_merch.workspace_actor();
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 if p_action in('counter_quote','withdraw_quote') then return loxada_merch.record_quote_negotiation(a,p_action,p_data);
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
  at_time:=(p_data->>'valid_until')::timestamptz;
  select * into q from loxada_merch.supplier_quote where id=(p_data->>'key')::uuid;
  if found then
   if (q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,q.terms,q.valid_until,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.advance_minor,q.revision_of,q.revision_event_id,q.fixed_fee_minor,q.credit_limit_minor,q.credit_terms) is distinct from (a.id,k,qty,cost,p_data->>'terms',at_time,req.id,lead,pack,p_data->>'rights_terms',due_days,advance_amount,revision_key,revision_event_key,fixed_fee,credit_limit,credit_terms) then raise exception 'quote key conflict';end if;return q.id;
  end if;
  if at_time is null or at_time<=clock_timestamp() or at_time>clock_timestamp()+interval '366 days' then raise exception 'invalid validity';end if;
  insert into loxada_merch.supplier_quote(id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,request_id,lead_days,pack_size,rights_terms,payment_due_days,advance_minor,revision_of,revision_event_id,fixed_fee_minor,credit_limit_minor,credit_terms) values((p_data->>'key')::uuid,a.id,k,qty,cost,p_data->>'terms',at_time,req.id,lead,pack,p_data->>'rights_terms',due_days,advance_amount,revision_key,revision_event_key,fixed_fee,credit_limit,credit_terms) returning id into result;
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
  if qty<=0 or qty+coalesce((select sum(case when inspected_at is null then quantity else accepted_quantity end) from loxada_merch.supply_delivery where commitment_id=c.id),0)>c.quantity then raise exception 'quantity exceeds commitment';end if;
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
  insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,evidence_hash,created_by,advance_minor,fixed_fee_minor,credit_limit_minor,credit_terms_hash) values(q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,encode(sha256(convert_to((jsonb_build_object('quote',q.id,'supplier',q.supplier_id,'sku',q.sku_id,'quantity',q.quantity,'cost',q.unit_cost_minor,'terms',q.terms,'valid_until',q.valid_until,'request',q.request_id,'lead_days',q.lead_days,'pack_size',q.pack_size,'rights_terms',q.rights_terms,'payment_due_days',q.payment_due_days,'advance_minor',q.advance_minor,'revision_of',q.revision_of,'revision_event_id',q.revision_event_id)||case when q.fixed_fee_minor is not null then jsonb_build_object('fixed_fee_minor',q.fixed_fee_minor,'trigger','allocated_on_acceptance') else '{}'::jsonb end||case when q.credit_limit_minor>0 then jsonb_build_object('credit_limit_minor',q.credit_limit_minor,'credit_terms',q.credit_terms) else '{}'::jsonb end)::text,'UTF8')),'hex'),a.id,q.advance_minor,q.fixed_fee_minor,q.credit_limit_minor,q.credit_terms_hash) returning id into result;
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
  select * into strict d from loxada_merch.supply_delivery where id=(p_data->>'id')::uuid for update;
  qty:=(p_data->>'quantity')::bigint;ref:=nullif(trim(p_data->>'evidence'),'');
  disp:=nullif(trim(p_data->>'disposition'),'');
  if d.observed_at is null or qty is null or qty<0 or qty>d.observed_quantity or (qty<d.quantity and ref is null) or (qty<d.observed_quantity and coalesce(disp,'') not in ('quarantined','returned_to_supplier')) or (qty=d.observed_quantity and disp is not null) or coalesce(length(ref),0)>500 then raise exception 'invalid inspection';end if;
  if d.inspected_at is not null then if (d.accepted_quantity,d.rejection_reason,d.rejected_disposition) is distinct from (qty,ref,disp) then raise exception 'inspection conflict';end if;return coalesce(d.receipt_id,d.id);end if;
  if qty>0 then
   select * into strict c from loxada_merch.supplier_commitment where id=d.commitment_id for update;
   select sq.* into strict q from loxada_merch.supplier_quote sq join loxada_merch.procurement_intent pi on pi.id=sq.intent_id where pi.commitment_id=c.id and sq.supplier_decision='accepted';
   result:=loxada_merch.accept_receipt(a.id,d.commitment_id,'delivery:'||d.id,qty);
   select acquisition_minor into strict receipt_cost from loxada_merch.receipt where id=result;
   if receipt_cost>0 then insert into loxada_merch.supplier_payable(receipt_id,commitment_id,supplier_id,amount_minor,currency,due_on) values(result,c.id,c.supplier_id,receipt_cost,'PHP',(clock_timestamp() at time zone 'Asia/Manila')::date+q.payment_due_days);end if;
  end if;
  update loxada_merch.supply_delivery set receipt_id=result,accepted_quantity=qty,rejection_reason=ref,rejected_disposition=disp,inspected_at=clock_timestamp() where id=d.id;
  result:=coalesce(result,d.id);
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
CREATE OR REPLACE FUNCTION loxada_link.request_intent(p_id uuid, p_actor uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare i loxada_merch.procurement_intent%rowtype; j uuid;h text;valid_until timestamptz;payload jsonb;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict i from loxada_merch.procurement_intent where id=p_id for update;
 if i.state not in ('draft','requested') then raise exception 'intent not requestable';end if;
 perform 1 from loxada_merch.account where id=i.supplier_id and active and role in ('wholesale_supplier','commission_supplier');
 if not found then raise exception 'supplier not active';end if;
 select id into j from loxada_link.job where peer='hq-v3-classroom' and operation='authority.intent' and effect_key=i.id::text||':'||i.version;
 if found then return j;end if;
 perform 1 from loxada_merch.sku where id=i.sku_id for update;
 h:=loxada_merch.procurement_scope_hash(i.id);
 select q.valid_until into valid_until from loxada_merch.supplier_quote q where q.intent_id=i.id;
 payload:=jsonb_build_object('intent_id',i.id,'version',i.version,'supplier_id',i.supplier_id,'sku_id',i.sku_id,'quantity',i.quantity::text,'unit_cost_minor',i.unit_cost_minor::text,'currency',i.currency,'evidence_hash',i.evidence_hash);
 if i.fixed_fee_minor is not null then payload:=payload||jsonb_build_object('fixed_fee_minor',i.fixed_fee_minor::text);end if;
 if i.credit_limit_minor>0 then payload:=payload||jsonb_build_object('credit_limit_minor',i.credit_limit_minor::text,'credit_terms_hash',i.credit_terms_hash);end if;
 if i.advance_minor>0 then payload:=payload||jsonb_build_object('advance_minor',i.advance_minor::text);end if;
 if h is not null then payload:=payload||jsonb_build_object('routine_scope_hash',h,'quote_valid_until',valid_until);end if;
 j:=loxada_link.enqueue('hq-v3-classroom','authority.intent',i.id::text||':'||i.version,payload);
 update loxada_merch.procurement_intent set state='requested',routine_scope_hash=h where id=i.id;
 return j;
end $function$;
CREATE OR REPLACE FUNCTION loxada_link.receive_grant(p_peer text, p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare i loxada_merch.procurement_intent%rowtype;e loxada_merch.authority_evidence%rowtype;hid uuid;issued timestamptz;expires timestamptz;
begin
 if p_peer<>'hq-v3-classroom' or (select count(*) from jsonb_object_keys(p)) not in(12,13,14,15) or not(p ?& array['hold_id','intent_id','version','supplier_id','sku_id','quantity','unit_cost_minor','amount_minor','currency','evidence_hash','granted_at','expires_at']) then raise exception 'grant invalid';end if;
 select * into strict i from loxada_merch.procurement_intent where id=(p->>'intent_id')::uuid for update;
 if (i.fixed_fee_minor is not null) is distinct from (p ? 'fixed_fee_minor') or (i.fixed_fee_minor::text is distinct from p->>'fixed_fee_minor') or (select count(*) from jsonb_object_keys(p))<>(12+case when i.fixed_fee_minor is null then 0 else 1 end+case when i.credit_limit_minor>0 then 2 else 0 end) or (i.fixed_fee_minor is not null and (jsonb_typeof(p->'fixed_fee_minor') is distinct from 'string' or p->'unit_cost_minor' is distinct from 'null'::jsonb)) then raise exception 'grant compensation mismatch';end if;
 if (i.credit_limit_minor>0) is distinct from (p ? 'credit_limit_minor' and p ? 'credit_terms_hash') or (i.credit_limit_minor>0 and (jsonb_typeof(p->'credit_limit_minor') is distinct from 'string' or i.credit_limit_minor::text is distinct from p->>'credit_limit_minor' or i.credit_terms_hash is distinct from p->>'credit_terms_hash')) or (i.credit_limit_minor=0 and (p ? 'credit_limit_minor' or p ? 'credit_terms_hash')) then raise exception 'grant credit scope mismatch';end if;
 if (i.version,i.supplier_id,i.sku_id,i.quantity::text,i.unit_cost_minor::text,i.amount_minor::text,i.currency,i.evidence_hash) is distinct from ((p->>'version')::integer,(p->>'supplier_id')::uuid,(p->>'sku_id')::uuid,p->>'quantity',p->>'unit_cost_minor',p->>'amount_minor',p->>'currency',p->>'evidence_hash') then raise exception 'grant terms mismatch';end if;
 hid:=(p->>'hold_id')::uuid;issued:=(p->>'granted_at')::timestamptz;expires:=(p->>'expires_at')::timestamptz;
 if issued is null or expires is null or expires<=issued or issued>clock_timestamp()+interval '15 seconds' then raise exception 'grant time invalid';end if;
 if i.hold_id is not null then
  select * into strict e from loxada_merch.authority_evidence where id=i.hold_id;
  if i.hold_id<>hid or i.granted_at is distinct from issued or e.expires_at is distinct from expires then raise exception 'grant conflict';end if;
  return jsonb_build_object('status','accepted','hold_id',hid);
 end if;
 if i.state<>'requested' then raise exception 'intent not requested';end if;
 insert into loxada_merch.authority_evidence(id,supplier_id,sku_id,quantity,unit_cost_minor,amount_minor,currency,evidence_hash,expires_at,fixed_fee_minor,credit_limit_minor,credit_terms_hash) values(hid,i.supplier_id,i.sku_id,i.quantity,i.unit_cost_minor,i.amount_minor,i.currency,i.evidence_hash,expires,i.fixed_fee_minor,i.credit_limit_minor,i.credit_terms_hash);
 update loxada_merch.procurement_intent set state='granted',hold_id=hid,granted_at=issued where id=i.id;
 return jsonb_build_object('status','accepted','hold_id',hid);
end $function$;
CREATE OR REPLACE FUNCTION loxada_merch.procurement_scope_hash(p_intent uuid)
 RETURNS text
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare q loxada_merch.supplier_quote;r loxada_merch.supply_request;right_ids jsonb;stamp timestamptz:=clock_timestamp();supplier_role text;
begin
 select * into q from loxada_merch.supplier_quote where intent_id=p_intent;
 if not found or q.request_id is null then return null;end if;
 select * into strict r from loxada_merch.supply_request where id=q.request_id;
 if q.lead_days is null or q.pack_size is null or q.payment_due_days is null or q.rights_terms is null then return null;end if;
 select role into supplier_role from loxada_merch.account where id=q.supplier_id and active;
 if supplier_role not in('wholesale_supplier','commission_supplier') or supplier_role is null then return null;end if;
 if not loxada_merch.has_right(q.sku_id,'distribution',stamp) or (supplier_role='commission_supplier' and not loxada_merch.has_right(q.sku_id,'manufacture',stamp)) then return null;end if;
 select jsonb_agg(jsonb_build_object('id',id,'version',covered_version,'from',valid_from,'to',valid_to,'distribution',distribution,'manufacture',manufacture,'restrictions',restrictions) order by id) into right_ids from loxada_merch.sku_rights where sku_id=q.sku_id and territory='PH' and revoked_at is null and valid_from<=stamp and valid_to>stamp and (distribution or (supplier_role='commission_supplier' and manufacture));
 return encode(sha256(convert_to((jsonb_build_object('scope_version',1,'supplier',q.supplier_id,'role',supplier_role,'sku',q.sku_id,'quantity',q.quantity,'cost_minor',q.unit_cost_minor,'currency','PHP','terms',q.terms,'rights_terms',q.rights_terms,'lead_days',q.lead_days,'pack_size',q.pack_size,'payment_due_days',q.payment_due_days,'advance_minor',q.advance_minor,'specifications',r.specifications,'required_by',r.required_by,'rights',right_ids)||case when q.fixed_fee_minor is not null then jsonb_build_object('fixed_fee_minor',q.fixed_fee_minor,'trigger','allocated_on_acceptance') else '{}'::jsonb end||case when q.credit_limit_minor>0 then jsonb_build_object('credit_limit_minor',q.credit_limit_minor,'credit_terms_hash',q.credit_terms_hash) else '{}'::jsonb end)::text,'UTF8')),'hex');
end$function$;