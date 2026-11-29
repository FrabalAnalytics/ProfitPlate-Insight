-- Read-only controls and estimated exposure. No stock, prices or approvals are changed.
begin;
create function public.requisition_approval_attention(p_organisation_id uuid,p_page integer default 1) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare packet jsonb;begin
 if not private.pp_stock_read(p_organisation_id) or not(private.pp_stock_role(p_organisation_id,'ceo',null) or private.pp_stock_role(p_organisation_id,'restaurant_admin',null) or private.pp_operations_any(p_organisation_id) or exists(select 1 from public.organisation_memberships m join public.membership_roles r on r.organisation_id=m.organisation_id and r.membership_id=m.id where m.organisation_id=p_organisation_id and m.user_id=auth.uid() and m.status='active' and r.role_code='finance')) then raise exception 'Management requisition review access required.' using errcode='42501';end if;
 if p_page is null or p_page not between 1 and 100000 then raise exception 'Choose a valid approval page.' using errcode='22023';end if;
 with docs as materialized(select d.*,s.name source,t.name destination from public.stock_documents d join public.stock_locations s on s.organisation_id=d.organisation_id and s.id=d.source_id join public.stock_locations t on t.organisation_id=d.organisation_id and t.id=d.destination_id where d.organisation_id=p_organisation_id and d.kind in('TRANSFER','ISSUE') and d.state='REQUESTED' and d.created_by<>auth.uid() and private.pp_requisition_approver(p_organisation_id,d.id)),
 stats as(select count(*) n,count(*) filter(where created_at<statement_timestamp()-interval '24 hours') late from docs),paged as(select * from docs order by created_at,id limit 10 offset(p_page-1)*10)
 select jsonb_build_object('queues',(select case when n>0 then jsonb_build_array(jsonb_build_object('queue','REQUISITION_APPROVAL','count',n,'overdue',late)) else '[]'::jsonb end from stats),'total',(select n from stats),'records',coalesce((select jsonb_agg(jsonb_build_object('id',id,'queue','REQUISITION_APPROVAL','reference',reference,'state',state,'date',document_date,'since',created_at,'where',concat_ws(' -> ',source,destination),'description',note,'path','/workspace/requisitions','params',jsonb_build_object('document',id)) order by created_at,id) from paged),'[]'::jsonb),'refreshed_at',statement_timestamp()) into packet;
 return packet;
end $$;
revoke all on function public.requisition_approval_attention(uuid,integer) from public,anon;
grant execute on function public.requisition_approval_attention(uuid,integer) to authenticated;
alter function public.workspace_attention(uuid,text,integer) rename to pp_attention_before_direct_receiving;
alter function public.pp_attention_before_direct_receiving(uuid,text,integer) set schema private;
revoke all on function private.pp_attention_before_direct_receiving(uuid,text,integer) from public,anon,authenticated;
create function public.workspace_attention(p_organisation_id uuid,p_queue text default null,p_page integer default 1) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare packet jsonb;direct_packet jsonb;begin
 if p_queue='REQUISITION_APPROVAL' then return public.requisition_approval_attention(p_organisation_id,p_page);end if;
 packet:=private.pp_attention_before_direct_receiving(p_organisation_id,case when p_queue='DIRECT_RECEIVING' then null else p_queue end,p_page);
 with docs as materialized(select d.* from private.direct_receiving_documents d where d.organisation_id=p_organisation_id and d.state='DRAFT' and private.pp_direct_receiving_read(p_organisation_id,d.id)
 and(private.pp_receiving_price_write(p_organisation_id) or(private.pp_inventory_access(p_organisation_id,d.outlet_id) and d.created_by<>auth.uid() and d.price_by<>auth.uid()))),
 paged as(select * from docs order by created_at,id limit 10 offset(p_page-1)*10)
 select jsonb_build_object('count',(select count(*) from docs),'overdue',(select count(*) from docs where created_at<statement_timestamp()-interval '24 hours'),
 'records',coalesce((select jsonb_agg(jsonb_build_object('id',id,'queue','DIRECT_RECEIVING','reference',reference,'state','AWAITING_INVENTORY','date',document_date,'since',created_at,'where',payload->'header'->>'location_name','description',payload->'header'->>'supplier_name','path','/workspace/purchases/receipts/direct','params',jsonb_build_object('id',id)) order by created_at,id) from paged),'[]'::jsonb)) into direct_packet;
 if(direct_packet->>'count')::integer>0 then packet:=packet||jsonb_build_object('queues',(packet->'queues')||jsonb_build_array(jsonb_build_object('queue','DIRECT_RECEIVING','count',direct_packet->'count','overdue',direct_packet->'overdue')));end if;
 if p_queue='DIRECT_RECEIVING' then packet:=packet||jsonb_build_object('total',direct_packet->'count','records',direct_packet->'records');end if;
 return packet;
