begin;
-- Additive, branch-scoped P&L workspace. Existing saved reports remain untouched.
create table goya_private.pnl_drafts_v2 (
 branch_id uuid not null references goya_private.branches(id),start_date date not null,end_date date not null,
 payload jsonb not null,updated_at timestamptz not null default clock_timestamp(),primary key(branch_id,start_date,end_date),
 check(end_date>=start_date and date_trunc('month',start_date::timestamp)=date_trunc('month',end_date::timestamp)),
 check(jsonb_typeof(payload)='object' and octet_length(payload::text)<=1000000)
);
create table goya_private.pnl_versions_v2 (
 id uuid primary key default gen_random_uuid(),branch_id uuid not null references goya_private.branches(id),start_date date not null,end_date date not null,
 revision integer not null check(revision>0),payload jsonb not null,submitted_at timestamptz not null default clock_timestamp(),submitted_by text not null,
 request_key uuid not null unique,unique(branch_id,start_date,end_date,revision),
 check(end_date>=start_date and date_trunc('month',start_date::timestamp)=date_trunc('month',end_date::timestamp)),
 check(jsonb_typeof(payload)='object' and octet_length(payload::text)<=1000000)
);
create table goya_private.pnl_settings_v2(branch_id uuid primary key references goya_private.branches(id),value jsonb not null default '{}',revision integer not null default 1);
create table goya_private.pnl_opening_v2(branch_id uuid not null references goya_private.branches(id),effective_on date not null,source_name text not null,sha256 text not null,opening_cost numeric not null,source_csv text not null,items jsonb not null,primary key(branch_id,effective_on));
create table goya_private.pnl_emails_v2(id uuid primary key,branch_id uuid not null references goya_private.branches(id),report_id uuid not null references goya_private.pnl_versions_v2(id),recipient text not null,pdf_sha256 text not null,state text not null default 'sending' check(state in('sending','accepted','failed','unknown')),created_at timestamptz not null default clock_timestamp(),provider_id text);
create index pnl_emails_report_idx on goya_private.pnl_emails_v2(report_id,created_at desc);
do $$declare t text;begin foreach t in array array['pnl_drafts_v2','pnl_versions_v2','pnl_settings_v2','pnl_opening_v2','pnl_emails_v2'] loop
 execute format('alter table goya_private.%I enable row level security',t);
 execute format('revoke all on goya_private.%I from public,anon,authenticated',t);
 execute format('grant select,insert,update on goya_private.%I to goya_operations',t);
 execute format('create policy branch_operations on goya_private.%I to goya_operations using(branch_id=goya_private.current_branch()) with check(branch_id=goya_private.current_branch())',t);
end loop;end$$;
-- Immutable submitted snapshots; drafts/settings may be updated with optimistic checks.
revoke update on goya_private.pnl_versions_v2 from goya_operations;
create function goya_private.pnl_number(v jsonb) returns numeric language plpgsql immutable set search_path='' as $$declare n numeric;begin
 if jsonb_typeof(v) is distinct from 'number' then raise exception 'Missing or invalid report amount';end if;n:=v::text::numeric;if abs(n)>100000000000 then raise exception 'Report amount exceeds supported range';end if;return n;
