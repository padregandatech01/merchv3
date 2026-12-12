begin;
do $$
declare a record;b record;s uuid;i integer;page jsonb;cursor jsonb;first_id text;
begin
 select ac.auth_id,ss.id sid into strict a from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='administrator';
 select ac.auth_id,ss.id sid into strict b from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='buyer';
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 -- Catalog-only rollback fixtures; no persistent inventory or sale.
 for i in 1..205 loop
 with pp as (insert into loxada_merch.product(name,category,description,created_by) values('Catalog fixture '||lpad(i::text,3,'0'),case when i=205 then 'Target category' else 'Common category' end,case when i=205 then 'Distinct target phrase' else 'Other entry' end,(select id from loxada_merch.account where role='administrator' limit 1)) returning id) insert into loxada_merch.sku(product_id,variant_label,code,name,category,description,rights_reference) select id,'Standard','rollback-'||gen_random_uuid(),'Catalog fixture '||lpad(i::text,3,'0'),case when i=205 then 'Target category' else 'Common category' end,case when i=205 then 'Distinct target phrase' else 'Other entry' end,'rollback fixture' from pp returning id into s;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),s,'Rollback fixture only','Rollback-only rights evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',(select id from loxada_merch.account where role='administrator' limit 1));
 insert into loxada_merch.stock(sku_id,on_hand) values(s,1);
 perform public.merch_command('record_product_specification',jsonb_build_object('id',s,'key',gen_random_uuid(),'specifications','Catalog fixture reviewed variant','measurements','Standard size','evidence','Rollback-only reviewed specification'));
 -- SQL-only reviewed media fixture; rolled back; not a real upload or storage-byte assertion.
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at)
 select mid,s,s::text||'/'||mid::text||'.png','SQL fixture','image/png','Rollback-only media readiness fixture',(select id from loxada_merch.account where role='administrator' limit 1),clock_timestamp() from (select gen_random_uuid() mid) f;
 insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(s,case when i=205 then 25000 else 10000 end,'PHP',clock_timestamp()-interval '1 second');
 end loop;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 page:=public.merch_catalog('distinct target','Target category',20000,30000,null);
 if jsonb_array_length(page->'rows')<>1 or page->'rows'->0->>'name'<>'Catalog fixture 205' then raise exception 'combined search beyond initial 200 failed';end if;
 if jsonb_array_length(public.merch_catalog('distinct target','Common category',20000,30000,null)->'rows')<>0 then raise exception 'same SKU filter failed';end if;
 page:=public.merch_catalog('','',null,null,null);cursor:=page->'next';first_id:=page->'rows'->0->>'id';
 if jsonb_array_length(page->'rows')<>24 or cursor is null then raise exception 'pagination failed';end if;
 page:=public.merch_catalog('','',null,null,cursor);
 if jsonb_array_length(page->'rows')<>24 or page->'rows'->0->>'id'=first_id then raise exception 'keyset failed';end if;
 begin perform public.merch_catalog('changed','',null,null,cursor);raise exception 'cursor unexpectedly accepted';exception when raise_exception then if sqlerrm<>'invalid cursor' then raise;end if;end;
end$$;
select 'passed: search beyond 200, combined category/price/text, keyset pagination and scoped cursor' result;
rollback;