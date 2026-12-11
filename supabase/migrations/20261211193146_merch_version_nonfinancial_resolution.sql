alter table loxada_merch.case_nonfinancial_resolution add column id uuid not null default gen_random_uuid(),add column superseded_at timestamptz,add column superseded_by uuid references loxada_merch.account(id),add check((superseded_at is null)=(superseded_by is null)),add check(acknowledged_at is null or superseded_at is null);
alter table loxada_merch.case_nonfinancial_resolution drop constraint case_nonfinancial_resolution_pkey,add primary key(id);
create unique index case_nonfinancial_current on loxada_merch.case_nonfinancial_resolution(case_id) where superseded_at is null;
create or replace function public.merch_nonfinancial_resolution(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;c loxada_merch.customer_case;r loxada_merch.case_nonfinancial_resolution;o uuid;v text;ev text;msg text;k uuid;
begin
 a:=loxada_merch.workspace_actor();
 if p_action not in('propose_nonfinancial_resolution','acknowledge_nonfinancial_resolution') or jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>6000 then raise exception 'invalid resolution';end if;
 select order_id into strict o from loxada_merch.customer_case where id=(p_data->>'id')::uuid and (a.role='administrator' or (a.role='buyer' and buyer_id=a.id));
 -- Same case-first order as refund proposal. Other order workflows need synchronized concurrency testing.
 select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and order_id=o for update;
 perform 1 from loxada_merch.customer_order where id=o for update;
 if p_action='propose_nonfinancial_resolution' then
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 k:=(p_data->>'key')::uuid;v:=p_data->>'decision';ev:=trim(p_data->>'evidence');msg:=trim(p_data->>'message');
 if k is null or v not in('corrected','no_refund_owed') or coalesce(length(ev),0) not between 1 and 2000 or coalesce(length(msg),0) not between 1 and 1000 then raise exception 'specific verified outcome and explanation required';end if;
 select * into r from loxada_merch.case_nonfinancial_resolution where id=k;
 if found then if (r.case_id,r.decision,r.evidence,r.explanation,r.proposed_by) is distinct from (c.id,v,ev,msg,a.id) then raise exception 'resolution replay conflict';end if;return k;end if;
 if c.state='resolved' or not loxada_merch.nonfinancial_resolution_eligible(c.id) then raise exception 'outstanding obligations or unverified order';end if;
 update loxada_merch.case_nonfinancial_resolution set superseded_at=clock_timestamp(),superseded_by=a.id where case_id=c.id and superseded_at is null and acknowledged_at is null;
 insert into loxada_merch.case_nonfinancial_resolution(id,case_id,decision,explanation,evidence,proposed_by) values(k,c.id,v,msg,ev,a.id);
 update loxada_merch.customer_case set state='awaiting_customer',updated_at=clock_timestamp() where id=c.id;
 else
 if a.role<>'buyer' or a.id<>c.buyer_id then raise exception 'buyer acknowledgement required' using errcode='42501';end if;
 k:=(p_data->>'line')::uuid;
 select * into strict r from loxada_merch.case_nonfinancial_resolution where id=k and case_id=c.id for update;
 if r.acknowledged_by=a.id and c.state='resolved' then return k;end if;
 if r.superseded_at is not null or c.state='resolved' or c.state<>'awaiting_customer' or not loxada_merch.nonfinancial_resolution_eligible(c.id) then raise exception 'resolution no longer current';end if;
 update loxada_merch.case_nonfinancial_resolution set acknowledged_by=a.id,acknowledged_at=clock_timestamp() where id=k;
 update loxada_merch.customer_case set state='resolved',updated_at=clock_timestamp() where id=c.id;
 end if;
 return k;
end$$;
CREATE OR REPLACE FUNCTION public.merch_cases()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; j jsonb;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in ('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (
 select c.id,c.order_id,c.reason,c.description,c.state,c.created_at,c.updated_at,(select jsonb_build_object('id',r.id,'decision',r.decision,'explanation',r.explanation,'acknowledged_at',r.acknowledged_at) from loxada_merch.case_nonfinancial_resolution r where r.case_id=c.id and r.superseded_at is null) nonfinancial_resolution,case when a.role='administrator' then loxada_merch.nonfinancial_resolution_eligible(c.id) else false end nonfinancial_eligible,case when a.role='administrator' then loxada_merch.refund_case_complete(c.id) else false end can_resolve_refund,(select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=c.order_id) name,
 case when a.role='administrator' then ac.display_name end buyer,
 (select coalesce(jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name),'[]') from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=c.order_id) lines,
 (select o.state from loxada_merch.customer_order o where o.id=c.order_id) order_state,
 coalesce((select jsonb_agg((to_jsonb(rt)-'buyer_id'-'decision_by'-'received_by'-'inspected_by')||jsonb_build_object('disposition',(select to_jsonb(rd)-'recorded_by' from loxada_merch.return_disposition rd where rd.return_id=rt.id)) order by rt.requested_at) from loxada_merch.customer_return rt where rt.case_id=c.id),'[]') returns,
 coalesce((select jsonb_agg(jsonb_build_object('id',pr.id,'order_line_id',pr.order_line_id,'return_id',pr.return_id,'amount_minor',pr.amount_minor,'state',case when exists(select 1 from loxada_merch.refund_confirmation c where c.operation_id=(select id from loxada_merch.refund_operation where proposal_id=pr.id)) then 'classroom_refund_confirmed' when exists(select 1 from loxada_merch.refund_operation where proposal_id=pr.id) then 'refund_requested' when exists(select 1 from loxada_merch.refund_authority where proposal_id=pr.id and terminal is null) then 'authority_received' when exists(select 1 from loxada_merch.refund_assessment where proposal_id=pr.id and decision='recommend') and pr.state<>'withdrawn' then 'awaiting_hq' else pr.state end,'evidence',case when a.role='administrator' then pr.evidence end) order by pr.proposed_at) from loxada_merch.refund_proposal pr where pr.case_id=c.id),'[]') refund_proposals,
 coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'body',m.body,'sender',ma.role,'created_at',m.created_at) order by m.created_at) from loxada_merch.case_message m join loxada_merch.account ma on ma.id=m.actor_id where m.case_id=c.id),'[]') messages
 from loxada_merch.customer_case c join loxada_merch.account ac on ac.id=c.buyer_id

 where a.role='administrator' or c.buyer_id=a.id order by c.updated_at desc limit 100) x;
 return j;
