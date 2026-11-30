"use server";
import {redirect} from 'next/navigation';
import {revalidatePath} from 'next/cache';
import {requireUser,getPlatformAccess,workspacePath} from '@/lib/auth';
import {isUuid} from '@/lib/catalogue';
import {createClient} from '@/lib/supabase/server';
export async function reviewGrn(_previous:{error?:string},form:FormData):Promise<{error?:string}>{
 await requireUser();const access=await getPlatformAccess();if(access!=='member')redirect(workspacePath(access));
 const org=String(form.get('organisation')??''),receipt=String(form.get('receipt')??''),token=String(form.get('request')??''),site=String(form.get('site')??''),kind=String(form.get('kind')??'PO'),decision=String(form.get('decision')??''),evidence=String(form.get('evidence')??''),note=String(form.get('note')??'').trim();
 if(![org,receipt,token].every(isUuid)||site&&!isUuid(site)||!['PO','DIRECT'].includes(kind)||!['APPROVE','REJECT'].includes(decision)||!/^[a-f0-9]{32}$/.test(evidence)||form.get('confirmed')!=='on')return {error:'Review the comparison and confirm your decision.'};
 if(decision==='REJECT'&&!note)return {error:'Enter a reason for rejecting this GRN.'};
 if(decision==='APPROVE'&&!site)return {error:'Choose the receiving stock centre.'};
 const client=await createClient(),result=await client.rpc('review_grn_and_post_stock',{p_organisation_id:org,p_receipt_id:receipt,p_request_id:token,p_evidence:evidence,p_site_id:site||null,p_decision:decision,p_note:note,p_kind:kind});
 if(result.error)return {error:['22023','42501'].includes(result.error.code)?result.error.message:'The review could not be completed. Refresh to check its status before retrying.'};
 revalidatePath('/workspace','layout');
 const order=String(form.get('order')??'');
 redirect(kind==='DIRECT'?`/workspace/purchases/receipts/direct?${new URLSearchParams({organisation:org,id:receipt,result:decision.toLowerCase()})}`:`/workspace/purchases/receipts?${new URLSearchParams({organisation:org,order,receipt,result:decision.toLowerCase()})}`);
}
