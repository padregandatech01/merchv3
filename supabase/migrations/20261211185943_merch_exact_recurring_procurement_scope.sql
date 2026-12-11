alter table loxada_merch.procurement_intent add column routine_scope_hash text check(routine_scope_hash ~ '^[0-9a-f]{64}$');
create function loxada_merch.procurement_scope_hash(p_intent uuid) returns text language plpgsql set search_path=pg_catalog as $$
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
 return encode(sha256(convert_to(jsonb_build_object('scope_version',1,'supplier',q.supplier_id,'role',supplier_role,'sku',q.sku_id,'quantity',q.quantity,'cost_minor',q.unit_cost_minor,'currency','PHP','terms',q.terms,'rights_terms',q.rights_terms,'lead_days',q.lead_days,'pack_size',q.pack_size,'payment_due_days',q.payment_due_days,'specifications',r.specifications,'required_by',r.required_by,'rights',right_ids)::text,'UTF8')),'hex');
end$$;
revoke all on function loxada_merch.procurement_scope_hash(uuid) from public,anon,authenticated,service_role;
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
 if h is not null then payload:=payload||jsonb_build_object('routine_scope_hash',h,'quote_valid_until',valid_until);end if;
 j:=loxada_link.enqueue('hq-v3-classroom','authority.intent',i.id::text||':'||i.version,payload);
 update loxada_merch.procurement_intent set state='requested',routine_scope_hash=h where id=i.id;
 return j;
end $function$;
CREATE OR REPLACE FUNCTION loxada_link.resolve_intent(p_id uuid, p_actor uuid, p_bind boolean)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare i loxada_merch.procurement_intent%rowtype;e loxada_merch.authority_evidence%rowtype;c uuid;tk uuid;at_time timestamptz;disposition text;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 if p_bind is null then raise exception 'decision required';end if;
 select * into strict i from loxada_merch.procurement_intent where id=p_id for update;
 if i.state in ('bound','never_bound') then
  if (i.state='bound') is distinct from p_bind then raise exception 'terminal conflict';end if;
  return i.terminal_key;
 end if;
 if i.state<>'granted' then raise exception 'grant not received';end if;
 select * into strict e from loxada_merch.authority_evidence where id=i.hold_id for update;
 if p_bind then
  if e.expires_at<=clock_timestamp() then raise exception 'grant expired';end if;
  perform 1 from loxada_merch.sku where id=i.sku_id for update;
  if i.routine_scope_hash is not null and loxada_merch.procurement_scope_hash(i.id) is distinct from i.routine_scope_hash then raise exception 'commercial scope changed; release unused authorization and revalidate';end if;
  c:=loxada_merch.bind_commitment(p_actor,e.id,i.sku_id,i.quantity,i.unit_cost_minor);
  at_time:=clock_timestamp();if at_time>e.expires_at then raise exception 'grant expired during bind';end if;
  disposition:='bound';
 else
  if exists(select 1 from loxada_merch.supplier_commitment where authority_id=e.id) then raise exception 'commitment already bound';end if;
  at_time:=clock_timestamp();disposition:='never_bound';
 end if;
 tk:=gen_random_uuid();
 update loxada_merch.procurement_intent set state=disposition,terminal_key=tk,terminal_at=at_time,commitment_id=c where id=i.id;
 perform loxada_link.enqueue('hq-v3-classroom','authority.terminal',tk::text,jsonb_build_object('hold_id',i.hold_id,'intent_id',i.id,'version',i.version,'evidence_hash',i.evidence_hash,'terminal_key',tk,'disposition',disposition,'commitment_id',c,'terminal_at',at_time));
 return tk;
end $function$;;