end $function$;
CREATE OR REPLACE FUNCTION public.merch_case_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;c loxada_merch.customer_case;k uuid;result uuid;target text;msg text;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in ('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 k:=(p_data->>'key')::uuid;
 if p_action='open_case' then
  if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
  perform 1 from loxada_merch.customer_order where id=(p_data->>'id')::uuid and buyer_id=a.id;
  if not found then raise exception 'not authorized' using errcode='42501';end if;
  insert into loxada_merch.customer_case(id,order_id,buyer_id,reason,description) values(k,(p_data->>'id')::uuid,a.id,p_data->>'reason',trim(p_data->>'description')) on conflict(id) do nothing returning id into result;
  if result is null then select id into result from loxada_merch.customer_case where id=k and buyer_id=a.id and order_id=(p_data->>'id')::uuid and reason=p_data->>'reason' and description=trim(p_data->>'description');end if;
  if result is null then raise exception 'case key conflict';end if;return result;
 end if;
 select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and (a.role='administrator' or buyer_id=a.id) for update;
 if p_action='reply_case' then
  if c.state='resolved' then raise exception 'case resolved';end if;
  msg:=trim(p_data->>'message');
  insert into loxada_merch.case_message(id,case_id,actor_id,body) values(k,c.id,a.id,msg) on conflict(id) do nothing returning id into result;
  if result is null then select id into result from loxada_merch.case_message where id=k and case_id=c.id and actor_id=a.id and body=msg;end if;
  if result is null then raise exception 'message key conflict';end if;
  if a.role='buyer' then update loxada_merch.case_nonfinancial_resolution set superseded_at=clock_timestamp(),superseded_by=a.id where case_id=c.id and superseded_at is null and acknowledged_at is null;end if;
  update loxada_merch.customer_case set updated_at=clock_timestamp(),state=case when state='awaiting_customer' and a.role='buyer' then 'investigating' else state end where id=c.id;
  return result;
 elsif p_action='update_case' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  target:=p_data->>'state';msg:=trim(p_data->>'message');
  if c.state='resolved' then raise exception 'case resolved';end if;
  if target not in ('investigating','awaiting_customer','escalated','resolved') then raise exception 'invalid state';end if;
  if target='resolved' and exists(select 1 from loxada_merch.case_nonfinancial_resolution where case_id=c.id and superseded_at is null and acknowledged_at is null) and not loxada_merch.refund_case_complete(c.id) then raise exception 'buyer acknowledgement of resolution required';end if;
  -- Financial and physical remedy execution is deliberately not represented by a status change.
  if target='resolved' and (c.reason in ('payment','missing','damaged','wrong_item') or c.state='escalated') and not loxada_merch.refund_case_complete(c.id) then raise exception 'independent remedy review required';end if;
  insert into loxada_merch.case_message(id,case_id,actor_id,body) values(k,c.id,a.id,msg);
  update loxada_merch.customer_case set state=target,updated_at=clock_timestamp() where id=c.id;return c.id;
 else raise exception 'invalid action';end if;
end $function$;;
