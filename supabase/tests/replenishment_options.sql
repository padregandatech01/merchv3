begin;
do $$
declare r jsonb;
begin
 r:=loxada_merch.replenishment_options(20,14,5,10,5,6,60,1000,jsonb_build_array(jsonb_build_object('id','small','label','Limited','available_minor','20000'),jsonb_build_object('id','wide','label','Larger','available_minor','60000')));
 if r->>'target_units'<>'45' or r->>'gap_units'<>'30' or r->'options'->0->>'quantity'<>'18' or r->'options'->0->>'unmet_units'<>'12' or r->'options'->1->>'quantity'<>'30' then raise exception 'replenishment constraint failure: %',r;end if;
 r:=loxada_merch.replenishment_options(2,7,0,20,0,6,60,1000,'[{"id":"a","label":"Budget","available_minor":"100000"}]');
 if r->'options'->0->>'quantity'<>'0' then raise exception 'unnecessary reorder';end if;
end$$;
select 'passed: lead demand, safety buffer, available/incoming, pack and independent budget caps; zero gap orders nothing' result;
rollback;