end $$;
revoke all on function public.workspace_attention(uuid,text,integer) from public,anon;
grant execute on function public.workspace_attention(uuid,text,integer) to authenticated;

-- Allocate the price premium embedded in a loss to its material inputs. Produced
-- SKUs follow their saved recipe version; unavailable allocation remains visible.
create function private.pp_loss_price_parts(org uuid,item uuid,amount numeric,source jsonb,day_at date,prices jsonb,path uuid[] default '{}') returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb:='{}';part jsonb;line jsonb;estimate jsonb;version_id uuid;yield_qty numeric;prior numeric;unit_cost numeric;delta numeric;incomplete boolean:=false;entry record;begin
 if amount<=0 or prices='{}'::jsonb then return jsonb_build_object('parts',result,'incomplete',false);end if;
 if item=any(path) or cardinality(path)>=20 then return jsonb_build_object('parts',result,'incomplete',true);end if;
 if source->>'basis'='RECIPE_DERIVED' then
  version_id:=nullif(source->>'recipe_version_id','')::uuid;
  select quantity into yield_qty from public.recipe_outputs where organisation_id=org and recipe_version_id=version_id;
  if version_id is null or yield_qty is null then return jsonb_build_object('parts',result,'incomplete',true);end if;
  begin estimate:=private.pp_recipe_cost(org,version_id,day_at,yield_qty,array_append(path,item));
  exception when sqlstate '22023' then return jsonb_build_object('parts',result,'incomplete',true);end;
  if estimate->>'cost_state'<>'ESTIMATED' or coalesce((estimate->>'batch_cost')::numeric,0)<=0 then return jsonb_build_object('parts',result,'incomplete',true);end if;
  for line in select value from jsonb_array_elements(estimate->'lines') loop
   part:=private.pp_loss_price_parts(org,(line->>'item_id')::uuid,amount*(line->>'batch_cost')::numeric/(estimate->>'batch_cost')::numeric,
    jsonb_build_object('unit_cost',line->>'unit_cost','basis',line->>'price_basis','recipe_version_id',line->>'cost_recipe_version_id'),day_at,prices,array_append(path,item));
   incomplete:=incomplete or(part->>'incomplete')::boolean;
   for entry in select * from jsonb_each_text(part->'parts') loop result:=jsonb_set(result,array[entry.key],to_jsonb(coalesce((result->>entry.key)::numeric,0)+entry.value::numeric));end loop;
  end loop;
 else
  if prices?item::text then
   prior:=(prices->item::text->>'prior_price')::numeric;unit_cost:=(source->>'unit_cost')::numeric;
   if unit_cost is null or unit_cost<=0 then incomplete:=true;
   else delta:=amount*greatest(unit_cost-prior,0)/unit_cost;result:=jsonb_build_object(item::text,least(amount,delta));end if;
  end if;
 end if;
 return jsonb_build_object('parts',result,'incomplete',incomplete);
end $$;
revoke all on function private.pp_loss_price_parts(uuid,uuid,numeric,jsonb,date,jsonb,uuid[]) from public,anon,authenticated;

