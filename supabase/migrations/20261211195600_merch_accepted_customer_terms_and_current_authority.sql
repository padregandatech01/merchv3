create table loxada_merch.customer_terms(
 id uuid primary key,revision integer not null unique check(revision>0),sections jsonb not null,routine_cancel_window integer check(routine_cancel_window>0),sales_allowed boolean not null,terms_hash text not null check(terms_hash ~ '^[0-9a-f]{64}$'),received_at timestamptz not null default clock_timestamp());
alter table loxada_merch.customer_terms enable row level security;
revoke all on loxada_merch.customer_terms from public,anon,authenticated,service_role;
alter table loxada_merch.quote add column customer_terms_id uuid references loxada_merch.customer_terms(id);
alter table loxada_merch.customer_order add column customer_terms_id uuid references loxada_merch.customer_terms(id);
create function loxada_link.receive_customer_terms(p_peer text,p jsonb) returns jsonb language plpgsql set search_path=pg_catalog as $$
declare k uuid;r integer;s jsonb;w integer;allowed boolean;h text;t loxada_merch.customer_terms;
begin
 if p_peer<>'hq-v3-classroom' or jsonb_typeof(p) is distinct from 'object' or (select count(*) from jsonb_object_keys(p))<>6 or not(p ?& array['terms_id','revision','sections','routine_cancel_window','sales_allowed','terms_hash']) then raise exception 'invalid customer terms envelope';end if;
 k:=(p->>'terms_id')::uuid;r:=(p->>'revision')::integer;s:=p->'sections';w:=(p->>'routine_cancel_window')::integer;allowed:=(p->>'sales_allowed')::boolean;h:=p->>'terms_hash';
 if k is null or r is null or r<=0 or (w is not null and w<=0) or allowed is null or jsonb_typeof(s) is distinct from 'object' or not coalesce((select count(*)=6 and bool_and(key in('cancellation','returns','replacements','refunds','delivery','warranty') and jsonb_typeof(value)='string' and length(trim(value#>>'{}')) between 1 and 1000) from jsonb_each(s)),false) or h is distinct from encode(sha256(convert_to((p-'terms_hash')::text,'UTF8')),'hex') then raise exception 'invalid approved customer terms';end if;
 perform pg_advisory_xact_lock(80451331);
 select * into t from loxada_merch.customer_terms where id=k;
 if found then if (t.revision,t.sections,t.routine_cancel_window,t.sales_allowed,t.terms_hash) is distinct from (r,s,w,allowed,h) then raise exception 'terms replay conflict';end if;
 else
 if r<>(select coalesce(max(revision),0)+1 from loxada_merch.customer_terms) then raise exception 'customer terms revision gap';end if;
 insert into loxada_merch.customer_terms(id,revision,sections,routine_cancel_window,sales_allowed,terms_hash) values(k,r,s,w,allowed,h);
 end if;
 return jsonb_build_object('status','accepted','terms_id',k,'revision',r,'terms_hash',h);
end$$;
create function loxada_merch.current_customer_terms() returns uuid language sql stable set search_path=pg_catalog as $$
 select case when sales_allowed then id end from loxada_merch.customer_terms order by revision desc limit 1
$$;
create function loxada_merch.customer_terms_view(p_id uuid) returns jsonb language sql stable set search_path=pg_catalog as $$
 select jsonb_build_object('id',id,'revision',revision,'sections',sections,'routine_cancel_window',routine_cancel_window) from loxada_merch.customer_terms where id=p_id
$$;
create function loxada_merch.contractual_cancel_due(p_order uuid) returns boolean language sql stable set search_path=pg_catalog as $$
 select exists(select 1 from loxada_merch.customer_order o join loxada_merch.customer_terms t on t.id=o.customer_terms_id join loxada_merch.paid_cancellation c on c.order_id=o.id and c.state='requested' where o.id=p_order and o.state='paid' and t.routine_cancel_window is not null and c.requested_at>=o.accepted_at and c.requested_at<=o.accepted_at+make_interval(mins=>t.routine_cancel_window) and not exists(select 1 from loxada_merch.shipment s where s.order_id=o.id))
$$;
create function loxada_merch.matching_cancel_authority(p_order uuid) returns uuid language sql stable set search_path=pg_catalog as $$
 select p.id from loxada_merch.customer_order o join loxada_merch.customer_terms t on t.id=o.customer_terms_id join loxada_merch.routine_cancel_policy p on p.id=loxada_merch.current_routine_cancel_policy() and p.window_minutes=t.routine_cancel_window and p.public_terms=t.sections->>'cancellation' where o.id=p_order
$$;
revoke all on function loxada_link.receive_customer_terms(text,jsonb),loxada_merch.current_customer_terms(),loxada_merch.customer_terms_view(uuid),loxada_merch.contractual_cancel_due(uuid),loxada_merch.matching_cancel_authority(uuid) from public,anon,authenticated,service_role;
update loxada_link.peer_key set capabilities=array(select distinct c from unnest(capabilities||array['customer.terms']) c) where peer='hq-v3-classroom' and direction='receive' and enabled;
CREATE OR REPLACE FUNCTION loxada_link.dispatch(p_peer text, p_operation text, p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
begin
 if p_operation='ping' and p_payload='{}'::jsonb then return jsonb_build_object('status','accepted','peer',loxada_link.identity());end if;
 if p_peer='hq-v3-classroom' and p_operation='customer.terms' then return loxada_link.receive_customer_terms(p_peer,p_payload);end if;
 if p_peer='hq-v3-classroom' and p_operation='authority.grant' then return loxada_link.receive_grant(p_peer,p_payload);end if;
 if p_peer='hq-v3-classroom' and p_operation='refund.delegation' then return loxada_link.receive_refund_delegation(p_peer,p_payload);end if;
 if p_peer='hq-v3-classroom' and p_operation='refund.grant' then return loxada_link.receive_refund_grant(p_peer,p_payload);end if;
 if p_peer='hq-v3-classroom' and p_operation='refund.revoke_delegation' then return loxada_link.receive_reviewer_revocation(p_peer,p_payload);end if;
 if p_peer='hq-v3-classroom' and p_operation='refund.routine_policy' then return loxada_link.receive_routine_cancel_policy(p_peer,p_payload);end if;
 if p_peer='hq-v3-classroom' and p_operation='refund.revoke_routine_policy' then return loxada_link.receive_routine_cancel_revocation(p_peer,p_payload);end if;
 raise exception 'operation unavailable' using errcode='22023';
end $function$;
CREATE OR REPLACE FUNCTION loxada_merch.snapshot_routine_cancel_policy()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
begin
 new.customer_terms_id:=loxada_merch.current_customer_terms();if new.customer_terms_id is null then raise exception 'approved customer terms unavailable';end if;
 new.routine_cancel_policy_id:=loxada_merch.current_routine_cancel_policy();return new;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.accept_checkout(p_actor uuid, p_quote uuid, p_key text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare q quote; existing customer_order; r record; result uuid; line_id uuid; net bigint; total bigint; duration integer;
begin
 perform loxada_merch.require_actor(p_actor,'buyer');
 if p_key is null or length(trim(p_key)) not between 1 and 128 then raise exception 'invalid operation key';end if;
 select * into strict q from quote where id=p_quote and buyer_id=p_actor for update;
 select * into existing from customer_order where buyer_id=p_actor and operation_key=p_key;
 if found then if existing.quote_id<>p_quote then raise exception 'checkout key conflict';end if;return existing.id;end if;
 if q.customer_terms_id is null or q.customer_terms_id is distinct from loxada_merch.current_customer_terms() then raise exception 'customer terms changed; review a new quote';end if;
 if q.expires_at<=clock_timestamp() then raise exception 'quote expired';end if;
 select reservation_minutes into duration from checkout_config where singleton;
 if duration is null then raise exception 'reservation configuration required';end if;
 if q.offer_id is not null then
  insert into quote_line select q.id,o.sku_id,o.id,q.quantity,q.unit_minor from offer o where o.id=q.offer_id on conflict do nothing;
 end if;
 select sum(quantity*unit_minor) into total from quote_line where quote_id=q.id;
 if total is null then raise exception 'empty quote';end if;
 -- Acquire all offer and stock locks in deterministic SKU order, revalidate each line.
 for r in select ql.*,o.effective_from,o.effective_to,o.unit_minor current_price,o.sku_id current_sku from quote_line ql join offer o on o.id=ql.offer_id where ql.quote_id=q.id order by ql.sku_id for share of o loop
  perform loxada_merch.require_distribution(r.sku_id);perform loxada_merch.require_product_media(r.sku_id);
  if r.current_sku<>r.sku_id or r.current_price<>r.unit_minor or r.effective_from>clock_timestamp() or (r.effective_to is not null and r.effective_to<=clock_timestamp()) then raise exception 'offer changed';end if;
  update stock set reserved=reserved+r.quantity where sku_id=r.sku_id and on_hand-reserved-allocated>=r.quantity;
  if not found then raise exception 'insufficient stock';end if;
 end loop;
 perform pg_advisory_xact_lock(80451331);
 if q.customer_terms_id is null or q.customer_terms_id is distinct from loxada_merch.current_customer_terms() then raise exception 'customer terms changed; review a new quote';end if;
 insert into customer_order(quote_id,buyer_id,operation_key,accepted_at,expires_at,shipping_minor,total_minor,currency,delivery_snapshot,state,routine_cancel_policy_id,customer_terms_id)
 values(q.id,p_actor,p_key,clock_timestamp(),clock_timestamp()+make_interval(mins=>duration),q.shipping_minor,total+q.shipping_minor,'PHP',q.delivery_snapshot,'awaiting_payment',q.routine_cancel_policy_id,q.customer_terms_id) returning id into result;
 insert into payment_operation(order_id,provider_account_key,effect_key,requested_minor,currency,state) values(result,'classroom-sandbox','classroom-order:'||result,total+q.shipping_minor,'PHP','requested');
 for r in select * from quote_line where quote_id=q.id order by sku_id loop
  net:=r.quantity*r.unit_minor;
  insert into order_line(order_id,sku_id,offer_id,quantity,unit_minor) values(result,r.sku_id,r.offer_id,r.quantity,r.unit_minor) returning id into line_id;
  insert into stock_claim values(result,r.sku_id,r.quantity,'reserved');
  insert into obligation(order_id,kind,amount_minor,order_line_id) values(result,'item',net,line_id);
  insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('order.line.accepted','order_line',line_id,'accept:'||line_id,jsonb_build_object('order_id',result::text,'customer_key',p_actor::text,'sku_id',r.sku_id::text,'offer_version_id',r.offer_id::text,'quantity',r.quantity::text,'unit','each','net_minor',net::text,'currency','PHP'));
 end loop;
 if q.shipping_minor>0 then insert into obligation(order_id,kind,amount_minor) values(result,'shipping',q.shipping_minor);end if;
 -- Remove only the accepted, unchanged cart quantities; other cart edits survive.
 delete from cart_line c using quote_line ql where ql.quote_id=q.id and c.buyer_id=p_actor and c.sku_id=ql.sku_id and c.offer_id=ql.offer_id and c.quantity=ql.quantity;
 return result;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.routine_cancel_eligible(p_order uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
 select exists(select 1 from loxada_merch.customer_order o join loxada_merch.paid_cancellation c on c.order_id=o.id and c.state='requested' join loxada_merch.routine_cancel_policy p on p.id=loxada_merch.matching_cancel_authority(o.id) join loxada_merch.payment_operation po on po.order_id=o.id and po.state='confirmed' and po.provider_account_key='classroom-sandbox' join loxada_merch.money_event m on m.id=po.money_event_id and m.order_id=o.id and m.provider_account_key='classroom-sandbox' and m.signed_minor=o.total_minor and m.currency='PHP'
 where o.id=p_order and o.state='paid' and loxada_merch.contractual_cancel_due(o.id) and p.valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.routine_cancel_revocation r where r.policy_id=p.id) and o.total_minor<=p.per_order_minor and o.total_minor+coalesce((select sum(u.amount_minor) from loxada_merch.routine_cancel_use u where u.policy_id=p.id),0)<=p.limit_minor
 and exists(select 1 from loxada_merch.checkout_config where singleton and classroom_enabled) and exists(select 1 from loxada_link.local_identity where singleton and environment='classroom')
 and not exists(select 1 from loxada_merch.shipment s where s.order_id=o.id)
 and not exists(select 1 from loxada_merch.refund_proposal pr join loxada_merch.customer_case cs on cs.id=pr.case_id where cs.order_id=o.id and (pr.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=pr.id)))
 and (select coalesce(sum(b.amount_minor),0) from loxada_merch.obligation b where b.order_id=o.id)=o.total_minor
 and not exists(select 1 from loxada_merch.obligation b where b.order_id=o.id and not exists(select 1 from loxada_merch.money_allocation ma where ma.obligation_id=b.id and ma.event_id=m.id and ma.amount_minor=b.amount_minor)))
$function$;
CREATE OR REPLACE FUNCTION public.merch_process_routine_cancel(p_order uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;o loxada_merch.customer_order;c loxada_merch.paid_cancellation;p loxada_merch.routine_cancel_policy;u loxada_merch.routine_cancel_use;b loxada_merch.obligation;ch uuid;pr uuid;ev text;hash text;stamp timestamptz:=clock_timestamp();
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select * into strict o from loxada_merch.customer_order where id=p_order for update;
 select * into u from loxada_merch.routine_cancel_use where order_id=o.id;if found then return o.id;end if;
 select * into strict p from loxada_merch.routine_cancel_policy where id=loxada_merch.matching_cancel_authority(o.id) for update;
 if not loxada_merch.routine_cancel_eligible(o.id) then raise exception 'standing cancellation unavailable; review applicable remedy and authority';end if;
 select * into strict c from loxada_merch.paid_cancellation where order_id=o.id for update;
 select money_event_id into strict ch from loxada_merch.payment_operation where order_id=o.id and state='confirmed' and provider_account_key='classroom-sandbox';
 stamp:=clock_timestamp();
 ev:='Full paid cancellation under accepted terms '||o.customer_terms_id::text||' and authority '||p.id::text;
 insert into loxada_merch.routine_cancel_use(order_id,policy_id,amount_minor,charge_id,actor_id,used_at) values(o.id,p.id,o.total_minor,ch,a.id,stamp);
 for b in select * from loxada_merch.obligation where order_id=o.id order by id for update loop
  pr:=gen_random_uuid();hash:=encode(sha256(convert_to(jsonb_build_object('case',c.case_id,'line',b.order_line_id,'return',null,'charge',ch,'obligation',b.id,'amount_minor',b.amount_minor,'currency','PHP','evidence',ev)::text,'UTF8')),'hex');
  insert into loxada_merch.refund_proposal(id,case_id,order_line_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by,state) values(pr,c.case_id,b.order_line_id,ch,b.id,b.amount_minor,'PHP',ev,hash,a.id,'routine_authorized');
  insert into loxada_merch.refund_operation(proposal_id,routine_cancel_order_id,actor_id,original_charge_id,obligation_id,amount_minor,provider_effect_key) values(pr,o.id,a.id,ch,b.id,b.amount_minor,'classroom-refund:'||pr);
 end loop;
 update loxada_merch.paid_cancellation set state='approved',decision_by=a.id,decision_evidence=ev,decided_at=stamp where order_id=o.id;
 perform loxada_link.enqueue('hq-v3-classroom','refund.routine_used',o.id::text,jsonb_build_object('policy_id',p.id,'order_id',o.id,'amount_minor',o.total_minor::text,'currency','PHP','approval_hash',p.approval_hash,'used_at',stamp));
 return o.id;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_paid_cancel_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;o loxada_merch.customer_order;c loxada_merch.paid_cancellation;ob loxada_merch.obligation;pr loxada_merch.refund_proposal;ch uuid;k uuid;ev text;paid bigint;remaining bigint;cl loxada_merch.stock_claim;stamp timestamptz:=clock_timestamp();target text;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>8000 then raise exception 'invalid input';end if;
 ev:=trim(p_data->>'evidence');k:=(p_data->>'key')::uuid;
 select * into strict o from loxada_merch.customer_order where id=(p_data->>'id')::uuid and (a.role='administrator' or buyer_id=a.id) for update;
 select * into c from loxada_merch.paid_cancellation where order_id=o.id;
 if p_action='request_paid_cancel' then
  if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
  if c.order_id is not null then if c.requested_by<>a.id or c.reason is distinct from ev or c.case_id<>k then raise exception 'request conflict';end if;return o.id;end if;
  if o.state<>'paid' or exists(select 1 from loxada_merch.shipment where order_id=o.id) or k is null or coalesce(length(ev),0) not between 1 and 2000 then raise exception 'paid unshipped order and reason required';end if;
  insert into loxada_merch.customer_case(id,order_id,buyer_id,reason,description,state) values(k,o.id,a.id,'payment',ev,'escalated');
  insert into loxada_merch.paid_cancellation(order_id,case_id,requested_by,reason) values(o.id,k,a.id,ev);return o.id;
 end if;
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if c.order_id is null then raise exception 'cancellation not requested';end if;
 if p_action in('approve_paid_cancel','decline_paid_cancel') then
  target:=case when p_action='approve_paid_cancel' then 'approved' else 'declined' end;
  if c.state=target and c.decision_evidence=ev then return o.id;end if;
  if c.state<>'requested' or o.state<>'paid' or coalesce(length(ev),0) not between 1 and 2000 then raise exception 'current request and policy evidence required';end if;
  if p_action='decline_paid_cancel' and loxada_merch.contractual_cancel_due(o.id) then raise exception 'accepted cancellation entitlement must be resolved';end if;
  if p_action='decline_paid_cancel' and exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.customer_case cs on cs.id=p.case_id where cs.order_id=o.id and p.state<>'withdrawn') then raise exception 'financial remedy already active';end if;
  update loxada_merch.paid_cancellation set state=target,decision_by=a.id,decision_evidence=ev,decided_at=stamp where order_id=o.id;
  if target='declined' then update loxada_merch.customer_case set state='resolved',updated_at=stamp where id=c.case_id;end if;
  return o.id;
 elsif p_action='propose_cancel_component' then
  if c.state<>'approved' or o.state<>'paid' or k is null or coalesce(length(ev),0) not between 1 and 2000 then raise exception 'approved paid cancellation required';end if;
  select * into strict ob from loxada_merch.obligation where id=(p_data->>'line')::uuid and order_id=o.id for update;
  select m.id,ma.amount_minor into strict ch,paid from loxada_merch.money_event m join loxada_merch.money_allocation ma on ma.event_id=m.id where m.order_id=o.id and ma.obligation_id=ob.id and m.signed_minor>0;
  select * into pr from loxada_merch.refund_proposal where id=k;
  if found then if (pr.case_id,pr.obligation_id,pr.evidence,pr.proposed_by) is distinct from (c.case_id,ob.id,ev,a.id) then raise exception 'proposal conflict';end if;return k;end if;
  remaining:=paid-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal where obligation_id=ob.id and state<>'withdrawn'),0);
  if remaining<=0 then raise exception 'component already covered by proposals';end if;
  insert into loxada_merch.refund_proposal(id,case_id,order_line_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by) values(k,c.case_id,ob.order_line_id,ch,ob.id,remaining,'PHP',ev,encode(sha256(convert_to(jsonb_build_object('case',c.case_id,'line',ob.order_line_id,'return',null,'charge',ch,'obligation',ob.id,'amount_minor',remaining,'currency','PHP','evidence',ev)::text,'UTF8')),'hex'),a.id);
  return k;
 elsif p_action='complete_paid_cancel' then
  if c.state='completed' and o.state='cancelled' then return o.id;end if;
  if c.state<>'approved' or o.state<>'paid' or exists(select 1 from loxada_merch.shipment where order_id=o.id) then raise exception 'not eligible for cancellation';end if;
  if not exists(select 1 from loxada_merch.money_event where order_id=o.id and signed_minor=o.total_minor) or exists(select 1 from loxada_merch.obligation b where b.order_id=o.id and (b.amount_minor is distinct from (select coalesce(sum(cf.amount_minor),0)::bigint from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.obligation_id=b.id and op.state='confirmed'))) then raise exception 'all paid components must be refunded and confirmed';end if;
  if exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.customer_case cs on cs.id=p.case_id where cs.order_id=o.id and p.state<>'withdrawn' and not exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=p.id and op.state='confirmed')) then raise exception 'unresolved refund proposal';end if;
  for cl in select * from loxada_merch.stock_claim where order_id=o.id order by sku_id for update loop
   if cl.state<>'allocated' then raise exception 'allocation not current';end if;
   update loxada_merch.stock set allocated=allocated-cl.quantity where sku_id=cl.sku_id;
   update loxada_merch.stock_claim set state='released' where order_id=o.id and sku_id=cl.sku_id;
  end loop;
  update loxada_merch.customer_order set state='cancelled' where id=o.id;
  update loxada_merch.paid_cancellation set state='completed',completed_at=stamp where order_id=o.id;
  update loxada_merch.customer_case set state='resolved',updated_at=stamp where id=c.case_id;
  return o.id;
 else raise exception 'invalid cancellation action';end if;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_checkout_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; o loxada_merch.offer; q loxada_merch.quote; co loxada_merch.customer_order; c loxada_merch.stock_claim; rate loxada_merch.shipping_rate; k uuid; n bigint; result uuid; checkout_enabled boolean; quote_duration integer; zip text; rec text; addr text; delivery jsonb;
begin
 a:=loxada_merch.workspace_actor();
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 if a.role='administrator' then
  if p_action='configure_checkout' then
   if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'classroom only';end if;
   update loxada_merch.checkout_config set classroom_enabled=(p_data->>'enabled')::boolean, reservation_minutes=coalesce((p_data->>'reservation_minutes')::integer,reservation_minutes),quote_minutes=coalesce((p_data->>'quote_minutes')::integer,quote_minutes) where singleton; if (p_data->>'enabled')::boolean and exists(select 1 from loxada_merch.checkout_config where reservation_minutes is null or quote_minutes is null) then raise exception 'configure quote and reservation duration';end if;
   return a.id;
  elsif p_action='set_shipping' then
   zip:=trim(p_data->>'postal_code');n:=(p_data->>'cost')::bigint;
   insert into loxada_merch.shipping_rate(postal_code,amount_minor,enabled) values(zip,n,true) on conflict(postal_code) do update set amount_minor=excluded.amount_minor,enabled=true;
   return a.id;
  elsif p_action='disable_shipping' then
   update loxada_merch.shipping_rate set enabled=false where postal_code=p_data->>'postal_code';return a.id;
  else raise exception 'invalid action';end if;
 end if;
 if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
 if p_action='cancel_unpaid' then return loxada_merch.cancel_unpaid(a.id,(p_data->>'id')::uuid);end if;
 select classroom_enabled,quote_minutes into checkout_enabled,quote_duration from loxada_merch.checkout_config where singleton for share;
 if not checkout_enabled or not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'payment unavailable';end if;
 if p_action='prepare_quote' then
  k:=(p_data->>'key')::uuid;n:=(p_data->>'quantity')::bigint;
  zip:=trim(p_data->>'postal_code');rec:=trim(p_data->>'recipient');addr:=trim(p_data->>'address');
  if n not between 1 and 1000 or coalesce(length(rec),0) not between 1 and 150 or coalesce(length(addr),0) not between 1 and 500 then raise exception 'invalid delivery information';end if;
  delivery:=jsonb_build_object('recipient',rec,'address',addr,'postal_code',zip);
  select * into q from loxada_merch.quote where id=k;
  if found then
   if (q.buyer_id,q.offer_id,q.quantity,q.delivery_snapshot) is distinct from (a.id,(p_data->>'id')::uuid,n,delivery) then raise exception 'quote conflict';end if;return q.id;
  end if;
  select * into strict o from loxada_merch.offer where id=(p_data->>'id')::uuid and effective_from<=clock_timestamp() and (effective_to is null or effective_to>clock_timestamp()) for share;
  perform loxada_merch.require_distribution(o.sku_id);perform loxada_merch.require_product_media(o.sku_id);
  select * into strict rate from loxada_merch.shipping_rate where postal_code=zip and enabled for share;
  if not exists(select 1 from loxada_merch.stock where sku_id=o.sku_id and on_hand-reserved-allocated>=n) then raise exception 'insufficient stock';end if;
  insert into loxada_merch.quote(id,buyer_id,offer_id,quantity,unit_minor,shipping_minor,delivery_snapshot,expires_at) values(k,a.id,o.id,n,o.unit_minor,rate.amount_minor,delivery,clock_timestamp()+make_interval(mins=>quote_duration)) returning id into result;
  return result;
 elsif p_action='place_order' then
  k:=(p_data->>'id')::uuid;
  select * into strict q from loxada_merch.quote where id=k and buyer_id=a.id;
  select id into result from loxada_merch.customer_order where quote_id=k and buyer_id=a.id;
  if result is not null then return result;end if;
  if not exists(select 1 from loxada_merch.shipping_rate where postal_code=q.delivery_snapshot->>'postal_code' and enabled and amount_minor=q.shipping_minor) then raise exception 'delivery terms changed';end if;
  if q.customer_terms_id is null or q.customer_terms_id::text is distinct from p_data->>'terms_id' then raise exception 'confirm exact customer terms';end if;
  return loxada_merch.accept_checkout(a.id,k,'quote:'||k);
 elsif p_action='classroom_payment' then
  select * into strict co from loxada_merch.customer_order where id=(p_data->>'id')::uuid and buyer_id=a.id for update;
  return loxada_merch.confirm_sandbox_charge(co.id,'classroom-order:'||co.id,co.total_minor);
 else raise exception 'invalid action';end if;
end $function$;
CREATE OR REPLACE FUNCTION public.merch_checkout_view()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; cfg loxada_merch.checkout_config; result jsonb;
begin
 a:=loxada_merch.workspace_actor();select * into cfg from loxada_merch.checkout_config where singleton;
 if a.role='administrator' then
 select jsonb_build_object('enabled',cfg.classroom_enabled,'reservation_minutes',cfg.reservation_minutes,'quote_minutes',cfg.quote_minutes,'routine_cancel_terms',loxada_merch.routine_cancel_terms(loxada_merch.current_routine_cancel_policy()),'customer_terms',loxada_merch.customer_terms_view(loxada_merch.current_customer_terms()),'rates',coalesce(jsonb_agg(to_jsonb(r)),'[]')) into result from loxada_merch.shipping_rate r;
 elsif a.role='buyer' then
 select jsonb_build_object('enabled',cfg.classroom_enabled and loxada_merch.current_customer_terms() is not null,'cart',coalesce((select jsonb_agg(jsonb_build_object('id',c.sku_id,'name',s.name,'quantity',c.quantity,'offer_id',c.offer_id,'unit_minor',o.unit_minor,'available',loxada_merch.has_right(c.sku_id,'distribution') and loxada_merch.product_media_ready(c.sku_id) and not loxada_merch.stock_count_hold(c.sku_id) and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and coalesce(st.on_hand-st.reserved-st.allocated,0)>=c.quantity) order by s.name) from loxada_merch.cart_line c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.offer o on o.id=c.offer_id left join loxada_merch.stock st on st.sku_id=c.sku_id where c.buyer_id=a.id),'[]'),'quotes',coalesce((select jsonb_agg(to_jsonb(x)) from (select q.id,coalesce((select string_agg(s.name,', ' order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id),(select s.name from loxada_merch.offer o join loxada_merch.sku s on s.id=o.sku_id where o.id=q.offer_id)) name,coalesce((select sum(quantity) from loxada_merch.quote_line where quote_id=q.id),q.quantity) quantity,q.unit_minor,q.shipping_minor,coalesce((select sum(quantity*unit_minor) from loxada_merch.quote_line where quote_id=q.id),q.quantity*q.unit_minor)+q.shipping_minor total_minor,q.expires_at,loxada_merch.customer_terms_view(q.customer_terms_id) customer_terms,(select jsonb_agg(jsonb_build_object('name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id) lines from loxada_merch.quote q where q.buyer_id=a.id and q.expires_at>clock_timestamp() and not exists(select 1 from loxada_merch.customer_order co where co.quote_id=q.id) order by q.expires_at desc limit 30) x),'[]')) into result;
 else raise exception 'not authorized' using errcode='42501';end if;return result;
end$function$;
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
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select r.id,s.name,r.quantity,r.specifications,r.required_by,ac.display_name supplier,ac.role supplier_role,r.supplier_id from loxada_merch.supply_request r join loxada_merch.sku s on s.id=r.sku_id join loxada_merch.account ac on ac.id=r.supplier_id where a.role='administrator' or (r.supplier_id=a.id and exists(select 1 from loxada_merch.supplier_relationship where supplier_id=a.id and active)) order by r.created_at desc limit 200) x;
 when 'relationships' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select ac.id,ac.display_name name,ac.role,coalesce(r.active,false) eligible,r.evidence,r.reviewed_at from loxada_merch.account ac left join loxada_merch.supplier_relationship r on r.supplier_id=ac.id where ac.role in ('wholesale_supplier','commission_supplier') and ac.active order by ac.display_name limit 200) x;
 when 'quotes' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select q.id,q.quantity,q.unit_cost_minor,q.terms,q.valid_until,q.declined_at,q.intent_id,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.supplier_decision,s.name,ac.display_name supplier,i.state intent_state from loxada_merch.supplier_quote q join loxada_merch.sku s on s.id=q.sku_id join loxada_merch.account ac on ac.id=q.supplier_id left join loxada_merch.procurement_intent i on i.id=q.intent_id where a.role='administrator' or q.supplier_id=a.id order by q.created_at desc limit 200) x;
 when 'supply' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select c.id,s.name,ac.display_name supplier,c.quantity,c.unit_cost_minor,coalesce((select sum(quantity) from loxada_merch.receipt where commitment_id=c.id),0) received,coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'quantity',d.quantity,'evidence',d.evidence,'inspected',d.inspected_at is not null,'accepted_quantity',d.accepted_quantity,'observed_quantity',d.observed_quantity,'observation_evidence',d.observation_evidence,'rejected_disposition',d.rejected_disposition,'rejection_reason',d.rejection_reason) order by d.submitted_at) from loxada_merch.supply_delivery d where d.commitment_id=c.id),'[]') deliveries from loxada_merch.supplier_commitment c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=c.supplier_id where a.role='administrator' or c.supplier_id=a.id order by c.bound_at desc limit 200) x;
 when 'settlement' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select p.id,s.name,ac.display_name supplier,p.amount_minor,p.due_on,r.quantity,i.invoice_ref,ss.confirmed_at,case when ss.id is not null then 'settled' when i.id is not null then 'invoiced' else 'awaiting_invoice' end state,case when a.role='administrator' then cfg.supplier_sandbox_enabled else false end sandbox_enabled from loxada_merch.supplier_payable p join loxada_merch.receipt r on r.id=p.receipt_id join loxada_merch.supplier_commitment c on c.id=p.commitment_id join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=p.supplier_id cross join loxada_merch.checkout_config cfg left join loxada_merch.supplier_invoice i on i.payable_id=p.id left join loxada_merch.supplier_settlement ss on ss.payable_id=p.id where a.role='administrator' or p.supplier_id=a.id order by p.due_on,p.id limit 200) x;
 when 'orders' then
  if a.role not in ('administrator','buyer') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when a.role='administrator' then loxada_merch.preparation_complete(o.id) else false end preparation_complete,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'shipping_minor',o.shipping_minor,'shipping_review',(select jsonb_build_object('amount_minor',ss.amount_minor,'evidence',ss.evidence,'confirmed',ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor)) from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal pr on pr.id=ss.proposal_id where ss.order_id=o.id and (ss.proposal_id is null or pr.state<>'withdrawn') order by ss.recorded_at desc limit 1),'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,case when a.role='administrator' then loxada_merch.routine_cancel_eligible(o.id) else false end routine_cancel_eligible,loxada_merch.customer_terms_view(o.customer_terms_id) customer_terms,case when a.role='administrator' then loxada_merch.contractual_cancel_due(o.id) else false end contractual_cancel_due,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'preparation',case when a.role='administrator' then (select jsonb_build_object('picked_at',f.picked_at,'packed_at',f.packed_at) from loxada_merch.fulfillment_preparation f where f.order_line_id=l.id) end,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;;
