import {test} from 'node:test';import assert from 'node:assert/strict';import {readFile,readdir} from 'node:fs/promises';import {randomUUID} from 'node:crypto';import {PGlite} from './helpers/active-restaurant-db.mjs';
test('production date corrections preserve stock and audit while protecting historical consumption',async t=>{
 const db=new PGlite(),[owner,chef,outsider]=Array.from({length:3},()=>randomUUID()),today=new Date().toISOString().slice(0,10),day=n=>new Date(Date.parse(today+'T12:00:00Z')+n*86400000).toISOString().slice(0,10),target=day(-2);
 const val=async(sql,args=[])=>Object.values((await db.query(sql,args)).rows[0])[0],login=async id=>{await db.exec('reset role');await db.query("select set_config('request.jwt.claim.sub',$1,false)",[id]);await db.exec('set role authenticated');},bad=(work,code='22023')=>assert.rejects(work,e=>e.code===code);
 try{
 await db.exec(`create role anon;create role authenticated;create schema auth;create table auth.users(id uuid primary key,email_confirmed_at timestamptz,email text);create function auth.uid() returns uuid language sql stable as $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;grant usage on schema public,auth to authenticated,anon;grant execute on function auth.uid() to authenticated,anon;`);
 for(const id of[owner,chef,outsider])await db.query('insert into auth.users values($1,now(),$2)',[id,`${id}@example.test`]);for(const file of(await readdir(new URL('../supabase/migrations/',import.meta.url))).filter(n=>n.endsWith('.sql')).sort())await db.exec(await readFile(new URL(`../supabase/migrations/${file}`,import.meta.url),'utf8'));
 await login(owner);await val("select public.save_restaurant_setup('Batch Test','FINE_DINING','NG','NGN','Brand','Outlet','Africa/Lagos','',3)");const org=await val('select public.complete_restaurant_setup()'),outlet=await val('select id from public.locations where organisation_id=$1',[org]),kg=await val("select id from public.units_of_measure where organisation_id=$1 and code='KG'",[org]);
 await db.exec('reset role');const member=await val('insert into public.organisation_memberships(organisation_id,user_id) values($1,$2) returning id',[org,chef]);await db.query("insert into public.membership_roles(organisation_id,membership_id,role_code,location_id) values($1,$2,'stock_department',$3)",[org,member,outlet]);await login(owner);
 const material=(code,name,processed=false)=>val('select public.save_material_setup($1,$2)',[org,{code,name,item_type:processed?'SEMI_FINISHED':'RAW',base_uom_id:kg,stock_tracked:true,is_active:true,supply_class:processed?'PROCESSED':'PURCHASED'}]);
 const seeds=await material('SEEDS','Egusi seeds'),oil=await material('OIL','Palm oil'),soup=await material('SOUP','Egusi soup',true),version=await val("select public.publish_recipe_version($1,null,$2,'EGUSI','Egusi soup','SUB_RECIPE',$3,10,$4,'',$5)",[org,randomUUID(),day(-6),kg,[{kind:'ITEM',target_id:seeds,quantity:'2',uom_id:kg},{kind:'ITEM',target_id:oil,quantity:'1',uom_id:kg}]]);
 await val("select public.save_stock_configuration($1,'BINDING',$2)",[org,{recipe_version_id:version,item_id:soup}]);
 const site=await val('select public.save_stock_centre($1,$2)',[org,{code:'KITCHEN',name:'Kitchen',kind:'KITCHEN',outlet_id:outlet,responsible:member,processing_enabled:true}]);
 await val("select public.save_stock_member_access($1,$2,0,'ASSIGNED',$3)",[org,member,[{location_id:site,can_request:true,can_receive:true,can_handle:false,can_dispatch:false,can_approve:false}]]);
 const standard=await val('select public.save_processing_standard($1,$2,$3)',[org,randomUUID(),{recipe_version_id:version,primary_item_id:seeds,output_spec:'Soup batch',tolerance_percent:'0',site_ids:[site]}]);
 const prices=[{material_code:'SEEDS',quantity:'1',unit_code:'KG',total_price:'1000',price_date:today,source_note:'Supplier price'},{material_code:'OIL',quantity:'1',unit_code:'KG',total_price:'500',price_date:today,source_note:'Supplier price'}],pricePreview=await val('select public.preview_material_reference_prices($1,$2)',[org,prices]);await val("select public.save_material_reference_prices($1,$2,'MANUAL',$3,$4)",[org,randomUUID(),prices,pricePreview]);
 await val('select public.record_admin_opening($1,$2,$3,$4)',[org,randomUUID(),{kind:'OPENING',destination_id:site,date:day(-4),note:'Verified opening'},[{item_id:seeds,quantity:'50'},{item_id:oil,quantity:'25'}]]);
 const row=(mode,planned,input,oilQty,output)=>({standard_id:standard,entry_mode:mode,planned_quantity:planned,actual_output:output,inputs:[{item_id:seeds,quantity:input},{item_id:oil,quantity:oilQty}]}),value=rows=>({source_id:site,date:today,submitter_name:'Ada',note:'Measured batch',rows}),submit=(rows,id=randomUUID())=>val('select public.submit_material_processing($1,$2,$3)',[org,id,value(rows)]),report=()=>val('select public.production_analysis($1,$2,$3,$3,$4,1)',[org,site,today,version]);

 const correction=(docs,date=target,reason='Wrong date selected during demo entry',evidence=null,apply=false,request=randomUUID())=>val('select public.correct_production_dates($1,$2,$3,$4,$5,$6,$7)',[org,docs,date,reason,request,evidence,apply]);
 let source,dependent,preview,request=randomUUID();
 await t.test('dependent output cannot be shifted before its source unless both batches move together',async()=>{
  await login(chef);source=(await submit([row('BATCHES','1','2','1','10')]))[0];
  await login(owner);
  const dish=await material('DISH','Finished soup',true),rv=await val("select public.publish_recipe_version($1,null,$2,'DISH','Finished soup','SUB_RECIPE',$3,6,$4,'',$5)",[org,randomUUID(),day(-6),kg,[{kind:'ITEM',target_id:soup,quantity:'3',uom_id:kg}]]);
  await val("select public.save_stock_configuration($1,'BINDING',$2)",[org,{recipe_version_id:rv,item_id:dish}]);
  const st=await val('select public.save_processing_standard($1,$2,$3)',[org,randomUUID(),{recipe_version_id:rv,primary_item_id:soup,output_spec:'Finished soup batch',tolerance_percent:'0',site_ids:[site]}]);
  await login(chef);dependent=(await val('select public.submit_material_processing($1,$2,$3)',[org,randomUUID(),{source_id:site,date:today,submitter_name:'Ada',rows:[{standard_id:st,entry_mode:'BATCHES',planned_quantity:'1',actual_output:'6',inputs:[{item_id:soup,quantity:'3'}]}]}]))[0];
  await login(owner);await assert.rejects(correction([dependent]),/insufficient dated stock/);
  preview=await correction([source,dependent]);assert.equal(preview.rows.length,2);assert.equal(preview.applied,false);
  assert.equal((await val('select public.production_date_records($1,$2,$3)',[org,day(-6),today])).rows.find(r=>r.id===source).document_date,today);
 });
 await t.test('permissions, future dates, opening dates, wrong records and missing review are enforced',async()=>{
  await login(chef);await bad(correction([source,dependent]),'42501');await login(outsider);await bad(correction([source,dependent]),'42501');await login(owner);
  await bad(correction([source],day(1)));await bad(correction([source],day(-7)));await bad(correction([source],day(-5)));await bad(correction([randomUUID()]));
  await bad(correction([source,dependent],target,'Changed review reason',preview.evidence,true));await bad(correction([source,source]));await bad(correction([source,dependent],target,'Wrong production date',null,true));
 });
 await t.test('review becomes stale when affected centre movements change',async()=>{
  await login(chef);await submit([row('BATCHES','0.5','1','0.5','5')]);await login(owner);
  await assert.rejects(correction([source,dependent],target,'Wrong date selected during demo entry',preview.evidence,true,request),/Stock records changed/);
  preview=await correction([source,dependent]);
 });
 await t.test('append-only corrections retain costs and current balances, update dated reports and retry exactly once',async()=>{
  await db.exec('reset role');const before=await db.query('select * from public.stock_ledger where organisation_id=$1 order by id',[org]);
  const costs=await db.query('select * from private.processing_batch_costs where organisation_id=$1 order by document_id',[org]);
  const balances=await db.query('select item_id,sum(quantity)::text qty from public.stock_ledger where organisation_id=$1 group by item_id order by item_id',[org]);await login(owner);
  const result=await correction([source,dependent],target,'Wrong date selected during demo entry',preview.evidence,true,request);assert.equal(result.applied,true);
  const repeated=await correction([dependent,source],target,'Wrong date selected during demo entry',preview.evidence,true,request);assert.deepEqual(repeated,result);
  await bad(correction([source],target,'Changed retry reason',preview.evidence,true,request));
  assert.equal((await val('select public.production_date_records($1,$2,$3)',[org,day(-6),today])).rows.find(r=>r.id===source).document_date,target);
  const history=await val('select public.production_date_records($1,$2,$3)',[org,target,today]);assert.equal(history.rows.find(r=>r.id===source).corrections[0].old_date,today);
  const analysis=await val('select public.production_analysis($1,$2,$3,$3,null,1)',[org,site,target]);assert.equal(analysis.batches,2);
  await db.exec('reset role');assert.deepEqual(await db.query('select * from public.stock_ledger where organisation_id=$1 and id<= $2 order by id',[org,before.rows.at(-1).id]),before);
  assert.deepEqual(await db.query('select * from private.processing_batch_costs where organisation_id=$1 order by document_id',[org]),costs);
  assert.deepEqual(await db.query('select item_id,sum(quantity)::text qty from public.stock_ledger where organisation_id=$1 group by item_id order by item_id',[org]),balances);
  assert.equal(Number(await val("select count(*) from public.audit_events where organisation_id=$1 and event_type='PRODUCTION_DATES_CORRECTED'",[org])),1);
 });
 await t.test('count evidence prevents subsequent historical date changes',async()=>{
  await login(owner);await val('select public.request_stock_correction($1,$2,$3,$4)',[org,randomUUID(),{kind:'COUNT',source_id:site,date:today,note:'Verified physical stock correction'},[{item_id:seeds,quantity:'47'}]]);
  await assert.rejects(correction([source],day(-1)),/stock count exists/);
 });
 }finally{await db.close();}
});
