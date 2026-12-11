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
 (select o.state from loxada_merch.customer_order o where o.id=c.order_id) order_state,(select loxada_merch.customer_terms_view(o.customer_terms_id) from loxada_merch.customer_order o where o.id=c.order_id) customer_terms,
 loxada_merch.replacement_case_ready(c.id) replacement_case_ready,coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'return_id',r.return_id,'quantity',r.quantity,'state',r.state,'name',s.name,'policy_evidence',case when a.role='administrator' then r.policy_evidence end,'received_quantity',coalesce((select max(received_quantity) from loxada_merch.replacement_receipt ro where ro.replacement_id=r.id),0)) order by r.proposed_at) from loxada_merch.replacement r join loxada_merch.sku s on s.id=r.sku_id where r.case_id=c.id),'[]') replacements,
 coalesce((select jsonb_agg((to_jsonb(rt)-'buyer_id'-'decision_by'-'received_by'-'inspected_by')||jsonb_build_object('replacement_eligible',a.role='administrator' and c.reason in('damaged','wrong_item') and c.state<>'resolved' and rt.state='inspected' and rt.eligible_quantity>0 and exists(select 1 from loxada_merch.return_disposition rd where rd.return_id=rt.id) and exists(select 1 from loxada_merch.customer_order o where o.id=c.order_id and o.customer_terms_id is not null and o.state in('delivered','partially_delivered')) and not loxada_merch.active_replacement_for_line(rt.order_line_id) and not exists(select 1 from loxada_merch.refund_proposal pr where pr.order_line_id=rt.order_line_id and (pr.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=pr.id))),'disposition',(select to_jsonb(rd)-'recorded_by' from loxada_merch.return_disposition rd where rd.return_id=rt.id)) order by rt.requested_at) from loxada_merch.customer_return rt where rt.case_id=c.id),'[]') returns,
 coalesce((select jsonb_agg(jsonb_build_object('id',pr.id,'order_line_id',pr.order_line_id,'return_id',pr.return_id,'amount_minor',pr.amount_minor,'state',case when exists(select 1 from loxada_merch.refund_confirmation c where c.operation_id=(select id from loxada_merch.refund_operation where proposal_id=pr.id)) then 'classroom_refund_confirmed' when exists(select 1 from loxada_merch.refund_operation where proposal_id=pr.id) then 'refund_requested' when exists(select 1 from loxada_merch.refund_authority where proposal_id=pr.id and terminal is null) then 'authority_received' when exists(select 1 from loxada_merch.refund_assessment where proposal_id=pr.id and decision='recommend') and pr.state<>'withdrawn' then 'awaiting_hq' else pr.state end,'evidence',case when a.role='administrator' then pr.evidence end) order by pr.proposed_at) from loxada_merch.refund_proposal pr where pr.case_id=c.id),'[]') refund_proposals,
 coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'body',m.body,'sender',ma.role,'created_at',m.created_at) order by m.created_at) from loxada_merch.case_message m join loxada_merch.account ma on ma.id=m.actor_id where m.case_id=c.id),'[]') messages
 from loxada_merch.customer_case c join loxada_merch.account ac on ac.id=c.buyer_id

 where a.role='administrator' or c.buyer_id=a.id order by c.updated_at desc limit 100) x;
 return j;
