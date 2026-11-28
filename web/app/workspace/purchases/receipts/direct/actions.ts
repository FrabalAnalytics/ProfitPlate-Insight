"use server";
import {redirect} from 'next/navigation';import {revalidatePath} from 'next/cache';import {requireUser} from '@/lib/auth';import {createClient} from '@/lib/supabase/server';import {isUuid} from '@/lib/catalogue';
export type ReceivingState={error?:string};
export async function receivingAction(_state:ReceivingState,form:FormData):Promise<ReceivingState>{
 await requireUser();const org=String(form.get('organisation')??''),id=String(form.get('id')??''),request=String(form.get('request')??''),mode=String(form.get('mode')??''),client=await createClient();
 if(!isUuid(org)||!isUuid(id)||!isUuid(request))return {error:'Refresh this receiving record and try again.'};
 let rows;try{const raw=String(form.get('lines')??'[]');if(raw.length>65536)throw Error();rows=JSON.parse(raw);}catch{return {error:'Check the material lines.'};}
 const result=mode==='CONFIRM'?await client.rpc('confirm_direct_receiving',{p_organisation_id:org,p_id:id,p_revision:Number(form.get('revision')),p_date:String(form.get('date')),p_site_id:String(form.get('site')),p_submitter:String(form.get('submitter')??'').trim(),p_lines:rows,p_confirmed:form.get('confirmed')==='on'}):mode==='LINK'?await client.rpc('link_receiving_invoice',{p_organisation_id:org,p_purchase_id:id,p_request_id:request,p_revision:Number(form.get('revision')),p_mappings:rows}):mode==='PRICE'?await client.rpc('revise_receiving_prices',{p_organisation_id:org,p_kind:String(form.get('kind')),p_receipt_id:id,p_request_id:request,p_revision:Number(form.get('revision')),p_prices:rows,p_reason:String(form.get('reason')??'').trim()}):{error:{code:'22023',message:'Choose a receiving action.'}};
 if(result.error)return {error:['22023','42501'].includes(result.error.code)?result.error.message:'The receiving action could not be saved. Refresh to check its status.'};
 revalidatePath('/workspace','layout');
 if(mode==='LINK')redirect(`/workspace/purchases/invoices?${new URLSearchParams({organisation:org,purchase:id,result:'reconciled'})}`);
 if(mode==='PRICE'&&form.get('kind')==='PO')redirect(`/workspace/purchases/receipts?${new URLSearchParams({organisation:org,receipt:id,order:String(form.get('order')),result:'price-updated'})}`);
 redirect(`/workspace/purchases/receipts/direct?${new URLSearchParams({organisation:org,id,result:mode==='CONFIRM'?'received':'price-updated'})}`);
}
export async function saveDirectReceiving(_state:ReceivingState,form:FormData):Promise<ReceivingState>{
 await requireUser();const org=String(form.get('organisation')??''),request=String(form.get('request')??'');if(!isUuid(org)||!isUuid(request))return {error:'Refresh before saving.'};
 let lines;try{const raw=String(form.get('lines')??'[]');if(raw.length>65536)throw Error();lines=JSON.parse(raw);}catch{return {error:'Check the delivery lines.'};}
 const client=await createClient(),document={supplier_id:String(form.get('supplier')),location_id:String(form.get('location')),date:String(form.get('date')),reference:String(form.get('reference')??'').trim(),price_basis:String(form.get('basis')),total:String(form.get('total'))};
 const result=await client.rpc('save_direct_receiving',{p_organisation_id:org,p_request_id:request,p_id:String(form.get('receiving_id')??'')||null,p_revision:Number(form.get('receiving_revision')??0),p_document:document,p_lines:lines});if(result.error)return {error:['22023','42501'].includes(result.error.code)?result.error.message:'The priced delivery could not be saved. Check the reference and your access.'};
 revalidatePath('/workspace','layout');redirect(`/workspace/purchases/receipts/direct?${new URLSearchParams({organisation:org,id:result.data,result:'prepared'})}`);
}
