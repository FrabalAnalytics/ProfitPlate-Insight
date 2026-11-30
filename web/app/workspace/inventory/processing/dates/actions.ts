"use server";
import {revalidatePath} from 'next/cache';
import {requireUser,getPlatformAccess} from '@/lib/auth';
import {createClient} from '@/lib/supabase/server';
import {isUuid} from '@/lib/catalogue';
import {stockEntryError} from '@/lib/stock-entry-errors';
export type CorrectionPreview={new_date:string;reason:string;evidence:string;applied:boolean;rows:{id:string;reference:string;old_date:string;centre:string;recipe:string;output_name:string;quantity:string;unit:string}[]};
export type DateCorrectionState={error?:string;preview?:CorrectionPreview;reviewed?:string;success?:boolean};
export async function correctDates(_state:DateCorrectionState,form:FormData):Promise<DateCorrectionState>{
 await requireUser();if(await getPlatformAccess()!=='member')return {error:'Restaurant membership is required.'};
 const org=String(form.get('organisation')??''),request=String(form.get('request')??''),documents=form.getAll('document').map(String).sort();
 const date=String(form.get('date')??''),reason=String(form.get('reason')??'').trim(),intent=String(form.get('intent')??'');
 if(!isUuid(org)||!isUuid(request)||documents.length<1||documents.length>20||documents.some(id=>!isUuid(id))||!/^\d{4}-\d{2}-\d{2}$/.test(date)||reason.length<5||reason.length>1000||!['preview','apply'].includes(intent))return {error:'Select up to 20 batches, choose the actual date and explain the correction.'};
 if(intent==='apply'&&form.get('confirmed')!=='on')return {error:'Confirm the reviewed date correction before applying it.'};
 const client=await createClient(),result=await client.rpc('correct_production_dates',{p_organisation_id:org,p_documents:documents,p_date:date,p_reason:reason,p_request_id:request,p_evidence:String(form.get('evidence')??''),p_apply:intent==='apply'});
 if(result.error)return {error:result.error.code==='22023'||result.error.code==='42501'?result.error.message:stockEntryError(result.error,'production')};
 const preview=result.data as CorrectionPreview;
 if(preview.applied)for(const path of ['/workspace','/workspace/inventory','/workspace/inventory/processing','/workspace/inventory/processing/dates','/workspace/inventory/processing/analysis','/workspace/inventory/statements','/workspace/inventory/sales-consumption','/workspace/reviews','/workspace/performance'])revalidatePath(path);
 return {preview,reviewed:JSON.stringify([documents,date,reason]),success:preview.applied};
}