end $function$;
CREATE OR REPLACE FUNCTION public.merch_replacement_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;c loxada_merch.customer_case;o loxada_merch.customer_order;l loxada_merch.order_line;rt loxada_merch.customer_return;r loxada_merch.replacement;step loxada_merch.replacement_step;obs loxada_merch.replacement_receipt;k uuid;ck uuid;ev text;qty bigint;target text;prior bigint;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in('administrator','buyer') or jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>6000 then raise exception 'not authorized or invalid' using errcode='42501';end if;
 ev:=trim(p_data->>'evidence');k:=(p_data->>'key')::uuid;
 if p_action='propose_replacement' then
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select case_id into strict ck from loxada_merch.customer_return where id=(p_data->>'id')::uuid;
 elsif p_action='resolve_replacement_case' then ck:=(p_data->>'id')::uuid;
 else select case_id into strict ck from loxada_merch.replacement where id=(p_data->>'id')::uuid;end if;
 select * into strict c from loxada_merch.customer_case where id=ck and (a.role='administrator' or buyer_id=a.id) for update;
 select * into strict o from loxada_merch.customer_order where id=c.order_id for update;
 if p_action='resolve_replacement_case' then
 if a.role<>'buyer' then raise exception 'buyer acknowledgement required' using errcode='42501';end if;
 if exists(select 1 from loxada_merch.replacement_case_resolution where case_id=c.id and buyer_id=a.id) then return c.id;end if;
 if c.state='resolved' or not loxada_merch.replacement_case_ready(c.id) then raise exception 'replacement obligations remain';end if;
 insert into loxada_merch.replacement_case_resolution(case_id,buyer_id) values(c.id,a.id);
 update loxada_merch.customer_case set state='resolved',updated_at=clock_timestamp() where id=c.id;return c.id;
 elsif p_action='propose_replacement' then
 select * into strict rt from loxada_merch.customer_return where id=(p_data->>'id')::uuid and case_id=c.id for update;
 select * into strict l from loxada_merch.order_line where id=rt.order_line_id and order_id=o.id for update;
 qty:=(p_data->>'quantity')::bigint;
 select * into r from loxada_merch.replacement where id=k;
 if found then if (r.return_id,r.quantity,r.policy_evidence,r.proposed_by) is distinct from (rt.id,qty,ev,a.id) then raise exception 'replacement replay conflict';end if;return k;end if;
 if k is null or c.state='resolved' or c.reason not in('damaged','wrong_item') or o.state not in('delivered','partially_delivered') or o.customer_terms_id is null or rt.state<>'inspected' or qty is null or qty<=0 or qty<>rt.eligible_quantity or coalesce(length(ev),0) not between 1 and 500 or not exists(select 1 from loxada_merch.return_disposition where return_id=rt.id) then raise exception 'review actual accepted terms and inspected return scope';end if;
 if loxada_merch.active_replacement_for_line(l.id) or exists(select 1 from loxada_merch.refund_proposal pr where pr.order_line_id=l.id and (pr.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=pr.id))) then raise exception 'line already has financial or replacement remedy';end if;
 insert into loxada_merch.replacement(id,return_id,case_id,order_line_id,terms_id,sku_id,quantity,state,policy_evidence,proposed_by) values(k,rt.id,c.id,l.id,o.customer_terms_id,l.sku_id,qty,'offered',ev,a.id);
 update loxada_merch.customer_case set state='awaiting_customer',updated_at=clock_timestamp() where id=c.id;return k;
 end if;
 select * into strict r from loxada_merch.replacement where id=(p_data->>'id')::uuid and case_id=c.id for update;
 if p_action='record_replacement_receipt' then
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 qty:=(p_data->>'quantity')::bigint;
 select * into obs from loxada_merch.replacement_receipt where id=k;
 if found then if (obs.replacement_id,obs.received_quantity,obs.evidence,obs.recorded_by) is distinct from (r.id,qty,ev,a.id) then raise exception 'receipt replay conflict';end if;return r.id;end if;
 select coalesce(max(received_quantity),0) into prior from loxada_merch.replacement_receipt where replacement_id=r.id;
 if c.state='resolved' or r.state<>'dispatched' or k is null or qty is null or qty<prior or qty>r.quantity or coalesce(length(ev),0) not between 1 and 500 then raise exception 'actual cumulative replacement receipt required';end if;
 insert into loxada_merch.replacement_receipt(id,replacement_id,received_quantity,evidence,recorded_by) values(k,r.id,qty,ev,a.id);
 if qty=r.quantity then update loxada_merch.replacement set state='delivered' where id=r.id;end if;
 update loxada_merch.customer_case set state=case when qty=r.quantity then 'awaiting_customer' else 'investigating' end,updated_at=clock_timestamp() where id=c.id;return r.id;
 end if;
 if p_action in('accept','decline') then if a.role<>'buyer' then raise exception 'buyer decision required' using errcode='42501';end if;
 else if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;end if;
 qty:=case when p_action in('pick','pack') then (p_data->>'quantity')::bigint else r.quantity end;
 if qty is distinct from r.quantity or coalesce(length(ev),0) not between 1 and 500 then raise exception 'exact replacement quantity and evidence required';end if;
 select * into step from loxada_merch.replacement_step where replacement_id=r.id and action=p_action;
 if found then if (step.actor_id,step.evidence,step.quantity) is distinct from (a.id,ev,qty) then raise exception 'replacement step replay conflict';end if;return r.id;end if;
 if c.state='resolved' then raise exception 'case closed';end if;
 if p_action='accept' and r.state='offered' then target:='accepted';
 elsif p_action='decline' and r.state='offered' then target:='declined';
 elsif p_action='allocate' and r.state='accepted' then
 perform loxada_merch.require_distribution(r.sku_id);
 if loxada_merch.stock_count_hold(r.sku_id) then raise exception 'stock discrepancy';end if;
 update loxada_merch.stock set allocated=allocated+r.quantity where sku_id=r.sku_id and on_hand-reserved-allocated>=r.quantity;
 if not found then raise exception 'replacement stock unavailable';end if;target:='allocated';
 elsif p_action='pick' and r.state='allocated' then
 perform 1 from loxada_merch.sku where id=r.sku_id for update;
 if loxada_merch.stock_count_hold(r.sku_id) then raise exception 'stock discrepancy';end if;target:='picked';
 elsif p_action='pack' and r.state='picked' then
 perform 1 from loxada_merch.sku where id=r.sku_id for update;
 if loxada_merch.stock_count_hold(r.sku_id) then raise exception 'stock discrepancy';end if;target:='packed';
 elsif p_action='dispatch' and r.state='packed' then
 perform loxada_merch.require_distribution(r.sku_id);
 if loxada_merch.stock_count_hold(r.sku_id) then raise exception 'stock discrepancy';end if;
 update loxada_merch.stock set allocated=allocated-r.quantity,on_hand=on_hand-r.quantity where sku_id=r.sku_id and allocated>=r.quantity;
 if not found then raise exception 'replacement allocation missing';end if;
 insert into loxada_merch.stock_movement(sku_id,replacement_id,delta) values(r.sku_id,r.id,-r.quantity);target:='dispatched';
 elsif p_action='cancel' and r.state in('offered','accepted','allocated','picked','packed') then
 if r.state in('allocated','picked','packed') then
 perform 1 from loxada_merch.sku where id=r.sku_id for update;
 update loxada_merch.stock set allocated=allocated-r.quantity where sku_id=r.sku_id and allocated>=r.quantity;if not found then raise exception 'replacement allocation missing';end if;end if;
 target:='cancelled';
 else raise exception 'replacement step not eligible';end if;
 insert into loxada_merch.replacement_step(replacement_id,action,actor_id,evidence,quantity) values(r.id,p_action,a.id,ev,qty);
 update loxada_merch.replacement set state=target where id=r.id;
 update loxada_merch.customer_case set state='investigating',updated_at=clock_timestamp() where id=c.id;return r.id;
end$function$;;
