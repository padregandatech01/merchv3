-- P09: exact order-line return request, observed physical receipt and inspection; no refund or restock by status.
create table loxada_merch.customer_return(
 id uuid primary key, case_id uuid not null references loxada_merch.customer_case(id), order_line_id uuid not null references loxada_merch.order_line(id),
 buyer_id uuid not null references loxada_merch.account(id),requested_quantity bigint not null check(requested_quantity>0),request_reason text not null check(length(trim(request_reason)) between 1 and 2000),
 requested_at timestamptz not null default clock_timestamp(),
 state text not null default 'requested' check(state in ('requested','authorized','declined','received','inspected')),
 decision_by uuid references loxada_merch.account(id),decision_at timestamptz,policy_evidence text,
 received_quantity bigint check(received_quantity>=0),received_by uuid references loxada_merch.account(id),received_at timestamptz,receipt_evidence text,
 eligible_quantity bigint check(eligible_quantity>=0),inspected_by uuid references loxada_merch.account(id),inspected_at timestamptz,inspection_evidence text,
 check(received_quantity is null or received_quantity<=requested_quantity),
 check(eligible_quantity is null or eligible_quantity<=received_quantity));
create table loxada_merch.refund_proposal(
 id uuid primary key,case_id uuid not null references loxada_merch.customer_case(id),order_line_id uuid not null references loxada_merch.order_line(id),
 return_id uuid references loxada_merch.customer_return(id),original_charge_id uuid not null references loxada_merch.money_event(id),
 obligation_id uuid not null references loxada_merch.obligation(id),amount_minor bigint not null check(amount_minor>0),currency text not null check(currency='PHP'),
 evidence text not null check(length(trim(evidence)) between 1 and 2000),evidence_hash text not null,proposed_by uuid not null references loxada_merch.account(id),proposed_at timestamptz not null default clock_timestamp(),
 state text not null default 'awaiting_independent_review' check(state in ('awaiting_independent_review','withdrawn')));
