(() => {
 'use strict';
 const $=id=>document.getElementById(id),ctx=()=>window.GoyaStaff?._liveContext?.()||{},esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
 let db,data=null,loading=false,noticeIndex=0,paused=false,noticeTimer=null,tickTimer=null,refreshTimer=null,offset=0,pushBusy=false,pushEnabled=false,pushEpoch=0,registration=null,requestId=0;
 const mins=n=>{n=Math.max(0,Math.floor(Number(n)||0));return `${Math.floor(n/60)}h ${String(n%60).padStart(2,'0')}m`;};
 const uae=v=>v?new Date(v).toLocaleTimeString('en-AE',{hour:'numeric',minute:'2-digit',timeZone:'Asia/Dubai'}):'—';
 async function rpc(name,args={}){const token=ctx().token;if(!token)throw Error('Please sign in again.');if(!db)db=window.supabase.createClient(GOYA_CONFIG.SUPABASE_URL,GOYA_CONFIG.SUPABASE_ANON_KEY,{auth:{persistSession:false,autoRefreshToken:false}});const {data,error}=await db.rpc(name,{p_token:token,...args});if(error)throw Error(error.message);return data;}
 function visible(){return !$('staffDashboard')?.classList.contains('hidden')&&!document.hidden;}
 function totals(row,rules={},live=false){
  if(row.legacy_precalc)return row.legacy_precalc;if(window.GoyaOT)return GoyaOT.totals(row,rules,live?Date.now()+offset:0);
  let work=0;const now=Date.now()+offset;
  for(const s of row.sessions||[]){const a=Date.parse(s.check_in_at),b=s.check_out_at?Date.parse(s.check_out_at):(live?now:a);if(Number.isFinite(a)&&Number.isFinite(b)&&b>a)work+=(b-a)/60000;}
  const regular=Number(rules.regular_net_minutes??480),breakMinutes=Number(rules.break_minutes??60),breakTaken=live&&rules.force_no_break?false:row.break_taken!==false;
  const target=regular+(breakTaken?breakMinutes:0),net=Math.max(0,work-(breakTaken?breakMinutes:0));return {work,net,ot:Math.max(0,Math.floor(net-regular)),target,breakTaken};
 }
 function mergedMonth(payload){
  const final=new Map((payload.legacy?.records||[]).map(r=>[r.operational_date,r])),legacy=new Map();
  for(const r of payload.legacy?.submissions||[])if(!legacy.has(r.operational_date))legacy.set(r.operational_date,r);
  for(const [date,r]of final)legacy.set(date,r);
  const converted=new Map([...legacy].map(([date,r])=>{const ss=r.day_off?[]:[{check_in_at:r.punch_in,check_out_at:r.punch_out},...(r.split_shift?[{check_in_at:r.shift2_in,check_out_at:r.shift2_out}]:[])].filter(s=>s.check_in_at);const c=totals({sessions:ss,break_taken:r.break_taken},payload.today?.rules);const net=r.net_work_minutes==null?c.net:Number(r.net_work_minutes);return[date,{operational_date:date,classification:r.day_off?'Day Off':'Duty',late_minutes:Number(r.late_minutes)||0,sessions:ss,legacy:true,legacy_precalc:{...c,net,ot:Math.max(0,Math.floor(net-480))}}];}));
  const result=[];for(const r of payload.attendance?.rows||[]){if(!(r.sessions||[]).length&&r.classification==='Day Off - Pending Review'&&converted.has(r.operational_date))result.push(converted.get(r.operational_date));else result.push(r);converted.delete(r.operational_date);}return [...result,...converted.values()];
 }
 function needsReview(r,today){const ss=r.sessions||[];return (!ss.length&&r.classification==='Day Off - Pending Review'&&r.operational_date<today)||ss.some(s=>s.check_in_verified===false||s.check_out_at&&s.check_out_verified===false||!s.check_out_at&&r.operational_date<today);}
 function render(){
  if(!data)return;const name=ctx().user?.name||'Staff',hour=Number(new Intl.DateTimeFormat('en-GB',{hour:'2-digit',hourCycle:'h23',timeZone:'Asia/Dubai'}).format(new Date(Date.now()+offset)));
  $('dashGreeting').textContent=`Good ${hour<12?'morning':hour<17?'afternoon':'evening'}, ${name}`;
  $('dashDate').textContent=new Date(Date.now()+offset).toLocaleDateString('en-AE',{weekday:'long',day:'numeric',month:'long',year:'numeric',timeZone:'Asia/Dubai'});
  const orders=data.orders||{};$('dashOrders').innerHTML=['Pending','Ordered','Received','Not Received'].map(st=>`<button class="dash-order-stat ${st==='Pending'?'pending':''}" ${['Pending','Ordered'].includes(st)?`onclick="GoyaStaff.openDashboardOrders('${st}')"`:'onclick="GoyaStaff.openMonthHistory()"'}><strong>${Number(orders[st])||0}</strong><span>${esc(st)}</span><small>${['Pending','Ordered'].includes(st)?'All dates':'This month'}</small></button>`).join('');
  $('dashMonthLabel').textContent=new Date(data.month+'T12:00:00').toLocaleDateString('en-AE',{month:'long',year:'numeric'});
  const rows=mergedMonth(data),summary={duty:0,off:0,leave:0,net:0,ot:0,late:0,review:0};
  const today=data.today.operational_date;
  for(const r of rows){const ss=r.sessions||[],c=totals(r,data.today.rules,false);if(ss.length){summary.duty++;summary.net+=c.net;summary.ot+=c.ot;}else if(['Weekly Off','Day Off','Public Holiday'].includes(r.classification))summary.off++;else if(/Leave/.test(r.classification||''))summary.leave++;if(Number(r.late_minutes)>0)summary.late++;if(needsReview(r,today))summary.review++;}
  $('dashMonthly').innerHTML=[['Duty Days',summary.duty],['Off / Holiday',summary.off],['Leave',summary.leave],['Net Hours',mins(summary.net)],['Overtime',mins(summary.ot)],['Late Days',summary.late]].map(([k,v])=>`<div><span>${k}</span><strong>${v}</strong></div>`).join('');
  $('dashAttention').textContent=summary.review?`${summary.review} attendance record${summary.review===1?'':'s'} need review. Open My Attendance for details.`:'No outstanding attendance issues.';
  const a=ctx().user?.access||{};$('dashQuick').innerHTML=[['History','staffHistory',['order','production','wastage','inventory'].some(k=>a[k])],['Production','staffProduction',a.production],['Wastage','staffWastage',a.wastage],['Inventory','staffInventory',a.inventory],['Additional Info','staffInfo',(ctx().data?.info_pages||[]).length],['Feedback','staffComplaint',true]].filter(x=>x[2]).map(([label,id])=>`<button class="btn secondary" onclick="GoyaDashboard.go('${id}')">${label} →</button>`).join('');
  $('dashOperations').textContent=`Team activity this month: ${Number(data.operations?.production)||0} production entries · ${Number(data.operations?.wastage)||0} wastage entries`;
  renderNotice();renderClock();
 }
 function renderClock(){renderDutyCard();if(rosterPublication&&!recentPublication()){rosterPublication=null;renderNotice();}if(!data)return;const d=data.today,ss=d.sessions||[],open=ss.find(s=>!s.check_out_at),row={...(d.day||{}),operational_date:d.operational_date,sessions:ss},c=totals(row,d.rules,true),status=open?'On Duty':ss.length?'Completed':d.day?.classification&&d.day.classification!=='Day Off - Pending Review'?d.day.classification:'Not checked in yet';
  $('dashTodayStatus').textContent=status;$('dashTodayStatus').classList.toggle('on',!!open);$('dashCheckIn').textContent=uae(ss[0]?.check_in_at);const outs=ss.filter(s=>s.check_out_at).sort((a,b)=>Date.parse(b.check_out_at)-Date.parse(a.check_out_at));$('dashCheckOut').textContent=uae(outs[0]?.check_out_at);
  $('dashWorked').textContent=mins(c.work);$('dashTarget').textContent=mins(c.target);$('dashBreak').textContent=d.rules?.force_no_break?'No break · set by Admin':c.breakTaken?'Break included':'No break';$('dashRemaining').textContent=mins(Math.ceil(Math.max(0,c.target-(c.otPolicy?c.creditedSeconds/60:c.work))));$('dashProgress').value=Math.min(100,(c.otPolicy?c.creditedSeconds/60:c.work)/c.target*100);
  $('dashReminderTime').textContent=c.otDisabled&&c.remainingSeconds<=0?'Overtime is currently disabled by management. Check Out when finished.':open?(c.work>=c.target?'Duty target reached':`Reminder ${c.work>=c.target-15?'is due now':`in ${mins(Math.ceil(c.target-15-c.work))}`} · ${c.target/60}h target`):'Reminder runs only while checked in';
 }
 let rosterPublication=null;
 function recentPublication() {
  const age=Date.now()-Date.parse(rosterPublication?.published_at);
  return Number.isFinite(age)&&age>=0&&age<48*60*60*1000;
 }
 function scheduleNotice() {
  if(!recentPublication())return null;
  const week=rosterPublication.week;
  if(!/^\d{4}-\d{2}-\d{2}$/.test(week||''))return null;
  const start=new Date(week+'T00:00:00Z'),end=new Date(start);
  if(Number.isNaN(start.getTime()))return null;
  end.setUTCDate(end.getUTCDate()+6);
  const format=new Intl.DateTimeFormat('en-GB',{day:'numeric',month:'short',year:'numeric',timeZone:'UTC'});
  return {title:'New schedule published',body:format.formatRange(start,end),published_at:rosterPublication.published_at,roster:true};
 }
 let dutyWindow=null,dutyRenderKey='',dutyReloadDate='';
 const dutyDateFormat=new Intl.DateTimeFormat('en-GB',{weekday:'short',day:'numeric',month:'short',timeZone:'UTC'});
 const dutyNowFormat=new Intl.DateTimeFormat('en-GB',{timeZone:'Asia/Dubai',year:'numeric',month:'2-digit',day:'2-digit',hour:'2-digit',minute:'2-digit',hourCycle:'h23'});
 function dutyNow() {
  const parts=Object.fromEntries(dutyNowFormat.formatToParts(new Date(Date.now()+offset)).map(item=>[item.type,item.value]));
  return {date:parts.year+'-'+parts.month+'-'+parts.day,time:parts.hour+':'+parts.minute};
 }
 function nextDutyDate(date) {
  const next=new Date(date+'T00:00:00Z');
  next.setUTCDate(next.getUTCDate()+1);
  return next.toISOString().slice(0,10);
 }
 function dutyTime(value) {
  const [hour,minute]=value.split(':');
  const hours=Number(hour);
  return (hours%12||12)+':'+minute+(hours>=12?' PM':' AM');
 }
 function dutyActivity(now,today) {
  if(!dutyWindow||dutyWindow.unavailable||dutyWindow.date!==now.date)return ['wave','Hi!'];
  const attendance=data?.today,ss=attendance?.sessions||[];
  if(ss.some(session=>!session.check_out_at)) {
   const c=totals({...attendance.day,sessions:ss},attendance.rules,true);
   if(c.target>0&&c.work>=c.target)return ['celebrate','Great work!'];
   return c.target>0&&c.work>=c.target-15?['celebrate','Almost done!']:['work','You’ve got this!'];
  }
  const minute=value=>Number(value.slice(0,2))*60+Number(value.slice(3,5));
  if(today?.kind==='Shift'&&(today.segments||[]).some(segment=>{
   const remaining=minute(segment.start)-minute(now.time);
   return remaining>=0&&remaining<=30;
  }))return ['ready','Get ready!'];
  if(today?.kind==='Weekly Off'&&now.time<'16:00')return ['celebrate','Enjoy your day!'];
  if(today&&today.kind!=='Shift'&&today.kind!=='Weekly Off'&&now.time<'16:00')return ['care','Take care'];
  if(attendance?.operational_date===now.date&&ss.length)return ['celebrate','Well done!'];
  if(now.time>='22:00'||now.time<'06:00')return ['rest','Rest well'];
  if(dutyWindow.tomorrow?.kind==='Weekly Off'&&today?.kind==='Shift'&&now.time>=today.segments?.[0]?.start)return ['celebrate','Day off next!'];
  return ['wave',now.time<'12:00'?'Good morning!':now.time<'17:00'?'Hello!':'Good evening!'];
 }
 function renderDutyCard() {
  const node=$('dashTomorrow');
  if(!node)return;
  const now=dutyNow(),today=dutyWindow?.date===now.date?dutyWindow.today:null;
  if(dutyWindow&&dutyWindow.date!==now.date&&dutyReloadDate!==now.date) {
   dutyReloadDate=now.date;
   void window.GoyaRoster?.reminder();
  }
  const start=today?.kind==='Shift'?today.segments?.[0]?.start:null;
  const showToday=today&&(start?now.time<start:now.time<'16:00');
  const period=showToday?'Today':'Tomorrow';
  const selectedDate=showToday?now.date:nextDutyDate(now.date);
  const day=dutyWindow?.date===now.date?(showToday?today:dutyWindow.tomorrow):null;
  const segments=day?.kind==='Shift'?day.segments||[]:[];
  const shift=segments.length>0,off=day?.kind==='Weekly Off';
  const unavailable=dutyWindow?.unavailable||!!dutyWindow&&dutyWindow.date!==now.date;
  const event=day?.kind==='Event';
  const heading=event?period+'’s Event Assignment':off?period+'’s Day Off':day&&!shift?period+'’s Leave':period+'’s Duty';
  const hint=!dutyWindow?'Loading schedule…':unavailable?'Schedule unavailable. Open My Schedule to retry.':
   event?'Working hours are in the Event branch schedule.':shift?'Be on time':off?'Enjoy your day':day?'Take care':'Schedule not published yet';
  const [activity,message]=dutyActivity(now,today);
  const key=JSON.stringify([selectedDate,heading,day,hint,activity,message]);
  if(key===dutyRenderKey)return;
  dutyRenderKey=key;
  node.dataset.activity=activity;
  const companionMessage=node.querySelector('.dash-companion-message');
  if(companionMessage)companionMessage.textContent=message;
  node.querySelector('.dash-clock-label').textContent=heading;
  $('dashDutyDate').textContent=dutyDateFormat.format(new Date(selectedDate+'T00:00:00Z'));
  const time=$('dashTomorrowTime');
  time.replaceChildren();
  if(shift) {
   for(const segment of segments) {
    const line=document.createElement('span');
    line.textContent=dutyTime(segment.start)+' – '+dutyTime(segment.end);
    if(segment.end<segment.start) {
     const suffix=document.createElement('small');
     suffix.className='dash-duty-overnight';
     suffix.textContent=' (+1 day)';
     line.append(suffix);
    }
    time.append(line);
   }
  } else {
   time.textContent=event?'EVENT':off?(showToday?'Today is your day off':'Tomorrow is your day off'):day?.kind||'—';
  }
  $('dashTomorrowHint').textContent=hint;
  node.dataset.kind=shift?'shift':off?'off':'other';
  const description=shift?segments.map(item=>dutyTime(item.start)+'–'+dutyTime(item.end)+(item.break?' · '+item.break+'m break':'')).join(' / '):time.textContent;
  node.setAttribute('aria-label',heading+' · '+$('dashDutyDate').textContent+' · '+description+'. '+hint+'. Open My Schedule.');
  node.title=description;
 }
 function setDutyWindow(window,publication) {
  dutyWindow=window;
  dutyReloadDate='';
  renderDutyCard();
  const was=rosterPublication?.published_at;
  rosterPublication=publication||null;
  if(was!==rosterPublication?.published_at)noticeIndex=0;
  renderNotice();
 }

 let noticeOrder='';
 function renderNotice() {
  const announcement=scheduleNotice(),ns=[...(announcement?[announcement]:[]),...(data?.notices||[])].sort((a,b)=>(Date.parse(b.published_at||b.created_at||b.updated_at)||0)-(Date.parse(a.published_at||a.created_at||a.updated_at)||0));
  const order=ns.map(n=>String(n.id||n.title)+':'+(n.published_at||n.created_at||n.updated_at||'')).join('|');if(order!==noticeOrder){noticeIndex=0;noticeOrder=order;}
  if(!ns.length){$('dashNoticeContent').innerHTML='<span class="dash-eyebrow">NOTICE BOARD</span><h2>No new notices</h2><p>Management updates will appear here.</p>';$('dashNoticeControls').hidden=true;return;}
  noticeIndex=((noticeIndex%ns.length)+ns.length)%ns.length;
  const n=ns[noticeIndex];
  $('dashNoticeContent').innerHTML='<span class="dash-eyebrow">NOTICE BOARD '+(n.important?'<b class="dash-important">IMPORTANT</b>':'')+
   '</span><h2>'+esc(n.title)+'</h2><p>'+esc(n.body)+'</p>'+
   (n.roster?'<button class="dash-schedule-link" type="button" data-open-schedule>View My Schedule →</button>':'')+
   '<small>'+(n.roster?'Published':'Management')+' · '+esc(new Date(n.published_at||n.created_at||n.updated_at).toLocaleDateString('en-AE',{day:'numeric',month:'short',timeZone:'Asia/Dubai'}))+'</small>';
  $('dashNoticeContent').querySelector('[data-open-schedule]')?.addEventListener('click',()=>go('staffSchedule'));
  $('dashNoticeControls').hidden=ns.length<2;
  $('dashNoticePosition').textContent=(noticeIndex+1)+' / '+ns.length;
  $('dashNoticePause').textContent=paused?'Play':'Pause';
  $('dashNoticePause').setAttribute('aria-pressed',String(paused));
 }

 function step(n){noticeIndex+=n;renderNotice();if($('dashNoticeContent'))$('dashNoticeContent').scrollTop=0;}function togglePause(){paused=!paused;renderNotice();}
 async function open(force=false){if(loading||!ctx().token)return;startTimers();if(force||!data)window.GoyaRoster?.reminder();if(data&&!force){renderClock();return;}const id=++requestId,token=ctx().token;loading=true;$('dashLoading').hidden=false;$('dashError').textContent='';
  try{const result=await rpc('goya_staff_dashboard');if(id!==requestId||token!==ctx().token)return;data=result;offset=Date.parse(data.server_now)-Date.now();render();await syncPushState();}
  catch(e){if(id===requestId){
  $('dashError').textContent='Dashboard could not refresh: '+e.message+' ';
  const retry=document.createElement('button');retry.type='button';retry.className='btn secondary';
  retry.textContent='Retry';retry.onclick=()=>open(true);$('dashError').append(retry);
 }}
  finally{if(id===requestId){loading=false;$('dashLoading').hidden=true;}}
 }
 function go(id){if(id==='staffHistory')return window.GoyaStaff.openMonthHistory();const btn=document.querySelector(`.nav button[onclick*="'${id}'"]`);window.GoyaStaff.nav(btn,id);if(id==='staffLiveAttendance')window.GoyaLiveAttendance.open();if(id==='staffSchedule')window.GoyaRoster?.open();}
 async function serviceWorker(){if(!('serviceWorker'in navigator))throw Error('This browser does not support reminders.');if(!registration)registration=await navigator.serviceWorker.register('sw.js');return navigator.serviceWorker.ready;}
 function keyBytes(s){const raw=atob(s.replace(/-/g,'+').replace(/_/g,'/'));return Uint8Array.from(raw,c=>c.charCodeAt(0));}
 async function syncPushState(){return setupPush(false);}
 async function togglePush(){return setupPush(true);}
 async function setupPush(ask){
  if(pushBusy||!ctx().token)return;const expected=ctx().token,epoch=pushEpoch,same=()=>ctx().token===expected&&pushEpoch===epoch;
  const label=$('dashPushStatus'),button=$('dashPushAllow');if(!label||!button)return;pushBusy=true;button.disabled=true;button.hidden=true;
  try{
   if(!('Notification'in window)||!('PushManager'in window)){label.textContent='Notifications are unavailable here. On iPhone, add GOYA Portal to the Home Screen and open it there.';return;}
   let permission=Notification.permission;
   // Ask only from the explicit Allow button, preserving the browser user gesture.
   if(ask&&permission==='default')permission=await Notification.requestPermission();if(!same())return;
   if(permission==='denied'){pushEnabled=false;label.textContent='Notifications are blocked. Allow GOYA Portal notifications in your browser/device settings.';return;}
   if(permission!=='granted'){pushEnabled=false;label.textContent='Allow GOYA notifications once to receive duty reminders and management notices.';button.textContent='Allow notifications';button.hidden=false;return;}
   const reg=await serviceWorker();if(!same())return;
   let sub=await reg.pushManager.getSubscription();if(!same())return;
   if(!sub){if(!data?.push_public_key)throw Error('Notifications are not configured yet. Please try again later.');sub=await reg.pushManager.subscribe({userVisibleOnly:true,applicationServerKey:keyBytes(data.push_public_key)});if(!same())return;}
   const saved=await rpc('goya_staff_push_state',{p_endpoint:sub.endpoint});if(!same())return;
   if(!saved?.enabled){await rpc('goya_staff_push',{p_subscription:sub.toJSON(),p_enabled:true});if(!same())return;}
   pushEnabled=true;label.textContent='Notifications are on for this device. Duty reminders and management notices are enabled.';
  }catch(error){if(same()){label.textContent=error.message||'Notifications could not connect. Try again when online.';button.textContent='Retry notifications';button.hidden=false;}}
  finally{if(same()){pushBusy=false;button.disabled=false;}}
 }
 async function logout(){pushEpoch++;pushBusy=false;const expected=ctx().token;let sub;
  try{if('serviceWorker'in navigator&&(pushEnabled||registration||('Notification'in window&&Notification.permission==='granted'))){const reg=await serviceWorker();sub=await reg.pushManager.getSubscription();if(sub&&ctx().token===expected)await rpc('goya_staff_push',{p_subscription:sub.toJSON(),p_enabled:false});}}
  catch{}finally{if(sub)try{await sub.unsubscribe();}catch{}stop();}
 }
 function stop(){pushEpoch++;pushBusy=false;pushEnabled=false;data=null;offset=0;window.GoyaRoster?.clearReminder();requestId++;loading=false;clearInterval(tickTimer);clearInterval(refreshTimer);clearInterval(noticeTimer);tickTimer=refreshTimer=noticeTimer=null;}
 function startTimers(){if(noticeTimer!==null)return;noticeTimer=setInterval(()=>{if(visible()&&!paused&&!$('dashNotice').matches(':hover')&&!$('dashNotice').contains(document.activeElement))step(1);},5000);tickTimer=setInterval(()=>{if(visible())renderClock();},1000);refreshTimer=setInterval(()=>{if(visible())open(true);},90000);}
 function init(){if(!$('staffDashboard'))return;const content=$('dashNoticeContent');content.tabIndex=0;content.setAttribute('aria-label','Notice content. Scroll to read; use Pause to keep this notice.');content.addEventListener('pointerdown',e=>{if(e.pointerType==='touch'){paused=true;$('dashNoticePause').textContent='Play';$('dashNoticePause').setAttribute('aria-pressed','true');}});paused=!!window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;startTimers();
  document.addEventListener('goya:attendance-updated',()=>{data=null;if(visible())open(true);});document.addEventListener('visibilitychange',()=>{if(visible()&&ctx().token)open(true);});}
 window.GoyaDashboard={open,go,setDutyWindow,scheduleDate:()=>dutyNow().date,step,togglePause,togglePush,logout,stop};document.addEventListener('DOMContentLoaded',init);
})();

