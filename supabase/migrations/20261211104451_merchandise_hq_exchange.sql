-- Source-owned procurement intent, exact grant and durable terminal outcomes.
create table loxada_merch.procurement_intent (
 id uuid primary key default gen_random_uuid(),version integer not null default 1 check(version>0),
 supplier_id uuid not null references loxada_merch.account(id),sku_id uuid not null references loxada_merch.sku(id),
 quantity bigint not null check(quantity>0),unit_cost_minor bigint not null check(unit_cost_minor>0),
 amount_minor bigint generated always as(quantity*unit_cost_minor) stored,currency text not null default 'PHP' check(currency='PHP'),
 evidence_hash text not null check(evidence_hash~'^[0-9a-f]{64}$'),created_by uuid not null references loxada_merch.account(id),
 state text not null default 'draft' check(state in ('draft','requested','granted','bound','never_bound')),
 created_at timestamptz not null default clock_timestamp(),hq_intent_id uuid,
 hold_id uuid unique references loxada_merch.authority_evidence(id),granted_at timestamptz,
 terminal_key uuid unique,terminal_at timestamptz,commitment_id uuid unique references loxada_merch.supplier_commitment(id),
 check((state in ('draft','requested') and hold_id is null and terminal_key is null and terminal_at is null and commitment_id is null) or
 (state='granted' and hold_id is not null and granted_at is not null and terminal_key is null and terminal_at is null and commitment_id is null) or
 (state in ('bound','never_bound') and hold_id is not null and granted_at is not null and terminal_key is not null and terminal_at is not null and ((state='bound' and commitment_id is not null) or (state='never_bound' and commitment_id is null))))
);
alter table loxada_merch.procurement_intent enable row level security;
revoke all on loxada_merch.procurement_intent from public,anon,authenticated,service_role;
-- Owner-only, future validated business command must establish actual supplier agreement/eligibility.
create function loxada_link.request_intent(p_id uuid,p_actor uuid) returns uuid language plpgsql security invoker set search_path=pg_catalog as $$
declare i loxada_merch.procurement_intent%rowtype; j uuid;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict i from loxada_merch.procurement_intent where id=p_id for update;
 if i.state not in ('draft','requested') then raise exception 'intent not requestable';end if;
 perform 1 from loxada_merch.account where id=i.supplier_id and active and role in ('wholesale_supplier','commission_supplier');
 if not found then raise exception 'supplier not active';end if;
 j:=loxada_link.enqueue('hq-v3-classroom','authority.intent',i.id::text||':'||i.version,jsonb_build_object('intent_id',i.id,'version',i.version,'supplier_id',i.supplier_id,'sku_id',i.sku_id,'quantity',i.quantity::text,'unit_cost_minor',i.unit_cost_minor::text,'currency',i.currency,'evidence_hash',i.evidence_hash));
 update loxada_merch.procurement_intent set state='requested' where id=i.id;
 return j;
end $$;
create function loxada_link.receive_grant(p_peer text,p jsonb) returns jsonb language plpgsql security invoker set search_path=pg_catalog as $$
declare i loxada_merch.procurement_intent%rowtype;e loxada_merch.authority_evidence%rowtype;hid uuid;issued timestamptz;expires timestamptz;
begin
 if p_peer<>'hq-v3-classroom' or (select count(*) from jsonb_object_keys(p))<>12 or not(p ?& array['hold_id','intent_id','version','supplier_id','sku_id','quantity','unit_cost_minor','amount_minor','currency','evidence_hash','granted_at','expires_at']) then raise exception 'grant invalid';end if;
 select * into strict i from loxada_merch.procurement_intent where id=(p->>'intent_id')::uuid for update;
 if (i.version,i.supplier_id,i.sku_id,i.quantity::text,i.unit_cost_minor::text,i.amount_minor::text,i.currency,i.evidence_hash) is distinct from ((p->>'version')::integer,(p->>'supplier_id')::uuid,(p->>'sku_id')::uuid,p->>'quantity',p->>'unit_cost_minor',p->>'amount_minor',p->>'currency',p->>'evidence_hash') then raise exception 'grant terms mismatch';end if;
 hid:=(p->>'hold_id')::uuid;issued:=(p->>'granted_at')::timestamptz;expires:=(p->>'expires_at')::timestamptz;
 if issued is null or expires is null or expires<=issued or issued>clock_timestamp()+interval '15 seconds' then raise exception 'grant time invalid';end if;
 if i.hold_id is not null then
  select * into strict e from loxada_merch.authority_evidence where id=i.hold_id;
  if i.hold_id<>hid or i.granted_at is distinct from issued or e.expires_at is distinct from expires then raise exception 'grant conflict';end if;
  return jsonb_build_object('status','accepted','hold_id',hid);
 end if;
 if i.state<>'requested' then raise exception 'intent not requested';end if;
 insert into loxada_merch.authority_evidence(id,supplier_id,sku_id,quantity,unit_cost_minor,amount_minor,currency,evidence_hash,expires_at) values(hid,i.supplier_id,i.sku_id,i.quantity,i.unit_cost_minor,i.amount_minor,i.currency,i.evidence_hash,expires);
 update loxada_merch.procurement_intent set state='granted',hold_id=hid,granted_at=issued where id=i.id;
 return jsonb_build_object('status','accepted','hold_id',hid);
