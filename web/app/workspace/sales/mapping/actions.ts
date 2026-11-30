"use server";
import {requireUser,getPlatformAccess,workspacePath} from '@/lib/auth';
import {redirect} from 'next/navigation';import {revalidatePath} from 'next/cache';import {createClient} from '@/lib/supabase/server';import {isUuid} from '@/lib/catalogue';
export async function savePosMapping(_state:{error?:string},form:FormData):Promise<{error?:string}>{
 await requireUser();const access=await getPlatformAccess();if(access!=='member')redirect(workspacePath(access));
 const org=String(form.get('organisation')??''),id=String(form.get('id')??''),revision=Number(form.get('revision'));if(!isUuid(org)||!isUuid(id)||!Number.isInteger(revision)||revision<0||form.get('confirmed')!=='on')return{error:'Review the POS mapping and confirm it before saving.'};
 let config,menus;try{const a=String(form.get('config')??''),b=String(form.get('menus')??'');if(a.length>32768||b.length>131072)throw new Error();config=JSON.parse(a);menus=JSON.parse(b);}catch{return{error:'The mapping is too large or invalid. Refresh and try again.'};}
 const client=await createClient(),result=await client.rpc('save_pos_sales_profile',{p_organisation_id:org,p_id:id,p_revision:revision,p_name:String(form.get('name')??'').trim(),p_source_system:String(form.get('source_system')??'').trim(),p_active:form.get('active')==='on',p_config:config,p_menus:menus});
 if(result.error)return{error:['22023','42501'].includes(result.error.code)?result.error.message:'The POS mapping could not be saved. Refresh to check its status.'};
 revalidatePath('/workspace/sales');revalidatePath('/workspace/sales/mapping');redirect(`/workspace/sales/mapping?${new URLSearchParams({organisation:org,id:result.data,result:'saved'})}`);
}
