-- Supplier own accepted-output forecasting, not inferred production capacity.
create function loxada_merch.supplier_output_baseline(p_series numeric[]) returns jsonb language plpgsql immutable set search_path=pg_catalog as $$
declare i int;ma numeric:=0;na numeric:=0;forecast numeric;model text;
begin
 if coalesce(array_length(p_series,1),0)<>16 or array_lower(p_series,1)<>1 or exists(select 1 from unnest(p_series) v where v is null or v<0) or (select sum(v) from unnest(p_series[1:12])v)<=0 then return jsonb_build_object('limitation','Insufficient comparable accepted-output history.');end if;
 for i in 13..16 loop ma:=ma+abs(p_series[i]-(p_series[i-1]+p_series[i-2]+p_series[i-3]+p_series[i-4])/4);na:=na+abs(p_series[i]-p_series[i-1]);end loop;
 ma:=ma/4;na:=na/4;
 if ma<na then model:='four-week moving average';forecast:=(p_series[13]+p_series[14]+p_series[15]+p_series[16])/4;else model:='last-week naive';forecast:=p_series[16];end if;
 return jsonb_build_object('model',model,'forecast_units',round(forecast,2),'selected_mae',round(least(ma,na),2),'moving_average_mae',round(ma,2),'naive_mae',round(na,2),'training_weeks',12,'holdout_weeks',4);
end$$;
revoke all on function loxada_merch.supplier_output_baseline(numeric[]) from public,anon,authenticated,service_role;
create function public.merch_supplier_plan(p_sku uuid,p_start date,p_end date) returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;series numeric[];report jsonb;next_end timestamptz;stamp timestamptz:=clock_timestamp();today date;due_qty bigint;overdue bigint;unknown_qty bigint;forecast numeric;
begin
 a:=loxada_merch.workspace_actor();if a.role not in('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
 if not exists(select 1 from loxada_merch.supplier_commitment c where c.supplier_id=a.id and c.sku_id=p_sku) then raise exception 'not authorized' using errcode='42501';end if;
 today:=(stamp at time zone 'Asia/Manila')::date;
 if p_start is null or p_end is null or p_end-p_start<>111 or extract(isodow from p_start)<>1 or p_end>=today then return jsonb_build_object('limitation','Choose 16 complete Monday–Sunday weeks.');end if;
 if not exists(select 1 from loxada_merch.supplier_commitment c where c.supplier_id=a.id and c.sku_id=p_sku and c.bound_at<=p_start::timestamp at time zone 'Asia/Manila') then return jsonb_build_object('limitation','No binding supply history at the beginning of the selected interval.');end if;
 select array_agg(qty order by w) into series from (select w,coalesce(sum(r.quantity),0)::numeric qty from generate_series(0,15) w left join (select r.quantity,r.received_at from loxada_merch.receipt r join loxada_merch.supplier_commitment c on c.id=r.commitment_id where c.supplier_id=a.id and c.sku_id=p_sku)r on r.received_at>=(p_start+w*7)::timestamp at time zone 'Asia/Manila' and r.received_at<(p_start+(w+1)*7)::timestamp at time zone 'Asia/Manila' group by w)x;
 report:=loxada_merch.supplier_output_baseline(series)||jsonb_build_object('series',to_jsonb(series),'forecast_start',p_end+1,'forecast_end',p_end+7,'scope','own observed accepted output; not proven production capacity','observed_at',stamp);
 if report->>'forecast_units' is null then return report;end if;
 if today not between p_end+1 and p_end+7 then return report||jsonb_build_object('plan_limitation','Use the 16 weeks immediately before the current week for a current plan.');end if;
 next_end:=(p_end+8)::timestamp at time zone 'Asia/Manila';
 with remaining as (select greatest(0,c.quantity-coalesce((select sum(r.quantity) from loxada_merch.receipt r where r.commitment_id=c.id),0)) qty,case when q.lead_days>0 then c.bound_at+make_interval(days=>q.lead_days) end due_at from loxada_merch.supplier_commitment c left join loxada_merch.procurement_intent i on i.commitment_id=c.id left join loxada_merch.supplier_quote q on q.intent_id=i.id where c.supplier_id=a.id and c.sku_id=p_sku)
 select coalesce(sum(qty) filter(where due_at<next_end),0),coalesce(sum(qty) filter(where due_at<stamp),0),coalesce(sum(qty) filter(where due_at is null),0) into due_qty,overdue,unknown_qty from remaining;
 forecast:=(report->>'forecast_units')::numeric;
 return report||jsonb_build_object('plan',jsonb_build_object('due_units',due_qty,'overdue_units',overdue,'unknown_due_units',unknown_qty,'indicative_gap',greatest(0,due_qty-floor(forecast)),'action',case when overdue>0 or due_qty>forecast then 'Review outstanding commitments and agree a feasible delivery correction with Merchandise.' when unknown_qty>0 then 'Confirm missing contractual lead times before relying on the delivery plan.' else 'Review the current delivery schedule; no additional commitment is implied.' end,'limitation','Forecast covers a whole week, while outstanding quantity is current; it is an indicative review signal, not a capacity promise or binding reschedule.'));
end$$;
revoke all on function public.merch_supplier_plan(uuid,date,date) from public,anon,service_role;
grant execute on function public.merch_supplier_plan(uuid,date,date) to authenticated;;
