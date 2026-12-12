-- Rollback-only catalog, media and specification fixtures; no actual supplier approval or upload.
begin;
do $test$
declare ad uuid;bu uuid;su uuid;p uuid;small_sku uuid;medium_sku uuid;hidden_sku uuid;other_p uuid;other_sku uuid;small_offer uuid;medium_offer uuid;mid uuid;k uuid:=gen_random_uuid();k2 uuid:=gen_random_uuid();r jsonb;j jsonb;denied boolean;sk uuid;
begin
 select id into strict ad from loxada_merch.account where role='administrator' and active limit 1;
 select id into strict bu from loxada_merch.account where role='buyer' and active limit 1;
 select id into strict su from loxada_merch.account where role='wholesale_supplier' and active limit 1;
 insert into loxada_merch.product(name,category,franchise,description,created_by) values('Rollback shirt','Apparel','Fixture franchise','Rollback product description',ad) returning id into p;
 insert into loxada_merch.sku(product_id,code,name,category,variant_label,size_label) values(p,'rollback-'||gen_random_uuid(),'Rollback shirt S','Apparel','Black','S') returning id into small_sku;
 insert into loxada_merch.sku(product_id,code,name,category,variant_label,size_label) values(p,'rollback-'||gen_random_uuid(),'Rollback shirt M','Apparel','Black','M') returning id into medium_sku;
 denied:=false;begin insert into loxada_merch.sku(product_id,code,name,category,variant_label,size_label) values(p,'rollback-'||gen_random_uuid(),'Duplicate','Apparel','Black','M');exception when unique_violation then denied:=true;end;if not denied then raise exception 'duplicate variant size allowed';end if;
 insert into loxada_merch.sku(product_id,code,name,category,variant_label,size_label) values(p,'rollback-'||gen_random_uuid(),'Rollback unpublished shirt','Apparel','White','L') returning id into hidden_sku;
 insert into loxada_merch.product(name,category,created_by) values('Rollback other','Apparel',ad) returning id into other_p;
 insert into loxada_merch.sku(product_id,code,name,category,variant_label) values(other_p,'rollback-'||gen_random_uuid(),'Rollback other','Apparel','Standard') returning id into other_sku;
 denied:=false;begin insert into loxada_merch.sku(product_id,code,name,category,variant_label) values(other_p,'rollback-'||gen_random_uuid(),'Duplicate','Apparel','Standard');exception when unique_violation then denied:=true;end;if not denied then raise exception 'duplicate unsized variant allowed';end if;
 foreach sk in array array[small_sku,medium_sku,other_sku] loop
  insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sk,'Rollback fixture','Rollback rights','Fixture version','PH',true,true,true,'Fixture only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',ad);
  mid:=gen_random_uuid();insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at) values(mid,sk,sk::text||'/'||mid::text||'.png','Rollback exact variant photo','image/png','Rollback media evidence',ad,clock_timestamp());
  insert into loxada_merch.stock(sku_id,on_hand) values(sk,2);
 end loop;
 insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(small_sku,10000,'PHP',clock_timestamp()-interval '1 minute') returning id into small_offer;
 insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(medium_sku,20000,'PHP',clock_timestamp()-interval '1 minute') returning id into medium_offer;
 insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(other_sku,30000,'PHP',clock_timestamp()-interval '1 minute');
 update loxada_merch.stock set on_hand=0 where sku_id=medium_sku;
 r:=jsonb_build_object('id',small_sku,'key',k,'specifications','Rollback cotton specification','measurements','Chest width: 45 cm','evidence','Private supplier reference');
 denied:=false;begin perform loxada_merch.record_product_specification(bu,r);exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'buyer edited specification';end if;
 if loxada_merch.record_product_specification(ad,r)<>k or loxada_merch.record_product_specification(ad,r)<>k then raise exception 'specification replay';end if;
 denied:=false;begin perform loxada_merch.record_product_specification(ad,r||jsonb_build_object('measurements','Changed'));exception when raise_exception then if sqlerrm='specification replay conflict' then denied:=true;else raise;end if;end;if not denied then raise exception 'changed replay accepted';end if;
 denied:=false;begin perform loxada_merch.record_product_specification(ad,r||jsonb_build_object('key',k2,'measurements','Chest width: 46 cm'));exception when raise_exception then if sqlerrm='specification changed; reload' then denied:=true;else raise;end if;end;if not denied then raise exception 'stale revision accepted';end if;
 perform loxada_merch.record_product_specification(ad,r||jsonb_build_object('key',k2,'revision',k,'measurements','Chest width: 46 cm'));
 if (select count(*) from loxada_merch.sku_specification where sku_id=small_sku)<>2 then raise exception 'history lost';end if;
 j:=loxada_merch.buyer_product_detail(bu,small_sku);
 if j->>'id' is distinct from p::text or j->'selected'->>'id' is distinct from small_sku::text or j->'selected'->>'offer_id' is distinct from small_offer::text or j->'selected'->>'unit_minor' is distinct from '10000' or j->'selected'->>'available' is distinct from 'true' or j->'selected'->'specification'->>'measurements' is distinct from 'Chest width: 46 cm' or j::text like '%Private supplier reference%' or jsonb_array_length(j->'variants')<>2 or j::text like '%on_hand%' then raise exception 'small detail projection mismatch: %',j;end if;
 j:=loxada_merch.buyer_product_detail(bu,medium_sku);
 if j->'selected'->>'id' is distinct from medium_sku::text or j->'selected'->>'unit_minor' is distinct from '20000' or j->'selected'->>'available' is distinct from 'false' or j->'selected'->'specification' is distinct from 'null'::jsonb then raise exception 'medium variant incorrectly substituted: %',j;end if;
 if loxada_merch.buyer_product_detail(bu,hidden_sku) is not null then raise exception 'unpublished variant exposed';end if;
 denied:=false;begin perform loxada_merch.buyer_product_detail(su,small_sku);exception when insufficient_privilege then denied:=true;end;if not denied then raise exception 'supplier buyer detail allowed';end if;
 perform loxada_merch.cart_command(bu,'set_cart',jsonb_build_object('id',small_offer,'quantity',2));
 if loxada_merch.buyer_product_detail(bu,small_sku)->'selected'->>'cart_quantity' is distinct from '2' or loxada_merch.buyer_product_detail(bu,medium_sku)->'selected'->'cart_quantity' is distinct from 'null'::jsonb then raise exception 'cart quantity crossed variant';end if;
 update loxada_merch.product_media set withdrawn_at=clock_timestamp() where sku_id=small_sku;
 if loxada_merch.buyer_product_detail(bu,small_sku) is not null or jsonb_array_length(loxada_merch.buyer_product_detail(bu,medium_sku)->'variants')<>1 then raise exception 'withdrawn media still exposed';end if;
end $test$;
select 'passed: exact variant price/availability/photos, reviewed specification version and replay, private provenance, cart scope, hidden/withdrawn variants, unique size and role denial' result;
rollback;