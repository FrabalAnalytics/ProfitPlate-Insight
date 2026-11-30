"use client";
import {TransactionTable} from '@/app/components/transaction-table';import type {SalesBatch} from '@/lib/sales-imports';import {displayQuantity} from '@/lib/recipes';import {referenceAmount} from '@/lib/reference-prices';
export function SalesSourceReview({batch}:{batch:SalesBatch}){
 const table=(rows:SalesBatch['report']['rows'],label:string)=><TransactionTable label={label} amountLabel="Net sales" rows={rows.map(row => ({
     id: String(row.row), date: row.source.Sale_Date, reference: `${row.source.Transaction_Ref} / ${row.source.Line_Ref}`,
     item: row.prepared?.menu_name ?? row.source.Menu_Name ?? row.source.Menu_Code,
     context: row.prepared ? `${row.prepared.location_name} · Saved menu version ${row.prepared.menu_version}` : row.source.Location_Code,
     quantity: displayQuantity(row.source.Quantity),
     amount: row.prepared ? referenceAmount(row.prepared.net_revenue, row.prepared.currency_code) : "Unresolved",
     status: row.state === "READY" ? batch.state === "POSTED" ? "Recorded" : "Ready" : row.state === "DUPLICATE" ? "Already recorded" : "Needs correction",
     attention: row.state === "REJECTED" || row.warnings.length > 0,
     notices: row.findings.length || row.warnings.length ? <>{row.findings.map((finding,index) => <p key={`f-${index}`} className="field-error">{finding}</p>)}{row.warnings.map((warning,index) => <p key={`w-${index}`} className="sales-warning">{warning}</p>)}</> : null,
     details: <><p>Row {row.row} · Source {row.source.Source_System} · Menu {row.source.Menu_Name??row.source.Menu_Code} · Channel {row.source.Channel_Code}</p>{row.prepared && <dl><div><dt>Matched selling menu</dt><dd>{row.prepared.menu_name} / version {row.prepared.menu_version}</dd></div><div><dt>Recipe</dt><dd>{row.prepared.recipe_name??'See saved menu version'}</dd></div><div><dt>Stock centre on sale date</dt><dd>{row.prepared.stock_centre??'Not assigned - stock consumption needs review'}</dd></div>{row.prepared.consumption_mode&&<div><dt>Stock method</dt><dd>{row.prepared.consumption_mode==='FINISHED'?'Stocked finished item':'Recipe ingredients and stocked preparations'}</dd></div>}{row.prepared.menu_match_basis&&<div><dt>Menu match</dt><dd>{row.prepared.menu_match_basis}</dd></div>}<div><dt>Recorded net revenue, excluding tax</dt><dd>{referenceAmount(row.prepared.net_revenue,row.prepared.currency_code)}</dd></div><div><dt>Source discount / tax</dt><dd>{referenceAmount(row.prepared.discount,row.prepared.currency_code)} / {referenceAmount(row.prepared.tax,row.prepared.currency_code)}</dd></div><div><dt>Customer total</dt><dd>{referenceAmount(row.prepared.customer_total,row.prepared.currency_code)}</dd></div></dl>}</>,
   }))}/>;
 if(!batch.pos_profile)return table(batch.report.rows,'Sales import lines');
 const exceptions=batch.report.rows.filter(r=>r.state==='REJECTED'||r.warnings.length>0||r.state!=='DUPLICATE'&&(!r.prepared?.stock_centre||!['Saved POS match','Recorded receipt'].includes(r.prepared?.menu_match_basis??'')));
 return <>{exceptions.length?<><h3>Check these sales lines</h3><p className="setup-help">New menu matches, missing stock mappings and validation findings appear here.</p>{table(exceptions,'Sales exceptions')}</>:<p className="setup-help">No new or changed matches need attention. Review the receipt totals before saving.</p>}<details><summary>View all sales lines ({batch.report.rows.length})</summary>{table(batch.report.rows,'Sales import lines')}</details></>;
}
