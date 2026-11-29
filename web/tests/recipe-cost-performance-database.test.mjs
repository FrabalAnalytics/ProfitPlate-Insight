import {test} from 'node:test';import assert from 'node:assert/strict';import {readFile,readdir} from 'node:fs/promises';import {randomUUID} from 'node:crypto';import {PGlite} from './helpers/active-restaurant-db.mjs';

test('recipe estimates calculate each material price once without changing financial results',async t=>{
 const db=new PGlite(),owner=randomUUID(),other=randomUUID();
 const scalar=async(q,a=[])=>Object.values((await db.query(q,a)).rows[0])[0];
 const login=async id=>{await db.exec('reset role');await db.query("select set_config('request.jwt.claim.sub',$1,false)",[id]);await db.exec('set role authenticated');};
 try{
  await db.exec("create role anon;create role authenticated;create schema auth;create table auth.users(id uuid primary key,email_confirmed_at timestamptz,email text);create function auth.uid() returns uuid language sql stable as $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;grant usage on schema public,auth to authenticated,anon;grant execute on function auth.uid() to authenticated,anon;");
  for(const id of [owner,other])await db.query('insert into auth.users values($1,now(),$2)',[id,id+'@example.test']);
  const migrations=(await readdir(new URL('../supabase/migrations/',import.meta.url))).filter(n=>n.endsWith('.sql')).sort();
  for(const n of migrations.filter(n=>n<'202611290078'))await db.exec(await readFile(new URL('../supabase/migrations/'+n,import.meta.url),'utf8'));
  await login(owner);await scalar("select public.save_restaurant_setup('Performance fixture','QSR','NG','NGN','Brand','Outlet','Africa/Lagos','',3)");const org=await scalar('select public.complete_restaurant_setup()');const kg=await scalar("select id from public.units_of_measure where organisation_id=$1 and code='KG'",[org]);
  const material=async(code,type='RAW',supply='PURCHASED')=>scalar('select public.save_material_setup($1,$2)',[org,{code,name:code,item_type:type,base_uom_id:kg,stock_tracked:true,is_active:true,supply_class:supply}]);
  const raw=await material('RAW'),oil=await material('OIL'),output=await material('PREPARED','SEMI_FINISHED','PROCESSED');
  const rows=[{action:'CREATE',recipe_code:'PREP',recipe_name:'Prepared',recipe_type:'SUB_RECIPE',yield_quantity:'10',yield_unit:'KG',effective_from:'2020-01-01',notes:'',component_kind:'ITEM',component_code:'RAW',component_version:'',component_quantity:'5',component_unit:'KG'},{action:'CREATE',recipe_code:'FINAL',recipe_name:'Final recipe',recipe_type:'FINAL',yield_quantity:'1',yield_unit:'KG',effective_from:'2020-01-01',notes:'',component_kind:'ITEM',component_code:'PREPARED',component_version:'',component_quantity:'0.5',component_unit:'KG'},{action:'CREATE',recipe_code:'FINAL',recipe_name:'Final recipe',recipe_type:'FINAL',yield_quantity:'1',yield_unit:'KG',effective_from:'2020-01-01',notes:'',component_kind:'ITEM',component_code:'OIL',component_version:'',component_quantity:'0.1',component_unit:'KG'}];
  const plan=await scalar("select public.preview_master_import($1,'RECIPE',null,$2)",[org,rows]);assert.equal(plan.valid,true,JSON.stringify(plan));await scalar("select public.post_master_import($1,'RECIPE',null,$2,$3,$4)",[org,randomUUID(),rows,plan]);
  const version=async code=>scalar('select v.id from public.recipe_versions v join public.recipes r on r.organisation_id=v.organisation_id and r.id=v.recipe_id where r.organisation_id=$1 and r.code=$2',[org,code]);const prep=await version('PREP'),final=await version('FINAL');
  await scalar("select public.save_stock_configuration($1,'BINDING',$2)",[org,{recipe_version_id:prep,item_id:output}]);
  const price=async(code,total)=>{const rows=[{material_code:code,quantity:'1',unit_code:'KG',total_price:total,price_date:'2020-01-01',source_note:'Verified'}],preview=await scalar('select public.preview_material_reference_prices($1,$2)',[org,rows]);return scalar("select public.save_material_reference_prices($1,$2,'MANUAL',$3,$4)",[org,randomUUID(),rows,preview]);};
  await price('RAW','100');await price('OIL','200');
  const estimate=()=>scalar("select public.recipe_reference_cost_estimate($1,$2,'2020-01-02',1)",[org,final]);
  // Test-only sequence counts evaluation even through recursive processed-SKU lookups.
  await db.exec('reset role');await db.exec("create sequence public.cost_lookup_probe;alter function private.pp_effective_material_cost(uuid,uuid,date,uuid[]) rename to pp_effective_material_cost_probe_original;create function private.pp_effective_material_cost(org uuid,item uuid,as_of_date date,material_path uuid[] default '{}') returns jsonb language plpgsql stable security definer set search_path='' as $$begin perform nextval('public.cost_lookup_probe');return private.pp_effective_material_cost_probe_original(org,item,as_of_date,material_path);end$$;revoke all on function private.pp_effective_material_cost(uuid,uuid,date,uuid[]) from public,anon,authenticated;");
  const reset=async()=>{await db.exec('reset role');await scalar("select setval('public.cost_lookup_probe',1,false)");await login(owner);};
  const calls=async()=>{await db.exec('reset role');const n=await scalar('select last_value::integer from public.cost_lookup_probe');await login(owner);return n;};
  await reset();const before=await estimate(),beforeCalls=await calls();
  const migration=await readFile(new URL('../supabase/migrations/202611290078_recipe_cost_lookup_performance.sql',import.meta.url),'utf8');await db.exec('reset role');await db.exec(migration);await login(owner);
  await t.test('recursive costs and source metadata are identical, with one lookup per material',async()=>{await reset();const after=await estimate(),afterCalls=await calls();assert.deepEqual(after,before);assert.equal(Number(after.batch_cost),45);assert.equal(afterCalls,3);assert.ok(beforeCalls>afterCalls*5,JSON.stringify({beforeCalls,afterCalls}));console.log('Material lookup counts:',{before:beforeCalls,after:afterCalls});});
  await t.test('reapplying the performance migration is harmless',async()=>{await db.exec('reset role');await db.exec(migration);await login(owner);assert.deepEqual(await estimate(),before);});
  await t.test('outsiders still cannot obtain recipe financial estimates',async()=>{await login(other);await assert.rejects(estimate(),e=>e.code==='42501');});
 }finally{await db.close();}
});
