import { test } from "node:test";
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFile, readdir } from "node:fs/promises";
import { PGlite } from "./helpers/active-restaurant-db.mjs";
const headers = 'Organisation_Code,Source_System,Location_Code,Sale_Date,Transaction_Ref,Line_Ref,Menu_Name,Quantity,Gross_Sales,Discount,Tax,Net_Sales,Channel_Code,Line_Type,Parent_Line_Ref,Status';
const base = ['ORG001','POS_A','PRIMARY','2020-01-15','TX001','001','Snapper Rice Plate','2','3000','0','0','3000','DINE_IN','NORMAL','','PAID'];
const row = (changes = {}) => base.map((value, i) => changes[i] ?? value);
const csv = rows => headers + '\r\n' + rows.map(values => values.map(value => '"' + value.replaceAll('"','""') + '"').join(',')).join('\r\n');

test('saved POS profiles map exports before reviewed sales and preserve source controls', async t => {
 const db = new PGlite();
 const ids = Array.from({ length: 8 }, (_, i) => `70000000-0000-0000-0000-${String(i+1).padStart(12,'0')}`);
 const [owner, other, finance, , procurement] = ids;
 const scalar = async (sql, params = []) => Object.values((await db.query(sql,params)).rows[0])[0];
 const login = async id => { await db.exec('reset role'); await db.query("select set_config('request.jwt.claim.sub',$1,false)",[id]); await db.exec('set role authenticated'); };
 const rejects = (work, code = '22023') => assert.rejects(work, error => error.code === code);
 let org, location, brand, kg, pcs, ingredient, recipe, menu, menuVersion;
 const stage = (text, { request = randomUUID(), basis = 'EXCLUSIVE', currency = 'NGN', maps = {}, tenant = org } = {}) => scalar("select public.stage_sales_import($1,$2,'sales.csv',$3,'ORG001',$4,$5,$6::jsonb)",[tenant,request,text,basis,currency,JSON.stringify(maps)]);
 const detail = id => scalar('select public.get_sales_import($1,$2)',[org,id]);
 const post = async (id, controls) => scalar('select public.post_sales_import($1,$2,$3::jsonb)',[org,id,JSON.stringify(controls ?? Object.fromEntries((await detail(id)).report.receipts.filter(r => !r.duplicate).map(r => [r.key,r.total])))]);
 const priceMaterial = async (code, amount) => {
  const rows=JSON.stringify([{material_code:code,quantity:'1',unit_code:'KG',total_price:amount,price_date:'2020-01-01',source_note:'Fictional cost'}]);
  const review=await scalar('select public.preview_material_reference_prices($1,$2::jsonb)',[org,rows]);
  await scalar("select public.save_material_reference_prices($1,$2,'MANUAL',$3::jsonb,$4::jsonb)",[org,randomUUID(),rows,JSON.stringify(review)]);
 };
 const publishRecipe = (code,item) => scalar("select public.publish_recipe_version($1,null,$2,$3,$3,'FINAL','2020-01-01',1,$4,'',$5::jsonb)",[org,randomUUID(),code,pcs,JSON.stringify([{kind:'ITEM',target_id:item,quantity:'1',uom_id:kg}])]);
 const publishMenu = ({id=null,code='MENU001',name='Snapper Rice Plate',source=recipe,quantity='1',day='2020-01-01'}={}) => scalar("select public.publish_menu_item_version($1,$2,$3,$4,$5,$6,'Mains',$7,$8,$9,'')",[org,id,randomUUID(),code,name,brand,source,quantity,day]);
 try {
  await db.exec(`create role anon; create role authenticated; create schema auth; create table auth.users(id uuid primary key,email_confirmed_at timestamptz,email text);
   create function auth.uid() returns uuid language sql stable as $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;
   grant usage on schema public,auth to authenticated,anon; grant execute on function auth.uid() to authenticated,anon;`);
  for(const id of ids) await db.query('insert into auth.users(id,email_confirmed_at) values($1,now())',[id]);
  for(const name of (await readdir(new URL('../supabase/migrations/',import.meta.url))).filter(name=>name.endsWith('.sql')).sort()) await db.exec(await readFile(new URL(`../supabase/migrations/${name}`,import.meta.url),'utf8'));
  for(const id of [other,owner]) { await login(id); await db.query("select public.save_restaurant_setup('Restaurant','QSR','NG','NGN','Brand','Outlet','Africa/Lagos','',3)"); const created=await scalar('select public.complete_restaurant_setup()'); if(id===owner) org=created; }
  brand=await scalar('select id from public.brands limit 1'); location=await scalar('select id from public.locations limit 1');
  kg=await scalar("select id from public.units_of_measure where code='KG'"); pcs=await scalar("select id from public.units_of_measure where code='PCS'");
  ingredient=await scalar("select public.save_catalogue_material($1,null,'RICE','Rice','RAW','',$2,true,true)",[org,kg]); await priceMaterial('RICE','900');
  recipe=await publishRecipe('RECIPE',ingredient); menuVersion=await publishMenu(); menu=await scalar('select menu_item_id from public.menu_item_versions where id=$1',[menuVersion]);
  await scalar("select public.save_menu_selling_price($1,$2,$3,$4,'DINE_IN',9999,'NONE',0,'2020-01-01',null,'Different listed price')",[org,menu,randomUUID(),location]);


  await db.exec('reset role');
  const member=await scalar('insert into public.organisation_memberships(organisation_id,user_id) values($1,$2) returning id',[org,procurement]);
  await db.query("insert into public.membership_roles(organisation_id,membership_id,role_code) values($1,$2,'inventory_manager')",[org,member]);
  await login(owner);const ownerMember=await scalar('select id from public.organisation_memberships where organisation_id=$1 and user_id=$2',[org,owner]);
  const centre=await scalar('select public.save_stock_centre($1,$2)',[org,{code:'KITCHEN',name:'Kitchen',kind:'KITCHEN',responsible:ownerMember}]);
  const read=async(sql,args=[])=>{await db.exec('reset role');try{return await scalar(sql,args);}finally{await db.exec('set role authenticated');}};
  const balance=()=>read('select coalesce(sum(quantity),0) from public.stock_ledger where organisation_id=$1 and location_id=$2 and item_id=$3',[org,centre,ingredient]);
  const opening=async(qty,day='2020-01-01')=>{
   await login(procurement);const id=await scalar('select public.request_stock_document($1,$2,$3,$4)',[org,randomUUID(),{kind:'OPENING',destination_id:centre,date:day,note:'Verified opening'},[{item_id:ingredient,quantity:String(qty)}]]);
   await login(owner);await scalar("select public.stock_document_action($1,$2,'APPROVE','Verified',null)",[org,id]);await login(owner);await scalar("select public.stock_document_action($1,$2,'POST','Verified',null)",[org,id]);await login(owner);
  };
  await opening(100);await scalar('select public.save_menu_stock_mapping($1,$2,$3,$4,$5,$6,$7)',[org,randomUUID(),menu,location,centre,'RECIPE','2020-01-01']);

  const review=id=>scalar('select public.get_sales_import($1,$2)',[org,id]);

  const config={source_org:'POS_RESTAURANT',basis:'EXCLUSIVE',delimiter:',',date_format:'DMY',number_format:'GROUPED',paid_only:true,standard_only:true,paid_values:['Closed'],normal_values:['Item'],columns:{Sale_Date:'Date',Transaction_Ref:'Receipt',Line_Ref:'Line',Menu_Name:'Product',Quantity:'Qty',Gross_Sales:'Gross',Net_Sales:'Net',Discount:'Discount',Tax:'Tax',Location_Code:'Branch',Channel_Code:'Service',Status:'State'},defaults:{Line_Type:'NORMAL',Parent_Line_Ref:''},locations:{SHOP:'PRIMARY'},channels:{EatIn:'DINE_IN'}};
  const save=(id,revision,c=config,menus=[],name='Till export',active=true)=>scalar('select public.save_pos_sales_profile($1,$2,$3,$4,$5,$6,$7,$8)',[org,id,revision,name,'DEMO_POS',active,c,menus]);
  const raw='Date,Receipt,Line,Product,Qty,Gross,Discount,Tax,Net,Branch,Service,State\r\n15/01/2020,PROFILE-1,L1,POS Special,2,"3,000.00",0,0,"3,000.00",SHOP,EatIn,Closed';
  let profile=randomUUID(),revision,batch;
  const profiles=()=>scalar('select public.pos_sales_profiles($1,$2)',[org,profile]);
  const stageProfile=(text=raw,request=randomUUID())=>scalar("select public.stage_pos_sales_import($1,$2,$3,'till.csv',$4)",[org,profile,request,text]);
  await t.test('saved profiles validate outlet/menu scope and preserve stable source IDs',async()=>{
   const m=await scalar('select menu_item_id from public.menu_item_versions where id=$1',[menuVersion]);const code=await scalar('select code from public.menu_items where id=$1',[m]);
   await save(profile,0,config,[{source:'POS Special',outlet:'PRIMARY',menu:code,effective_from:'2020-01-01'}]);const packet=await profiles();revision=packet.profiles[0].revision;assert.equal(packet.matches[0].source,'POS Special');assert.ok(revision>=1);
   await rejects(save(profile,0));await rejects(save(randomUUID(),0,{...config,locations:{SHOP:'FOREIGN'}}));
  });
  await t.test('custom export columns, dates, numbers and translations stage without posting sales',async()=>{
   const token=randomUUID();batch=await stageProfile(raw,token);assert.equal(await stageProfile(raw,token),batch);await rejects(stageProfile(raw.replace('PROFILE-1','DIFFERENT'),token));
   const d=await review(batch);assert.equal(d.report.ready,1,JSON.stringify(d.report));assert.equal(d.pos_profile.id,profile);assert.equal(Number(d.report.rows[0].prepared.net_revenue),3000);assert.equal(d.report.rows[0].prepared.menu_name,'Snapper Rice Plate');
   const exported=await scalar('select public.sales_import_source($1,$2)',[org,batch]);assert.equal(exported.csv,raw);assert.ok(exported.canonical_csv.startsWith('Organisation_Code'));assert.equal(await scalar('select count(*)::int from public.sales_headers'),0);assert.equal(Number(await balance()),100);
   await rejects(stageProfile(raw.replace('Date,','WrongDate,')));await rejects(stageProfile(raw.replace('15/01/2020','31/02/2020')));
  });
  await t.test('recording retains review totals, remembered names and duplicate protection',async()=>{
   await rejects(post(batch,{}));await post(batch);assert.equal(Number(await balance()),98);assert.equal((await post(batch)).already_posted,true);assert.equal(Number(await balance()),98);const again=await stageProfile();assert.equal((await review(again)).report.duplicates,1);await post(again);assert.equal(Number(await balance()),98);
  });
  await t.test('stale profiles cannot record pending sales and may be reuploaded safely',async()=>{
   const pending=await stageProfile(raw.replace('PROFILE-1','PROFILE-2'));const packet=await profiles();await save(profile,packet.profiles[0].revision,config,[],'Updated till');await rejects(post(pending));const fresh=await stageProfile(raw.replace('PROFILE-1','PROFILE-2'));await post(fresh);
  });
  await t.test('review corrections retain the original POS file and remembered names on later imports',async()=>{
   const text=raw.replace('PROFILE-1','PROFILE-3').replace('POS Special','Different POS label'),pending=await stageProfile(text),d=await review(pending);assert.equal(d.report.rejected,1);
   const maps={...d.mappings,menu_rows:{'1':'MENU001'}},token=randomUUID(),fixed=await scalar('select public.restage_pos_sales_import($1,$2,$3,$4)',[org,pending,token,maps]);assert.equal(await scalar('select public.restage_pos_sales_import($1,$2,$3,$4)',[org,pending,token,maps]),fixed);
   assert.equal((await review(fixed)).report.ready,1);assert.equal((await scalar('select public.sales_import_source($1,$2)',[org,fixed])).csv,text);await post(fixed);
   const later=await stageProfile(text.replace('PROFILE-3','PROFILE-4'));assert.equal((await review(later)).report.ready,1);assert.equal((await review(later)).report.rows[0].prepared.menu_match_basis,'Saved POS match');await post(later);
  });
  await t.test('reclassifying a POS name invalidates older pending profile reviews',async()=>{
   const waiting=await stageProfile(raw.replace('PROFILE-1','PROFILE-5'));await publishMenu({code:'ALTERNATE',name:'Alternate plate'});
   const manual=await stage(csv([row({1:'DEMO_POS',4:'RECLASSIFY',6:'POS Special'})]),{maps:{menu_rows:{'1':'ALTERNATE'}}});await post(manual);await rejects(post(waiting));
  });
  await t.test('retiring a mapping blocks new or pending uploads but preserves posted history and retries',async()=>{
   const waiting=await stageProfile(raw.replace('PROFILE-1','PROFILE-6')),before=await profiles();await save(profile,before.profiles[0].revision,config,[],'Retired till',false);await rejects(stageProfile());await rejects(post(waiting));assert.equal((await post(batch)).already_posted,true);assert.equal((await scalar('select public.sales_import_source($1,$2)',[org,batch])).csv,raw);
   const retired=await profiles();await save(profile,retired.profiles[0].revision);
  });
  await t.test('unsupported statuses and malformed source values do not post partial sales',async()=>{
   const pending=await stageProfile(raw.replace('PROFILE-1','UNPAID').replace('Closed','Cancelled'));assert.equal((await review(pending)).report.rejected,1);await rejects(post(pending));await rejects(stageProfile(raw.replace('3,000.00','3,00.00')));
   const conflict=raw.replace('Date,','Source_System,Date,').replace('15/01/2020,','OTHER_SYSTEM,15/01/2020,');await rejects(stageProfile(conflict));
  });
  await t.test('Finance can configure POS profiles without gaining menu/setup editing rights',async()=>{
   await db.exec('reset role');const m=await scalar('insert into public.organisation_memberships(organisation_id,user_id) values($1,$2) returning id',[org,finance]);await db.query("insert into public.membership_roles(organisation_id,membership_id,role_code) values($1,$2,'finance')",[org,m]);await login(finance);
   const packet=await profiles();await save(profile,packet.profiles[0].revision);assert.equal((await scalar('select public.menu_access($1)',[org])).write,false);await rejects(scalar('select * from private.pos_sales_sources'),'42501');await login(other);await rejects(profiles(),'42501');await rejects(stageProfile(),'42501');
  });
 }finally{await db.close();}
});
