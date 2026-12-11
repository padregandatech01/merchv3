create function loxada_merch.refund_case_complete(p_case uuid) returns boolean language sql stable set search_path=pg_catalog as $$
 select exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.refund_operation o on o.proposal_id=p.id join loxada_merch.refund_confirmation cf on cf.operation_id=o.id where p.case_id=p_case and o.state='confirmed')
 and not exists(select 1 from loxada_merch.refund_proposal p left join loxada_merch.refund_operation o on o.proposal_id=p.id left join loxada_merch.refund_confirmation cf on cf.operation_id=o.id where p.case_id=p_case and p.state<>'withdrawn' and (o.state is distinct from 'confirmed' or cf.operation_id is null))
 and not exists(select 1 from loxada_merch.customer_return r left join loxada_merch.return_disposition d on d.return_id=r.id where r.case_id=p_case and r.state<>'declined' and (r.state<>'inspected' or d.return_id is null))
$$;
revoke all on function loxada_merch.refund_case_complete(uuid) from public,anon,authenticated,service_role;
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
  update loxada_merch.customer_case set updated_at=clock_timestamp(),state=case when state='awaiting_customer' and a.role='buyer' then 'investigating' else state end where id=c.id;
  return result;
 elsif p_action='update_case' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  target:=p_data->>'state';msg:=trim(p_data->>'message');
  if c.state='resolved' then raise exception 'case resolved';end if;
  if target not in ('investigating','awaiting_customer','escalated','resolved') then raise exception 'invalid state';end if;
  -- Financial and physical remedy execution is deliberately not represented by a status change.
  if target='resolved' and (c.reason in ('payment','missing','damaged','wrong_item') or c.state='escalated') and not loxada_merch.refund_case_complete(c.id) then raise exception 'independent remedy review required';end if;
  insert into loxada_merch.case_message(id,case_id,actor_id,body) values(k,c.id,a.id,msg);
  update loxada_merch.customer_case set state=target,updated_at=clock_timestamp() where id=c.id;return c.id;
 else raise exception 'invalid action';end if;
end $function$;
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
 select c.id,c.order_id,c.reason,c.description,c.state,c.created_at,c.updated_at,case when a.role='administrator' then loxada_merch.refund_case_complete(c.id) else false end can_resolve_refund,(select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=c.order_id) name,
 case when a.role='administrator' then ac.display_name end buyer,
 (select coalesce(jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name),'[]') from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=c.order_id) lines,
 (select o.state from loxada_merch.customer_order o where o.id=c.order_id) order_state,
 coalesce((select jsonb_agg((to_jsonb(rt)-'buyer_id'-'decision_by'-'received_by'-'inspected_by')||jsonb_build_object('disposition',(select to_jsonb(rd)-'recorded_by' from loxada_merch.return_disposition rd where rd.return_id=rt.id)) order by rt.requested_at) from loxada_merch.customer_return rt where rt.case_id=c.id),'[]') returns,
 coalesce((select jsonb_agg(jsonb_build_object('id',pr.id,'order_line_id',pr.order_line_id,'return_id',pr.return_id,'amount_minor',pr.amount_minor,'state',case when exists(select 1 from loxada_merch.refund_confirmation c where c.operation_id=(select id from loxada_merch.refund_operation where proposal_id=pr.id)) then 'classroom_refund_confirmed' when exists(select 1 from loxada_merch.refund_operation where proposal_id=pr.id) then 'refund_requested' when exists(select 1 from loxada_merch.refund_authority where proposal_id=pr.id and terminal is null) then 'authority_received' when exists(select 1 from loxada_merch.refund_assessment where proposal_id=pr.id and decision='recommend') and pr.state<>'withdrawn' then 'awaiting_hq' else pr.state end,'evidence',case when a.role='administrator' then pr.evidence end) order by pr.proposed_at) from loxada_merch.refund_proposal pr where pr.case_id=c.id),'[]') refund_proposals,
 coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'body',m.body,'sender',ma.role,'created_at',m.created_at) order by m.created_at) from loxada_merch.case_message m join loxada_merch.account ma on ma.id=m.actor_id where m.case_id=c.id),'[]') messages
 from loxada_merch.customer_case c join loxada_merch.account ac on ac.id=c.buyer_id

 where a.role='administrator' or c.buyer_id=a.id order by c.updated_at desc limit 100) x;
 return j;
end $function$;;
