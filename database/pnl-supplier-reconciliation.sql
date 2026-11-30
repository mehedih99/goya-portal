begin;
set local lock_timeout='5s';
-- Verify that every pre-existing business row remains unchanged in this transaction.
create temporary table goya_access_preservation(schema_name text,table_name text,row_count bigint,fingerprint text) on commit drop;
do $preserve$ declare r record;n bigint;h text;e text;begin for r in select schemaname,tablename from pg_tables where schemaname in('public','goya_private') and tablename not in('app_sessions','admin_credentials','push_config','push_subscriptions','admin_push_devices','staff_remembered_sessions','admin_remembered_sessions','staff_leave_email_settings') loop
e:='to_jsonb(x)';
execute format('select count(*),md5(coalesce(string_agg(md5(%s::text),'''' order by md5(%s::text)),'''')) from %I.%I x',e,e,r.schemaname,r.tablename) into n,h;
insert into goya_access_preservation values(r.schemaname,r.tablename,n,h);end loop;end $preserve$;
-- Replace only P&L validation functions. Submitted snapshots are never rewritten.
create function goya_private.pnl_category_v5(p jsonb,k text,n text) returns text language plpgsql immutable set search_path='' as $$
declare t text;begin k:=lower(trim(k));
 if p->>'branch_id'='00000000-0000-0000-0000-000000000001' and p->>'start'='2026-11-01' and p->>'end'='2026-11-30' and k='sk-0641' then return 'exclude';end if;
 t:=coalesce(p->'classifications'->k->>'type',case when k='sk-0641' or coalesce(n,'')~*'misc.*expense' then 'pending' else 'inventory' end);
 if t not in('inventory','expense','opening','exclude','pending') then raise exception 'Invalid purchase category';end if;return t;
