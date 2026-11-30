/* Deterministic report calculations; raw sources remain unchanged in each revision. */
(function(root,factory){if(typeof module==='object')module.exports=factory();else root.GoyaPnlReconcile=factory();})(typeof globalThis!=='undefined'?globalThis:this,function(){
 'use strict';const round=n=>Math.round((n+Number.EPSILON)*100)/100,sum=(rows,key)=>rows.reduce((n,r)=>n+Number(r[key]||0),0),sku=v=>String(v||'').trim().toLowerCase();
 const GOYA='00000000-0000-0000-0000-000000000001',types=['inventory','expense','opening','exclude','pending'];
 function oldMisc(d,r){return d.branch_id===GOYA&&d.start==='2026-11-01'&&d.end==='2026-11-30'&&sku(r.sku)==='sk-0641';}
 function candidates(d){const s=d.imports?.suppliers?.data,rows=s?.format==='items'?s.rows:[],map=new Map();for(const r of rows){const k=sku(r.sku);if(!k)throw Error('Supplier item detail has a missing SKU.');const m=map.get(k)||{sku:k,name:r.name,purchase:0,returns:0};m.purchase+=r.purchase;m.returns+=r.returns;map.set(k,m);}for(const r of d.imports?.stock?.data?.items||[])if((sku(r.sku)==='sk-0641'||/misc.*expense/i.test(r.name))&&!map.has(sku(r.sku)))map.set(sku(r.sku),{sku:sku(r.sku),name:r.name,purchase:Number(r.purchase||0),returns:Number(r.returns||0)});return [...map.values()].sort((a,b)=>a.name.localeCompare(b.name));}
 function category(d,r){if(oldMisc(d,r))return 'exclude';const value=d.classifications?.[sku(r.sku)];const type=value?.type||((sku(r.sku)==='sk-0641'||/misc.*expense/i.test(r.name))?'pending':'inventory');if(!types.includes(type))throw Error('Invalid purchase category');return type;}
 function calculate(d){
  const raw=d.imports?.stock?.data;if(!raw)throw Error('Import Inventory Control first.');const source=d.imports?.suppliers?.data,detail=source?.format==='items',rows=detail?source.rows:[],items=raw.items||[],warnings=[],pending=[];
  const cats=candidates(d);for(const r of cats)if(category(d,r)==='pending')pending.push(r.sku);
  const excluded=r=>category(d,r)!=='inventory'&&category(d,r)!=='pending';
  const removed=items.filter(excluded);const stock={...raw};for(const key of ['opening','purchase','returns','closing','transferIn','transferOut','returnTransfer'])stock[key]=Number(raw[key]||0)-sum(removed,key);
  let opening=stock.opening,openingSource='Inventory Control';if(d.opening&&d.opening_source!=='period'){
   let subtraction=0;for(const [k,v]of Object.entries(d.opening.item_opening||{}))if(excluded({sku:k,name:''}))subtraction+=Number(v);opening=Number(d.opening.value)-subtraction;openingSource=d.opening.source;
   if(Math.abs(opening-stock.opening)>.01)warnings.push('Opening sources differ by AED '+round(stock.opening-opening).toFixed(2)+'. Saved reference and period CSV cover different opening values.');
  }
  let purchaseSource=d.purchase_source||'auto';if(purchaseSource==='auto')purchaseSource=detail?'supplier_items':'inventory';if(!['supplier_items','inventory'].includes(purchaseSource))throw Error('Invalid purchase source');if(purchaseSource==='supplier_items'&&!detail)throw Error('Upload Supplier CSV with item details, or choose Inventory Control as purchase source.');
  const included=rows.filter(r=>!excluded(r)),excludedRows=rows.filter(excluded),expenseRows=(detail?rows:items).filter(r=>category(d,r)==='expense');
  const supplierPurchase=sum(included,'purchase'),supplierReturns=sum(included,'returns'),extraExpense=round(sum(expenseRows,'purchase')-sum(expenseRows,'returns'));
  if(detail&&Math.abs((supplierPurchase-supplierReturns)-(stock.purchase-stock.returns))>.01)warnings.push('Net purchases differ: supplier item detail AED '+round(supplierPurchase-supplierReturns).toFixed(2)+'; Inventory Control AED '+round(stock.purchase-stock.returns).toFixed(2)+'. Check matching dates and receipts.');
  if(detail&&items.length){const ids=new Set(items.map(r=>sku(r.sku)));const missing=[...new Set(included.filter(r=>!ids.has(sku(r.sku))).map(r=>sku(r.sku)))];if(missing.length)warnings.push(missing.length+' purchased SKU(s) are missing from Inventory Control; reconcile stock coverage.');}
  if(pending.length)warnings.push('Classify Misc. Expenses before submitting.');
  if(source?.format==='summary')warnings.push('Supplier summary imported for supplier totals only. Item detail is needed to classify or exclude individual items.');
  if(!items.length)warnings.push('Saved Inventory Control source has no item details. Re-upload it to reconcile excluded SKUs.');
  if(rows.some(r=>category(d,r)==='opening'))warnings.push('Opening-balance entries are excluded from current purchases. Opening stock remains the selected stock source; verify it includes those balances.');
  if(purchaseSource==='supplier_items'){stock.purchase=supplierPurchase;stock.returns=supplierReturns;}stock.opening=opening;
  const cogs=round(opening+stock.purchase-stock.returns+stock.transferIn+stock.returnTransfer-stock.transferOut-stock.closing);if(cogs<0)warnings.push('Calculated COGS is negative. Check opening, purchases and closing before relying on this result.');
  const supplierSummary=new Map();if(source?.format==='summary'){for(const r of source.rows)supplierSummary.set(r.code,{name:r.supplier,gross:r.purchase,returns:r.returns,excluded:0});}else for(const r of rows){const m=supplierSummary.get(r.code)||{name:r.supplier,gross:0,returns:0,excluded:0};if(excluded(r))m.excluded+=r.purchase-r.returns;else{m.gross+=r.purchase;m.returns+=r.returns;}supplierSummary.set(r.code,m);}
  return {stock,cogs,purchase_source:purchaseSource,opening_source:openingSource,extra_expense:extraExpense,supplier_purchase:round(supplierPurchase),supplier_returns:round(supplierReturns),excluded_net:round(sum(excludedRows,'purchase')-sum(excludedRows,'returns')),raw_supplier_total:source?round(sum(source.rows,'purchase')-sum(source.rows,'returns')):null,inventory_net:round((raw.purchase-sum(removed,'purchase'))-(raw.returns-sum(removed,'returns'))),warnings,pending,suppliers:[...supplierSummary.values()].map(r=>({...r,gross:round(r.gross),returns:round(r.returns),excluded:round(r.excluded)})),categories:cats.map(r=>({...r,type:category(d,r),automatic:oldMisc(d,r)}))};
 }
 return {calculate,candidates,category,oldMisc};
});
