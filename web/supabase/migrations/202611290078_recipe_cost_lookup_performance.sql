-- Evaluate each recipe material's cost once. Preserve all dated costs, access
-- checks, output fields, recursion guards and calculation precision.
-- No stock, master records, saved costs or report history are changed.
begin;
do $migration$
declare definition text; marker text; lookup text;
begin
 definition:=replace(pg_get_functiondef('private.pp_recipe_cost(uuid,uuid,date,numeric,uuid[])'::regprocedure),chr(13),'');
 if position('material_costs as materialized' in definition)>0 then return;end if;
 marker:=$old$ ), priced as (
  select t.*,u.code as unit_code$old$;
 lookup:='private.pp_effective_material_cost(p_organisation_id,t.item_id,p_as_of,p_material_path)';
 if position(marker in definition)=0 or position('from totals t join public.units_of_measure' in definition)=0
    or position('cross join lateral(select '||lookup||' value)p' in definition)=0 then
  raise exception 'Recipe cost foundation differs. Apply migrations through 077 before update 078.';
 end if;
 definition:=replace(definition,marker,$new$ ), material_costs as materialized (
  select t.*,private.pp_effective_material_cost(p_organisation_id,t.item_id,p_as_of,p_material_path) material_cost
  from totals t
 ), priced as (
  select t.*,u.code as unit_code$new$);
 definition:=replace(definition,'from totals t join public.units_of_measure','from material_costs t join public.units_of_measure');
 definition:=replace(definition,'cross join lateral(select '||lookup||' value)p','cross join lateral(select t.material_cost value)p');
 execute definition;
end $migration$;
notify pgrst,'reload schema';
commit;
