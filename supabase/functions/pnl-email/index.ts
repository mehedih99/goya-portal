import {createClient} from 'npm:@supabase/supabase-js@2.49.8';
const env=(n:string)=>Deno.env.get(n)||'';
const db=createClient(env('SUPABASE_URL'),env('SUPABASE_SERVICE_ROLE_KEY'),{auth:{persistSession:false}});
const origin=env('GOYA_PORTAL_ORIGIN')||'https://mehedih99.github.io';
const uuid=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const escape=(s:unknown)=>String(s??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]!));
Deno.serve(async req=>{
 const headers={'Access-Control-Allow-Origin':origin,'Access-Control-Allow-Headers':'content-type,x-goya-session','Access-Control-Allow-Methods':'POST,OPTIONS','Cache-Control':'no-store','Vary':'Origin'};
 const reply=(n:number,v:unknown)=>Response.json(v,{status:n,headers});
 if(req.headers.get('origin')!==origin)return reply(403,{error:'Origin denied'});
 if(req.method==='OPTIONS')return new Response(null,{status:204,headers});if(req.method!=='POST')return reply(405,{error:'Method not allowed'});
 const token=req.headers.get('x-goya-session');if(!token||token.length>512)return reply(401,{error:'Sign in again.'});
 let key:string|undefined;
 try{
  // Read a bounded stream rather than trusting Content-Length.
  const reader=req.body?.getReader();if(!reader)throw Error('Missing request');const chunks:Uint8Array[]=[];let size=0;while(true){const {done,value}=await reader.read();if(done)break;size+=value.length;if(size>8500000){await reader.cancel();return reply(413,{error:'PDF exceeds the email attachment limit.'});}chunks.push(value);}const bytes=new Uint8Array(size);let at=0;for(const c of chunks){bytes.set(c,at);at+=c.length;}
  const body=JSON.parse(new TextDecoder().decode(bytes));if(![body.branch,body.report,body.key].every(v=>typeof v==='string'&&uuid.test(v)))throw Error('Invalid report request');
  if(typeof body.pdf!=='string'||!/^JVBERi0[A-Za-z0-9+/=\r\n]*$/.test(body.pdf))throw Error('A valid report PDF is required');
  const pdf=Uint8Array.from(atob(body.pdf),c=>c.charCodeAt(0));if(pdf.length>6000000||pdf.length<100)throw Error('PDF attachment must be between 100 bytes and 6 MB');
  const hash=[...new Uint8Array(await crypto.subtle.digest('SHA-256',pdf))].map(b=>b.toString(16).padStart(2,'0')).join('');
  const {data,error}=await db.rpc('goya_pnl_workspace',{p_token:token,p_branch:body.branch,p_action:'email_begin',p_data:{report:body.report,key:body.key,sha:hash}});
  if(error)return reply(400,{error:error.message});key=body.key;
  if(data.attempt.state==='accepted')return reply(200,{state:'accepted'});
  const apiKey=env('GOYA_PNL_RESEND_KEY')||env('GOYA_LEAVE_RESEND_KEY'),from=env('GOYA_PNL_FROM_EMAIL')||env('GOYA_LEAVE_FROM_EMAIL');
  if(!apiKey||!from){await db.rpc('goya_pnl_email_result',{p_id:key,p_state:'failed'});return reply(503,{error:'Email service needs sender configuration. Your submitted report remains saved.'});}
  const r=data.report,p=r.payload,branch=String(p.labels.branch),estimated=p.version===6||p.calculated?.provisional,hasEstimates=p.costTypes?.some((t:string)=>t==='estimated'),needsReconciliation=p.calculated?.reconciliation;
  const month=new Date(r.start_date+'T00:00:00Z').toLocaleDateString('en-GB',{month:'long',year:'numeric',timeZone:'UTC'});
  const subject=branch+' | P&L Report | '+month+' | Revision '+r.revision;
  const text='Dear Owner,\n\nPlease find attached the '+branch+' P&L Report for the period '+r.start_date+' to '+r.end_date+', submitted for your review.\n\nThe report summarises revenue, cost of goods sold, operating expenses, and the resulting '+(estimated?'estimated ':'')+'operating profit or loss.\n\n'+(p.version===6?'Cost of Sales is based on Foodics sales records. Supplier purchases and payments are presented separately in the attached report.\n\n':'')+(hasEstimates?'Please note that rent, utilities, and any other expenses marked Estimated have been approximated where confirmed figures were unavailable. These estimates are identified in the report, and the reported result remains provisional pending confirmation of actual expenses.\n\n':'')+(needsReconciliation?'Inventory or purchase sources contain differences requiring reconciliation. The report identifies these differences, and the result remains provisional until they are resolved.\n\n':'')+'Management comments and recommendations, where provided, are included within the attached report.\n\nPlease let us know if you require any clarification or further supporting information.\n\nKind regards,\nGOYA Management';
  const result=await fetch('https://api.resend.com/emails',{method:'POST',headers:{Authorization:'Bearer '+apiKey,'Content-Type':'application/json','Idempotency-Key':'goya-pnl/'+key},body:JSON.stringify({from,to:[data.attempt.recipient],subject,text,html:'<div style="font-family:Arial,sans-serif;color:#18324c;max-width:640px;line-height:1.65"><h2>'+escape(branch)+' · P&amp;L</h2>'+text.split('\n\n').map(x=>'<p>'+escape(x).replaceAll('\n','<br>')+'</p>').join('')+'</div>',attachments:[{filename:branch.replace(/[^a-z0-9]+/gi,'_')+'_P&L_'+r.start_date+'_'+r.end_date+'_R'+r.revision+'.pdf',content:body.pdf}]}),signal:AbortSignal.timeout(20000)});
  const response=await result.json().catch(()=>({}));if(!result.ok){await db.rpc('goya_pnl_email_result',{p_id:key,p_state:'failed'});return reply(502,{error:'The mail provider rejected this send. The report is saved; check the email address and retry.'});}
  const logged=await db.rpc('goya_pnl_email_result',{p_id:key,p_state:'accepted',p_provider:response.id||null});
  if(logged.error)return reply(502,{error:'Mail provider accepted the email, but its history status could not be updated. Retry this same request to reconcile; do not start another send.'});
  return reply(200,{state:'accepted'});
 }catch{if(key)await db.rpc('goya_pnl_email_result',{p_id:key,p_state:'unknown'});return reply(400,{error:key?'Email delivery status is uncertain. Retry this same send to check without creating a duplicate.':'Could not prepare email. Check the report and attachment.'});}
});
