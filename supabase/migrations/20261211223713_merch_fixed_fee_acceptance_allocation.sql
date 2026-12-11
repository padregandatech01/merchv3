-- P06, FR-13/21, I04/I14: mutually agreed fixed total, allocated on actual accepted quantities.
alter table loxada_merch.supplier_quote add column fixed_fee_minor bigint;
alter table loxada_merch.supplier_quote alter column unit_cost_minor drop not null, add constraint supplier_quote_exact_compensation check((fixed_fee_minor is null and unit_cost_minor is not null and unit_cost_minor>0) or (fixed_fee_minor is not null and fixed_fee_minor between 1 and 999999999999999 and unit_cost_minor is null));
alter table loxada_merch.procurement_intent add column fixed_fee_minor bigint;
alter table loxada_merch.procurement_intent alter column unit_cost_minor drop not null, add constraint procurement_intent_exact_compensation check((fixed_fee_minor is null and unit_cost_minor is not null and unit_cost_minor>0) or (fixed_fee_minor is not null and fixed_fee_minor between 1 and 999999999999999 and unit_cost_minor is null));
alter table loxada_merch.authority_evidence add column fixed_fee_minor bigint;
alter table loxada_merch.authority_evidence alter column unit_cost_minor drop not null, add constraint authority_evidence_exact_compensation check((fixed_fee_minor is null and unit_cost_minor is not null and unit_cost_minor>0) or (fixed_fee_minor is not null and fixed_fee_minor between 1 and 999999999999999 and unit_cost_minor is null));
alter table loxada_merch.supplier_commitment add column fixed_fee_minor bigint;
alter table loxada_merch.supplier_commitment alter column unit_cost_minor drop not null, add constraint supplier_commitment_exact_compensation check((fixed_fee_minor is null and unit_cost_minor is not null and unit_cost_minor>0) or (fixed_fee_minor is not null and fixed_fee_minor between 1 and 999999999999999 and unit_cost_minor is null));
alter table loxada_merch.supplier_quote drop constraint supplier_quote_check,add constraint supplier_quote_advance_scope check(advance_minor>=0 and advance_minor<=coalesce(fixed_fee_minor,quantity*unit_cost_minor));
alter table loxada_merch.procurement_intent alter column amount_minor set expression as (coalesce(fixed_fee_minor,quantity*unit_cost_minor));
alter table loxada_merch.procurement_intent drop constraint procurement_intent_check1,add constraint procurement_intent_advance_scope check(advance_minor>=0 and advance_minor<=amount_minor);
alter table loxada_merch.authority_evidence drop constraint authority_evidence_check,add constraint authority_evidence_amount_scope check(amount_minor=coalesce(fixed_fee_minor,quantity*unit_cost_minor));
create function loxada_merch.allocated_receipt_cost(p_total_qty bigint,p_unit bigint,p_fixed bigint,p_before bigint,p_qty bigint) returns bigint
language plpgsql immutable set search_path=pg_catalog as $$
begin
 if p_total_qty is null or p_total_qty<=0 or p_before is null or p_before<0 or p_qty is null or p_qty<=0 or p_before::numeric+p_qty>p_total_qty or (p_fixed is null)=(p_unit is null) or coalesce(p_fixed,p_unit)<=0 then raise exception 'invalid receipt cost scope';end if;
 if p_fixed is null then return (p_qty::numeric*p_unit)::bigint;end if;
 return (floor(p_fixed::numeric*(p_before+p_qty)/p_total_qty)-floor(p_fixed::numeric*p_before/p_total_qty))::bigint;
end $$;
alter table loxada_merch.receipt add column accepted_before bigint,add column acquisition_minor bigint;
with prior as (select r.id,c.quantity total_qty,c.unit_cost_minor,c.fixed_fee_minor,r.quantity,coalesce(sum(r.quantity) over(partition by r.commitment_id order by r.received_at,r.id rows between unbounded preceding and 1 preceding),0)::bigint accepted_before from loxada_merch.receipt r join loxada_merch.supplier_commitment c on c.id=r.commitment_id)
update loxada_merch.receipt r set accepted_before=p.accepted_before,acquisition_minor=loxada_merch.allocated_receipt_cost(p.total_qty,p.unit_cost_minor,p.fixed_fee_minor,p.accepted_before,p.quantity) from prior p where r.id=p.id;
alter table loxada_merch.receipt alter column accepted_before set not null,alter column acquisition_minor set not null,add check(accepted_before>=0 and acquisition_minor>=0),add unique(commitment_id,accepted_before);
create function loxada_merch.assign_receipt_cost() returns trigger language plpgsql set search_path=pg_catalog as $$
declare c loxada_merch.supplier_commitment;prior bigint;
begin
 select * into strict c from loxada_merch.supplier_commitment where id=new.commitment_id for update;
 select coalesce(sum(quantity),0)::bigint into prior from loxada_merch.receipt where commitment_id=c.id;
 new.accepted_before:=prior;new.acquisition_minor:=loxada_merch.allocated_receipt_cost(c.quantity,c.unit_cost_minor,c.fixed_fee_minor,prior,new.quantity);return new;
