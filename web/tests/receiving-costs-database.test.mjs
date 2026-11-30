// Historical receiving-cost foundation (076?079); independent stock/price gating is exercised in grn-stock-review-database.test.mjs.
import {test} from 'node:test';import assert from 'node:assert/strict';import {readFile,readdir} from 'node:fs/promises';import {randomUUID} from 'node:crypto';import {PGlite} from './helpers/active-restaurant-db.mjs';
test('GRN-based costs reconcile accepted quantities and preserve permissions',async t=>{
 const db=new PGlite(),[owner,procurement,finance,other,scoped,inventory,inventoryScoped]=Array.from({length:7},()=>randomUUID());
 const value=async(sql,args=[])=>Object.values((await db.query(sql,args)).rows[0])[0];
 const login=async id=>{await db.exec('reset role');await db.query("select set_config('request.jwt.claim.sub',$1,false)",[id]);await db.exec('set role authenticated');};
 const deny=(sql,args=[],code='42501')=>assert.rejects(db.query(sql,args),e=>e.code===code);
 let org,otherOrg,supplier,location,item,kg,order,line,grn1,purchase,purchase2,document,inputs,voidRequest;
 const get=()=>value('select public.get_purchase_order($1,$2)',[org,order]);
 const register=(status='ALL',page=1)=>value('select public.list_purchase_order_register($1,$2,$3)',[org,page,status]);
 const receipt=async(reference,accepted,rejected='0',reason='',request=randomUUID())=>{
  await login(inventory);
  try{return await value('select public.record_goods_receipt($1,$2,$3,$4,$5,true)',[org,order,request,{date:'2020-10-02',delivery_reference:reference,notes:'Confirmed delivery'},[{order_line_id:line,accepted,rejected,reason}]]);}finally{await login(procurement);}
 };
 const record=async(ref,qty='5',route='PO',extra={})=>{
  const invoice={supplier_id:supplier,location_id:location,date:'2020-10-02',reference:ref,price_basis:'EXCLUSIVE',total:String(BigInt(qty)*100n),route,order_id:order,direct_reason:'Emergency purchase',evidence:'Supplier paper invoice held in office',...extra};
  const rows=[{item_id:item,uom_id:kg,quantity:qty,unit_price:'100',discount:'0',tax:'0',po_line_id:line}];
  const batch=await value('select public.stage_manual_purchase($1,$2,$3,$4)',[org,randomUUID(),invoice,rows]);const data=await value('select public.get_purchase_import($1,$2)',[org,batch]);await value('select public.post_purchase_import($1,$2,$3)',[org,batch,Object.fromEntries(data.report.documents.map(d=>[d.key,d.total]))]);return value('select id from public.purchase_headers where organisation_id=$1 and purchase_ref=$2',[org,ref]);
 };
 const match=id=>value('select public.purchase_invoice_matching($1,$2)',[org,id]);
 const review=async(id,decision='ACKNOWLEDGED',request=randomUUID(),fingerprint=null)=>value('select public.review_invoice_exceptions($1,$2,$3,$4,$5,$6,true)',[org,id,request,fingerprint??(await match(id)).fingerprint,decision,'Checked supplier evidence; this records review, not payment.']);
 try{
  await db.exec(`create role anon;create role authenticated;create schema auth;create table auth.users(id uuid primary key,email_confirmed_at timestamptz,email text);create function auth.uid() returns uuid language sql stable as $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;grant usage on schema public,auth to authenticated,anon;grant execute on function auth.uid() to authenticated,anon;`);
  for(const id of[owner,procurement,finance,other,scoped,inventory,inventoryScoped])await db.query('insert into auth.users values($1,now(),$2)',[id,`${id}@example.test`]);
  for(const name of(await readdir(new URL('../supabase/migrations/',import.meta.url))).filter(n=>n.endsWith('.sql')&&n<'202611300080').sort())await db.exec(await readFile(new URL(`../supabase/migrations/${name}`,import.meta.url),'utf8'));
  for(const id of[other,owner]){await login(id);await value("select public.save_restaurant_setup('Procurement Test','QSR','NG','NGN','Brand','Outlet','Africa/Lagos','',3)");const result=await value('select public.complete_restaurant_setup()');if(id===owner)org=result;else otherOrg=result;}
  location=await value('select id from public.locations where organisation_id=$1',[org]);kg=await value("select id from public.units_of_measure where organisation_id=$1 and code='KG'",[org]);item=await value("select public.save_catalogue_material($1,null,'RICE','Rice','RAW','',$2,true,true)",[org,kg]);supplier=await value("select public.save_catalogue_supplier($1,null,'SUP','Supplier','','','',true)",[org]);
  await db.exec('reset role');for(const[id,role,scope]of[[procurement,'procurement',null],[finance,'finance',null],[scoped,'procurement',location],[inventory,'inventory',null],[inventoryScoped,'inventory',location]]){const m=await value('insert into public.organisation_memberships(organisation_id,user_id) values($1,$2) returning id',[org,id]);await db.query('insert into public.membership_roles(organisation_id,membership_id,role_code,location_id) values($1,$2,$3,$4)',[org,m,role,scope]);}await login(procurement);
  document={supplier_id:supplier,location_id:location,date:'2020-10-01',needed_by:'2020-10-02',price_basis:'EXCLUSIVE',total:'1000',notes:'Weekly supplies'};inputs=[{item_id:item,uom_id:kg,quantity:'10',unit_price:'100',discount:'0',tax:'0'}];

  await t.test('priced PO drafts do not change costs; accepted GRNs do, excluding rejects',async()=>{
   order=await value('select public.save_purchase_order($1,null,$2,0,$3,$4)',[org,randomUUID(),document,inputs]);
   await value('select public.issue_purchase_order($1,$2,1,true)',[org,order]);line=(await get()).lines[0].id;
   await db.exec('reset role');assert.equal((await db.query('select * from private.pp_received_purchase_costs($1,$2)',[org,'2020-10-02'])).rows.length,0);await login(procurement);
   grn1=await receipt('COST-1','4','1','Rejected');
   await db.exec('reset role');const f=(await db.query('select * from private.pp_received_purchase_costs($1,$2)',[org,'2020-10-02'])).rows;assert.equal(f.length,1);assert.equal(Number(f[0].base_quantity),4);assert.equal(Number(f[0].net_amount),400);assert.equal(f[0].source_kind,'GRN');
   const m=(await db.query('select * from private.pp_material_months($1,$2,$3)',[org,'2020-10-02',item])).rows[0];assert.equal(m.basis,'RECEIPTS');assert.equal(Number(m.cost_per_base_unit),100);await login(procurement);
   assert.equal((await value('select public.po_last_purchase_price($1,$2,$3,$4)',[org,item,kg,'2020-10-02'])).source,'GRN');
  });
  await t.test('partial invoices reconcile received units instead of adding purchase quantities',async()=>{
   purchase=await record('RECONCILE','2','PO',{total:'240'}).catch(()=>null);
   // Existing helper uses 100/unit, so record a normal bill then approve its price correction.
   if(!purchase)purchase=await record('RECONCILE','2');
   const correction=await value('select public.request_purchase_correction($1,$2,$3,0,$4,$5,$6,$7)',[org,purchase,randomUUID(),'REPLACE','New agreed price',{supplier_id:supplier,location_id:location,date:'2020-10-03',reference:'RECONCILE',price_basis:'EXCLUSIVE',total:'240'},[{item_id:item,uom_id:kg,quantity:'2',unit_price:'120',discount:'0',tax:'0'}]]);
   await login(finance);await value("select public.decide_purchase_correction($1,$2,true,'Checked')",[org,correction]);await db.exec('reset role');
   const f=(await db.query('select * from private.pp_received_purchase_costs($1,$2)',[org,'2020-10-02'])).rows;assert.equal(f.length,1);assert.equal(Number(f[0].base_quantity),4);assert.equal(Number(f[0].net_amount),440);assert.equal(Number(f[0].reconciled_quantity),2);assert.equal(f[0].cost_date.toISOString?.().slice(0,10)??f[0].cost_date,'2020-10-02');await login(procurement);
  });
  await t.test('Inventory cannot revise prices; Procurement can correct only unbilled quantities safely',async()=>{
   const detail=await value('select public.receiving_cost_detail($1,$2)',[org,grn1]);const req=randomUUID(),prices=[{line_id:detail.rows[0].id,unit_cost:'110'}];
   await login(inventory);await deny('select public.revise_receiving_prices($1,$2,$3,$4,0,$5,$6)',[org,'PO',grn1,req,prices,'Supplier price evidence']);await login(procurement);
   await value('select public.revise_receiving_prices($1,$2,$3,$4,0,$5,$6)',[org,'PO',grn1,req,prices,'Supplier price evidence']);await value('select public.revise_receiving_prices($1,$2,$3,$4,0,$5,$6)',[org,'PO',grn1,req,prices,'Supplier price evidence']);
   const after=await value('select public.receiving_cost_detail($1,$2)',[org,grn1]);assert.equal(Number(after.rows[0].amount),460);assert.equal(after.history.length,1);
  });
  await t.test('direct receiving drafts validate prices and retain separate physical receiving',async()=>{
   const id=await value('select public.save_direct_receiving($1,$2,null,0,$3,$4)',[org,randomUUID(),{...document,reference:'MARKET-1'},inputs]);
   const d=await value('select public.direct_receiving_detail($1,$2)',[org,id]);assert.equal(d.state,'DRAFT');assert.equal(d.can_receive,false);
   await db.exec('reset role');assert.equal(Number(await value('select count(*) from private.pp_received_purchase_costs($1,$2)',[org,'2020-10-03'])),1);await login(inventory);
   const inv=await value('select public.direct_receiving_detail($1,$2)',[org,id]);assert.equal(inv.can_receive,true);
   await deny('select public.save_direct_receiving($1,$2,null,0,$3,$4)',[org,randomUUID(),{...document,reference:'DENY'},inputs]);await login(procurement);
   await login(owner);const site=await value("select public.save_stock_configuration($1,'LOCATION',$2)",[org,{code:'MAIN',name:'Main Store',kind:'STORE'}]);await value('select public.save_centre_materials($1,$2,0,$3,$4)',[org,site,randomUUID(),[item]]);
   const rows=[{line_id:d.lines[0].id,accepted:'7',rejected:'3',reason:'Damaged'}];
   await login(inventory);const args=[org,id,1,'2020-10-02',site,'Receiver',rows,true];
   assert.equal(await value('select public.confirm_direct_receiving($1,$2,$3,$4,$5,$6,$7,$8)',args),id);
   assert.equal(await value('select public.confirm_direct_receiving($1,$2,$3,$4,$5,$6,$7,$8)',args),id);
   const after=await value('select public.direct_receiving_detail($1,$2)',[org,id]);assert.equal(after.state,'RECEIVED');assert.ok(after.stock_document_id);
   await db.exec('reset role');assert.equal(Number(await value('select count(*) from public.stock_documents where id=$1',[after.stock_document_id])),1);assert.equal(Number(await value('select count(*) from public.stock_ledger where document_id=$1',[after.stock_document_id])),0);await login(procurement);
   const costs=await value('select public.receiving_cost_detail($1,$2)',[org,id]);assert.equal(Number(costs.rows[0].amount),700);
   const bill=await record('DIRECT-BILL','7','DIRECT');const mappings=[{invoice_line:1,line_id:d.lines[0].id}],req=randomUUID();await value('select public.link_receiving_invoice($1,$2,$3,0,$4)',[org,bill,req,mappings]);await value('select public.link_receiving_invoice($1,$2,$3,0,$4)',[org,bill,req,mappings]);
   const match=await value('select public.receiving_cost_detail($1,$2)',[org,id]);assert.equal(Number(match.rows[0].reconciled_quantity),7);assert.equal(Number(match.rows[0].amount),700);
   const report=await value("select public.purchasing_history_report($1,'GRN','REGISTER','2020-10-02','2020-10-03',null,null,null,null,'ALL','ALL','',1,false)",[org]);assert.ok(report.rows.some(r=>r.document_id===id));

  });
  await t.test('analysis reports defined comparison periods and invoice-adjusted acquisition prices',async()=>{
   const a=await value('select public.purchase_price_analysis($1,$2,$3,null,null,null)',[org,'2020-10-02','2020-10-03']);assert.equal(a.materials.length,1);assert.equal(Number(a.materials[0].quantity),11);assert.ok(Math.abs(Number(a.materials[0].price)-1160/11)<1e-8);assert.equal(a.materials[0].change_percent,null);assert.equal(a.vendors[0].inflation_percent,null);
   await login(inventory);await deny('select public.purchase_price_analysis($1,$2,$3,null,null,null)',[org,'2020-10-02','2020-10-03']);await login(other);await deny('select public.purchase_price_analysis($1,$2,$3,null,null,null)',[org,'2020-10-02','2020-10-03']);
  });

  await t.test('vendor inflation compares like-for-like unit prices, not changes in spend or volume',async()=>{
   await login(procurement);const po=await value('select public.save_purchase_order($1,null,$2,0,$3,$4)',[org,randomUUID(),{...document,total:'800'},[{...inputs[0],unit_price:'80'}]]);await value('select public.issue_purchase_order($1,$2,1,true)',[org,po]);const l=(await value('select public.get_purchase_order($1,$2)',[org,po])).lines[0].id;
   await login(inventory);await value('select public.record_goods_receipt($1,$2,$3,$4,$5,true)',[org,po,randomUUID(),{date:'2020-10-01',delivery_reference:'PRIOR-COST'},[{order_line_id:l,accepted:'10',rejected:'0',reason:''}]]);await login(procurement);
   const a=await value('select public.purchase_price_analysis($1,$2,$3,null,null,null)',[org,'2020-10-02','2020-10-03']);assert.equal(Number(a.materials[0].prior_price),80);assert.ok(Math.abs(Number(a.materials[0].change_percent)-(1160/11/80-1)*100)<1e-9);assert.ok(Math.abs(Number(a.vendors[0].inflation_percent)-280/880*100)<1e-9);assert.equal(a.vendors[0].comparable_materials,1);
  });
  await t.test('net tax-exclusive costs convert received quantities into the material base unit',async()=>{
   const grams=await value("select id from public.units_of_measure where organisation_id=$1 and code='G'",[org]);const po=await value('select public.save_purchase_order($1,null,$2,0,$3,$4)',[org,randomUUID(),{...document,date:'2020-10-04',needed_by:'2020-10-04',price_basis:'INCLUSIVE',total:'200'},[{...inputs[0],uom_id:grams,quantity:'1000',unit_price:'0.2',tax:'20'}]]);await value('select public.issue_purchase_order($1,$2,1,true)',[org,po]);const l=(await value('select public.get_purchase_order($1,$2)',[org,po])).lines[0].id;
   await login(inventory);const id=await value('select public.record_goods_receipt($1,$2,$3,$4,$5,true)',[org,po,randomUUID(),{date:'2020-10-04',delivery_reference:'GRAMS-COST'},[{order_line_id:l,accepted:'500',rejected:'500',reason:'Damaged'}]]);await login(procurement);const c=await value('select public.receiving_cost_detail($1,$2)',[org,id]);assert.equal(Number(c.rows[0].quantity),0.5);assert.equal(Number(c.rows[0].unit_cost),180);assert.equal(Number(c.rows[0].amount),90);
   await login(inventory);const request=await value('select public.review_goods_receipt_void($1,$2,$3,$4,$5,$6)',[org,id,randomUUID(),'Wrong receiving record','REQUEST','']);await login(finance);await value('select public.review_goods_receipt_void($1,$2,$3,$4,$5,$6)',[org,id,request,'','APPROVE','Checked original delivery']);assert.equal((await value('select public.receiving_cost_detail($1,$2)',[org,id])).rows.length,0);await login(procurement);const latest=await value('select public.po_last_purchase_price($1,$2,$3,$4)',[org,item,kg,'2020-10-04']);assert.equal(latest.source,'GRN');assert.equal(Number(latest.unit_price),100);
  });
  await t.test('anonymous and inactive accounts cannot read or change receiving costs',async()=>{
   await db.exec('reset role;set role anon');await deny('select public.direct_receiving_register($1,1)',[org]);await login(db.fixtureFounder);await value("select public.set_restaurant_access($1,'ACTIVE','INACTIVE','Suspend test access',true)",[org]);await login(procurement);await deny('select public.purchase_price_analysis($1,$2,$3,null,null,null)',[org,'2020-10-01','2020-10-03']);await deny('select public.direct_receiving_register($1,1)',[org]);
  });
 }finally{await db.close();}
});