end $$;
create function loxada_link.resolve_intent(p_id uuid,p_actor uuid,p_bind boolean) returns uuid language plpgsql security invoker set search_path=pg_catalog as $$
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
end $$;
create function loxada_link.guard_commitment_grant() returns trigger language plpgsql security invoker set search_path=pg_catalog as $$
declare i loxada_merch.procurement_intent%rowtype;
begin
 select * into i from loxada_merch.procurement_intent where hold_id=new.authority_id for update;
 if found and (i.state<>'granted' or (i.supplier_id,i.sku_id,i.quantity,i.unit_cost_minor) is distinct from (new.supplier_id,new.sku_id,new.quantity,new.unit_cost_minor)) then raise exception 'grant not bindable';end if;
 return new;
end $$;
create trigger guard_integrated_commitment before insert on loxada_merch.supplier_commitment for each row execute function loxada_link.guard_commitment_grant();
create function loxada_link.queue_outbox(p_limit integer default 12) returns integer language plpgsql security invoker set search_path=pg_catalog as $$
declare e loxada_merch.outbox%rowtype; n integer:=0;
begin
 if p_limit not between 1 and 25 then raise exception 'invalid limit';end if;
 for e in select o.* from loxada_merch.outbox o where not exists(select 1 from loxada_link.job j where j.peer='hq-v3-classroom' and j.operation='warehouse.event' and j.effect_key=o.event_id::text) order by o.recorded_at,o.event_id limit p_limit loop
 perform loxada_link.enqueue('hq-v3-classroom','warehouse.event',e.event_id::text,jsonb_build_object('contract_version',1,'schema_version',1,'source_namespace',loxada_link.identity(),'environment','classroom','department','merchandise','event_id',e.event_id,'event_type',e.event_type,'entity_type',e.entity_type,'entity_id',e.entity_id,'entity_version',1,'effect_key',e.effect_key,'occurred_at',to_char(e.occurred_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),'recorded_at',to_char(e.recorded_at at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),'payload',e.payload));
 n:=n+1;
 end loop;
 return n;
end $$;
create or replace function loxada_link.operator_prepare() returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
begin perform loxada_link.require_operator();perform loxada_link.queue_outbox(12);return loxada_link.prepare_one();end $$;
create or replace function loxada_link.dispatch(p_peer text,p_operation text,p_payload jsonb) returns jsonb language plpgsql security invoker set search_path=pg_catalog as $$
begin
 if p_operation='ping' and p_payload='{}'::jsonb then return jsonb_build_object('status','accepted','peer',loxada_link.identity());end if;
 if p_peer='hq-v3-classroom' and p_operation='authority.grant' then return loxada_link.receive_grant(p_peer,p_payload);end if;
 raise exception 'operation unavailable' using errcode='22023';
end $$;
create or replace function loxada_link.on_result(p_job loxada_link.job,p_result jsonb) returns void language plpgsql security invoker set search_path=pg_catalog as $$
declare v_status text:=p_result->>'status'; v_disposition text; expected_disposition text;
begin
 if p_job.operation='ping' and v_status='accepted' and p_result->>'peer' is distinct from p_job.peer then raise exception 'peer response mismatch';end if;
 if p_job.operation='authority.intent' and v_status='accepted' then
  if p_result->>'intent_id' is distinct from p_job.payload->>'intent_id' then raise exception 'intent response mismatch';end if;
  update loxada_merch.procurement_intent set hq_intent_id=(p_result->>'hq_intent_id')::uuid where id=(p_job.payload->>'intent_id')::uuid and (hq_intent_id is null or hq_intent_id=(p_result->>'hq_intent_id')::uuid);
  if not found then raise exception 'intent receipt conflict';end if;
 end if;
 if p_job.operation='authority.terminal' and v_status='accepted' then
  expected_disposition:=case when p_job.payload->>'disposition'='bound' then 'bound' else 'released' end;
  if p_result->>'hold_id' is distinct from p_job.payload->>'hold_id' or p_result->>'disposition' is distinct from expected_disposition then raise exception 'terminal response mismatch';end if;
 end if;
 if p_job.operation='warehouse.event' then
  if p_result->>'event_id' is distinct from p_job.payload->>'event_id' or coalesce(p_result->>'receipt_key','')='' then raise exception 'event response mismatch';end if;
  v_disposition:=case when v_status='accepted' then 'applied' when v_status='staged' then 'staged' else 'quarantined' end;
  insert into loxada_merch.outbox_disposition(event_id,consumer,state,receipt_key) values((p_job.payload->>'event_id')::uuid,'hq_dw',v_disposition,p_result->>'receipt_key') on conflict(event_id,consumer) do update set state=excluded.state,receipt_key=excluded.receipt_key,updated_at=clock_timestamp() where loxada_merch.outbox_disposition.state<>'applied';
 end if;
end $$;
revoke all on all functions in schema loxada_link from public,anon,authenticated,service_role;
grant execute on function loxada_link.receive(text,text) to anon;
grant execute on function loxada_link.operator_ping(text),loxada_link.operator_prepare(),loxada_link.operator_finish(uuid,text,text),loxada_link.operator_status() to authenticated;
update loxada_link.peer_key set capabilities=case when direction='receive' then array['ping','authority.grant'] else array['ping','authority.intent','authority.terminal','warehouse.event'] end where peer='hq-v3-classroom';