end $$;
create trigger assign_receipt_cost before insert on loxada_merch.receipt for each row execute function loxada_merch.assign_receipt_cost();
revoke all on function loxada_merch.allocated_receipt_cost(bigint,bigint,bigint,bigint,bigint),loxada_merch.assign_receipt_cost() from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.merch_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; q loxada_merch.supplier_quote; c loxada_merch.supplier_commitment; d loxada_merch.supply_delivery; k uuid; result uuid; qty bigint; cost bigint; at_time timestamptz; ref text; req loxada_merch.supply_request; lead integer; pack integer; accepted text; product_row loxada_merch.product; due_days integer; observed bigint; disp text; pay loxada_merch.supplier_payable; inv loxada_merch.supplier_invoice; settled loxada_merch.supplier_settlement;target_offer loxada_merch.offer;advance_amount bigint;adv loxada_merch.supplier_advance;bal loxada_merch.supplier_balance;offset_amount bigint;cash_amount bigint;
revision_key uuid;revision_event_key uuid;fixed_fee bigint;receipt_cost bigint;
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
  at_time:=(p_data->>'valid_until')::timestamptz;
  select * into q from loxada_merch.supplier_quote where id=(p_data->>'key')::uuid;
  if found then
   if (q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,q.terms,q.valid_until,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.advance_minor,q.revision_of,q.revision_event_id,q.fixed_fee_minor) is distinct from (a.id,k,qty,cost,p_data->>'terms',at_time,req.id,lead,pack,p_data->>'rights_terms',due_days,advance_amount,revision_key,revision_event_key,fixed_fee) then raise exception 'quote key conflict';end if;return q.id;
  end if;
  if at_time is null or at_time<=clock_timestamp() or at_time>clock_timestamp()+interval '366 days' then raise exception 'invalid validity';end if;
  insert into loxada_merch.supplier_quote(id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,request_id,lead_days,pack_size,rights_terms,payment_due_days,advance_minor,revision_of,revision_event_id,fixed_fee_minor) values((p_data->>'key')::uuid,a.id,k,qty,cost,p_data->>'terms',at_time,req.id,lead,pack,p_data->>'rights_terms',due_days,advance_amount,revision_key,revision_event_key,fixed_fee) returning id into result;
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
  insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,evidence_hash,created_by,advance_minor,fixed_fee_minor) values(q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,encode(sha256(convert_to((jsonb_build_object('quote',q.id,'supplier',q.supplier_id,'sku',q.sku_id,'quantity',q.quantity,'cost',q.unit_cost_minor,'terms',q.terms,'valid_until',q.valid_until,'request',q.request_id,'lead_days',q.lead_days,'pack_size',q.pack_size,'rights_terms',q.rights_terms,'payment_due_days',q.payment_due_days,'advance_minor',q.advance_minor,'revision_of',q.revision_of,'revision_event_id',q.revision_event_id)||case when q.fixed_fee_minor is not null then jsonb_build_object('fixed_fee_minor',q.fixed_fee_minor,'trigger','allocated_on_acceptance') else '{}'::jsonb end)::text,'UTF8')),'hex'),a.id,q.advance_minor,q.fixed_fee_minor) returning id into result;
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
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select r.id,s.name,r.quantity,r.specifications,r.required_by,ac.display_name supplier,ac.role supplier_role,r.supplier_id,(select jsonb_build_object('quote_id',v.quote_id,'state',v.quote_state,'revision_event_id',v.event_id,'event_action',v.event_action,'event_evidence',v.event_evidence,'revisable',v.revisable,'quantity',sq.quantity,'unit_cost_minor',sq.unit_cost_minor,'fixed_fee_minor',sq.fixed_fee_minor,'advance_minor',sq.advance_minor,'lead_days',sq.lead_days,'pack_size',sq.pack_size,'payment_due_days',sq.payment_due_days,'terms',sq.terms,'rights_terms',sq.rights_terms,'valid_until',sq.valid_until) from loxada_merch.quote_version_status v join loxada_merch.supplier_quote sq on sq.id=v.quote_id where v.request_id=r.id and not v.superseded) current_quote from loxada_merch.supply_request r join loxada_merch.sku s on s.id=r.sku_id join loxada_merch.account ac on ac.id=r.supplier_id where a.role='administrator' or (r.supplier_id=a.id and exists(select 1 from loxada_merch.supplier_relationship where supplier_id=a.id and active)) order by r.created_at desc limit 200) x;
 when 'relationships' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select ac.id,ac.display_name name,ac.role,coalesce(r.active,false) eligible,r.evidence,r.reviewed_at from loxada_merch.account ac left join loxada_merch.supplier_relationship r on r.supplier_id=ac.id where ac.role in ('wholesale_supplier','commission_supplier') and ac.active order by ac.display_name limit 200) x;
 when 'quotes' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select q.id,q.quantity,q.unit_cost_minor,q.fixed_fee_minor,q.terms,q.valid_until,q.declined_at,q.intent_id,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.advance_minor,q.supplier_decision,s.name,ac.display_name supplier,i.state intent_state,v.quote_state,v.reviewable,v.withdrawable,v.event_id,v.event_action,v.event_evidence,v.superseded,q.revision_of,q.revision_event_id from loxada_merch.supplier_quote q join loxada_merch.sku s on s.id=q.sku_id join loxada_merch.account ac on ac.id=q.supplier_id left join loxada_merch.procurement_intent i on i.id=q.intent_id join loxada_merch.quote_version_status v on v.quote_id=q.id where a.role='administrator' or q.supplier_id=a.id order by q.created_at desc limit 200) x;
 when 'supply' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select c.id,s.name,ac.display_name supplier,c.quantity,c.unit_cost_minor,c.fixed_fee_minor,loxada_merch.contract_advance(c.id) advance_minor,loxada_merch.advance_remaining(c.id) advance_remaining_minor,loxada_merch.supplier_completion_with_record(c.id) completion,(select jsonb_build_object('id',sa.id,'invoice_ref',sa.invoice_ref,'confirmed_at',sa.confirmed_at,'amount_minor',sa.amount_minor) from loxada_merch.supplier_advance sa where sa.commitment_id=c.id) advance_record,case when a.role='administrator' then (select supplier_sandbox_enabled from loxada_merch.checkout_config where singleton) else false end sandbox_enabled,coalesce((select sum(quantity) from loxada_merch.receipt where commitment_id=c.id),0) received,coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'quantity',d.quantity,'evidence',d.evidence,'inspected',d.inspected_at is not null,'accepted_quantity',d.accepted_quantity,'observed_quantity',d.observed_quantity,'observation_evidence',d.observation_evidence,'rejected_disposition',d.rejected_disposition,'rejection_reason',d.rejection_reason) order by d.submitted_at) from loxada_merch.supply_delivery d where d.commitment_id=c.id),'[]') deliveries from loxada_merch.supplier_commitment c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=c.supplier_id where a.role='administrator' or c.supplier_id=a.id order by c.bound_at desc limit 200) x;
 when 'settlement' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select p.id,s.name,ac.display_name supplier,p.amount_minor,p.due_on,r.quantity,i.invoice_ref,coalesce(ss.confirmed_at,bl.confirmed_at) confirmed_at,coalesce(bl.advance_minor,0) applied_advance_minor,case when bl.id is not null then bl.cash_minor when ss.id is not null then ss.amount_minor else null end confirmed_cash_minor,case when bl.id is null and ss.id is null then least(p.amount_minor,loxada_merch.advance_remaining(p.commitment_id)) else null end available_advance_minor,case when ss.id is not null or bl.id is not null then 'settled' when i.id is not null then 'invoiced' else 'awaiting_invoice' end state,case when a.role='administrator' then cfg.supplier_sandbox_enabled else false end sandbox_enabled from loxada_merch.supplier_payable p join loxada_merch.receipt r on r.id=p.receipt_id join loxada_merch.supplier_commitment c on c.id=p.commitment_id join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=p.supplier_id cross join loxada_merch.checkout_config cfg left join loxada_merch.supplier_invoice i on i.payable_id=p.id left join loxada_merch.supplier_settlement ss on ss.payable_id=p.id left join loxada_merch.supplier_balance bl on bl.payable_id=p.id where a.role='administrator' or p.supplier_id=a.id order by p.due_on,p.id limit 200) x;
 when 'orders' then
  if a.role not in ('administrator','buyer') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when a.role='administrator' then loxada_merch.preparation_complete(o.id) else false end preparation_complete,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'shipping_minor',o.shipping_minor,'shipping_review',(select jsonb_build_object('amount_minor',ss.amount_minor,'evidence',ss.evidence,'confirmed',ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor)) from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal pr on pr.id=ss.proposal_id where ss.order_id=o.id and (ss.proposal_id is null or pr.state<>'withdrawn') order by ss.recorded_at desc limit 1),'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'recovered_quantity',coalesce((select sum(received_quantity) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),0),'recovery_records',coalesce((select jsonb_agg(jsonb_build_object('received_quantity',rs.received_quantity,'sellable_quantity',rs.sellable_quantity,'quarantined_quantity',rs.quarantined_quantity,'disposed_quantity',rs.disposed_quantity,'recorded_at',rs.recorded_at) order by rs.recorded_at) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),'[]'),'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,case when a.role='administrator' then loxada_merch.routine_cancel_eligible(o.id) else false end routine_cancel_eligible,loxada_merch.customer_terms_view(o.customer_terms_id) customer_terms,case when a.role='administrator' then loxada_merch.contractual_cancel_due(o.id) else false end contractual_cancel_due,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'preparation',case when a.role='administrator' then (select jsonb_build_object('picked_at',f.picked_at,'packed_at',f.packed_at) from loxada_merch.fulfillment_preparation f where f.order_line_id=l.id) end,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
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
 if p_peer<>'hq-v3-classroom' or (select count(*) from jsonb_object_keys(p)) not in(12,13) or not(p ?& array['hold_id','intent_id','version','supplier_id','sku_id','quantity','unit_cost_minor','amount_minor','currency','evidence_hash','granted_at','expires_at']) then raise exception 'grant invalid';end if;
 select * into strict i from loxada_merch.procurement_intent where id=(p->>'intent_id')::uuid for update;
 if (i.fixed_fee_minor is not null) is distinct from (p ? 'fixed_fee_minor') or (i.fixed_fee_minor::text is distinct from p->>'fixed_fee_minor') or (select count(*) from jsonb_object_keys(p))<>(case when i.fixed_fee_minor is null then 12 else 13 end) or (i.fixed_fee_minor is not null and (jsonb_typeof(p->'fixed_fee_minor') is distinct from 'string' or p->'unit_cost_minor' is distinct from 'null'::jsonb)) then raise exception 'grant compensation mismatch';end if;
 if (i.version,i.supplier_id,i.sku_id,i.quantity::text,i.unit_cost_minor::text,i.amount_minor::text,i.currency,i.evidence_hash) is distinct from ((p->>'version')::integer,(p->>'supplier_id')::uuid,(p->>'sku_id')::uuid,p->>'quantity',p->>'unit_cost_minor',p->>'amount_minor',p->>'currency',p->>'evidence_hash') then raise exception 'grant terms mismatch';end if;
 hid:=(p->>'hold_id')::uuid;issued:=(p->>'granted_at')::timestamptz;expires:=(p->>'expires_at')::timestamptz;
 if issued is null or expires is null or expires<=issued or issued>clock_timestamp()+interval '15 seconds' then raise exception 'grant time invalid';end if;
 if i.hold_id is not null then
  select * into strict e from loxada_merch.authority_evidence where id=i.hold_id;
  if i.hold_id<>hid or i.granted_at is distinct from issued or e.expires_at is distinct from expires then raise exception 'grant conflict';end if;
  return jsonb_build_object('status','accepted','hold_id',hid);
 end if;
 if i.state<>'requested' then raise exception 'intent not requested';end if;
 insert into loxada_merch.authority_evidence(id,supplier_id,sku_id,quantity,unit_cost_minor,amount_minor,currency,evidence_hash,expires_at,fixed_fee_minor) values(hid,i.supplier_id,i.sku_id,i.quantity,i.unit_cost_minor,i.amount_minor,i.currency,i.evidence_hash,expires,i.fixed_fee_minor);
 update loxada_merch.procurement_intent set state='granted',hold_id=hid,granted_at=issued where id=i.id;
 return jsonb_build_object('status','accepted','hold_id',hid);
