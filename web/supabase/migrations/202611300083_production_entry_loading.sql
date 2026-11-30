-- Production entry must not depend on unrelated movement documents or alerts.
-- Read only: no existing stock, production dates or permissions are changed.
begin;
create function public.production_entry_setup(p_organisation_id uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare setup jsonb; sites jsonb; materials jsonb; balances jsonb;
begin
 if not private.pp_stock_read(p_organisation_id) then
  raise exception 'Stock access required.' using errcode='42501';
 end if;
 setup:=public.processing_setup(p_organisation_id);
 select coalesce(jsonb_agg(to_jsonb(s)||jsonb_build_object(
  'read',true,'request',private.pp_stock_site(p_organisation_id,s.id,'request'),
  'inventory',private.pp_stock_site(p_organisation_id,s.id,'inventory'),
  'dispatch',private.pp_stock_site(p_organisation_id,s.id,'dispatch'),
  'receive',private.pp_stock_site(p_organisation_id,s.id,'receive')) order by s.name,s.id),'[]'::jsonb)
 into sites from public.stock_locations s where s.organisation_id=p_organisation_id
 and s.is_active and s.processing_enabled and private.pp_stock_site(p_organisation_id,s.id,'read');

 select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'name',i.name,'code',i.code,
  'unit',u.code,'item_type',i.item_type,'centre_ids',a.ids) order by i.name,i.id),'[]'::jsonb)
 into materials from public.items i join public.units_of_measure u
 on u.organisation_id=i.organisation_id and u.id=i.base_uom_id
 cross join lateral(select coalesce(jsonb_agg(s->'id'),'[]'::jsonb) ids
  from jsonb_array_elements(sites)s where private.pp_centre_material(p_organisation_id,(s->>'id')::uuid,i.id))a
 where i.organisation_id=p_organisation_id and i.is_active and i.stock_tracked and jsonb_array_length(a.ids)>0;

 select coalesce(jsonb_agg(jsonb_build_object('location_id',q.location_id,'item_id',q.item_id,
  'quantity',q.quantity::text,'reserved',r.quantity::text,'available',(q.quantity-r.quantity)::text)
  order by q.location_id,q.item_id),'[]'::jsonb) into balances
 from (select e.location_id,e.item_id,sum(e.quantity) quantity from public.stock_ledger e
  join jsonb_array_elements(sites)s on (s->>'id')::uuid=e.location_id
  join jsonb_array_elements(materials)i on (i->>'id')::uuid=e.item_id
  where e.organisation_id=p_organisation_id
  and private.pp_centre_material(p_organisation_id,e.location_id,e.item_id)
  group by e.location_id,e.item_id)q
 cross join lateral(select private.pp_stock_reserved(p_organisation_id,q.location_id,q.item_id) quantity)r;

 return jsonb_build_object('processing',setup,'manage',private.pp_stock_manager(p_organisation_id),
  'locations',sites,'items',materials,'balances',balances,'routes','[]'::jsonb,'outlets','[]'::jsonb,
  'suppliers','[]'::jsonb,'recipes','[]'::jsonb,'grns','[]'::jsonb,'documents','[]'::jsonb,
  'ledger','[]'::jsonb,'total',0);
end $$;
revoke all on function public.production_entry_setup(uuid) from public,anon;
grant execute on function public.production_entry_setup(uuid) to authenticated;
notify pgrst,'reload schema';
commit;
