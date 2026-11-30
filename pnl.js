(() => {
  'use strict';
  const $ = id => document.getElementById(id);
  const form = $('editor');
  const sources = {
    sales: ['Sales by Branch','https://console.foodics.com/reports/sales-by-branch'],
    stock: ['Inventory Control','https://console.foodics.com/reports/inventory-control'],
    payments: ['Payments','https://console.foodics.com/reports/payments'],
    suppliers: ['Suppliers','https://bi.foodics.com/home/dashboards/suppliers'],
    types: ['Order Type','https://console.foodics.com/reports/sales-by-branch?group_by=order_type'],
  };
  const partners = ['Talabat','Keeta','Noon Food','Deliveroo'];
  const processors = ['Network POS','Qlub','Beanz'];
  const costs = ['Salary and overtime','Rent','Utilities','Packaging','Maintenance','Pest Control','Other operating expenses'];
  const esc = value => String(value ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'})[c]);
  const amount = n => n == null ? 'N/A' : n.toLocaleString('en-AE',{minimumFractionDigits:2,maximumFractionDigits:2});
  const margin = (value, net) => net ? (100*value/net).toFixed(1)+'%' : 'N/A';
  const rounded = n => Math.round(n*100)/100;
  const field = name => form.elements.namedItem(name);
  const val = name => field(name).value;
  const sum = values => values.reduce((a,b) => a+b,0);
  const normalized = s => String(s).trim().toLowerCase();
  let imports = {}, history = [], editing = null, current = null, busy = false;
  let readingFiles=0;let categoryScope='';let workspace={}, draftRevision=null, dirty=false, frozen=false, renderedRow=null, submitKey=crypto.randomUUID();
  let token = sessionStorage.getItem('goya-pnl-handoff') || localStorage.getItem('goya-admin-session-v1');
  sessionStorage.removeItem('goya-pnl-handoff');
  let db;
  const settings=$('report-settings');
  const operationId=new URLSearchParams(location.search).get('branch')||'00000000-0000-0000-0000-000000000001';
  const settingsKey='goya-pnl-settings-v1'+(operationId==='00000000-0000-0000-0000-000000000001'?'':':'+operationId);
  const clean=v=>({branch:String(v?.branch||'GOYA').trim().slice(0,60)||'GOYA',
    location:String(v?.location||'Jarir Bookstore').trim().slice(0,60)||'Jarir Bookstore',
    manager:String(v?.manager??'Md mehedi hasan, Cafe Manager').trim().slice(0,100)||'Md mehedi hasan, Cafe Manager',
    foodics:String(v?.foodics||'').trim().slice(0,120),owner:String(v?.owner||'').trim().slice(0,254),signature:typeof v?.signature==='string'&&v.signature.length<=48000&&/^data:image\/png;base64,[A-Za-z0-9+/]+=*$/.test(v.signature)?v.signature:''});
  let defaults=clean(), reportLabels, signatureDraft='';
  try {defaults=clean(JSON.parse(localStorage.getItem(settingsKey)));} catch {}
  function showSignature(){
    const img=$('signature-preview');
    img.hidden=!signatureDraft;
    if(signatureDraft) img.src=signatureDraft;
    else img.removeAttribute('src');
  }
  function useLabels(value){
    reportLabels=clean(value);
    settings.elements.branch.value=reportLabels.branch;settings.elements.owner.value=reportLabels.owner;settings.elements.foodics.value=reportLabels.foodics;
    settings.elements.location.value=reportLabels.location;
    settings.elements.manager.value=reportLabels.manager;
    $('report-location').textContent=reportLabels.branch+' / '+reportLabels.location+' · AED';
    signatureDraft=reportLabels.signature;
    $('signature-file').value='';
    showSignature();
  }
  useLabels(defaults);
  $('remove-signature').onclick=()=>{$('signature-file').value='';signatureDraft='';showSignature();};
  $('signature-file').onchange=async e=>{
    const input=e.currentTarget,file=input.files[0];
    if(!file) return;
    try {
      if(!['image/png','image/jpeg','image/webp'].includes(file.type)||file.size>5000000) throw Error('Choose a PNG, JPEG or WebP up to 5 MB.');
      const image=await createImageBitmap(file);
      try {
        if(input.files[0]!==file) return;
        const canvas=document.createElement('canvas');
        const scale=Math.min(1,240/image.width,72/image.height);
        canvas.width=Math.max(1,Math.round(image.width*scale));
        canvas.height=Math.max(1,Math.round(image.height*scale));
        canvas.getContext('2d').drawImage(image,0,0,canvas.width,canvas.height);
        const signature=clean({signature:canvas.toDataURL('image/png')}).signature;
        if(!signature) throw Error('Choose a smaller signature image.');
        signatureDraft=signature;showSignature();
        status('Signature ready. Select Save settings.');
      } finally {image.close();}
    } catch(error){if(input.files[0]===file)status(error.message);}
  };
  settings.onsubmit=async e=>{
    e.preventDefault();
    if(busy) return;
    const next=clean({branch:settings.elements.branch.value,location:settings.elements.location.value,signature:signatureDraft,manager:settings.elements.manager.value,owner:settings.elements.owner.value,foodics:settings.elements.foodics.value});
    try {
      await api('settings',{value:next,expected:workspace.settings?.revision||0});
      workspace=await api('bootstrap');localStorage.setItem(settingsKey,JSON.stringify(next));
      defaults=next;
      useLabels(next);
      if(current&&!frozen){current={...current,labels:next,manager:next.manager};render(current);}dirty=true;
      status('Settings saved.');
    } catch(error){status('Could not save settings. '+error.message);}
  };
  function periodFields(){
    const monthly=val('period')==='month';
    for(const [id,visible] of [['month',monthly],['start',!monthly],['end',!monthly]]) {
      $(id+'-field').hidden=!visible;field(id).required=visible;
    }
  }
  function initPeriod(){
    const parts=new Intl.DateTimeFormat('en-CA',{timeZone:'Asia/Dubai',year:'numeric',month:'2-digit'}).formatToParts(new Date());
    field('month').value=parts.find(p=>p.type==='year').value+'-'+parts.find(p=>p.type==='month').value;
    periodFields();
  }
  field('period').onchange=()=>{periodFields();updateOpeningHint();};
  initPeriod();

  function status(message) { $('status').textContent = message; }
  async function rpc(name,args={}) {
    const {data,error} = await db.rpc('goya_pnl_'+name,{p_token:token,...args}).abortSignal(AbortSignal.timeout(20000));
    if (error) {
      if (error.code==='28000' || /invalid session|session expired|unauthorized/i.test(error.message)) {
        token = null;
        $('workspace').hidden = true;
        $('preview').hidden = true;
        $('pnl-login').hidden=false;
      }
      throw Error(error.message);
    }
    return data;
  }
  async function run(action) {
    if (busy) return;
    busy = true;
    try { await action(); }
    catch (e) { status(e.message); }
    finally { busy = false; }
  }
  function table(head,rows) {
    return '<table><thead><tr>'+head.map(v=>'<th>'+esc(v)+'</th>').join('')+'</tr></thead><tbody>'+
      rows.map(row=>'<tr'+(/^Total/.test(row[0])?' class="total"':'')+'>'+row.map(v=>'<td>'+esc(v)+'</td>').join('')+'</tr>').join('')+'</tbody></table>';
  }
  function numberField(name,label,max='') {
    return '<input type="number" min="0" step="0.01" '+(max?'max="'+max+'" ':'')+'name="'+name+'" aria-label="'+esc(label)+'" placeholder="0">';
  }
  function inputTable(id, labels, cols, prefix) {
    $(id).innerHTML = '<thead><tr><th>Name</th>'+cols.map(c=>'<th>'+c+'</th>').join('')+'</tr></thead><tbody>'+
      labels.map((name,i)=>'<tr><th scope="row">'+esc(name)+'</th>'+cols.map((col,j)=>'<td>'+numberField(prefix+i+'_'+j,name+' '+col,col.includes('%')?'100':'')+'</td>').join('')+'</tr>').join('')+'</tbody>';
  }
  $('uploads').innerHTML = Object.entries(sources).map(([key,[label,url]])=>
    '<div class="field"><label for="csv-'+key+'">'+label+' CSV</label><input type="file" id="csv-'+key+'" accept=".csv,text/csv">'+
    '<small id="file-'+key+'">No file selected</small><a href="'+url+'" target="_blank" rel="noopener noreferrer">Open Foodics report ↗</a></div>').join('');
  setupPartners();
  $('fees').innerHTML='<thead><tr><th>Provider</th><th>Gross payments (AED)</th><th>Fee %</th><th>Charge Amount (AED)</th></tr></thead><tbody>'+
    processors.map((name,i)=>'<tr><th scope="row">'+name+'</th><td id="fee-base-'+i+'">Awaiting CSV</td><td>'+
      numberField('processor'+i,name+' fee %','100')+'</td><td>'+numberField('processorCharge'+i,name+' charge amount')+'</td></tr>').join('')+'</tbody>';
  function feeBases(p){
    return [p.visa==null&&p.mastercard==null?null:(p.visa??0)+(p.mastercard??0),p.qlub??null,p.beanz??null];
  }
  function showFeeBases(){
    const gross=imports.payments?.data.gross;
    feeBases(gross||{}).forEach((v,i)=>{$('fee-base-'+i).textContent=v==null?(gross?'Not in CSV':'Awaiting CSV'):amount(v);});
  }
  $('expenses').innerHTML = costs.map((label,i)=>'<label class="field">'+label+numberField('cost'+i,label)+'<select name="costType'+i+'"><option value="estimated">Estimated</option><option value="actual">Actual</option></select></label>').join('');
  function num(value, label) {
    const text = String(value ?? '').trim().replaceAll(',','');
    if (!text || !Number.isFinite(Number(text))) throw Error('Invalid number for '+label+'.');
    return Number(text);
  }
  function parse(key,text) {
    const book = XLSX.read(text.replace(/^\uFEFF/,''),{type:'string',raw:true,FS:','});
    const rows = XLSX.utils.sheet_to_json(book.Sheets[book.SheetNames[0]],{defval:''});
    if (!rows.length) {
      if (key==='suppliers') throw Error('The Supplier CSV has no rows.');
      throw Error('The CSV has no report rows.');
    }
    function cell(row,name) {
      if (!(name in row)) throw Error('Missing CSV column '+name+'.');
      return row[name];
    }
    function matchBranch(value) {const expected=reportLabels.foodics||(operationId==='00000000-0000-0000-0000-000000000001'?'Goya Cafe-Jarir Bookstore':'');return expected&&normalized(value).replace(/\s+/g,' ')===normalized(expected).replace(/\s+/g,' ');}
    const branchColumn = {sales:'Branch',stock:'Branch',suppliers:('BRANCH_NAME' in rows[0]?'BRANCH_NAME':('Branch' in rows[0]?'Branch':null)),types:'Branch'}[key];
    const selected = branchColumn ? rows.filter(r=>matchBranch(cell(r,branchColumn))) : rows;
    if (!selected.length) throw Error('The CSV does not contain the configured Foodics branch. Check P&L Settings and the selected Branch / Event.');
    const read = (row,key)=>num(cell(row,key),key);
    const total = key=>sum(selected.map(row=>read(row,key)));
    if (key==='sales') {
      if (selected.length!==1 || 'Order Type' in selected[0]) throw Error('Upload the branch summary without Order Type grouping.');
      const row=selected[0];
      return {net:read(row,'Net Sales'),gross:read(row,'Gross Sales Without Tax'),discount:read(row,'Discount Amount'),returns:read(row,'Return Amount')};
    }
    if (key==='stock') {
      if (selected.every(r=>read(r,'Closing Quantity')===0 && read(r,'Closing Cost')===0) &&
          selected.some(r=>Math.abs(read(r,'Opening Quantity')+read(r,'Total in Quantity')-read(r,'Total Out Quantity'))>0.01)) {
        throw Error('Closing stock is zero across the report despite inventory movements. Verify and re-export Foodics.');
      }
      return {opening:total('Opening Cost'),purchase:total('Purchasing Cost'),closing:total('Closing Cost'),
        returns:total('Return to Supplier Cost'),transferIn:total('Transfer Receiving Cost'),transferOut:total('Transfer Sending Cost'),
        returnTransfer:total('Return Transfer Cost'),items:selected.map(row=>({sku:String(cell(row,'SKU')).trim().toLowerCase(),name:cell(row,'Name'),opening:read(row,'Opening Cost'),purchase:read(row,'Purchasing Cost'),returns:read(row,'Return to Supplier Cost'),closing:read(row,'Closing Cost'),transferIn:read(row,'Transfer Receiving Cost'),transferOut:read(row,'Transfer Sending Cost'),returnTransfer:read(row,'Return Transfer Cost')}))};
    }
    if(key==='suppliers'){
      const detail='ITEM_SKU' in selected[0];if(detail&&!('ITEM_NAME' in selected[0]))throw Error('Missing CSV column ITEM_NAME.');
      return {format:detail?'items':'summary',branch_in_file:!!branchColumn,rows:selected.map(row=>({code:String(cell(row,'SUPPLIER_CODE')).trim(),supplier:String(cell(row,'SUPPLIER_NAME')).trim(),sku:detail?String(cell(row,'ITEM_SKU')).trim().toLowerCase():null,name:detail?String(cell(row,'ITEM_NAME')).trim():'',purchase:read(row,'PURCHASING_COST'),returns:read(row,'RETURN_TO_SUPPLIER_COST')}))};
    }
    const label=key==='types'?'Order Type':'Payment Method';
    const metric=key==='types'?'Net Sales':'Net Amount';
    const grouped=new Map(), gross=new Map();
    for(const row of selected) {
      const name=normalized(cell(row,label));
      grouped.set(name,(grouped.get(name)||0)+read(row,metric));
      if(key==='payments') gross.set(name,(gross.get(name)||0)+read(row,'Amount'));
    }
    return key==='payments'?{net:Object.fromEntries(grouped),gross:Object.fromEntries(gross)}:Object.fromEntries(grouped);
  }
  function invalidate() {
    current=null;$('email').disabled=true;
    $('preview').hidden=true;
    $('save').disabled=true;
    $('print').disabled=true;
  }
  for (const key of Object.keys(sources)) {
    const input=$('csv-'+key);
    input.addEventListener('change',async ()=>{
      const file=input.files[0];
      if (!file) return;
      invalidate();
      const previousImport=imports[key];
      showFeeBases();
      syncFees();
      $('file-'+key).textContent='Reading…';readingFiles++;
      try {
        if (file.size>15_000_000) throw Error('Export exceeds 15 MB.');
        const scope={...periodRange(),branch:operationId};const raw=await file.text();const data = parse(key,raw);const digest=await fingerprint(raw);
        if (input.files[0]!==file) return;
        invalidate();
        imports[key]={name:file.name,data,scope,sha256:digest,imported_at:new Date().toISOString()};dirty=true;submitKey=crypto.randomUUID();
        showFeeBases();
        syncFees();
        $('file-'+key).textContent=file.name;updatePurchaseUI();
        status(sources[key][0]+' imported.');
      } catch (error) {
        if (input.files[0]!==file) return;
        $('file-'+key).textContent='Import failed: '+error.message+(previousImport?' Previous source retained: '+previousImport.name:'');
        status(sources[key][0]+' — '+error.message);
      } finally {readingFiles--;}
    });
  }
  const feeRows=[
    ...partners.map((_,i)=>({
      rate:'partner'+i+'_3',charge:'partner'+i+'_4',basis:()=>rounded([0,1,2].reduce((n,k)=>n+(k===0?1:-1)*getValue('partner'+i+'_'+k),0))
    })),
    ...processors.map((_,i)=>({
      rate:'processor'+i,charge:'processorCharge'+i,basis:()=>feeBases(imports.payments?.data.gross||{})[i]
    })),
  ];
  const feeMode=new Map();
  function calculatedFee(base,entry){
    if(entry.charge!=null) return {fee:entry.charge,rate:base>0?rounded(entry.charge/base*100):null};
    return {rate:entry.rate,fee:rounded((base??0)*entry.rate/100)};
  }
  function syncFee(row){
    const rate=field(row.rate), charge=field(row.charge);
    const mode=feeMode.get(row.rate);
    if(Array.isArray(mode)) return;
    const fromCharge=mode==='charge', input=fromCharge?charge:rate, output=fromCharge?rate:charge;
    if(!fromCharge) rate.max='100';
    else rate.removeAttribute('max');
    const base=row.basis();
    output.placeholder=base==null||(fromCharge&&base<=0)?'N/A':'0';
    if(!input.value || input.validity.badInput || base==null || base<0 || (fromCharge&&base===0)) {
      output.value='';
      return;
    }
    const n=Number(input.value);
    output.value=fromCharge?rounded(n/base*100):rounded(base*n/100);
  }
  function syncFees(){feeRows.forEach(syncFee);}
  function readFee(row){
    const mode=feeMode.get(row.rate);
    if(Array.isArray(mode)) return mode;
    if(mode==='charge')return {charge:getValue(row.charge)};
    const rate=getValue(row.rate);
    if(rate>100)throw Error('Enter a fee percentage between 0 and 100, or enter the charge amount.');
    return {rate};
  }
  form.addEventListener('input',event=>{
    invalidate();dirty=true;frozen=false;submitKey=crypto.randomUUID();
    const name=event.target.name;
    const row=feeRows.find(r=>r.rate===name||r.charge===name);
    if(row)feeMode.set(row.rate,row.charge===name?'charge':'rate');
    syncFees();syncPartners();
  });
  const getValue = (name,fallback=0) => val(name)==='' ? fallback : num(val(name),name);
  const getImport = (data,key) => data.imports[key]?.data;
  function metrics(data) {
    const sales=getImport(data,'sales');
    const accounting=data.version===5?GoyaPnlReconcile.calculate(data):null;const stock=accounting?accounting.stock:{...getImport(data,'stock')};if(data.opening&&!accounting)stock.opening=data.opening.value;
    const payment=getImport(data,'payments') || {};
    const paymentOf=name=>(payment.net||payment)[name] ?? 0;
    const bases=feeBases(payment.gross||{});
    const defaults=[paymentOf('visa')+paymentOf('mastercard'),paymentOf('qlub'),paymentOf('beanz')];
    const delivery = data.delivery.map(([gross,discount,refund,entry],i)=>{
      const net=rounded(gross-discount-refund);
      if(net<0) throw Error(partners[i]+' discounts and refunds exceed gross sales.');
      return {name:partners[i],gross,discount,refund,net,...calculatedFee(net,data.version>=3?entry:{rate:entry})};
    });
    const fees=data.processing.map((entry,i)=>{
      if(data.version===1 || Array.isArray(entry)){
        const [base,rate,actual]=entry;
        return {name:processors[i],rate,fee:actual??rounded((base??defaults[i])*rate/100)};
      }
      const input=data.version>=3?entry:{rate:entry};
      if(input.rate&&bases[i]==null) throw Error('Upload a Payments CSV with '+processors[i]+' gross payments, or enter its charge amount.');
      return {name:processors[i],...calculatedFee(bases[i],input)};
    });
    const cogs=rounded(stock.opening+stock.purchase-stock.returns+stock.transferIn+stock.returnTransfer-stock.transferOut-stock.closing);
    const deliveryFees=rounded(sum(delivery.map(row=>row.fee)));
    const payFees=rounded(sum(fees.map(row=>row.fee)));
    const expenses=rounded(sum(data.costs)+deliveryFees+payFees+(accounting?.extra_expense||0));
    const profit=rounded(sales.net-cogs-expenses);
    return {sales,stock,delivery,fees,cogs,deliveryFees,payFees,expenses,profit,accounting};
  }
  function periodRange(){
    const period=val('period'),month=val('month'),start=period==='month'?(month?month+'-01':''):val('start'),d=start?dateOf(start):null;
    const end=period==='month'&&d&&!isNaN(d)?new Date(Date.UTC(d.getUTCFullYear(),d.getUTCMonth()+1,0)).toISOString().slice(0,10):val('end');
    if(!start||!end||end<start||start.slice(0,7)!==end.slice(0,7))throw Error('Choose valid dates within one month.');return {period,start,end};
  }
  function rawDraft(){const fields={};for(const el of form.elements)if(el.name&&el.type!=='file')fields[el.name]=el.type==='checkbox'?el.checked:el.value;return {version:5,raw:true,...periodRange(),fields,imports:structuredClone(imports),labels:reportLabels};}
  function collect(){
    const range=periodRange();if(!imports.sales||!imports.stock)throw Error('Sales by Branch and Inventory Control CSVs are required.');
    const payouts=partners.map((name,i)=>{const sales=getValue('statement'+i),payout=getValue('payout'+i),reflected=getValue('reflected'+i),deduction=rounded(sales-payout);
      if(payout>sales||reflected>deduction)throw Error(name+': payout must not exceed statement sales; already-reflected deductions must not exceed total deductions.');
      return {name,sales,payout,deduction,reflected,expense:rounded(deduction-reflected),rate:sales?rounded(deduction/sales*100):null};});
    const opening=openingFor(range.start);const result={version:5,branch_id:operationId,purchase_source:val('purchase_source'),opening_source:val('opening_source'),classifications:readCategories(),...range,labels:{...reportLabels,branch:GoyaBranches.current().name},imports:structuredClone(imports),opening,
      payouts,delivery:payouts.map(r=>[r.sales,0,0,{charge:r.expense}]),processing:processors.map((_,i)=>readFee(feeRows[partners.length+i])),
      costs:costs.map((_,i)=>getValue('cost'+i)),costTypes:costs.map((_,i)=>val('costType'+i)),manager:reportLabels.manager,suggestions:val('suggestions').trim(),
      source_note:'Imported for the selected branch and period; source export filters must match.'};
    for(const [key,source]of Object.entries(imports)){if(source.scope&&(source.scope.start!==range.start||source.scope.end!==range.end||source.scope.branch!==operationId))throw Error(sources[key][0]+': source was imported for another branch/date range. Re-upload the matching export.');}result.accounting=GoyaPnlReconcile.calculate(result);const prior=matching(result,-1);result.comparison={previous:prior?comparisonValues(metrics(prior)):null,trend:Array.from({length:6},(_,i)=>{const offset=i-5,old=offset?matching(result,offset):result;return [month(shift(result.start,offset)),old?metrics(old).profit:null];})};return result;
  }

  function chart(rows) {
    const max=Math.max(1,...rows.map(([,v])=>Math.abs(v??0)));
    return rows.map(([label,v])=>'<div class="pnl-chart"><div class="pnl-bar-label"><span>'+esc(label)+'</span><strong>'+amount(v)+'</strong></div>'+
      (v==null?'':'<div class="pnl-track"><span class="'+(v<0?'negative':'')+'" style="width:'+Math.abs(v)/max*100+'%"></span></div>')+'</div>').join('');
  }
  function profitTrend(rows) {
    const ceiling=Math.max(1,...rows.map(([,value])=>Math.abs(value??0)));
    return '<div class="pnl-trend">'+rows.map(([label,value])=>{
      const height=Math.abs(value??0)/ceiling*44;
      return '<div><div class="pnl-trend-plot">'+(value==null?'<small>N/A</small>':
        '<span class="'+(value<0?'loss':'')+'" style="height:'+height+'%;top:'+(value<0?50:50-height)+'%"></span>')+
        '</div><small>'+esc(label.split(' ')[0])+'</small><br><small>'+ (value==null?'':amount(value))+'</small></div>';
    }).join('')+'</div>';
  }
  function dateOf(s) {return new Date(s+'T00:00:00Z');}
  function shift(s, offset) {
    const date=dateOf(s), y=date.getUTCFullYear(), m=date.getUTCMonth()+offset, day=date.getUTCDate();
    const last=new Date(Date.UTC(y,m+1,0)).getUTCDate();
    return new Date(Date.UTC(y,m,Math.min(day,last))).toISOString().slice(0,10);
  }
  function isMonthEnd(s) {
    const next=dateOf(s);
    next.setUTCDate(next.getUTCDate()+1);
    return next.getUTCDate()===1;
  }
  function matching(data,offset) {
    const start=shift(data.start,offset);
    let end=shift(data.end,offset);
    if (data.start.endsWith('-01') && isMonthEnd(data.end)) {
      const d=dateOf(end);
      end=new Date(Date.UTC(d.getUTCFullYear(),d.getUTCMonth()+1,0)).toISOString().slice(0,10);
    } else if (start.slice(-2)!==data.start.slice(-2) || end.slice(-2)!==data.end.slice(-2)) return null;
    return history.find(row=>row.status!=='draft'&&!row.payload.raw&&row.start_date===start && row.end_date===end)?.payload || null;
  }
  function month(s) {return dateOf(s).toLocaleDateString('en-GB',{month:'short',year:'numeric',timeZone:'UTC'});}
  function render(data) {
    const m=metrics(data), {sales,stock,delivery,fees,cogs,deliveryFees,payFees,expenses,profit}=m;
    const previous=matching(data,-1);
    const prev=data.comparison?data.comparison.previous:(previous?metrics(previous):null);
    const paymentSource=getImport(data,'payments')||{};
    const payment=paymentSource.net||paymentSource;
    const order=getImport(data,'types') || {};
    const supplier=data.version===5?m.accounting.suppliers:getImport(data,'suppliers');
    const netPartner=rounded(sum(delivery.map(r=>r.net))),partnerPayout=data.version>=4?rounded(sum(data.payouts.map(r=>r.payout))):netPartner;
    const difference=Object.keys(order).length?rounded(sum(Object.values(order))-sales.net):null;
    const report=clean(data.labels);
    const place=esc(report.branch.toUpperCase()+' / '+report.location.toUpperCase());
    const monthName=dateOf(data.start).toLocaleDateString('en-GB',{month:'long',year:'numeric',timeZone:'UTC'});
    const custom=data.period==='custom'||!data.start.endsWith('-01')||!isMonthEnd(data.end);
    const range=custom?'<small>'+Number(data.start.slice(-2))+'–'+Number(data.end.slice(-2))+' '+
      dateOf(data.start).toLocaleDateString('en-GB',{month:'long',timeZone:'UTC'})+'</small>':'';
    const footer='<p class="pnl-caption">'+place+' · '+esc(data.start)+' to '+esc(data.end)+' · AED</p>';
    const head=title=>'<header><div class="pnl-heading"><strong>'+place+'</strong><span class="pnl-period">'+monthName+range+
      '</span></div><h1>'+title+'</h1><div class="pnl-caption">AED · Net sales excluding VAT</div></header>';
    const trend=data.comparison?.trend||Array.from({length:6},(_,i)=>{
      const offset=i-5, prior=offset?matching(data,offset):data;
      return [month(shift(data.start,offset)),prior?metrics(prior).profit:null];
    });
    const kpi=(label,value,prior)=>'<div>'+label+'<strong>'+value+'</strong><span class="pnl-caption">Previous month '+prior+'</span></div>';
    const values = [['Net sales',sales.net,prev?.sales.net],['COGS estimate',cogs,prev?.cogs],['Operating expenses',expenses,prev?.expenses],['Operating profit',profit,prev?.profit]];
    const comparison=values.map(([label,now,old])=>[label,amount(now),amount(old),amount(old==null?null:rounded(now-old))]);
    comparison.push(['Operating margin',margin(profit,sales.net),prev?margin(prev.profit,prev.sales.net):'N/A',
      prev&&prev.sales.net&&sales.net?(100*(profit/sales.net-prev.profit/prev.sales.net)).toFixed(1)+' pp':'N/A']);

    let supplierSection='<p>No Supplier CSV is included in this report. Purchases currently use Inventory Control.</p>';
    if (Array.isArray(supplier)&&getImport(data,'suppliers')) {
      const ranked=[...supplier].sort((a,b)=>(b.gross-b.returns)-(a.gross-a.returns));
      const aggregate=(name,rows)=>({name,gross:rounded(sum(rows.map(r=>r.gross))),returns:rounded(sum(rows.map(r=>r.returns)))});
      const total=aggregate('Total',ranked), list=ranked.slice(0,5);
      if(ranked.length>5) list.push(aggregate('Other Suppliers ('+(ranked.length-5)+')',ranked.slice(5)));
      list.push(total);
      supplierSection=table(['Supplier','Purchases','Returns','Net purchases','Share'],list.map(r=>[r.name,amount(r.gross),amount(r.returns),amount(rounded(r.gross-r.returns)),margin(r.gross-r.returns,total.gross-total.returns)]));
      if(total.gross!==rounded(stock.purchase) || total.returns!==rounded(stock.returns)) supplierSection+='<p class="pnl-caption">Supplier export and Inventory Control totals differ. See the selected purchase source in the COGS calculation.</p>';
    }

    const displayedStockCogs=rounded(stock.opening)+rounded(stock.purchase)-rounded(stock.returns)+rounded(stock.transferIn+stock.returnTransfer-stock.transferOut)-rounded(stock.closing);
    const stockRounding=rounded(cogs-displayedStockCogs);
    const sourceNotes=[
      'Inventory COGS includes items in the Inventory Control export. Check any packaging overlap with operating expenses.',
      'Partner revenue is shown for reference. Foodics Sales by Branch supplies P&L revenue.',
    ];
    if (difference) sourceNotes.push('Order Type total differs from branch sales by AED '+amount(difference)+'.');
    if(!Array.isArray(data.processing[0])&&fees[0].rate) sourceNotes.push('Network POS fee uses gross Visa and Mastercard payments.');
    if(data.version>=2) sourceNotes.push('Processing fee percentages use gross Foodics payments. Entered charges are included at their stated amount.');
    if(data.processing.some(Array.isArray)) sourceNotes.push('Payment fees reflect the inputs saved with this report.');
    const lines = [['Net sales',sales.net],['Inventory COGS estimate',cogs],['Gross profit',rounded(sales.net-cogs)],
      ...costs.map((label,i)=>[label+(data.costTypes?.[i]==='estimated'?' (Estimated)':''),data.costs[i]]),...(m.accounting?.extra_expense?[['Reclassified supplier operating expenses',m.accounting.extra_expense]]:[]),['Delivery partner fees',deliveryFees],['Payment processing fees',payFees],
      ['Total operating expenses',expenses],['Operating profit',profit]];
    $('preview').innerHTML=
      '<section class="pnl-sheet">'+head('P&L')+'<div class="pnl-summary">'+
      kpi('Operating Profit',amount(profit),amount(prev?.profit))+kpi('Net Sales',amount(sales.net),amount(prev?.sales.net))+
      kpi('Operating Margin',margin(profit,sales.net),prev?margin(prev.profit,prev.sales.net):'N/A')+'</div>'+
      '<div class="pnl-columns"><section><h2>Profit trend</h2>'+profitTrend(trend)+'</section><section><h2>Delivery partners</h2>'+chart(data.version>=4?data.payouts.map(r=>[r.name,r.payout]):delivery.map(r=>[r.name,r.net]))+
      '<p>'+(data.version>=4?'Total net payout AED ':'Total net revenue AED ')+amount(partnerPayout)+'</p></section></div>'+
      '<h2>Gross sales to net sales</h2>'+table(['Gross sales ex VAT','Discounts','Returns reported','Net sales'],[[sales.gross,sales.discount,sales.returns,sales.net].map(amount)])+
      '<p class="pnl-caption">Foodics sales already reflect returns.</p><div class="pnl-columns"><section><h2>Payment mix</h2>'+
      chart(['Visa','Mastercard','Qlub','Beanz','Cash'].map(label=>[label,payment[normalized(label)]??null]))+
      '</section><section><h2>Order type</h2>'+chart([['Dine In',order['dine in']??null],['Pickup',order['pick up']??order.pickup??null],['Drive Thru',order['drive thru']??null],['All Aggregators',netPartner]])+
      '<p class="pnl-caption">Aggregator figures may overlap with Foodics order types.</p></section></div>'+footer+'</section>'+
      '<section class="pnl-sheet">'+head('P&L · Sales and purchasing')+'<h2>Delivery partner charges</h2>'+
      (data.version>=4?table(['Partner','Statement sales','Net payout','Total deductions','Effective %','Already in Foodics','P&L expense'],data.payouts.map(r=>[r.name,amount(r.sales),amount(r.payout),amount(r.deduction),r.rate==null?'N/A':r.rate+'%',amount(r.reflected),amount(r.expense)])):table(['Partner','Gross','Discount','Refund','Rate','Fee'],delivery.map(r=>[r.name,amount(r.gross),amount(r.discount),amount(r.refund),r.rate==null?'N/A':r.rate+'%',amount(r.fee)]).concat([['Total',amount(sum(delivery.map(r=>r.gross))),amount(sum(delivery.map(r=>r.discount))),amount(sum(delivery.map(r=>r.refund))),'',amount(deliveryFees)]])))+
      '<h2>Period comparison</h2>'+table(['Metric','Current','Previous','Change'],comparison)+
      '<h2>Purchases by supplier</h2>'+supplierSection+(m.accounting?accountingDetails(m.accounting):'')+footer+'</section>'+
      '<section class="pnl-sheet">'+head('P&L · Operating statement')+table(['Line item','AED','% of net sales'],lines.map(([label,n])=>[label,amount(n),margin(n,sales.net)]))+
      '<div class="pnl-columns"><section><h2>Inventory cost</h2>'+table(['Line item','AED'],[
        ['Opening stock',stock.opening],['Purchases',stock.purchase],['Supplier returns',-stock.returns],
        ...(stock.transferIn || stock.transferOut || stock.returnTransfer?[['Net transfers',stock.transferIn+stock.returnTransfer-stock.transferOut]]:[]),
        ['Closing stock',-stock.closing],
        ...(stockRounding?[['Rounding',stockRounding]]:[]),
        ['Total COGS estimate',cogs],
      ].map(([label,n])=>[label,amount(n)]))+'</section><section><h2>Payment processing fees</h2>'+
      table(['Provider','AED'],fees.map(r=>[r.name,amount(r.fee)]).concat([['Total',amount(payFees)]]))+'</section></div>'+
      '<p class="pnl-caption">'+sourceNotes.map(esc).join('\n')+'</p>'+
      (data.suggestions?'<h2>Manager suggestions</h2><p>'+esc(data.suggestions)+'</p>':'')+
      (report.signature?'<img class="pnl-signature" src="'+report.signature+'" alt="Manager signature">':'')+
      '<p><strong>Prepared by '+esc(data.manager)+'</strong></p>'+footer+'</section>';
    $('preview').hidden=false;
    $('save').disabled=frozen;
    $('print').disabled=false;appendReportDetails(data);
  }
  function reset() {
    form.reset();dirty=false;frozen=false;renderedRow=null;draftRevision=null;submitKey=crypto.randomUUID();
    feeMode.clear();
    imports={};
    syncFees();
    showFeeBases();
    useLabels(defaults);
    editing=null;
    field('period').disabled=false;
    field('month').readOnly=false;
    initPeriod();
    for(const key of Object.keys(sources)) $('file-'+key).textContent='No file selected';
    field('start').readOnly=field('end').readOnly=false;updatePurchaseUI();
    invalidate();
  }
  function lockPeriod(){
    field('period').disabled=true;
    field('month').readOnly=field('start').readOnly=field('end').readOnly=true;
    periodFields();
  }
  function edit(row,{view=false}={}){
    if(dirty&&!confirm('Leave unsaved changes? Save Draft first if needed.'))return;
    reset();editing=row;renderedRow=view?row:null;frozen=view;draftRevision=history.find(r=>r.status==='draft'&&r.start_date===row.start_date&&r.end_date===row.end_date)?.updated_at||null;
    const data=row.payload;imports=structuredClone(data.imports||{});field('start').value=row.start_date;field('end').value=row.end_date;field('period').value=data.period||'month';field('month').value=row.start_date.slice(0,7);lockPeriod();useLabels({...data.labels,manager:data.manager||data.labels?.manager});updatePurchaseUI(data);
    if(data.raw){for(const [k,v]of Object.entries(data.fields||{})){const el=field(k);if(el){if(el.type==='checkbox')el.checked=!!v;else el.value=v;}}showFeeBases();syncPartners();current=null;}
    else{
      const saved=metrics(data);
      if(data.version>=4)data.payouts.forEach((r,i)=>{field('statement'+i).value=r.sales;field('payout'+i).value=r.payout;field('reflected'+i).value=r.reflected;});
      else data.delivery.forEach(([gross,discount,refund],i)=>{field('statement'+i).value=gross;field('payout'+i).value=rounded(gross-discount-refund-saved.delivery[i].fee);field('reflected'+i).value=rounded(discount+refund);});
      data.processing.forEach((entry,i)=>{const r=feeRows[partners.length+i];if(Array.isArray(entry)||entry?.charge!=null){feeMode.set(r.rate,'charge');field(r.charge).value=Array.isArray(entry)?saved.fees[i].fee:entry.charge;}else field(r.rate).value=typeof entry==='number'?entry:entry.rate;});
      data.costs.forEach((v,i)=>{field('cost'+i).value=v;field('costType'+i).value=data.costTypes?.[i]||'estimated';});field('suggestions').value=data.suggestions||'';
      for(const [k,v]of Object.entries(data.review||{}))if(field(k))field(k).checked=v;
      showFeeBases();syncFees();syncPartners();current=structuredClone(data);render(current);
    }
    for(const [key,file]of Object.entries(imports))$('file-'+key).textContent=file.name+' (saved)';
    form.querySelectorAll('input,select,textarea').forEach(el=>el.disabled=view);$('draft').disabled=view;$('save').disabled=view||!current;$('email').disabled=!view||row.status!=='submitted';dirty=false;updateOpeningHint();form.scrollIntoView();
  }

  const historyMonth=$('history-month');
  historyMonth.addEventListener('change',renderHistory);
  async function api(action,data={}){const result=await client().rpc('goya_pnl_workspace',{p_token:token,p_branch:operationId,p_action:action,p_data:data}).abortSignal(AbortSignal.timeout(25000));if(result.error)throw Error(result.error.message);return result.data;}
  async function refresh(){workspace=await api('bootstrap');history=workspace.reports||[];const selectedMonth=historyMonth.value,months=[...new Set(history.map(r=>r.start_date.slice(0,7)))].sort().reverse();historyMonth.replaceChildren(new Option('All months',''),...months.map(m=>new Option(month(m+'-01'),m)));historyMonth.value=months.includes(selectedMonth)?selectedMonth:'';renderHistory();}
  function renderHistory(){
    $('reports').replaceChildren();const rows=history.filter(r=>!(r.status==='draft'&&r.payload.submitted_version)&&(!historyMonth.value||r.start_date.startsWith(historyMonth.value)));if(!rows.length)$('reports').textContent='No saved reports.';
    for(const row of rows){const node=document.createElement('article');node.className='pnl-history-row';const title=document.createElement('strong');title.textContent=row.start_date+' to '+row.end_date+' · '+(row.status==='submitted'?'Submitted · Revision '+row.revision:row.status==='legacy'?'Saved report (legacy)':'Draft');node.append(title);
      const stamp=document.createElement('small');stamp.textContent=(row.submitted_at||row.updated_at||'')+(row.submitted_by?' · '+row.submitted_by:'');node.append(stamp);
      const button=(name,fn)=>{const el=document.createElement('button');el.type='button';el.className='btn secondary';el.textContent=name;el.onclick=()=>run(fn);node.append(el);};
      button(row.status==='draft'?'Continue Draft':'Open / View',async()=>edit(row,{view:row.status!=='draft'}));
      if(row.status!=='draft')button('Create Revision',async()=>{edit(row);if(!frozen){dirty=true;status('New revision draft. The submitted version remains unchanged.');}});
      if(row.status==='submitted'){button('Download PDF',async()=>{if(dirty&&!confirm('Leave unsaved changes and view this submitted revision?'))return;dirty=false;edit(row,{view:true});await downloadPdf();});button('Send / Resend Email',async()=>{if(dirty&&!confirm('Leave unsaved changes and view this submitted revision?'))return;dirty=false;edit(row,{view:true});await emailReport();});}
      const logs=(workspace.emails||[]).filter(e=>e.report_id===row.id);if(logs.length){const p=document.createElement('small');p.textContent=logs.map(e=>e.recipient+' · '+e.state+' · '+e.created_at).join(' | ');node.append(p);}
      $('reports').append(node);
    }
  }
  form.addEventListener('submit',e=>{e.preventDefault();if(busy||frozen)return;try{invalidate();current=collect();render(current);$('preview').scrollIntoView({behavior:'smooth'});status('Preview ready. Review before submitting.');}catch(e){status(e.message);}});
  async function saveDraft(){if(frozen)return;if(readingFiles)throw Error('Wait for CSV uploads to finish before saving or switching branches.');const payload=rawDraft();const saved=await api('draft',{payload,expected:draftRevision});draftRevision=saved.updated_at;dirty=false;await refresh();status('Draft saved privately for this branch and period.');}
  $('draft').onclick=()=>run(saveDraft);
  $('save').onclick=()=>run(async()=>{
    if(!current||frozen)return;const payload=collect();if(payload.accounting.pending.length)throw Error('Choose a category for Misc. Expenses before submitting.');
    const m=metrics(payload);if(!confirm('Submit '+GoyaBranches.current().name+' P&L for '+payload.start+' to '+payload.end+'? Operating result AED '+amount(m.profit)+'. Existing revisions remain in history.'))return;
    const base=Math.max(0,...history.filter(r=>r.status==='submitted'&&r.start_date===payload.start&&r.end_date===payload.end).map(r=>r.revision));const row=await api('submit',{payload,key:submitKey,expected:draftRevision,base});dirty=false;await refresh();edit(row,{view:true});status('Submitted as Revision '+row.revision+'. History and earlier versions are preserved.');
  });
  $('print').onclick=()=>run(downloadPdf);$('email').onclick=()=>run(emailReport);
  $('new-report').onclick=()=>{if(busy||dirty&&!confirm('Leave unsaved changes? Save Draft first if needed.'))return;reset();form.querySelectorAll('input,select,textarea').forEach(el=>el.disabled=false);$('draft').disabled=false;status('New report.');updateOpeningHint();};

  function client(){
    db ||= window.supabase.createClient(GOYA_CONFIG.SUPABASE_URL,GOYA_CONFIG.SUPABASE_ANON_KEY,{auth:{persistSession:false,autoRefreshToken:false}});
    return db;
  }
  async function unlock(){await window.GoyaBranches?.ready(token);defaults={...defaults,branch:GoyaBranches.current().name,location:GoyaBranches.current().address||(GoyaBranches.current().id==='00000000-0000-0000-0000-000000000001'?defaults.location:'Location shared separately')};
    await refresh();defaults=clean({...defaults,...workspace.settings?.value,branch:GoyaBranches.current().name});useLabels(defaults);updateOpeningHint();
    $('pnl-login').hidden=true;
    $('workspace').hidden=false;
    status('');
  }
  $('pnl-login').onsubmit=e=>{
    e.preventDefault();
    const pin=e.currentTarget.elements.pin;
    run(async ()=>{
      try {
        const {data,error}=await client().rpc('admin_login',{p_pin:pin.value.trim()}).abortSignal(AbortSignal.timeout(20000));
        if(error) throw Error(error.message);
        token=data.token;
        await unlock();
      } finally {pin.value='';}
    });
  };
  function setupPartners(){
    $('partners').innerHTML='<thead><tr><th>Partner</th><th>Statement sales (AED)</th><th>Net payout (AED)</th><th>Total deductions</th><th>Effective %</th></tr></thead><tbody>'+partners.map((n,i)=>'<tr><th>'+n+'</th><td>'+numberField('statement'+i,n+' statement sales')+'</td><td>'+numberField('payout'+i,n+' net payout')+'</td><td data-deduction="'+i+'">—</td><td data-rate="'+i+'">—</td></tr><tr><td colspan="5"><details><summary>Reconciliation · '+n+'</summary><label>Discounts/refunds already reflected in Foodics net sales (AED) '+numberField('reflected'+i,n+' already reflected deductions')+'</label><p class="small">Leave zero only if none of the statement deductions are already included in Foodics net sales. Statement differences can include tax, adjustments and other periods: verify before submitting.</p></details><span hidden>'+[0,1,2,3,4].map(j=>numberField('partner'+i+'_'+j,'Legacy '+j)).join('')+'</span></td></tr>').join('')+'</tbody>';
  }
  function syncPartners(){partners.forEach((_,i)=>{const gross=Number(val('statement'+i)||0),net=Number(val('payout'+i)||0),d=rounded(gross-net);document.querySelector('[data-deduction="'+i+'"]').textContent=amount(d);document.querySelector('[data-rate="'+i+'"]').textContent=gross?(d/gross*100).toFixed(2)+'%':'N/A';});}
  async function fingerprint(text){const bytes=await crypto.subtle.digest('SHA-256',new TextEncoder().encode(text));return [...new Uint8Array(bytes)].map(b=>b.toString(16).padStart(2,'0')).join('');}
  function comparisonValues(m){return {sales:{net:m.sales.net},cogs:m.cogs,expenses:m.expenses,profit:m.profit};}
  function openingFor(start){const base=(workspace.opening||[]).find(r=>r.effective_on===start);if(base)return {value:Number(base.opening_cost),source:base.source_name,sha256:base.sha256,effective_on:start,kind:'verified_reference',item_opening:base.item_opening||{}};return null;}
  function updateOpeningHint(){let text='Opening inventory comes from the selected period’s Foodics Opening Cost. It is never added twice.';try{const range=periodRange(),base=openingFor(range.start);if(base)text='Opening inventory reference: '+base.source+' · '+base.effective_on+' · AED '+amount(base.value)+'. Opening Cost replaces the period CSV opening; it is not added on top.';}catch{}$('opening-hint').textContent=text;}
  function readCategories(){const result={};for(const el of document.querySelectorAll('[data-purchase-category]')){const reason=document.querySelector('[data-category-reason="'+CSS.escape(el.dataset.purchaseCategory)+'"]');result[el.dataset.purchaseCategory]={type:el.value,reason:reason?.value.trim()||''};}return result;}
  function updatePurchaseUI(saved){
    if(!document.getElementById('purchase-categories'))return;
    if(Array.isArray(imports.suppliers?.data)){imports.suppliers.data={format:'summary',branch_in_file:false,rows:imports.suppliers.data.map(r=>({code:r.name,supplier:r.name,sku:null,name:'',purchase:r.gross,returns:r.returns}))};}
    let range;try{range=periodRange();}catch{return;}
    if(saved){field('purchase_source').value=saved.purchase_source||'auto';field('opening_source').value=saved.opening_source||'reference';}
    const scopeKey=range.start+':'+range.end+':'+(imports.suppliers?.sha256||'')+':'+(imports.stock?.sha256||'');const model={...range,branch_id:operationId,imports,classifications:saved?.classifications||(categoryScope===scopeKey?readCategories():{})};categoryScope=scopeKey;
    const rows=GoyaPnlReconcile.candidates(model);document.getElementById('purchase-categories').innerHTML=(imports.suppliers?'<p class="small">Supplier source: '+esc(imports.suppliers.name)+' · '+(imports.suppliers.data.format==='items'?'Item details mapped by supplier and SKU.':'Supplier summary mapped. Upload item detail to classify individual purchases.')+' Branch/date labels come from this workspace when absent in the CSV.</p>':'')+(rows.length?'<details><summary>Purchase categories · '+rows.length+' items</summary><p class="small">Ingredients use Inventory / COGS. Misc. Expenses needs a category. Supplier expenses classified here are added once; do not enter them again in Operating expenses. Opening-balance entries are excluded from purchases and must already be reflected in your chosen opening stock.</p><div class="pnl-scroll"><table><thead><tr><th>Item</th><th>Net purchase</th><th>Category</th><th>Note</th></tr></thead><tbody>'+rows.map(r=>{const auto=GoyaPnlReconcile.oldMisc(model,r),type=GoyaPnlReconcile.category(model,r);return '<tr><td>'+esc(r.name)+'<br><small>'+esc(r.sku)+'</small></td><td>'+amount(r.purchase-r.returns)+'</td><td><select data-purchase-category="'+esc(r.sku)+'" name="category_'+esc(r.sku)+'" '+(auto?'disabled':'')+'>'+[['pending','Choose category'],['inventory','Inventory / COGS'],['expense','Operating expense'],['opening','Opening balance entry'],['exclude','Exclude from this period']].map(([v,n])=>'<option value="'+v+'" '+(v===type?'selected':'')+'>'+n+'</option>').join('')+'</select></td><td><input name="reason_'+esc(r.sku)+'" data-category-reason="'+esc(r.sku)+'" value="'+esc(auto?'Prior-period opening entry — excluded for November 2026 only':model.classifications[r.sku]?.reason||'')+'" '+(auto?'readonly':'')+' maxlength="300"></td></tr>';}).join('')+'</tbody></table></div></details>':'');
  }
  function accountingDetails(a){return '<section class="pnl-cost-reconciliation"><h3>COGS calculation</h3>'+table(['Component','AED'],[['Opening inventory',a.stock.opening],['Purchases — '+(a.purchase_source==='supplier_items'?'Supplier item detail':'Inventory Control'),a.stock.purchase],['Supplier returns',-a.stock.returns],['Net transfers',a.stock.transferIn+a.stock.returnTransfer-a.stock.transferOut],['Closing inventory',-a.stock.closing],['Total COGS estimate',a.cogs]].map(([k,v])=>[k,amount(v)]))+'<p>Supplier statement total: AED '+amount(a.raw_supplier_total)+' · Excluded / reclassified purchases: AED '+amount(a.excluded_net)+' · Reclassified operating expenses: AED '+amount(a.extra_expense)+'. Excluded source rows remain in report records.</p>'+(a.warnings.length?'<div class="pnl-callout"><strong>Provisional — reconciliation needed</strong><ul>'+a.warnings.map(w=>'<li>'+esc(w)+'</li>').join('')+'</ul></div>':'')+'</section>';}
  function isProvisional(data){return !!(data.costTypes?.some(t=>t==='estimated')||(data.version===5&&GoyaPnlReconcile.calculate(data).warnings.length));}
  function appendReportDetails(data){
    const banner=document.createElement('div');banner.className='pnl-report-banner';const provisional=isProvisional(data);
    banner.innerHTML='<strong>'+(frozen?'Submitted · Revision '+(renderedRow?.revision||'Legacy'):'Draft preview')+'</strong>'+(provisional?' · Provisional — includes estimates or unresolved source differences':'')+(data.costTypes?.some(t=>t==='estimated')?'<p>Expenses marked Estimated are approximate and may be revised when confirmed figures are available.</p>':'');
    $('preview').querySelector('.pnl-sheet header').after(banner);
    const node=document.createElement('details');node.className='pnl-report-meta';node.innerHTML='<summary>Report sources and calculation notes</summary><p>Previous month: '+((data.comparison?data.comparison.previous:matching(data,-1))?'available':'No previous P&L report saved')+'.</p>'+(data.opening?'<p>Saved opening reference: '+esc(data.opening.source)+' · '+esc(data.opening.effective_on)+' · AED '+amount(data.opening.value)+'.</p>':'')+Object.entries(data.imports||{}).map(([k,v])=>'<p>'+esc(sources[k]?.[0]||k)+': '+esc(v.name)+'</p>').join('')+'<p>Partner sales are not added again to Foodics revenue. Partner deductions exclude amounts entered as already reflected in Foodics.</p>';
    $('preview').append(node);$('email').disabled=!frozen||renderedRow?.status!=='submitted';
  }

  async function makePdf(){
    if(!current)throw Error('Generate or open a report first.');if(!window.html2canvas||!window.jspdf)throw Error('PDF tools did not load. Refresh and retry.');
    const before=scrollY,pdf=new jspdf.jsPDF({unit:'mm',format:'a4',compress:true});const clone=$('preview').cloneNode(true);clone.id='pnl-pdf-export';clone.hidden=false;clone.style.cssText='position:absolute;left:-12000px;top:0;width:830px;max-width:none;background:white;color:#202821';document.body.append(clone);
    try{await document.fonts.ready;const sections=[...clone.querySelectorAll('.pnl-sheet')],meta=clone.querySelector('.pnl-report-meta');clone.querySelectorAll('details').forEach(d=>d.open=false);if(meta)sections[sections.length-1].append(meta);
      for(let i=0;i<sections.length;i++){const canvas=await html2canvas(sections[i],{scale:1.5,backgroundColor:'#ffffff',logging:false,windowWidth:1100});const image=canvas.toDataURL('image/jpeg',0.88),w=190,h=canvas.height/canvas.width*w,usable=277;
        let y=0;while(y<h){if(i||y)pdf.addPage();pdf.addImage(image,'JPEG',10,10-y,w,h,undefined,'FAST');pdf.setFillColor(255,255,255);pdf.rect(0,0,210,9,'F');pdf.rect(0,287,210,10,'F');pdf.setFontSize(8);pdf.setTextColor(80);pdf.text('P&L | '+current.start+' to '+current.end+' | '+(renderedRow?.revision?'Revision '+renderedRow.revision:'Draft'),10,293);y+=usable;}}
      return pdf;
    }finally{clone.remove();scrollTo(0,before);}
  }
  function pdfName(){return (current.labels?.branch||'GOYA').replace(/[^a-z0-9]+/gi,'_')+'_P&L_'+current.start+'_'+current.end+'_R'+(renderedRow?.revision||'Draft')+'.pdf';}
  async function downloadPdf(){const pdf=await makePdf();pdf.save(pdfName());status('PDF downloaded for the displayed report version.');}
  function emailText(){const branch=current.labels?.branch||'GOYA',period=current.start+' to '+current.end,estimated=isProvisional(current),hasEstimates=current.costTypes?.some(t=>t==='estimated'),needsReconciliation=current.version===5&&GoyaPnlReconcile.calculate(current).warnings.length>0;return 'Dear Owner,\n\nPlease find attached the '+branch+' P&L Report for the period '+period+', submitted for your review.\n\nThe report summarises revenue, cost of goods sold, operating expenses, and the resulting '+(estimated?'estimated ':'')+'operating profit or loss.\n\n'+(hasEstimates?'Please note that rent, utilities, and any other expenses marked Estimated have been approximated where confirmed figures were unavailable. These estimates are identified in the report, and the reported result remains provisional pending confirmation of actual expenses.\n\n':'')+(needsReconciliation?'Inventory or purchase sources contain differences requiring reconciliation. The report identifies these differences, and the result remains provisional until they are resolved.\n\n':'')+'Management comments and recommendations, where provided, are included within the attached report.\n\nPlease let us know if you require any clarification or further supporting information.\n\nKind regards,\nGOYA Management';}
  async function emailReport(){
    if(!frozen||renderedRow?.status!=='submitted')throw Error('Open a submitted report before emailing.');const owner=workspace.settings?.value?.owner;if(!owner)throw Error('Add the owner email in P&L Settings, then save settings.');
    const node=document.createElement('dialog');node.className='card pnl-email-preview';const subject=current.labels.branch+' | P&L Report | '+dateOf(current.start).toLocaleDateString('en-GB',{month:'long',year:'numeric',timeZone:'UTC'})+' | Revision '+renderedRow.revision;
    node.innerHTML='<h2>Email preview</h2><p><strong>To:</strong> '+esc(owner)+'</p><p><strong>Subject:</strong> '+esc(subject)+'</p><pre>'+esc(emailText())+'</pre><p>Attachment: '+esc(pdfName())+'</p><button class="btn" data-send>Send email with PDF</button> <button class="btn secondary" data-close>Cancel</button><p role="status"></p>';document.body.append(node);node.showModal();const id=crypto.randomUUID();let cachedPdf=null;
    node.querySelector('[data-close]').onclick=()=>node.close();node.onclose=()=>node.remove();node.querySelector('[data-send]').onclick=async()=>{const button=node.querySelector('[data-send]');button.disabled=true;node.querySelector('[data-close]').disabled=true;node.oncancel=e=>e.preventDefault();try{cachedPdf ||= (await makePdf()).output('datauristring').split(',')[1];const base64=cachedPdf;const result=await fetch(GOYA_CONFIG.SUPABASE_URL+'/functions/v1/pnl-email',{method:'POST',headers:{'Content-Type':'application/json','x-goya-session':token},body:JSON.stringify({branch:operationId,report:renderedRow.id,key:id,pdf:base64}),signal:AbortSignal.timeout(55000)});const body=await result.json();if(!result.ok)throw Error(body.error||'Email could not be sent.');await refresh();node.close();status('Email accepted by the mail provider with the selected revision PDF.');}catch(e){node.querySelector('[role=status]').textContent=e.message;button.disabled=false;node.querySelector('[data-close]').disabled=false;node.oncancel=null;}};
  }
  for(const k of ['month','start','end','period'])field(k).addEventListener('change',()=>{updateOpeningHint();updatePurchaseUI();});
  window.addEventListener('beforeunload',e=>{if(dirty){e.preventDefault();e.returnValue='';}});
  GoyaBranches.guard(async()=>{if(readingFiles)throw Error('Wait for CSV uploads to finish.');if(dirty&&!frozen)await saveDraft();});

  run(async ()=>{
    if(!token){$('pnl-login').hidden=false;status('');return;}
    client();
    await unlock();
  });
})();


