begin;
do $$
declare r jsonb;
begin
 r:=loxada_merch.supplier_output_baseline(array_fill(10::numeric,array[16]));
 if (r->>'forecast_units')::numeric<>10 or (r->>'selected_mae')::numeric<>0 or r->>'training_weeks'<>'12' then raise exception 'baseline failure';end if;
 r:=loxada_merch.supplier_output_baseline(array_fill(0::numeric,array[16]));
 if r->>'limitation' is null then raise exception 'zero history forecast';end if;
 r:=loxada_merch.supplier_output_baseline(array_fill(10::numeric,array[15]));
 if r->>'limitation' is null then raise exception 'short history forecast';end if;
end$$;
select 'passed: chronological 16-week supplier baseline and insufficient-history gate' result;
rollback;