create function public.executive_margin_exposure(p_organisation_id uuid,p_from date,p_to date,p_outlet_id uuid default null,p_page integer default 1) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare analysis jsonb;prices jsonb:='{}';premiums jsonb:='{}';records jsonb:='[]';r record;j jsonb;part jsonb;entry record;source jsonb;amount numeric;gross_prices numeric:=0;deduction numeric:=0;waste numeric:=0;production numeric:=0;shortages numeric:=0;unpriced integer:=0;unallocated integer:=0;unmatched integer:=0;currency text;incomplete boolean;price_count integer:=0;vendor_count integer:=0;missing_waste integer;pending_counts integer;pending_sales integer;begin
 if not private.pp_sales_read(p_organisation_id) then raise exception 'CEO, Finance, Operations Manager or Restaurant Administrator financial access required.' using errcode='42501';end if;
 if p_page is null or p_page not between 1 and 100000 then raise exception 'Choose a valid exposure page.' using errcode='22023';end if;
 -- Reuses the same period, currency, tenant and outlet checks as the price report.
 analysis:=public.purchase_price_analysis(p_organisation_id,p_from,p_to,p_outlet_id,null,null);currency:=analysis->>'currency';
 for j in select value from jsonb_array_elements(analysis->'materials') loop
  if j->>'prior_price' is null or (j->>'prior_price')::numeric<=0 then unmatched:=unmatched+1;end if;
  if coalesce((j->>'impact')::numeric,0)>0 and coalesce((j->>'prior_price')::numeric,0)>0 then
   prices:=prices||jsonb_build_object(j->>'item_id',jsonb_build_object('prior_price',j->>'prior_price','impact',j->>'impact'));gross_prices:=gross_prices+(j->>'impact')::numeric;price_count:=price_count+1;
  end if;
 end loop;
 select count(*) into vendor_count from jsonb_array_elements(analysis->'vendors')v where(v->>'inflation_percent')::numeric>0;

 -- Standalone waste is valued once from the immutable posting estimate.
 for r in select v.*,d.reference,d.document_date,d.source_id,s.name centre from private.waste_value_snapshots v join public.stock_documents d on d.organisation_id=v.organisation_id and d.id=v.document_id join public.stock_locations s on s.organisation_id=d.organisation_id and s.id=d.source_id
  where v.organisation_id=p_organisation_id and v.source='WASTE' and d.state='POSTED' and d.document_date between p_from and p_to and(p_outlet_id is null or s.outlet_id=p_outlet_id) and private.pp_stock_doc_read(p_organisation_id,d.id)
 loop
  amount:=case when r.price_source->>'currency_code'=currency then r.estimated_value end;incomplete:=false;part:=null;
  if amount is not null then part:=private.pp_loss_price_parts(p_organisation_id,r.item_id,amount,r.price_source,r.document_date,prices);incomplete:=(part->>'incomplete')::boolean;end if;
  if amount is null then unpriced:=unpriced+1;elsif incomplete then unallocated:=unallocated+1;else waste:=waste+amount;for entry in select * from jsonb_each_text(part->'parts') loop premiums:=jsonb_set(premiums,array[entry.key],to_jsonb(coalesce((premiums->>entry.key)::numeric,0)+entry.value::numeric));end loop;end if;
  records:=records||jsonb_build_array(jsonb_build_object('id',r.document_id::text||':'||r.item_id::text,'kind','WASTE','reference',r.reference,'date',r.document_date,'centre',r.centre,'site_id',r.source_id,'gross_value',amount::text,'included_value',case when not incomplete then amount::text end,'issue',case when amount is null then 'Cost unavailable' when incomplete then 'Price overlap needs a usable recipe cost' end,'path','/workspace/inventory/waste','params',jsonb_build_object('site',r.source_id,'from',r.document_date,'to',r.document_date)));
 end loop;

 -- Extra input cost relative to the standard cost of the actual usable output.
 -- This combines input overuse and output shortfalls, and already includes
 -- processing waste. Normal baseline yield loss is not counted again.
 for r in select b.*,d.reference,d.document_date,d.source_id,s.name centre,c.value costs from public.processing_batches b join public.stock_documents d on d.organisation_id=b.organisation_id and d.id=b.document_id join public.stock_locations s on s.organisation_id=d.organisation_id and s.id=d.source_id left join private.processing_batch_costs c on c.organisation_id=b.organisation_id and c.document_id=b.document_id
  where b.organisation_id=p_organisation_id and d.state='POSTED' and d.document_date between p_from and p_to and(p_outlet_id is null or s.outlet_id=p_outlet_id) and private.pp_stock_doc_read(p_organisation_id,d.id)
 loop
  amount:=null;incomplete:=false;part:=jsonb_build_object('parts','{}'::jsonb);
  if r.costs->>'currency'=currency and r.costs->>'batch_cost' is not null and(r.actual_output=0 or r.costs->>'standard_unit_cost' is not null) then amount:=greatest(0,(r.costs->>'batch_cost')::numeric-r.actual_output*coalesce((r.costs->>'standard_unit_cost')::numeric,0));end if;
  if amount>0 then
   for j in select value from jsonb_array_elements(r.costs->'lines') loop
    source:=private.pp_loss_price_parts(p_organisation_id,(j->>'item_id')::uuid,amount*(j->>'amount')::numeric/nullif((r.costs->>'batch_cost')::numeric,0),j->'source',r.document_date,prices);
    incomplete:=incomplete or(source->>'incomplete')::boolean;
    for entry in select * from jsonb_each_text(source->'parts') loop part:=jsonb_set(part,array['parts',entry.key],to_jsonb(coalesce((part->'parts'->>entry.key)::numeric,0)+entry.value::numeric));end loop;
   end loop;
  end if;
  if amount is null then unpriced:=unpriced+1;elsif incomplete then unallocated:=unallocated+1;else production:=production+amount;for entry in select * from jsonb_each_text(part->'parts') loop premiums:=jsonb_set(premiums,array[entry.key],to_jsonb(coalesce((premiums->>entry.key)::numeric,0)+entry.value::numeric));end loop;end if;
  if amount is null or amount>0 then records:=records||jsonb_build_array(jsonb_build_object('id',r.document_id,'kind','PRODUCTION','reference',r.reference,'date',r.document_date,'centre',r.centre,'site_id',r.source_id,'gross_value',amount::text,'included_value',case when not incomplete then amount::text end,'expected_output',r.expected_output::text,'actual_output',r.actual_output::text,'issue',case when amount is null then 'Batch or standard cost unavailable' when incomplete then 'Price overlap needs a usable recipe cost' end,'path','/workspace/inventory/processing','params',jsonb_build_object('site',r.source_id,'from',r.document_date,'to',r.document_date)));end if;
 end loop;

 -- Only shortages posted from reviewed weekly/monthly counts. Opening-balance
 -- corrections and positive count gains are not operational losses.
 for r in select l.id,l.document_id,l.item_id,-l.quantity quantity,c.count_date occurred_on,d.reference,l.location_id,s.name centre from public.stock_ledger l join public.stock_documents d on d.organisation_id=l.organisation_id and d.id=l.document_id join private.weekly_counts c on c.organisation_id=d.organisation_id and c.stock_document_id=d.id and c.state='POSTED' join public.stock_locations s on s.organisation_id=l.organisation_id and s.id=l.location_id
  where l.organisation_id=p_organisation_id and d.kind='COUNT' and d.state='POSTED' and d.output->>'weekly_count_id' is not null and l.quantity<0 and c.count_date between p_from and p_to and(p_outlet_id is null or s.outlet_id=p_outlet_id) and private.pp_stock_doc_read(p_organisation_id,d.id)
 loop
  source:=private.pp_effective_material_cost(p_organisation_id,r.item_id,r.occurred_on);amount:=case when source->>'currency_code'=currency then r.quantity*(source->>'unit_cost')::numeric end;incomplete:=false;part:=null;
  if amount is not null then part:=private.pp_loss_price_parts(p_organisation_id,r.item_id,amount,source,r.occurred_on,prices);incomplete:=(part->>'incomplete')::boolean;end if;
  if amount is null then unpriced:=unpriced+1;elsif incomplete then unallocated:=unallocated+1;else shortages:=shortages+amount;for entry in select * from jsonb_each_text(part->'parts') loop premiums:=jsonb_set(premiums,array[entry.key],to_jsonb(coalesce((premiums->>entry.key)::numeric,0)+entry.value::numeric));end loop;end if;
  records:=records||jsonb_build_array(jsonb_build_object('id','COUNT:'||r.id::text,'kind','COUNT','reference',r.reference,'date',r.occurred_on,'centre',r.centre,'site_id',r.location_id,'gross_value',amount::text,'included_value',case when not incomplete then amount::text end,'issue',case when amount is null then 'Material cost unavailable' when incomplete then 'Price overlap needs a usable recipe cost' end,'path','/workspace/inventory','params',jsonb_build_object('document',r.document_id)));
 end loop;
 for entry in select * from jsonb_each_text(premiums) loop deduction:=deduction+least(entry.value::numeric,coalesce((prices->entry.key->>'impact')::numeric,0));end loop;
 select count(*) into missing_waste from private.pp_waste_daily_rows(p_organisation_id,p_from,p_to,null)w join public.stock_locations s on s.organisation_id=p_organisation_id and s.id=w.site_id where w.expected and w.state not like 'COMPLETE_%' and w.state<>'CLOSED' and(p_outlet_id is null or s.outlet_id=p_outlet_id);
 select count(*) into pending_counts from private.weekly_counts c join public.stock_locations s on s.organisation_id=c.organisation_id and s.id=c.site_id where c.organisation_id=p_organisation_id and c.count_date between p_from and p_to and c.state not in('POSTED','REVIEWED') and(p_outlet_id is null or s.outlet_id=p_outlet_id) and private.pp_stock_site(p_organisation_id,s.id,'read');
 select count(*) into pending_sales from private.sales_stock_jobs j join public.sales_lines l on l.organisation_id=j.organisation_id and l.id=j.sale_line_id join public.sales_headers h on h.organisation_id=l.organisation_id and h.id=l.sale_id where j.organisation_id=p_organisation_id and j.state='PENDING' and h.sale_date between p_from and p_to and(p_outlet_id is null or h.location_id=p_outlet_id);
 return jsonb_build_object('from',p_from,'to',p_to,'currency',currency,'known_total',round(greatest(0,gross_prices-deduction)+waste+production+shortages,12)::text,'price_gross',round(gross_prices,12)::text,'overlap_removed',round(deduction,12)::text,'price_exposure',round(greatest(0,gross_prices-deduction),12)::text,'waste',round(waste,12)::text,'production',round(production,12)::text,'count_shortages',round(shortages,12)::text,
 'material_increases',price_count,'vendor_increases',vendor_count,'unpriced',unpriced,'unallocated',unallocated,'unbenchmarked_materials',unmatched,'currency_exclusions',analysis->'excluded_currency_lines','missing_waste_days',missing_waste,'pending_counts',pending_counts,'pending_sales',pending_sales,
 'partial',unpriced+unallocated+unmatched+missing_waste+pending_counts+pending_sales+(analysis->>'excluded_currency_lines')::integer>0,'source_records',jsonb_array_length(records),'sources_total',jsonb_array_length(records),'page',p_page,
 'sources',coalesce((select jsonb_agg(v order by v->>'date' desc,v->>'reference',v->>'id') from(select value v from jsonb_array_elements(records) order by value->>'date' desc,value->>'reference',value->>'id' limit 10 offset(p_page-1)*10)q),'[]'::jsonb),'as_of',statement_timestamp());
end $$;
revoke all on function public.executive_margin_exposure(uuid,date,date,uuid,integer) from public,anon;
grant execute on function public.executive_margin_exposure(uuid,date,date,uuid,integer) to authenticated;
notify pgrst,'reload schema';
commit;
