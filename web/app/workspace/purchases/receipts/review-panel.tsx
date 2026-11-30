import Link from 'next/link';
import {DataTable,StatusBadge} from '@/app/components/data-table';
import {displayQuantity} from '@/lib/recipes';
import {referenceAmount} from '@/lib/reference-prices';
import {grnState,type GrnReview} from '@/lib/grn-review';
import {GrnReviewForm} from './review-form';
export function GrnReviewPanel({organisation,packet,kind='PO'}:{organisation:string;packet:GrnReview;kind?:'PO'|'DIRECT'}){
 const money=(value:string|null)=>value==null?'-':referenceAmount(value,packet.currency||'NGN');
 return <section className="purchase-panel grn-review-panel"><div className="page-heading-row"><div><h2>{packet.reference}</h2><p>{packet.supplier} | {packet.outlet}</p></div><StatusBadge tone={packet.state==='PENDING'?'warning':packet.state==='REJECTED'||packet.state==='VOIDED'?'danger':'success'}>{grnState(packet.state)}</StatusBadge></div>
 <p>{packet.po_reference?`PO ${packet.po_reference}`:'Delivery without a Purchase Order'} | Received {packet.date} by {packet.received_by}</p><p>Delivery reference: {packet.delivery_reference} | Stock centre: <strong>{packet.site_name??'Choose during review'}</strong></p>
 <DataTable label="PO and GRN comparison" columns={[{label:'Material'},{label:kind==='PO'?'PO ordered':'Expected',numeric:true},{label:'GRN accepted',numeric:true},{label:'GRN rejected',numeric:true},...(kind==='PO'?[{label:'Still outstanding',numeric:true}]:[]),...(packet.financial?[...(kind==='PO'?[{label:'PO net unit cost',numeric:true}]:[]),{label:'GRN net unit cost',numeric:true},{label:'Received net value',numeric:true}]:[])]} rows={(packet.lines??[]).map(l=>({id:l.id,cells:[<span key="name">{l.name}<small>{l.unit}{l.reason?` | ${l.reason}`:''}</small></span>,displayQuantity(l.ordered),displayQuantity(l.accepted),displayQuantity(l.rejected),...(kind==='PO'?[displayQuantity(l.outstanding)]:[]),...(packet.financial?[...(kind==='PO'?[money(l.po_unit_cost)]:[]),money(l.grn_unit_cost),money(l.net_value)]:[])]}))}/>
 {packet.financial&&<p className="history-note">Net unit costs exclude tax. Received value covers accepted quantities only.</p>}
 {packet.state==='PENDING'&&<p role="status">Awaiting independent Finance or management review. Stock and recipe prices have not been updated.</p>}
 {packet.reviewed_at&&<p>Reviewed by {packet.reviewed_by??'Management colleague'} | {packet.reviewed_at.slice(0,10)}{packet.review_note?` | ${packet.review_note}`:''}</p>}
 {packet.state==='REJECTED'&&<p>No stock was added. Resolve the rejection and record a corrected delivery.</p>}
 {packet.can_review&&<GrnReviewForm organisation={organisation} packet={packet} kind={kind} request={crypto.randomUUID()}/>}
 {packet.stock_document_id&&['APPROVED','LEGACY_POSTED'].includes(packet.state)&&<Link className="inline-link" href={`/workspace/inventory?${new URLSearchParams({organisation,document:packet.stock_document_id})}`}>View recorded stock receipt</Link>}
 </section>;
}