end$$;
create function goya_private.pnl_validate_v4(p jsonb,b uuid) returns jsonb language plpgsql set search_path='' as $$
declare stock jsonb;sales numeric;opening numeric;cogs numeric;cost numeric:=0;delivery numeric:=0;fees numeric:=0;x jsonb;n numeric;gross numeric;net numeric;reflected numeric;basis numeric;i integer:=0;provisional boolean:=false;profile text; baseline record;
begin
 if p->>'version'<>'4' or p->>'raw'='true' or coalesce(trim(p->>'manager'),'')='' then raise exception 'Generate the report preview before submitting';end if;
 if not (coalesce(p->'review'->>'sourceConfirmed','')='true' and coalesce(p->'review'->>'costConfirmed','')='true' and coalesce(p->'review'->>'deductionConfirmed','')='true' and coalesce(p->'review'->>'openingConfirmed','')='true') then raise exception 'Complete all report review checks';end if;
 select name into profile from goya_private.branches where id=b;p:=jsonb_set(p,'{labels,branch}',to_jsonb(profile));
 sales:=goya_private.pnl_number(p#>'{imports,sales,data,net}');stock:=p#>'{imports,stock,data}';opening:=goya_private.pnl_number(stock->'opening');
 select * into baseline from goya_private.pnl_opening_v2 where branch_id=b and effective_on=(p->>'start')::date;
 if found then
  if p->'opening'->>'sha256' is distinct from baseline.sha256 or round(goya_private.pnl_number(p->'opening'->'value'),2)<>round(baseline.opening_cost,2) then raise exception 'Opening inventory reference changed. Reload and preview again.';end if;opening:=baseline.opening_cost;
 elsif p->'opening' is not null and p->'opening'<>'null'::jsonb then raise exception 'Opening reference unavailable for this branch and date';end if;
 cogs:=round(opening+goya_private.pnl_number(stock->'purchase')-goya_private.pnl_number(stock->'returns')+goya_private.pnl_number(stock->'transferIn')+goya_private.pnl_number(stock->'returnTransfer')-goya_private.pnl_number(stock->'transferOut')-goya_private.pnl_number(stock->'closing'),2);
 if jsonb_array_length(p->'costs') is distinct from 7 or jsonb_array_length(p->'costTypes') is distinct from 7 or jsonb_array_length(p->'payouts') is distinct from 4 or jsonb_array_length(p->'processing') is distinct from 3 then raise exception 'Incomplete report inputs';end if;
 for x in select value from jsonb_array_elements(p->'costs') loop n:=goya_private.pnl_number(x);if n<0 then raise exception 'Expenses cannot be negative';end if;cost:=cost+n;if coalesce(p->'costTypes'->>i,'') not in('actual','estimated') then raise exception 'Mark expenses Actual or Estimated';end if;provisional:=provisional or p->'costTypes'->>i='estimated';i:=i+1;end loop;
 i:=0;for x in select value from jsonb_array_elements(p->'payouts') loop
  gross:=goya_private.pnl_number(x->'sales');net:=goya_private.pnl_number(x->'payout');reflected:=goya_private.pnl_number(x->'reflected');
  if gross<0 or net<0 or reflected<0 or net>gross or reflected>round(gross-net,2) then raise exception 'Invalid partner reconciliation';end if;
  n:=round(gross-net-reflected,2);if goya_private.pnl_number(x->'expense')<>n or goya_private.pnl_number(p->'delivery'->i->3->'charge')<>n then raise exception 'Partner expense does not match the reconciliation';end if;delivery:=delivery+n;i:=i+1;
 end loop;
 i:=0;for x in select value from jsonb_array_elements(p->'processing') loop
  if x ? 'charge' then n:=goya_private.pnl_number(x->'charge');else
   n:=goya_private.pnl_number(x->'rate');if n<0 or n>100 then raise exception 'Invalid processing rate';end if;
   if i=0 then basis:=coalesce((p#>>'{imports,payments,data,gross,visa}')::numeric,0)+coalesce((p#>>'{imports,payments,data,gross,mastercard}')::numeric,0);
   elsif i=1 then basis:=coalesce((p#>>'{imports,payments,data,gross,qlub}')::numeric,0);else basis:=coalesce((p#>>'{imports,payments,data,gross,beanz}')::numeric,0);end if;
   if n<>0 and not p#>'{imports,payments,data,gross}' ? (case i when 0 then 'visa' when 1 then 'qlub' else 'beanz' end) then raise exception 'Payments source required for percentage fees';end if;n:=round(basis*n/100,2);
  end if;if n<0 then raise exception 'Negative processing fee';end if;fees:=fees+n;i:=i+1;
 end loop;
 return p||jsonb_build_object('calculated',jsonb_build_object('net_sales',sales,'cogs',cogs,'gross_profit',round(sales-cogs,2),'operating_expenses',round(cost+delivery+fees,2),'operating_result',round(sales-cogs-cost-delivery-fees,2),'provisional',provisional));
end$$;
revoke all on function goya_private.pnl_number(jsonb),goya_private.pnl_validate_v4(jsonb,uuid) from public;
grant execute on function goya_private.pnl_number(jsonb),goya_private.pnl_validate_v4(jsonb,uuid) to goya_operations;

create function public.goya_pnl_workspace(p_token text,p_branch uuid,p_action text,p_data jsonb default '{}') returns jsonb
language plpgsql security definer set search_path='' as $$
declare payload jsonb;r record;result jsonb;s date;e date;expected timestamptz;latest integer;key uuid;owner text;
begin
 perform public.require_session(p_token,true);
 if not exists(select 1 from goya_private.branches where id=p_branch) then raise exception 'Branch unavailable';end if;
 perform set_config('goya.branch_id',p_branch::text,true);
 if p_action='bootstrap' then
  return jsonb_build_object('settings',(select to_jsonb(x) from goya_private.pnl_settings_v2 x where branch_id=p_branch),
   'opening',coalesce((select jsonb_agg(to_jsonb(x)-'source_csv'-'items') from goya_private.pnl_opening_v2 x where branch_id=p_branch),'[]'),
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
  payload:=goya_private.pnl_validate_v4(payload,p_branch);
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
alter function public.goya_pnl_workspace(text,uuid,text,jsonb) owner to goya_operations;
revoke create on schema public from goya_operations;
revoke all on function public.goya_pnl_workspace(text,uuid,text,jsonb) from public;
grant execute on function public.goya_pnl_workspace(text,uuid,text,jsonb) to anon,authenticated,service_role;
create function public.goya_pnl_email_result(p_id uuid,p_state text,p_provider text default null) returns void language plpgsql security definer set search_path='' as $$begin
 if p_state not in('accepted','failed','unknown') then raise exception 'Invalid state';end if;
 update goya_private.pnl_emails_v2 set state=p_state,provider_id=left(p_provider,200) where id=p_id and state<>'accepted';
end$$;
revoke all on function public.goya_pnl_email_result(uuid,text,text) from public,anon,authenticated;grant execute on function public.goya_pnl_email_result(uuid,text,text) to service_role;
-- Existing APIs remain available for older clients, but deletion is no longer allowed.
create or replace function public.goya_pnl_delete(p_token text,p_start date,p_end date,p_expected timestamptz) returns boolean language plpgsql security definer set search_path='' as $$begin perform public.require_session(p_token,true);raise exception 'P&L history is retained. Create a revision instead.';end$$;
create or replace function public.goya_pnl_save(p_token text,p_start date,p_end date,p_payload jsonb,p_expected timestamptz default null) returns boolean language plpgsql security definer set search_path='' as $$begin perform public.require_session(p_token,true);raise exception 'Refresh P&L and use Save Draft or Submit Report. Existing reports remain in history.';end$$;
commit;