alter table loxada_merch.customer_return enable row level security;
alter table loxada_merch.refund_proposal enable row level security;
revoke all on loxada_merch.customer_return,loxada_merch.refund_proposal from public,anon,authenticated,service_role;
create function public.merch_remedy_command(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;c loxada_merch.customer_case;l loxada_merch.order_line;o loxada_merch.customer_order;rt loxada_merch.customer_return;pr loxada_merch.refund_proposal;k uuid;qty bigint;msg text;amount_value bigint;ob uuid;charge uuid;paid bigint;cap bigint;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in ('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid remedy input';end if;
 msg:=trim(p_data->>'evidence');k:=(p_data->>'key')::uuid;
 if p_action='request_return' then
  if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
  select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and buyer_id=a.id and state<>'resolved' for update;
  select * into strict l from loxada_merch.order_line where id=(p_data->>'line')::uuid and order_id=c.order_id for update;
  select * into strict o from loxada_merch.customer_order where id=l.order_id and buyer_id=a.id and state='delivered';
  qty:=(p_data->>'quantity')::bigint;
  select * into rt from loxada_merch.customer_return where id=k;
  if found then if (rt.case_id,rt.order_line_id,rt.buyer_id,rt.requested_quantity,rt.request_reason) is distinct from (c.id,l.id,a.id,qty,msg) then raise exception 'return replay conflict';end if;return k;end if;
  if qty is null or qty<=0 or qty+coalesce((select sum(case when state in('received','inspected') then received_quantity else requested_quantity end) from loxada_merch.customer_return where order_line_id=l.id and state<>'declined'),0)>l.quantity then raise exception 'return exceeds delivered line';end if;
  insert into loxada_merch.customer_return(id,case_id,order_line_id,buyer_id,requested_quantity,request_reason) values(k,c.id,l.id,a.id,qty,msg);return k;
 end if;
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if p_action='propose_refund' then
  select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and state<>'resolved' for update;
  select * into strict l from loxada_merch.order_line where id=(p_data->>'line')::uuid and order_id=c.order_id for update;
  select m.id,obligation.id,ma.amount_minor into strict charge,ob,paid from loxada_merch.money_event m join loxada_merch.money_allocation ma on ma.event_id=m.id join loxada_merch.obligation obligation on obligation.id=ma.obligation_id where m.order_id=c.order_id and m.signed_minor>0 and obligation.order_line_id=l.id;
  amount_value:=(p_data->>'cost')::bigint;
  if nullif(p_data->>'return_id','') is not null then
   select * into strict rt from loxada_merch.customer_return where id=(p_data->>'return_id')::uuid and case_id=c.id and order_line_id=l.id and state='inspected';
   cap:=least(paid,rt.eligible_quantity*l.unit_minor);
  else cap:=paid;end if;
  select * into pr from loxada_merch.refund_proposal where id=k;
  if found then if (pr.case_id,pr.order_line_id,pr.return_id,pr.amount_minor,pr.evidence,pr.proposed_by) is distinct from (c.id,l.id,rt.id,amount_value,msg,a.id) then raise exception 'refund proposal replay conflict';end if;return k;end if;
  if amount_value is null or amount_value<=0 or amount_value>cap or amount_value+coalesce((select sum(amount_minor) from loxada_merch.refund_proposal where obligation_id=ob and state='awaiting_independent_review'),0)>paid then raise exception 'refund exceeds original allocation';end if;
  if rt.id is not null and amount_value+coalesce((select sum(amount_minor) from loxada_merch.refund_proposal where return_id=rt.id and state='awaiting_independent_review'),0)>cap then raise exception 'refund exceeds inspected quantity';end if;
  insert into loxada_merch.refund_proposal(id,case_id,order_line_id,return_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by)
  values(k,c.id,l.id,rt.id,charge,ob,amount_value,'PHP',msg,encode(sha256(convert_to(jsonb_build_object('case',c.id,'line',l.id,'return',rt.id,'charge',charge,'obligation',ob,'amount_minor',amount_value,'currency','PHP','evidence',msg)::text,'UTF8')),'hex'),a.id);
  update loxada_merch.customer_case set state='escalated',updated_at=clock_timestamp() where id=c.id;return k;
 end if;
 select * into strict rt from loxada_merch.customer_return where id=(p_data->>'id')::uuid for update;
 if coalesce(length(msg),0) not between 1 and 2000 then raise exception 'evidence required';end if;
 if p_action in ('authorize_return','decline_return') then
  if rt.state<>'requested' then raise exception 'return already decided';end if;
  update loxada_merch.customer_return set state=case when p_action='authorize_return' then 'authorized' else 'declined' end,decision_by=a.id,decision_at=clock_timestamp(),policy_evidence=msg where id=rt.id;
 elsif p_action='receive_return' then
  qty:=(p_data->>'quantity')::bigint;
  if rt.state<>'authorized' or qty is null or qty<0 or qty>rt.requested_quantity then raise exception 'invalid physical receipt';end if;
  update loxada_merch.customer_return set state='received',received_quantity=qty,received_by=a.id,received_at=clock_timestamp(),receipt_evidence=msg where id=rt.id;
 elsif p_action='inspect_return' then
  qty:=(p_data->>'quantity')::bigint;
  if rt.state<>'received' or qty is null or qty<0 or qty>rt.received_quantity then raise exception 'invalid inspection';end if;
  -- Physical goods remain segregated pending disposition. No automatic restock or cash.
  update loxada_merch.customer_return set state='inspected',eligible_quantity=qty,inspected_by=a.id,inspected_at=clock_timestamp(),inspection_evidence=msg where id=rt.id;
 else raise exception 'invalid action';end if;
 return rt.id;
end$$;
revoke all on function public.merch_remedy_command(text,jsonb) from public,anon,service_role;
grant execute on function public.merch_remedy_command(text,jsonb) to authenticated;;
