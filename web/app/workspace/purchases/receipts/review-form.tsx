"use client";
import {useActionState,useId,useState} from 'react';
import {reviewGrn} from './review-actions';
import type {GrnReview} from '@/lib/grn-review';
export function GrnReviewForm({organisation,packet,kind,request}:{organisation:string;packet:GrnReview;kind:'PO'|'DIRECT';request:string}){
 const [state,action,pending]=useActionState(reviewGrn,{}),id=useId(),[decision,setDecision]=useState('APPROVE');
 return <form action={action} className="procurement-no-print" aria-busy={pending}><input type="hidden" name="organisation" value={organisation}/><input type="hidden" name="receipt" value={packet.id}/><input type="hidden" name="order" value={packet.order_id??''}/><input type="hidden" name="kind" value={kind}/><input type="hidden" name="request" value={request}/><input type="hidden" name="evidence" value={packet.evidence}/><fieldset disabled={pending}>
 {packet.site_id?<input type="hidden" name="site" value={packet.site_id}/>:<div className="setup-field"><label htmlFor={id+'-site'}>Receiving stock centre</label><select id={id+'-site'} name="site" required={decision==='APPROVE'} defaultValue=""><option value="">Choose receiving centre</option>{packet.sites.map(s=><option key={s.id} value={s.id}>{s.name}</option>)}</select></div>}
 <div className="setup-field-grid"><div className="setup-field"><label htmlFor={id+'-decision'}>Review decision</label><select id={id+'-decision'} name="decision" value={decision} onChange={e=>setDecision(e.target.value)}><option value="APPROVE">Approve &amp; add to stock</option><option value="REJECT">Reject GRN</option></select></div><div className="setup-field"><label htmlFor={id+'-note'}>{decision==='REJECT'?'Rejection reason':'Review note (optional)'}</label><textarea id={id+'-note'} name="note" maxLength={1000} rows={2} required={decision==='REJECT'}/></div></div>
 <label className="invoice-confirm"><input type="checkbox" name="confirmed" required/>I checked the delivery quantities, prices and receiving centre.</label>
 {state.error&&<p className="auth-alert" role="alert">{state.error}</p>}<button className="auth-button" disabled={pending}>{pending?'Saving review...':decision==='APPROVE'?'Approve & add to stock':'Reject GRN'}</button>
 </fieldset></form>;
}
