import {test} from 'node:test';import assert from 'node:assert/strict';import {readFile,readdir} from 'node:fs/promises';import {randomUUID} from 'node:crypto';import {PGlite} from './helpers/active-restaurant-db.mjs';
test('batch plans preserve expected yield, stock atomicity, saved costs and scoped production analysis',async t=>{
 const db=new PGlite(),[owner,chef,outsider]=Array.from({length:3},()=>randomUUID()),today=new Date().toISOString().slice(0,10);
 const val=async(sql,args=[])=>Object.values((await db.query(sql,args)).rows[0])[0],login=async id=>{await db.exec('reset role');await db.query("select set_config('request.jwt.claim.sub',$1,false)",[id]);await db.exec('set role authenticated');},bad=(work,code='22023')=>assert.rejects(work,e=>e.code===code);
 try{
 await db.exec(`create role anon;create role authenticated;create schema auth;create table auth.users(id uuid primary key,email_confirmed_at timestamptz,email text);create function auth.uid() returns uuid language sql stable as $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;grant usage on schema public,auth to authenticated,anon;grant execute on function auth.uid() to authenticated,anon;`);
 for(const id of[owner,chef,outsider])await db.query('insert into auth.users values($1,now(),$2)',[id,`${id}@example.test`]);for(const file of(await readdir(new URL('../supabase/migrations/',import.meta.url))).filter(n=>n.endsWith('.sql')).sort())await db.exec(await readFile(new URL(`../supabase/migrations/${file}`,import.meta.url),'utf8'));
 await login(owner);await val("select public.save_restaurant_setup('Batch Test','FINE_DINING','NG','NGN','Brand','Outlet','Africa/Lagos','',3)");const org=await val('select public.complete_restaurant_setup()'),outlet=await val('select id from public.locations where organisation_id=$1',[org]),kg=await val("select id from public.units_of_measure where organisation_id=$1 and code='KG'",[org]);
 await db.exec('reset role');const member=await val('insert into public.organisation_memberships(organisation_id,user_id) values($1,$2) returning id',[org,chef]);await db.query("insert into public.membership_roles(organisation_id,membership_id,role_code,location_id) values($1,$2,'stock_department',$3)",[org,member,outlet]);await login(owner);
 const material=(code,name,processed=false)=>val('select public.save_material_setup($1,$2)',[org,{code,name,item_type:processed?'SEMI_FINISHED':'RAW',base_uom_id:kg,stock_tracked:true,is_active:true,supply_class:processed?'PROCESSED':'PURCHASED'}]);
 const seeds=await material('SEEDS','Egusi seeds'),oil=await material('OIL','Palm oil'),soup=await material('SOUP','Egusi soup',true),version=await val("select public.publish_recipe_version($1,null,$2,'EGUSI','Egusi soup','SUB_RECIPE',$3,10,$4,'',$5)",[org,randomUUID(),today,kg,[{kind:'ITEM',target_id:seeds,quantity:'2',uom_id:kg},{kind:'ITEM',target_id:oil,quantity:'1',uom_id:kg}]]);
 await val("select public.save_stock_configuration($1,'BINDING',$2)",[org,{recipe_version_id:version,item_id:soup}]);
 const site=await val('select public.save_stock_centre($1,$2)',[org,{code:'KITCHEN',name:'Kitchen',kind:'KITCHEN',outlet_id:outlet,responsible:member,processing_enabled:true}]);
 await val("select public.save_stock_member_access($1,$2,0,'ASSIGNED',$3)",[org,member,[{location_id:site,can_request:true,can_receive:true,can_handle:false,can_dispatch:false,can_approve:false}]]);
 const standard=await val('select public.save_processing_standard($1,$2,$3)',[org,randomUUID(),{recipe_version_id:version,primary_item_id:seeds,output_spec:'Soup batch',tolerance_percent:'0',site_ids:[site]}]);
 const prices=[{material_code:'SEEDS',quantity:'1',unit_code:'KG',total_price:'1000',price_date:today,source_note:'Supplier price'},{material_code:'OIL',quantity:'1',unit_code:'KG',total_price:'500',price_date:today,source_note:'Supplier price'}],preview=await val('select public.preview_material_reference_prices($1,$2)',[org,prices]);await val("select public.save_material_reference_prices($1,$2,'MANUAL',$3,$4)",[org,randomUUID(),prices,preview]);
 await val('select public.record_admin_opening($1,$2,$3,$4)',[org,randomUUID(),{kind:'OPENING',destination_id:site,date:today,note:'Verified opening'},[{item_id:seeds,quantity:'50'},{item_id:oil,quantity:'25'}]]);
 const row=(mode,planned,input,oilQty,output)=>({standard_id:standard,entry_mode:mode,planned_quantity:planned,actual_output:output,inputs:[{item_id:seeds,quantity:input},{item_id:oil,quantity:oilQty}]}),value=rows=>({source_id:site,date:today,submitter_name:'Ada',note:'Measured batch',rows}),submit=(rows,id=randomUUID())=>val('select public.submit_material_processing($1,$2,$3)',[org,id,value(rows)]),report=()=>val('select public.production_analysis($1,$2,$3,$3,$4,1)',[org,site,today,version]);
 let token,half;
 await t.test('half batch retains planned output when actual main input differs and retries do not repost',async()=>{await login(chef);token=randomUUID();const rows=[row('BATCHES','0.5','1.2','0.5','4')];half=await submit(rows,token);assert.deepEqual(await submit(rows,token),half);await bad(submit([row('BATCHES','1','1.2','0.5','4')],token));const history=await val("select public.processing_activity($1,$2,$3,$3,'BATCHES',1,'POSTED')",[org,site,today]);assert.equal(Number(history.rows[0].expected_output),5);assert.equal(Number(history.rows[0].variance_percent),-20);});
 await t.test('target and legacy main-input entry coexist with the original ledger rules',async()=>{await submit([row('TARGET','20','4','2','18')]);const legacy=row('INPUT','2','2','1','10');delete legacy.entry_mode;delete legacy.planned_quantity;await submit([legacy]);const history=await val('select public.stock_workspace($1,$2,1)',[org,site]);assert.equal(Number(history.balances.find(b=>b.item_id===seeds).quantity),42.8);assert.equal(Number(history.balances.find(b=>b.item_id===soup).quantity),32);});
 await t.test('shortages, zero plans and multi-row failures roll back every document and stock movement',async()=>{const before=(await report()).batches;await bad(submit([row('BATCHES','1','100','1','10')]));await bad(submit([row('BATCHES','0','2','1','10')]));await bad(submit([row('BATCHES','1','2','1','10'),row('TARGET','0','2','1','10')]));assert.equal((await report()).batches,before);});
 await t.test('analysis keeps planned ingredient differences, weighted costs, clear rates and role confidentiality',async()=>{const scoped=await report();assert.equal(scoped.batches,3);assert.equal(scoped.exceptions,2);assert.equal(scoped.financial,false);assert.equal(scoped.rows[0].actual_unit_cost,null);await login(owner);const p=await report(),r=p.rows[0];assert.equal(p.total,1);assert.equal(Number(r.expected),35);assert.equal(Number(r.actual),32);assert.equal(Number(r.actual_unit_cost),279.6875);assert.equal(Number(r.standard_unit_cost),250);assert.equal(Number(r.inputs.find(i=>i.item_id===seeds).gap),0.2);assert.equal(Number(r.inputs.find(i=>i.item_id===oil).gap),0);assert.equal(p.daily[0].batches,3);assert.equal(p.daily[0].exceptions,2);const changed=prices.map(row=>({...row,total_price:'9000'})),checked=await val('select public.preview_material_reference_prices($1,$2)',[org,changed]);await val("select public.save_material_reference_prices($1,$2,'MANUAL',$3,$4)",[org,randomUUID(),changed,checked]);const again=await report();assert.deepEqual(again,p);await login(outsider);await bad(report(),'42501');await login(owner);await bad(val('select public.production_analysis($1,$2,$3,$3,$4,1)',[org,site,today,randomUUID()]),'42501');});
 await t.test('production entry still loads after posted batches',async()=>{
  await login(chef);
  await val('select public.processing_setup($1)',[org]);
  await val("select public.stock_workspace_v2($1,null,1,'ALL','',null)",[org]);
 });
 await t.test('dedicated entry preserves centre scope and balances without loading the movement register',async()=>{
  await login(owner);
  const bar=await val('select public.save_stock_centre($1,$2)',[org,{code:'BAR',name:'Bar',kind:'BAR',outlet_id:outlet,responsible:await val('select id from public.organisation_memberships where organisation_id=$1 and user_id=$2',[org,owner]),processing_enabled:true}]);
  await login(chef);
  const packet=await val('select public.production_entry_setup($1)',[org]);
  assert.deepEqual(packet.locations.map(s=>s.id),[site]);
  assert.ok(!packet.locations.some(s=>s.id===bar));
  assert.equal(Number(packet.balances.find(b=>b.item_id===soup).quantity),32);
  assert.equal(Number(packet.balances.find(b=>b.item_id===seeds).available),42.8);
  assert.ok(packet.items.every(i=>i.centre_ids.length===1&&i.centre_ids[0]===site));
  assert.ok(packet.processing.standards.some(s=>s.id===standard));
  assert.deepEqual(packet.documents,[]);
  await login(outsider);await bad(val('select public.production_entry_setup($1)',[org]),'42501');
  await db.exec('reset role');
  await db.exec("create or replace function public.stock_workspace_v2(p_organisation_id uuid,p_location_id uuid default null,p_page integer default 1,p_status text default 'ALL',p_search text default '',p_document_id uuid default null) returns jsonb language plpgsql as $$begin raise exception 'Unrelated movement register failure';end $$");
  await login(chef);
  assert.ok((await val('select public.production_entry_setup($1)',[org])).locations.some(s=>s.id===site));
 });
 }finally{await db.close();}
});