end $function$;
CREATE OR REPLACE FUNCTION loxada_merch.bind_commitment(p_actor uuid, p_authority uuid, p_sku uuid, p_quantity bigint, p_cost bigint)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare a loxada_merch.authority_evidence%rowtype; c loxada_merch.supplier_commitment%rowtype; result uuid;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict a from loxada_merch.authority_evidence where id=p_authority for update;
 select * into c from loxada_merch.supplier_commitment where authority_id=p_authority;
 if found then
  if (c.sku_id,c.quantity,c.unit_cost_minor,c.fixed_fee_minor) is distinct from (p_sku,p_quantity,p_cost,a.fixed_fee_minor) then raise exception 'authority reused with different terms'; end if;
  return c.id;
 end if;
 perform loxada_merch.require_distribution(p_sku);
 if exists(select 1 from loxada_merch.account where id=a.supplier_id and role='commission_supplier') and not loxada_merch.has_right(p_sku,'manufacture') then raise exception 'current manufacture rights required';end if;
 if a.expires_at<=clock_timestamp() or p_quantity<=0 or coalesce(a.fixed_fee_minor,p_quantity*p_cost) is distinct from a.amount_minor or (p_sku,p_quantity,p_cost) is distinct from (a.sku_id,a.quantity,a.unit_cost_minor) then raise exception 'authority scope invalid'; end if;
 perform 1 from loxada_merch.account where id=a.supplier_id and active and role in ('wholesale_supplier','commission_supplier') for update;
 if not found then raise exception 'supplier not eligible'; end if;
 insert into loxada_merch.supplier_commitment(supplier_id,sku_id,authority_id,quantity,unit_cost_minor,fixed_fee_minor) values(a.supplier_id,p_sku,p_authority,p_quantity,p_cost,a.fixed_fee_minor) returning id into result;
 return result;
