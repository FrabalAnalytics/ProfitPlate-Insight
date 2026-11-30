"use server";
import {revalidatePath} from 'next/cache';
import {requireUser,getPlatformAccess} from '@/lib/auth';
import {createClient} from '@/lib/supabase/server';
import {isUuid} from '@/lib/catalogue';
import type {PoAmendmentValue} from '@/lib/procurement';
export type AmendmentState={error?:string;preview?:{before:PoAmendmentValue;after:PoAmendmentValue;evidence:string};reviewed?:string;success?:boolean};
export async function amendOrder(_state:AmendmentState,form:FormData):Promise<AmendmentState>{
 await requireUser();if(await getPlatformAccess()!=='member')return {error:'Restaurant membership is required.'};
 const org=String(form.get('organisation')??''),order=String(form.get('order')??''),request=String(form.get('request')??''),revision=Number(form.get('revision')),reason=String(form.get('reason')??'').trim(),intent=String(form.get('intent')??'');
 if(!isUuid(org)||!isUuid(order)||!isUuid(request)||!Number.isInteger(revision)||reason.length<5||reason.length>1000||!['preview','apply'].includes(intent))return {error:'Explain the amendment and review the updated quantities and prices.'};
 if(intent==='apply'&&form.get('confirmed')!=='on')return {error:'Confirm the reviewed amendment before applying it.'};
 let lines:unknown;try{const raw=String(form.get('lines')??'');if(raw.length>65536)throw new Error();lines=JSON.parse(raw);}catch{return {error:'Check the PO line quantities and prices.'};}
 const client=await createClient(),result=await client.rpc('amend_issued_purchase_order',{p_organisation_id:org,p_order_id:order,p_request_id:request,p_revision:revision,p_lines:lines,p_reason:reason,p_evidence:String(form.get('evidence')??''),p_apply:intent==='apply'});
 if(result.error)return {error:['22023','42501'].includes(result.error.code)?result.error.message:'The PO amendment could not be saved. Refresh and try again.'};
 if(result.data.applied){for(const path of ['/workspace/purchases/orders','/workspace/purchases/receipts','/workspace/purchases/invoices','/workspace','/workspace/performance/exposure'])revalidatePath(path);return {success:true};}
 return {preview:result.data,reviewed:JSON.stringify([lines,reason])};
}
