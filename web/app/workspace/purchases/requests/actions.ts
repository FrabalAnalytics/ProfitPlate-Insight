"use server";
import {revalidatePath} from 'next/cache';
import {redirect} from 'next/navigation';
import {requireUser,getPlatformAccess} from '@/lib/auth';
import {createClient} from '@/lib/supabase/server';
import {isUuid} from '@/lib/catalogue';
export type RequestActionState={error?:string};
async function context(form:FormData){await requireUser();if(await getPlatformAccess()!=='member')throw new Error('Restaurant membership is required.');const org=String(form.get('organisation')??'');if(!isUuid(org))throw new Error('Choose a valid restaurant.');return {org,client:await createClient()};}
function errorText(error:unknown){return {error:error instanceof Error?error.message:'The purchase request could not be saved. Refresh and try again.'};}
function check(error:{code?:string;message:string}|null){if(error)throw new Error(['22023','42501'].includes(error.code??'')?error.message:'Purchase requests could not be saved. Refresh and try again.');}
function json(form:FormData,key:string){const raw=String(form.get(key)??'');if(raw.length>65536)throw new Error('Use up to 50 materials.');return JSON.parse(raw);}
function refresh(){for(const path of ['/workspace','/workspace/purchases/requests','/workspace/purchases/orders'])revalidatePath(path);}
export async function submitRequest(_state:RequestActionState,form:FormData):Promise<RequestActionState>{let org:string,id:string;try{
 const auth=await context(form);org=auth.org;const token=String(form.get('submission')??'');if(!isUuid(token)||form.get('confirmed')!=='on')throw new Error('Review the materials before sending them to Procurement.');
 const result=await auth.client.rpc('submit_purchase_request',{p_organisation_id:org,p_submission_id:token,p_document:json(form,'document'),p_lines:json(form,'lines')});check(result.error);id=result.data;refresh();
 }catch(error){return errorText(error);}redirect(`/workspace/purchases/requests?${new URLSearchParams({organisation:org,request:id,result:'sent'})}`);
}
export async function actOnRequest(_state:RequestActionState,form:FormData):Promise<RequestActionState>{let org:string,id:string,resultMessage:string;try{
 const auth=await context(form);org=auth.org;id=String(form.get('request')??'');const token=String(form.get('command')??''),revision=Number(form.get('revision')),intent=String(form.get('intent')??''),note=String(form.get('note')??'').trim();
 if(!isUuid(id)||!isUuid(token)||!Number.isInteger(revision)||revision<1)throw new Error('Refresh before acting on this request.');
 let result;
 if(intent==='LINK'||intent==='UNLINK'){
  const order=String(form.get('order')??'');if(!isUuid(order)||form.get('confirmed')!=='on')throw new Error('Select the issued PO and confirm the request link.');
  if(intent==='LINK')result=await auth.client.rpc('link_purchase_request_order',{p_organisation_id:org,p_request_id:id,p_revision:revision,p_command_id:token,p_order_id:order,p_allocations:json(form,'allocations')});
  else result=await auth.client.rpc('unlink_purchase_request_order',{p_organisation_id:org,p_request_id:id,p_revision:revision,p_command_id:token,p_order_id:order,p_reason:note});
 }else result=await auth.client.rpc('act_purchase_request',{p_organisation_id:org,p_request_id:id,p_revision:revision,p_command_id:token,p_action:intent,p_note:note});
 check(result.error);resultMessage=intent;refresh();
 }catch(error){return errorText(error);}redirect(`/workspace/purchases/requests?${new URLSearchParams({organisation:org,request:id,result:resultMessage})}`);
}
export async function markRequestSeen(org:string,id:string):Promise<RequestActionState>{try{
 await requireUser();if(await getPlatformAccess()!=='member'||!isUuid(org)||!isUuid(id))throw new Error('Request access is required.');
 const client=await createClient(),result=await client.rpc('mark_purchase_request_seen',{p_organisation_id:org,p_request_id:id});check(result.error);revalidatePath('/workspace/purchases/requests');return {};
 }catch{return {error:'Your view could not be recorded. Refresh this request to try again.'};}}