end $function$;
CREATE OR REPLACE FUNCTION loxada_link.guard_commitment_grant()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare i loxada_merch.procurement_intent%rowtype;
begin
 select * into i from loxada_merch.procurement_intent where hold_id=new.authority_id for update;
 if found and (i.state<>'granted' or (i.supplier_id,i.sku_id,i.quantity,i.unit_cost_minor,i.fixed_fee_minor) is distinct from (new.supplier_id,new.sku_id,new.quantity,new.unit_cost_minor,new.fixed_fee_minor)) then raise exception 'grant not bindable';end if;
 return new;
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
 return encode(sha256(convert_to((jsonb_build_object('scope_version',1,'supplier',q.supplier_id,'role',supplier_role,'sku',q.sku_id,'quantity',q.quantity,'cost_minor',q.unit_cost_minor,'currency','PHP','terms',q.terms,'rights_terms',q.rights_terms,'lead_days',q.lead_days,'pack_size',q.pack_size,'payment_due_days',q.payment_due_days,'advance_minor',q.advance_minor,'specifications',r.specifications,'required_by',r.required_by,'rights',right_ids)||case when q.fixed_fee_minor is not null then jsonb_build_object('fixed_fee_minor',q.fixed_fee_minor,'trigger','allocated_on_acceptance') else '{}'::jsonb end)::text,'UTF8')),'hex');
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.record_inventory_cost()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare pool loxada_merch.inventory_cost_pool; current_qty bigint;delta_value bigint;line_id uuid;original_qty bigint;original_cost bigint;previous_qty bigint;fulfillment_id uuid;
begin
 select on_hand into strict current_qty from loxada_merch.stock where sku_id=new.sku_id for update;
 insert into loxada_merch.inventory_cost_pool(sku_id,quantity,value_minor) values(new.sku_id,0,0) on conflict do nothing;
 select * into strict pool from loxada_merch.inventory_cost_pool where sku_id=new.sku_id for update;
 if pool.quantity<>current_qty-new.delta then raise exception 'inventory cost quantity mismatch; reconcile opening balance';end if;
 if new.receipt_id is not null then
 select r.acquisition_minor into strict delta_value from loxada_merch.receipt r join loxada_merch.supplier_commitment c on c.id=r.commitment_id where r.id=new.receipt_id and c.sku_id=new.sku_id and r.quantity=new.delta;
 elsif new.shipment_id is not null or new.count_id is not null or new.replacement_id is not null then
 if pool.quantity< -new.delta then raise exception 'insufficient costed stock';end if;
 delta_value:=-floor(pool.value_minor::numeric*(-new.delta)/pool.quantity)::bigint;
 elsif new.recovery_id is not null then
 select dl.shipment_line_id,dl.missing_quantity,dl.missing_cost_minor into strict fulfillment_id,original_qty,original_cost from loxada_merch.recovered_stock rs join loxada_merch.delivery_shortfall_line dl on dl.shipment_line_id=rs.shipment_line_id where rs.id=new.recovery_id and rs.sellable_quantity=new.delta;
 select coalesce(sum(sm.delta),0) into previous_qty from loxada_merch.stock_movement sm join loxada_merch.recovered_stock rs on rs.id=sm.recovery_id where rs.shipment_line_id=fulfillment_id and sm.id<>new.id;
 if previous_qty+new.delta>original_qty then raise exception 'recovery exceeds missing cost scope';end if;
 delta_value:=floor(original_cost::numeric*(previous_qty+new.delta)/original_qty)::bigint-floor(original_cost::numeric*previous_qty/original_qty)::bigint;
 elsif new.return_id is not null then
 select rt.order_line_id,loxada_merch.recognized_quantity(l.id),coalesce(dl.received_cost_minor,-ce.value_delta_minor),sl.id into strict line_id,original_qty,original_cost,fulfillment_id from loxada_merch.customer_return rt join loxada_merch.order_line l on l.id=rt.order_line_id join loxada_merch.shipment_line sl on sl.order_line_id=l.id join loxada_merch.stock_movement sm on sm.shipment_id=sl.shipment_id and sm.sku_id=l.sku_id join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id left join loxada_merch.delivery_shortfall_line dl on dl.shipment_line_id=sl.id where rt.id=new.return_id and l.sku_id=new.sku_id;
 select coalesce(sum(sm.delta),0) into previous_qty from loxada_merch.stock_movement sm join loxada_merch.customer_return rt on rt.id=sm.return_id where rt.order_line_id=line_id and sm.id<>new.id;
 if previous_qty+new.delta>original_qty then raise exception 'return cost exceeds original dispatch';end if;
 delta_value:=floor(original_cost::numeric*(previous_qty+new.delta)/original_qty)::bigint-floor(original_cost::numeric*previous_qty/original_qty)::bigint;
 else raise exception 'unrecognized stock movement';end if;
 update loxada_merch.inventory_cost_pool set quantity=current_qty,value_minor=pool.value_minor+delta_value where sku_id=new.sku_id;
 insert into loxada_merch.inventory_cost_entry(movement_id,sku_id,quantity_delta,value_delta_minor) values(new.id,new.sku_id,new.delta,delta_value);
 if new.return_id is not null then
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('sale.cost.recorded','sale_cost',new.id,'sale-cost:'||new.id,jsonb_build_object('currency','PHP','cost_kind','return','cost_minor',delta_value::text,'fulfillment_line_id',fulfillment_id::text,'stock_movement_id',new.id::text,'quantity',new.delta::text,'unit','each'));
 end if;
 return new;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.supplier_completion(p_commitment uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
with contract as (
 select c.*,i.id intent_id,i.advance_minor agreed_advance,
  (i.id is not null and q.id is not null and q.supplier_decision is not distinct from 'accepted'
   and (i.supplier_id,i.sku_id,i.quantity,i.unit_cost_minor,i.fixed_fee_minor,i.hold_id) is not distinct from
       (c.supplier_id,c.sku_id,c.quantity,c.unit_cost_minor,c.fixed_fee_minor,c.authority_id)
   and (q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,q.fixed_fee_minor,q.advance_minor) is not distinct from
       (i.supplier_id,i.sku_id,i.quantity,i.unit_cost_minor,i.fixed_fee_minor,i.advance_minor)) binding_evidence
 from loxada_merch.supplier_commitment c
 left join loxada_merch.procurement_intent i on i.commitment_id=c.id and i.state='bound'
 left join loxada_merch.supplier_quote q on q.intent_id=i.id
 where c.id=p_commitment
), receipt_totals as (
 select coalesce(sum(r.quantity),0)::bigint accepted,
 count(*) filter(where d.id is null or d.inspected_at is null or d.accepted_quantity is distinct from r.quantity or d.commitment_id is distinct from c.id) receipt_evidence_errors,
 count(*) filter(where (r.acquisition_minor=0 and p.id is not null) or (r.acquisition_minor>0 and (p.id is null or p.commitment_id is distinct from c.id or p.supplier_id is distinct from c.supplier_id or p.amount_minor is distinct from r.acquisition_minor)) or r.acquisition_minor is distinct from loxada_merch.allocated_receipt_cost(c.quantity,c.unit_cost_minor,c.fixed_fee_minor,r.accepted_before,r.quantity)) payable_evidence_errors
 from contract c join loxada_merch.receipt r on r.commitment_id=c.id
 left join loxada_merch.supply_delivery d on d.receipt_id=r.id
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
       when b.id is not null and s.id is null and i.id=b.invoice_id and i.amount_minor=p.amount_minor and i.supplier_id=c.supplier_id and b.gross_minor=p.amount_minor and b.advance_minor+b.cash_minor=p.amount_minor and a.commitment_id=c.id and a.supplier_id=c.supplier_id and a.confirmed_at is not null then true
       else false end valid_closure,
  (s.id is not null or b.id is not null) closure_recorded,
  i.id is null awaiting_invoice,
  case when s.id is not null then s.amount_minor when b.id is not null then b.cash_minor else 0 end cash_minor,
  coalesce(b.advance_minor,0) applied_minor,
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
 count(*) filter(where awaiting_invoice) awaiting_invoice,
 count(*) filter(where closure_recorded and not valid_closure) closure_errors,
 count(*) filter(where dispute_action in('raise','respond')) unresolved_concerns
 from payables
), evidence as (
 select c.*,r.*,d.*,f.*,coalesce(a.amount_minor,0) requested_advance,
 case when a.confirmed_at is not null then a.amount_minor else 0 end confirmed_advance,
 (a.id is not null and (a.amount_minor is distinct from c.agreed_advance or a.supplier_id is distinct from c.supplier_id)) advance_error
 from contract c cross join receipt_totals r cross join delivery_totals d cross join finance f
 left join loxada_merch.supplier_advance a on a.commitment_id=c.id
), checks as (
 select *,
  (not binding_evidence or accepted>quantity or receipt_evidence_errors>0 or delivery_evidence_errors>0 or payable_evidence_errors>0
   or gross_minor is distinct from (case when fixed_fee_minor is null then accepted::numeric*unit_cost_minor else floor(fixed_fee_minor::numeric*accepted/quantity) end) or closure_errors>0
   or advance_error or applied_minor>confirmed_advance or quarantined<0
   or confirmed_advance>coalesce(agreed_advance,0) or (accepted>0 and confirmed_advance<coalesce(agreed_advance,0))) evidence_issue,
  (accepted=quantity and pending_inspections=0 and quarantined=0) supply_complete,
  (outstanding_minor=0 and awaiting_invoice=0 and confirmed_advance=coalesce(agreed_advance,0) and applied_minor=confirmed_advance) recognized_finance_complete
 from evidence
)
select jsonb_build_object(
 'accepted_quantity',accepted,'outstanding_quantity',greatest(quantity-accepted,0),'pending_inspections',pending_inspections,'quarantined_quantity',quarantined,
 'gross_payable_minor',gross_minor,'outstanding_payable_minor',outstanding_minor,'due_payable_minor',due_minor,
 'agreed_advance_minor',agreed_advance,'confirmed_advance_minor',confirmed_advance,'applied_advance_minor',applied_minor,'unapplied_advance_minor',confirmed_advance-applied_minor,
 'residual_cash_minor',cash_minor,'awaiting_invoice',awaiting_invoice,'unresolved_concerns',unresolved_concerns,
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
CREATE OR REPLACE FUNCTION loxada_merch.source_evidence_audit()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
 with expected(event_type,entity_type,entity_id,effect_key,payload) as (
 select 'order.line.accepted','order_line',l.id,'accept:'||l.id,jsonb_build_object('order_id',o.id::text,'customer_key',o.buyer_id::text,'sku_id',l.sku_id::text,'offer_version_id',l.offer_id::text,'quantity',l.quantity::text,'unit','each','net_minor',l.net_minor::text,'currency',o.currency) from loxada_merch.order_line l join loxada_merch.customer_order o on o.id=l.order_id
 union all select 'sale.line.fulfilled','fulfillment_line',sl.id,'fulfill:'||sl.id,jsonb_build_object('order_line_id',l.id::text,'shipment_line_id',sl.id::text,'quantity',sl.quantity::text,'unit','each','net_minor',l.net_minor::text,'currency','PHP') from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id and sh.delivered_at is not null join loxada_merch.order_line l on l.id=sl.order_line_id
 union all select 'money.verified','money_event',m.id,'money:'||m.id,jsonb_build_object('provider_account_key',m.provider_account_key,'provider_effect_id',m.provider_effect_id,'kind','charge','signed_minor',m.signed_minor::text,'currency',m.currency) from loxada_merch.money_event m
 union all select 'stock.movement.recorded','stock_movement',m.id,'stock:'||m.id,jsonb_build_object('currency','PHP','movement_kind',case when m.receipt_id is not null then 'receipt' when m.return_id is not null then 'return' when m.count_id is not null then 'count_loss' when m.replacement_id is not null then 'replacement_dispatch' when m.recovery_id is not null then 'recovery' else 'dispatch' end,'quantity',m.delta::text,'sku_id',m.sku_id::text,'source_record_key',coalesce(m.receipt_id,m.shipment_id,m.return_id,m.count_id,m.replacement_id,m.recovery_id)::text,'unit','each') from loxada_merch.stock_movement m
 union all select 'supplier.payable.recognized','supplier_payable',p.id,'payable:'||p.id,jsonb_build_object('amount_minor',p.amount_minor::text,'commitment_key',p.commitment_id::text,'currency',p.currency,'due_on',p.due_on::text,'receipt_key',p.receipt_id::text,'supplier_key',p.supplier_id::text) from loxada_merch.supplier_payable p
 union all select 'supplier.settlement.confirmed','supplier_settlement',s.id,'settlement:'||s.id,jsonb_build_object('amount_minor',s.amount_minor::text,'currency',s.currency,'payable_key',p.id::text,'provider_effect_key',s.provider_effect_key,'supplier_key',p.supplier_id::text) from loxada_merch.supplier_settlement s join loxada_merch.supplier_payable p on p.id=s.payable_id
 union all select case when pr.order_line_id is null then 'shipping.refund.confirmed' else 'customer.refund.confirmed' end,'refund_operation',op.id,'refund:'||op.id,(jsonb_build_object('currency','PHP','amount_minor',op.amount_minor::text,'charge_key',op.original_charge_id::text,'provider_effect_key',op.provider_effect_key)||case when pr.order_line_id is null then jsonb_build_object('order_id',b.order_id::text,'obligation_id',b.id::text) else jsonb_build_object('order_line_key',pr.order_line_id::text) end) from loxada_merch.refund_confirmation c join loxada_merch.refund_operation op on op.id=c.operation_id join loxada_merch.refund_proposal pr on pr.id=op.proposal_id join loxada_merch.obligation b on b.id=op.obligation_id
 union all select 'supplier.advance.confirmed','supplier_advance',a.id,'supplier-advance:'||a.id,jsonb_build_object('amount_minor',a.amount_minor::text,'commitment_key',a.commitment_id::text,'currency','PHP','provider_effect_key',a.provider_effect_key,'supplier_key',a.supplier_id::text) from loxada_merch.supplier_advance a where a.confirmed_at is not null
 union all select 'supplier.balance.closed','supplier_balance',b.id,'supplier-balance:'||b.id,jsonb_build_object('advance_key',b.advance_id::text,'advance_minor',b.advance_minor::text,'cash_minor',b.cash_minor::text,'currency','PHP','gross_minor',b.gross_minor::text,'payable_key',b.payable_id::text,'provider_effect_key',coalesce(b.provider_effect_key,'none'),'supplier_key',p.supplier_id::text) from loxada_merch.supplier_balance b join loxada_merch.supplier_payable p on p.id=b.payable_id
 union all select 'sale.cost.recorded','sale_cost',sm.id,'sale-cost:'||sm.id,jsonb_build_object('currency','PHP','cost_kind','delivery','cost_minor',(-ce.value_delta_minor)::text,'fulfillment_line_id',sl.id::text,'stock_movement_id',sm.id::text,'quantity',sl.quantity::text,'unit','each') from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id and sh.delivered_at is not null join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.stock_movement sm on sm.shipment_id=sh.id and sm.sku_id=l.sku_id join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id
 union all select 'sale.cost.recorded','sale_cost',sm.id,'sale-cost:'||sm.id,jsonb_build_object('currency','PHP','cost_kind','return','cost_minor',ce.value_delta_minor::text,'fulfillment_line_id',sl.id::text,'stock_movement_id',sm.id::text,'quantity',sm.delta::text,'unit','each') from loxada_merch.stock_movement sm join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id join loxada_merch.customer_return rt on rt.id=sm.return_id join loxada_merch.shipment_line sl on sl.order_line_id=rt.order_line_id
 union all select 'sale.adjustment.recorded','sale_adjustment',sa.refund_operation_id,'sale-adjustment:'||sa.refund_operation_id,jsonb_build_object('currency','PHP','refund_key',sa.refund_operation_id::text,'fulfillment_line_id',sa.shipment_line_id::text,'reduction_minor',sa.reduction_minor::text) from loxada_merch.sale_adjustment sa
 union all select 'shipment.line.shortfall_resolved','shipment_line',dl.shipment_line_id,'shortfall:'||dl.shipment_line_id,jsonb_build_object('currency','PHP','order_line_id',sl.order_line_id::text,'shipment_line_id',dl.shipment_line_id::text,'stock_movement_id',sm.id::text,'received_quantity',dl.received_quantity::text,'missing_quantity',dl.missing_quantity::text,'received_minor',dl.received_minor::text,'missing_minor',dl.missing_minor::text,'received_cost_minor',dl.received_cost_minor::text,'missing_cost_minor',dl.missing_cost_minor::text,'refund_key',coalesce((select op.id::text from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_operation op on op.proposal_id=sr.proposal_id and op.state='confirmed' where sr.shipment_line_id=dl.shipment_line_id),'none'),'unit','each') from loxada_merch.delivery_shortfall_line dl join loxada_merch.delivery_shortfall ds on ds.order_id=dl.order_id and ds.completed_at is not null join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.stock_movement sm on sm.shipment_id=sl.shipment_id and sm.sku_id=l.sku_id
 ), matched as (
 select coalesce(x.event_type,o.event_type) family,x.effect_key expected_key,o.effect_key actual_key,
 (x.event_type,x.entity_type,x.entity_id,x.payload) is not distinct from (o.event_type,o.entity_type,o.entity_id,o.payload) exact
 from expected x full join loxada_merch.outbox o on o.effect_key=x.effect_key
 ), stats as (
 select family,count(*) filter(where expected_key is not null) expected_count,count(*) filter(where actual_key is not null) actual_count,count(*) filter(where actual_key is null) missing_count,count(*) filter(where expected_key is null) orphan_count,count(*) filter(where expected_key is not null and actual_key is not null and not exact) mismatch_count from matched group by family
 ), structural as (
 select
 (select count(*) from loxada_merch.stock_movement sm where not exists(select 1 from loxada_merch.inventory_cost_entry ce where ce.movement_id=sm.id and ce.sku_id=sm.sku_id and ce.quantity_delta=sm.delta)) missing_cost,
 (select count(*) from loxada_merch.receipt r where (r.acquisition_minor>0 and not exists(select 1 from loxada_merch.supplier_payable p where p.receipt_id=r.id and p.amount_minor=r.acquisition_minor)) or (r.acquisition_minor=0 and exists(select 1 from loxada_merch.supplier_payable p where p.receipt_id=r.id))) missing_payable,
 (select count(*) from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id join loxada_merch.order_line l on l.id=sl.order_line_id where not exists(select 1 from loxada_merch.stock_movement sm where sm.shipment_id=sh.id and sm.sku_id=l.sku_id and sm.delta=-sl.quantity)) missing_dispatch_movement,
 (select count(*) from loxada_merch.refund_operation op join loxada_merch.refund_proposal p on p.id=op.proposal_id join loxada_merch.refund_confirmation cf on cf.operation_id=op.id join loxada_merch.shipment_line sl on sl.order_line_id=p.order_line_id where op.state='confirmed' and coalesce(loxada_merch.recognized_quantity(p.order_line_id),0)>0 and not exists(select 1 from loxada_merch.shortfall_refund_proposal sr where sr.proposal_id=p.id) and not exists(select 1 from loxada_merch.sale_adjustment sa where sa.refund_operation_id=op.id)) missing_sale_classification
 )
 select jsonb_build_object('complete',not exists(select 1 from stats where missing_count+orphan_count+mismatch_count>0) and missing_cost+missing_payable+missing_dispatch_movement+missing_sale_classification=0,'families',coalesce((select jsonb_agg(to_jsonb(s) order by family) from stats s),'[]'),'missing_cost',missing_cost,'missing_payable',missing_payable,'missing_dispatch_movement',missing_dispatch_movement,'missing_sale_classification',missing_sale_classification) from structural
$function$;
CREATE OR REPLACE FUNCTION loxada_merch.replenishment_from_verified_report(p_query jsonb, p_report jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare q loxada_merch.supplier_quote;policy loxada_merch.replenishment_policy;available bigint;incoming bigint;now_stamp timestamptz:=clock_timestamp();sku uuid;result jsonb;
begin
 if p_report->>'coverage' is distinct from 'reconciled_snapshot' or p_report->'details'->>'forecast_units' is null then return p_report;end if;
 if (now_stamp at time zone 'Asia/Manila')::date not between (p_report->'details'->>'forecast_start')::date and (p_report->'details'->>'forecast_end')::date then return p_report||jsonb_build_object('limitation','Use a sixteen-week revision ending before the current Monday–Sunday week to produce a current replenishment recommendation.');end if;
 sku:=(p_query->>'sku')::uuid;
 select * into q from loxada_merch.supplier_quote where id=(p_query->>'quote_id')::uuid and sku_id=sku and exists(select 1 from loxada_merch.quote_version_status v where v.quote_id=supplier_quote.id and v.reviewable);
 if q.fixed_fee_minor is not null then return p_report||jsonb_build_object('limitation','This quotation fixes the total for its exact quantity. A different quantity requires a revised quotation; no per-unit recommendation is calculated.');end if;
 select * into policy from loxada_merch.replenishment_policy where sku_id=sku;
 if q.id is null or policy.sku_id is null or not exists(select 1 from loxada_merch.supplier_relationship where supplier_id=q.supplier_id and active) or not loxada_merch.has_right(sku,'distribution') or (exists(select 1 from loxada_merch.account where id=q.supplier_id and role='commission_supplier') and not loxada_merch.has_right(sku,'manufacture')) then return p_report||jsonb_build_object('limitation','A current eligible supplier quotation, rights and recorded safety-stock policy are required.');end if;
 select coalesce((select on_hand-reserved-allocated from loxada_merch.stock where sku_id=sku),0) into available;
 select coalesce(sum(greatest(0,c.quantity-coalesce((select sum(r.quantity) from loxada_merch.receipt r where r.commitment_id=c.id),0))),0) into incoming
 from loxada_merch.supplier_commitment c join loxada_merch.procurement_intent i on i.commitment_id=c.id join loxada_merch.supplier_quote sq on sq.intent_id=i.id
 where c.sku_id=sku and c.bound_at+make_interval(days=>sq.lead_days)>=now_stamp and c.bound_at+make_interval(days=>sq.lead_days)<=now_stamp+make_interval(days=>q.lead_days);
 result:=loxada_merch.replenishment_options((p_report->'details'->>'forecast_units')::numeric,q.lead_days,policy.safety_units,available,incoming,q.pack_size,q.quantity,q.unit_cost_minor,p_report->'budgets');
 return p_report||jsonb_build_object('recommendation',result,'inventory_observed_at',now_stamp,'quote_id',q.id,'policy_evidence',policy.evidence,'recommendation_notice','Nonbinding alternatives; incoming is outstanding binding supply within expected lead time, not verified arrival. Demand rate is held constant across lead days; a different suggested quantity requires new supplier terms. HQ must authorize the exact new commitment.');
end$function$;