import Link from 'next/link';
import {redirect} from 'next/navigation';
import {requireUser,getPlatformAccess,workspacePath} from '@/lib/auth';
import {createClient} from '@/lib/supabase/server';
import {WorkspaceShell} from '@/app/components/workspace-shell';
import {stockEntryError} from '@/lib/stock-entry-errors';
import {DateCorrectionForm,type ProductionDateRecord} from './form';
import '../../inventory.css';import '../../../materials/catalogue.css';
export const instant=false;
export default async function Page({searchParams}:{searchParams:Promise<{organisation?:string;from?:string;to?:string}>}){
 const user=await requireUser(),access=await getPlatformAccess();if(access!=='member')redirect(workspacePath(access));
 const p=await searchParams,client=await createClient(),orgs=await client.from('organisations').select('id,name,time_zone').order('name');
 const org=p.organisation?orgs.data?.find(o=>o.id===p.organisation):orgs.data?.[0];if(!org)redirect('/workspace');
 const today=new Intl.DateTimeFormat('en-CA',{timeZone:org.time_zone,year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date());
 const from=p.from??`${today.slice(0,7)}-01`,to=p.to??today;
 const result=await client.rpc('production_date_records',{p_organisation_id:org.id,p_from:from,p_to:to});
 const rows=(result.data?.rows??[]) as ProductionDateRecord[];
 return <WorkspaceShell email={user.email} restaurantName={org.name} organisationId={org.id} sectionLabel="Correct production dates">
 <Link href={`/workspace/inventory/processing?organisation=${org.id}`}>Back to processing records</Link>
 <h1 className="workspace-title">Correct production dates</h1>
 <p>Select batches recorded on the wrong day. Review the correction before applying it.</p>
 <form method="get" className="stock-filter"><input type="hidden" name="organisation" value={org.id}/><label>Records from<input type="date" name="from" required defaultValue={from}/></label><label>Through<input type="date" name="to" required max={today} defaultValue={to}/></label><button className="secondary-button">Find batches</button></form>
 {result.error?<p role="alert" className="auth-alert">{stockEntryError(result.error,'production')}</p>:<DateCorrectionForm organisation={org.id} records={rows} today={today}/>}
 </WorkspaceShell>;
}
