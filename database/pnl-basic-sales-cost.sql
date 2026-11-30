begin;
set local lock_timeout='5s';
-- Verify that every pre-existing business row remains unchanged in this transaction.
create temporary table goya_access_preservation(schema_name text,table_name text,row_count bigint,fingerprint text) on commit drop;
do $preserve$ declare r record;n bigint;h text;e text;begin for r in select schemaname,tablename from pg_tables where schemaname in('public','goya_private') and tablename not in('app_sessions','admin_credentials','push_config','push_subscriptions','admin_push_devices','staff_remembered_sessions','admin_remembered_sessions','staff_leave_email_settings') loop
e:='to_jsonb(x)';
execute format('select count(*),md5(coalesce(string_agg(md5(%s::text),'''' order by md5(%s::text)),'''')) from %I.%I x',e,e,r.schemaname,r.tablename) into n,h;
insert into goya_access_preservation values(r.schemaname,r.tablename,n,h);end loop;end $preserve$;
create table goya_private.pnl_supplier_reference_v6(
 branch_id uuid not null references goya_private.branches(id),start_date date not null,end_date date not null,supplier_code text not null,
 purchases numeric not null,returns numeric not null,excluded numeric not null,reason text not null,source_hash text not null,
 primary key(branch_id,start_date,end_date,supplier_code),check(excluded>=0 and excluded<=purchases-returns)
);
alter table goya_private.pnl_supplier_reference_v6 enable row level security;
revoke all on goya_private.pnl_supplier_reference_v6 from public,anon,authenticated;
grant select on goya_private.pnl_supplier_reference_v6 to goya_operations;
create policy branch_operations on goya_private.pnl_supplier_reference_v6 to goya_operations using(branch_id=goya_private.current_branch());
create function goya_private.pnl_validate_v6(p jsonb,b uuid) returns jsonb language plpgsql set search_path='' as $$
declare revenue numeric;cost numeric;operating numeric:=0;delivery numeric:=0;fees numeric:=0;x jsonb;i integer:=0;n numeric;gross numeric;payout numeric;reflected numeric;basis numeric;expenses numeric;profit numeric;provisional boolean:=false;profile text;supplier record;ref record;adjustment numeric;paid jsonb;known_paid numeric:=0;unknown_paid integer:=0;
begin
 if p->>'version'<>'6' or p->>'raw'='true' or p->>'cost_basis' is distinct from 'foodics_sales_cost' or coalesce(trim(p->>'manager'),'')='' then raise exception 'Generate the basic P&L preview before submitting';end if;
 select name into profile from goya_private.branches where id=b;p:=jsonb_set(p,'{labels,branch}',to_jsonb(profile));p:=jsonb_set(p,'{branch_id}',to_jsonb(b::text));
 for x in select value from jsonb_each(p->'imports') loop if x->'scope' is not null and (x->'scope'->>'start' is distinct from p->>'start' or x->'scope'->>'end' is distinct from p->>'end' or x->'scope'->>'branch' is distinct from b::text) then raise exception 'Re-upload sources for the selected branch and dates';end if;end loop;
 revenue:=round(goya_private.pnl_number(p#>'{imports,sales,data,net}'),2);cost:=round(goya_private.pnl_number(p#>'{imports,sales,data,cost}'),2);
 if jsonb_array_length(p->'costs') is distinct from 7 or jsonb_array_length(p->'costTypes') is distinct from 7 or jsonb_array_length(p->'payouts') is distinct from 4 or jsonb_array_length(p->'processing') is distinct from 3 then raise exception 'Incomplete P&L inputs';end if;
 for x in select value from jsonb_array_elements(p->'costs') loop n:=goya_private.pnl_number(x);if n<0 then raise exception 'Operating expenses cannot be negative';end if;operating:=operating+round(n,2);if coalesce(p->'costTypes'->>i,'') not in('actual','estimated') then raise exception 'Mark expenses Actual or Estimated';end if;provisional:=provisional or p->'costTypes'->>i='estimated';i:=i+1;end loop;
 for x in select value from jsonb_array_elements(p->'payouts') loop gross:=goya_private.pnl_number(x->'sales');payout:=goya_private.pnl_number(x->'payout');reflected:=goya_private.pnl_number(x->'reflected');if gross<0 or payout<0 or reflected<0 or payout>gross or reflected>round(gross-payout,2) then raise exception 'Invalid delivery partner reconciliation';end if;delivery:=delivery+round(round(gross-payout,2)-reflected,2);end loop;
 i:=0;for x in select value from jsonb_array_elements(p->'processing') loop
  if x ? 'charge' then n:=round(goya_private.pnl_number(x->'charge'),2);else
   n:=goya_private.pnl_number(x->'rate');if n<0 or n>100 then raise exception 'Invalid payment fee rate';end if;
   if i=0 then if p#>'{imports,payments,data,gross,visa}' is null and p#>'{imports,payments,data,gross,mastercard}' is null then basis:=null;else basis:=coalesce((p#>>'{imports,payments,data,gross,visa}')::numeric,0)+coalesce((p#>>'{imports,payments,data,gross,mastercard}')::numeric,0);end if;
   elsif i=1 then basis:=(p#>>'{imports,payments,data,gross,qlub}')::numeric;else basis:=(p#>>'{imports,payments,data,gross,beanz}')::numeric;end if;
   if n<>0 and basis is null then raise exception 'Upload Payments CSV or enter an actual charge amount';end if;n:=round(coalesce(basis,0)*n/100,2);
  end if;if n<0 then raise exception 'Payment fees cannot be negative';end if;fees:=fees+n;i:=i+1;
 end loop;
 -- Supplier purchases/payments are contextual information, never P&L deductions.
 for supplier in select r->>'code' code,sum(goya_private.pnl_number(r->'purchase')) purchases,sum(goya_private.pnl_number(r->'returns')) returns
  from jsonb_array_elements(coalesce(p#>'{imports,suppliers,data,rows}','[]')) r group by r->>'code' loop
  adjustment:=coalesce((p->'supplier_adjustments'->supplier.code->>'amount')::numeric,0);
  if adjustment<0 or (adjustment>0 and adjustment>round(supplier.purchases-supplier.returns,2)) then raise exception 'Invalid supplier prior-period adjustment';end if;
  if adjustment<>0 then
   select * into ref from goya_private.pnl_supplier_reference_v6 where branch_id=b and start_date=(p->>'start')::date and end_date=(p->>'end')::date and supplier_code=supplier.code;
   if not found or abs(ref.purchases-supplier.purchases)>.01 or abs(ref.returns-supplier.returns)>.01 or abs(ref.excluded-adjustment)>.01 then raise exception 'Supplier reference differs. Re-upload the summary and generate a new preview';end if;
  end if;
  paid:=p->'supplier_paid'->supplier.code;if paid is null or paid='null'::jsonb then unknown_paid:=unknown_paid+1;else n:=goya_private.pnl_number(paid);if n<0 then raise exception 'Supplier paid amount cannot be negative';end if;known_paid:=known_paid+round(n,2);end if;
 end loop;
 expenses:=operating+delivery+fees;profit:=revenue-cost-expenses;
 return p||jsonb_build_object('calculated',jsonb_build_object('net_sales',revenue,'cogs',cost,'cost_of_sales',cost,'cost_basis','foodics_sales_cost','gross_profit',revenue-cost,'operating_expenses',expenses,'operating_result',profit,'operating_margin',case when revenue=0 then null else profit/revenue*100 end,'supplier_paid_known',known_paid,'supplier_paid_missing',unknown_paid,'provisional',provisional));
end$$;
revoke all on function goya_private.pnl_validate_v6(jsonb,uuid) from public,anon,authenticated;
grant execute on function goya_private.pnl_validate_v6(jsonb,uuid) to goya_operations;

create or replace function public.goya_pnl_workspace(p_token text,p_branch uuid,p_action text,p_data jsonb default '{}') returns jsonb
language plpgsql security definer set search_path='' as $$
declare payload jsonb;r record;result jsonb;s date;e date;expected timestamptz;latest integer;key uuid;owner text;
begin
 perform public.require_session(p_token,true);
 if not exists(select 1 from goya_private.branches where id=p_branch) then raise exception 'Branch unavailable';end if;
 perform set_config('goya.branch_id',p_branch::text,true);
 if p_action='bootstrap' then
  return jsonb_build_object('settings',(select to_jsonb(x) from goya_private.pnl_settings_v2 x where branch_id=p_branch),
   'supplier_reference_v6',coalesce((select jsonb_agg(to_jsonb(x)-'source_hash') from goya_private.pnl_supplier_reference_v6 x where branch_id=p_branch),'[]'),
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
  if payload->>'version'='6' then payload:=goya_private.pnl_validate_v6(payload,p_branch);elsif payload->>'version'='5' then payload:=goya_private.pnl_validate_v5(payload,p_branch);else payload:=goya_private.pnl_validate_v4(payload,p_branch);end if;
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
