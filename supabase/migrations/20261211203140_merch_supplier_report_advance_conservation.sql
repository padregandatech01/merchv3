CREATE OR REPLACE FUNCTION public.merch_supplier_performance(p_start date, p_end date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare actor loxada_merch.account;from_at timestamptz;until_at timestamptz;now_at timestamptz:=clock_timestamp();mid_at timestamptz;days int;data jsonb;
begin
 actor:=loxada_merch.workspace_actor();
 if actor.role not in('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
 if p_start is null or p_end is null or p_end<p_start or p_end-p_start>1096 or p_end>(now_at at time zone 'Asia/Manila')::date then raise exception 'invalid period';end if;
 from_at:=p_start::timestamp at time zone 'Asia/Manila';until_at:=(p_end+1)::timestamp at time zone 'Asia/Manila';days:=p_end-p_start+1;
 if days>=14 and days%2=0 and until_at<=now_at then mid_at:=(p_start+days/2)::timestamp at time zone 'Asia/Manila';end if;
 with commitments as (
 select c.id,c.sku_id,c.quantity,c.bound_at,case when q.lead_days>0 then c.bound_at+make_interval(days=>q.lead_days) end due_at
 from loxada_merch.supplier_commitment c left join loxada_merch.procurement_intent i on i.commitment_id=c.id left join loxada_merch.supplier_quote q on q.intent_id=i.id where c.supplier_id=actor.id
 ), fulfillment as (
 select c.*,coalesce(sum(r.quantity) filter(where r.received_at<=now_at),0) accepted_now,
 coalesce(sum(r.quantity) filter(where r.received_at>=from_at and r.received_at<until_at),0) accepted_period,
 coalesce(sum(r.quantity) filter(where r.received_at<=c.due_at),0) accepted_by_due,
 coalesce(sum(r.quantity) filter(where r.received_at>=from_at and r.received_at<mid_at),0) earlier,
 coalesce(sum(r.quantity) filter(where r.received_at>=mid_at and r.received_at<until_at),0) later
 from commitments c left join loxada_merch.receipt r on r.commitment_id=c.id group by c.id,c.sku_id,c.quantity,c.bound_at,c.due_at
 ), skus as (
 select f.sku_id,s.code,s.name,
 coalesce(sum(f.quantity) filter(where f.bound_at>=from_at and f.bound_at<until_at),0) committed_units,sum(f.accepted_period) accepted_units,
 coalesce(sum(f.quantity) filter(where f.due_at>=from_at and f.due_at<until_at and f.due_at<=now_at),0) due_units,
 coalesce(sum(f.accepted_by_due) filter(where f.due_at>=from_at and f.due_at<until_at and f.due_at<=now_at),0) on_time_units,
 count(*) filter(where f.due_at is null) unknown_due_commitments,
 sum(greatest(0,f.quantity-f.accepted_now)) outstanding_units,
 coalesce(sum(greatest(0,f.quantity-f.accepted_now)) filter(where f.due_at<=now_at),0) overdue_units,
 case when mid_at is not null then sum(f.earlier) end earlier_units,case when mid_at is not null then sum(f.later) end later_units
 from fulfillment f join loxada_merch.sku s on s.id=f.sku_id group by f.sku_id,s.code,s.name
 ), pay as (
 select b.id,b.amount_minor,b.recognized_at,b.due_on,coalesce(st.confirmed_at,bl.confirmed_at) confirmed_at,coalesce(bl.cash_minor,st.amount_minor,0) cash_minor,coalesce(bl.advance_minor,0) applied_advance_minor,inv.id invoice_id
 from loxada_merch.supplier_payable b left join loxada_merch.supplier_settlement st on st.payable_id=b.id left join loxada_merch.supplier_balance bl on bl.payable_id=b.id left join loxada_merch.supplier_invoice inv on inv.payable_id=b.id where b.supplier_id=actor.id
 )
 select jsonb_build_object('scope','own supplier operational records','start',p_start,'end',p_end,'observed_at',now_at,'comparison_midpoint',mid_at,
 'skus',coalesce((select jsonb_agg(to_jsonb(s) order by name,sku_id) from (select * from skus order by name,sku_id limit 501)s),'[]'),
 'settlement',(select jsonb_build_object('recognized_minor',coalesce(sum(amount_minor) filter(where recognized_at>=from_at and recognized_at<until_at),0),'settled_minor',coalesce(sum(amount_minor) filter(where confirmed_at>=from_at and confirmed_at<until_at),0),'residual_cash_minor',coalesce(sum(cash_minor) filter(where confirmed_at>=from_at and confirmed_at<until_at),0),'advance_applied_minor',coalesce(sum(applied_advance_minor) filter(where confirmed_at>=from_at and confirmed_at<until_at),0),'advance_paid_minor',(select coalesce(sum(sa.amount_minor),0) from loxada_merch.supplier_advance sa where sa.supplier_id=actor.id and sa.confirmed_at>=from_at and sa.confirmed_at<until_at),'advance_unapplied_minor',(select coalesce(sum(loxada_merch.advance_remaining(sa.commitment_id)),0) from loxada_merch.supplier_advance sa where sa.supplier_id=actor.id and sa.confirmed_at is not null),'unsettled_minor',coalesce(sum(amount_minor) filter(where confirmed_at is null),0),'overdue_minor',coalesce(sum(amount_minor) filter(where confirmed_at is null and due_on<(now_at at time zone 'Asia/Manila')::date),0),'awaiting_invoice_count',count(*) filter(where confirmed_at is null and invoice_id is null)) from pay)) into data;
 if jsonb_array_length(data->'skus')>500 then raise exception 'supplier scope too large for one report';end if;
 return data;
end$function$;;