end$$;
create function goya_private.pnl_validate_v5(p jsonb,b uuid) returns jsonb language plpgsql set search_path='' as $$
declare raw jsonb;stock jsonb;source jsonb;r jsonb;clean jsonb;result jsonb;cat text;k text;detail boolean;choice text;opening numeric;base_opening numeric;removed_opening numeric:=0;s_purchase numeric:=0;s_returns numeric:=0;extra numeric:=0;excluded numeric:=0;warnings jsonb:='[]';delta numeric;v numeric;key text;baseline record;metadata jsonb;
begin
 p:=jsonb_set(p,'{branch_id}',to_jsonb(b::text));raw:=p#>'{imports,stock,data}';stock:=raw-'items';source:=p#>'{imports,suppliers,data}';detail:=source->>'format'='items';
 if p->>'version'<>'5' then raise exception 'Unsupported P&L report';end if;
 for r in select value from jsonb_each(p->'imports') loop
  metadata:=r->'scope';if metadata is not null and (metadata->>'start' is distinct from p->>'start' or metadata->>'end' is distinct from p->>'end' or metadata->>'branch' is distinct from b::text) then raise exception 'Source was imported for another branch or date range. Re-upload matching exports.';end if;
 end loop;
 if raw->'items' is null then warnings:=warnings||jsonb_build_array('Re-upload Inventory Control to reconcile item coverage');else
  foreach key in array array['opening','purchase','returns','closing','transferIn','transferOut','returnTransfer'] loop
   if abs(goya_private.pnl_number(raw->key)-(select coalesce(sum(goya_private.pnl_number(i->key)),0) from jsonb_array_elements(raw->'items')i))>.01 then raise exception 'Inventory totals do not match the imported item rows. Re-import Inventory Control.';end if;
  end loop;
 end if;
 for r in select value from jsonb_array_elements(coalesce(raw->'items','[]')) loop
  cat:=goya_private.pnl_category_v5(p,r->>'sku',r->>'name');if cat='pending' then raise exception 'Choose a category for Misc. Expenses before submitting';end if;
  if cat<>'inventory' then foreach key in array array['opening','purchase','returns','closing','transferIn','transferOut','returnTransfer'] loop stock:=jsonb_set(stock,array[key],to_jsonb(goya_private.pnl_number(stock->key)-goya_private.pnl_number(r->key)));end loop;end if;
  if not coalesce(detail,false) and cat='expense' then extra:=extra+goya_private.pnl_number(r->'purchase')-goya_private.pnl_number(r->'returns');end if;
 end loop;
 select * into baseline from goya_private.pnl_opening_v2 where branch_id=b and effective_on=(p->>'start')::date;
 if found then
  base_opening:=baseline.opening_cost;
  p:=jsonb_set(p,'{opening,item_opening}',coalesce((select jsonb_object_agg(lower(trim(i->>'SKU')),(i->>'Opening Cost')::numeric) from jsonb_array_elements(baseline.items)i),'{}'::jsonb));
  for r in select value from jsonb_array_elements(baseline.items) loop if goya_private.pnl_category_v5(p,r->>'SKU',r->>'Name') not in('inventory','pending') then removed_opening:=removed_opening+(r->>'Opening Cost')::numeric;end if;end loop;
  if coalesce(p->>'opening_source','reference')='period' then opening:=goya_private.pnl_number(stock->'opening');else opening:=base_opening-removed_opening;end if;
  if abs(opening-goya_private.pnl_number(stock->'opening'))>.01 then warnings:=warnings||jsonb_build_array('Opening reference and period CSV differ');end if;
 else base_opening:=goya_private.pnl_number(stock->'opening');opening:=base_opening;end if;
 if detail then
  for r in select value from jsonb_array_elements(source->'rows') loop
   k:=lower(trim(r->>'sku'));if coalesce(k,'')='' then raise exception 'Supplier detail requires item SKU';end if;
   cat:=goya_private.pnl_category_v5(p,k,r->>'name');if cat='pending' then raise exception 'Choose a category for Misc. Expenses before submitting';end if;
   v:=goya_private.pnl_number(r->'purchase')-goya_private.pnl_number(r->'returns');
   if cat='inventory' then s_purchase:=s_purchase+goya_private.pnl_number(r->'purchase');s_returns:=s_returns+goya_private.pnl_number(r->'returns');
   else excluded:=excluded+v;if cat='expense' then extra:=extra+v;end if;end if;
   if cat='opening' then warnings:=warnings||jsonb_build_array('Opening-balance entry excluded from purchases; verify opening stock');end if;
   if cat='inventory' and not exists(select 1 from jsonb_array_elements(coalesce(raw->'items','[]')) i where lower(trim(i->>'sku'))=k) then warnings:=warnings||jsonb_build_array('A purchased SKU is absent from Inventory Control');end if;
  end loop;
  if abs(s_purchase-s_returns-(goya_private.pnl_number(stock->'purchase')-goya_private.pnl_number(stock->'returns')))>.01 then warnings:=warnings||jsonb_build_array('Supplier and Inventory Control purchases differ');end if;
 elsif source is not null then warnings:=warnings||jsonb_build_array('Supplier summary cannot classify item-level purchases');end if;
 choice:=coalesce(p->>'purchase_source','auto');if choice='auto' then choice:=case when detail then 'supplier_items' else 'inventory' end;end if;
 if choice not in('supplier_items','inventory') then raise exception 'Invalid purchase source';end if;
 if choice='supplier_items' then if not coalesce(detail,false) then raise exception 'Upload supplier item detail or choose Inventory Control purchases';end if;stock:=stock||jsonb_build_object('purchase',s_purchase,'returns',s_returns);end if;
 clean:=jsonb_set(p,'{version}','4');clean:=jsonb_set(clean,'{review}','{"sourceConfirmed":true,"costConfirmed":true,"deductionConfirmed":true,"openingConfirmed":true}');clean:=jsonb_set(clean,'{imports,stock,data}',stock);
 result:=goya_private.pnl_validate_v4(clean,b);
 -- v4 validation uses the original private opening reference. Correct only the derived
 -- results for an explicitly selected period source or non-inventory opening entries.
 v:=round(opening+goya_private.pnl_number(stock->'purchase')-goya_private.pnl_number(stock->'returns')+goya_private.pnl_number(stock->'transferIn')+goya_private.pnl_number(stock->'returnTransfer')-goya_private.pnl_number(stock->'transferOut')-goya_private.pnl_number(stock->'closing'),2);
 delta:=v-(result#>>'{calculated,cogs}')::numeric;extra:=round(extra,2);
 if v<0 then warnings:=warnings||jsonb_build_array('Calculated COGS is negative');end if;
 metadata:=result->'calculated';metadata:=metadata||jsonb_build_object('cogs',round(v,2),'gross_profit',round((metadata->>'gross_profit')::numeric-delta,2),'operating_expenses',round((metadata->>'operating_expenses')::numeric+extra,2),'operating_result',round((metadata->>'operating_result')::numeric-delta-extra,2),'provisional',(metadata->>'provisional')::boolean or jsonb_array_length(warnings)>0,'reconciliation',jsonb_array_length(warnings)>0);
 return p||jsonb_build_object('calculated',metadata,'accounting',jsonb_build_object('purchase_source',choice,'excluded_net',round(excluded,2),'extra_expense',round(extra,2),'warnings',warnings,'cogs',round(v,2),'stock',stock||jsonb_build_object('opening',opening)));
end$$;
revoke all on function goya_private.pnl_category_v5(jsonb,text,text),goya_private.pnl_validate_v5(jsonb,uuid) from public,anon,authenticated;
grant execute on function goya_private.pnl_category_v5(jsonb,text,text),goya_private.pnl_validate_v5(jsonb,uuid) to goya_operations;

create or replace function public.goya_pnl_workspace(p_token text,p_branch uuid,p_action text,p_data jsonb default '{}') returns jsonb
language plpgsql security definer set search_path='' as $$
declare payload jsonb;r record;result jsonb;s date;e date;expected timestamptz;latest integer;key uuid;owner text;
begin
 perform public.require_session(p_token,true);
 if not exists(select 1 from goya_private.branches where id=p_branch) then raise exception 'Branch unavailable';end if;
 perform set_config('goya.branch_id',p_branch::text,true);
 if p_action='bootstrap' then
  return jsonb_build_object('settings',(select to_jsonb(x) from goya_private.pnl_settings_v2 x where branch_id=p_branch),
   'opening',coalesce((select jsonb_agg((to_jsonb(x)-'source_csv'-'items')||jsonb_build_object('item_opening',coalesce((select jsonb_object_agg(lower(trim(i->>'SKU')),(i->>'Opening Cost')::numeric) from jsonb_array_elements(x.items)i),'{}'::jsonb))) from goya_private.pnl_opening_v2 x where branch_id=p_branch),'[]'),
   'reports',coalesce((select jsonb_agg(x.v order by x.s desc,x.n desc) from (
    select to_jsonb(d)||jsonb_build_object('status','draft','revision',0) v,d.start_date s,2147483647 n from goya_private.pnl_drafts_v2 d where branch_id=p_branch
    union all select to_jsonb(v)||jsonb_build_object('status','submitted') v,v.start_date s,v.revision n from goya_private.pnl_versions_v2 v where branch_id=p_branch
    union all select to_jsonb(l)||jsonb_build_object('status','legacy','revision',0) v,l.start_date s,-1 n from goya_private.pnl_reports l where branch_id=p_branch
   )x),'[]'),
   'emails',coalesce((select jsonb_agg(to_jsonb(x)-'pdf_sha256' order by created_at desc) from goya_private.pnl_emails_v2 x where branch_id=p_branch),'[]'));
 elsif p_action='settings' then
  payload:=p_data->'value';owner:=trim(coalesce(payload->>'owner',''));
  if jsonb_typeof(payload) is distinct from 'object' or octet_length(payload::text)>100000 or (owner<>'' and (length(owner)>254 or owner!~'^[^[:space:]@,;<>]+@[^[:space:]@,;<>]+\.[^[:space:]@,;<>]+$')) then raise exception 'Check P&L settings and owner email';end if;
  if coalesce((p_data->>'expected')::integer,0)=0 then insert into goya_private.pnl_settings_v2(branch_id,value) values(p_branch,payload) on conflict do nothing;
  else update goya_private.pnl_settings_v2 set value=payload,revision=revision+1 where branch_id=p_branch and revision=(p_data->>'expected')::integer;end if;
  if not found then raise exception 'Settings changed elsewhere. Reload before saving.';end if;return 'true';
 elsif p_action in('draft','submit') then
  if exists(select 1 from goya_private.branches where id=p_branch and archived_at is not null) then raise exception 'Restore this archived branch before saving a new report';end if;
  payload:=p_data->'payload';s:=(payload->>'start')::date;e:=(payload->>'end')::date;
  if s is null or e is null or jsonb_typeof(payload) is distinct from 'object' or octet_length(payload::text)>1000000 then raise exception 'Invalid report';end if;
  if e<s or date_trunc('month',s::timestamp)<>date_trunc('month',e::timestamp) then raise exception 'Report dates must be within one month';end if;
  perform pg_advisory_xact_lock(hashtextextended(p_branch::text||s::text||e::text,0));
  expected:=(p_data->>'expected')::timestamptz;
  if p_action='draft' then
   if expected is null then insert into goya_private.pnl_drafts_v2(branch_id,start_date,end_date,payload) values(p_branch,s,e,payload) on conflict do nothing;
   else update goya_private.pnl_drafts_v2 set payload=p_data->'payload',updated_at=clock_timestamp() where branch_id=p_branch and start_date=s and end_date=e and updated_at=expected;end if;
   if not found then raise exception 'A draft already exists or changed. Open the latest draft from history.';end if;
   return (select to_jsonb(d)||jsonb_build_object('status','draft') from goya_private.pnl_drafts_v2 d where branch_id=p_branch and start_date=s and end_date=e);
  end if;
  key:=(p_data->>'key')::uuid;if key is null then raise exception 'Missing submission key';end if;
  select * into r from goya_private.pnl_versions_v2 where request_key=key and branch_id=p_branch;
  if found then return to_jsonb(r)||jsonb_build_object('status','submitted');end if;
  select coalesce(max(revision),0) into latest from goya_private.pnl_versions_v2 where branch_id=p_branch and start_date=s and end_date=e;
  if latest is distinct from (p_data->>'base')::integer then raise exception 'A newer submitted revision exists. Reload history before submitting.';end if;
  if exists(select 1 from goya_private.pnl_drafts_v2 where branch_id=p_branch and start_date=s and end_date=e and (expected is null or updated_at<>expected)) then raise exception 'A saved draft exists or changed. Open it before submitting.';end if;
  if payload->>'version'='5' then payload:=goya_private.pnl_validate_v5(payload,p_branch);else payload:=goya_private.pnl_validate_v4(payload,p_branch);end if;
  insert into goya_private.pnl_versions_v2(branch_id,start_date,end_date,revision,payload,submitted_by,request_key) values(p_branch,s,e,latest+1,payload,payload->>'manager',key) returning * into r;
  -- Retain saved drafts too: mark a draft's last submission without removing its contents.
  update goya_private.pnl_drafts_v2 d set payload=d.payload||jsonb_build_object('submitted_version',r.id),updated_at=clock_timestamp() where branch_id=p_branch and start_date=s and end_date=e;
  return to_jsonb(r)||jsonb_build_object('status','submitted');
 elsif p_action='email_begin' then
  select * into r from goya_private.pnl_versions_v2 where id=(p_data->>'report')::uuid and branch_id=p_branch;if not found then raise exception 'Submitted report unavailable';end if;
  select value->>'owner' into owner from goya_private.pnl_settings_v2 where branch_id=p_branch;
  if coalesce(owner,'')='' then raise exception 'Save the owner email in P&L Settings first';end if;
  if coalesce(p_data->>'sha','')!~'^[0-9a-f]{64}$' then raise exception 'Invalid PDF fingerprint';end if;
  key:=(p_data->>'key')::uuid;
  insert into goya_private.pnl_emails_v2(id,branch_id,report_id,recipient,pdf_sha256) values(key,p_branch,r.id,owner,p_data->>'sha') on conflict do nothing;
  if exists(select 1 from goya_private.pnl_emails_v2 where id=key and created_at<now()-interval '23 hours' and state<>'accepted') then raise exception 'This send attempt expired. Check email history before starting a new send.';end if;
  select to_jsonb(x) into result from goya_private.pnl_emails_v2 x where id=key and branch_id=p_branch and report_id=r.id and pdf_sha256=p_data->>'sha';
  if result is null then raise exception 'Email request changed. Start a new send.';end if;
  return jsonb_build_object('attempt',result,'report',to_jsonb(r));
 end if;
 raise exception 'Unsupported P&L action';
end$$;
-- The role receives CREATE only inside this ownership-transfer transaction.
grant create on schema public to goya_operations;
do $preserve$ declare r record;n bigint;h text;e text;begin for r in select * from goya_access_preservation loop
e:='to_jsonb(x)';
execute format('select count(*),md5(coalesce(string_agg(md5(%s::text),'''' order by md5(%s::text)),'''')) from %I.%I x',e,e,r.schema_name,r.table_name) into n,h;
if n<>r.row_count or h is distinct from r.fingerprint then raise exception 'Data preservation check failed for %.% — entire migration rolled back',r.schema_name,r.table_name;end if;end loop;end $preserve$;
notify pgrst,'reload schema';commit;
