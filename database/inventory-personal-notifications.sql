begin;
set local lock_timeout='5s';
-- Verify that every pre-existing business row remains unchanged in this transaction.
create temporary table goya_access_preservation(schema_name text,table_name text,row_count bigint,fingerprint text) on commit drop;
do $preserve$ declare r record;n bigint;h text;begin for r in select schemaname,tablename from pg_tables where schemaname in('public','goya_private') and tablename not in('app_sessions','admin_credentials','push_config','push_subscriptions','admin_push_devices','staff_remembered_sessions','admin_remembered_sessions','staff_leave_email_settings') loop
execute format('select count(*),md5(coalesce(string_agg(md5((to_jsonb(x)-''permissions'')::text),'''' order by md5((to_jsonb(x)-''permissions'')::text)),'''')) from %I.%I x',r.schemaname,r.tablename) into n,h;
insert into goya_access_preservation values(r.schemaname,r.tablename,n,h);end loop;end $preserve$;
-- Notification metadata only. Inventory lines, submissions and history are not changed.
create table goya_private.inventory_notice_cycles(
 session_id uuid primary key references public.inventory_sessions(id) on delete cascade,
 generation bigint not null default 1 check(generation>0),
 opened_at timestamptz not null default clock_timestamp()
);
alter table goya_private.inventory_notice_cycles enable row level security;
revoke all on goya_private.inventory_notice_cycles from public,anon,authenticated;
insert into goya_private.inventory_notice_cycles(session_id,opened_at)
 select id,coalesce(updated_at,created_at) from public.inventory_sessions where active;

create function goya_private.inventory_notice_emit(p_session uuid,p_employee uuid default null)
returns void language plpgsql security definer set search_path='' as $function$
declare v public.inventory_sessions;c goya_private.inventory_notice_cycles;employee record;branch_name text;open_sections text[];
begin
 select * into v from public.inventory_sessions where id=p_session and active;
 if not found then return;end if;
 select name into branch_name from goya_private.branches where id=v.branch_id and archived_at is null;
 if not found then return;end if;
 select * into c from goya_private.inventory_notice_cycles where session_id=v.id;
 if not found then return;end if;
 for employee in
  select s.id,a.permissions from public.staff s
  join goya_private.branch_members m on m.staff_id=s.id and m.branch_id=v.branch_id
  cross join lateral(select goya_private.branch_access(s.id,v.branch_id) permissions)a
  where s.active and (p_employee is null or s.id=p_employee)
   and goya_private.employed_on(s.id,(now() at time zone 'Asia/Dubai')::date)
   and (cardinality(v.assigned_staff_ids)=0 or s.id=any(v.assigned_staff_ids))
   and coalesce((a.permissions->>'inventory')::boolean,false)
 loop
  select array_agg(section order by section) into open_sections
   from (select distinct x.section from unnest(v.sections) x(section)
    where x.section in(select jsonb_array_elements_text(employee.permissions->'sections'))
    and case when v.shared_count then not exists(select 1 from goya_private.inventory_shared_sheets h where h.session_id=v.id and h.section=x.section and h.submitted_at is not null)
     else not exists(select 1 from public.inventory_submissions h where h.session_id=v.id and h.staff_id=employee.id and h.section=x.section) end) available;
  if cardinality(open_sections)>0 then
   perform goya_private.staff_notice_emit(employee.id,
    'inventory:'||v.branch_id::text||':'||v.id::text||':'||c.generation::text,
    'inventory','Inventory count sheet is open',
    branch_name||E'\n'||coalesce(nullif(v.title,''),'Inventory Count')||E'\nSection: '||array_to_string(open_sections,', ')||
    case when v.counting_date is not null then E'\nCounting date: '||to_char(v.counting_date,'DD Mon YYYY') else '' end||
    E'\nYou have been assigned to this inventory count. Open Inventory Counts to complete your sheet.'||
    case when coalesce(v.notice_text,'')<>'' then E'\n'||v.notice_text else '' end||E'\nManagement',
    jsonb_build_object('view','inventory','id',v.id,'section',open_sections[1],'branch_id',v.branch_id));
  end if;
 end loop;
end $function$;

create function goya_private.inventory_notice_changed() returns trigger
language plpgsql security definer set search_path='' as $function$
begin
 if not new.active then return new;end if;
 if tg_op='INSERT' then
  insert into goya_private.inventory_notice_cycles(session_id) values(new.id);
 elsif not old.active then
  insert into goya_private.inventory_notice_cycles(session_id) values(new.id)
   on conflict(session_id) do update set generation=inventory_notice_cycles.generation+1,opened_at=clock_timestamp();
 else
  insert into goya_private.inventory_notice_cycles(session_id) values(new.id) on conflict do nothing;
 end if;
 begin perform goya_private.inventory_notice_emit(new.id);
 exception when others then raise warning 'Inventory notification pending retry (SQLSTATE %)',sqlstate;end;
 return new;
exception when others then
 -- A notification failure must never discard a count-sheet activation or assignment.
 raise warning 'Inventory notification unavailable (SQLSTATE %)',sqlstate;return new;
end $function$;
create trigger inventory_private_notification after insert or update of active,assigned_staff_ids,sections
 on public.inventory_sessions for each row execute function goya_private.inventory_notice_changed();

create function goya_private.inventory_notice_refresh(p_employee uuid) returns void
language plpgsql security definer set search_path='' as $function$
declare v record;
begin
 for v in select i.id from public.inventory_sessions i
  join goya_private.branch_members m on m.branch_id=i.branch_id and m.staff_id=p_employee
  where i.active and (cardinality(i.assigned_staff_ids)=0 or p_employee=any(i.assigned_staff_ids))
 loop
  begin perform goya_private.inventory_notice_emit(v.id,p_employee);
  exception when others then raise warning 'Inventory notification refresh unavailable (SQLSTATE %)',sqlstate;end;
 end loop;
end $function$;
revoke all on function goya_private.inventory_notice_emit(uuid,uuid),goya_private.inventory_notice_changed(),goya_private.inventory_notice_refresh(uuid) from public,anon,authenticated;
grant execute on function goya_private.inventory_notice_refresh(uuid) to goya_operations;

-- The existing private-inbox refresh function is extended below, preserving its other events.
CREATE OR REPLACE FUNCTION goya_private.staff_notice_refresh(employee uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r record;request_row goya_private.staff_leave_requests;off_row goya_private.off_balance_events;today date:=(now() at time zone 'Asia/Dubai')::date;bucket text;rules jsonb;work_seconds numeric;target_minutes integer;
begin
 perform goya_private.inventory_notice_refresh(employee);
 for request_row in select * from (select * from goya_private.staff_leave_requests where staff_id=employee and state in ('Approved','Declined') order by updated_at desc limit 200)r order by updated_at loop
  if not exists(select 1 from goya_private.staff_notifications n where n.staff_id=employee and n.kind='request' and n.target->>'id'=request_row.id::text) then perform goya_private.staff_notice_request(request_row);end if;
 end loop;
 for off_row in select * from (select * from goya_private.off_balance_events where staff_id=employee order by id desc limit 200)r order by id loop perform goya_private.staff_notice_off(off_row);end loop;
 for r in select * from (select d.*,row_number() over(partition by category order by uploaded_at desc,id desc) rn from goya_private.staff_document_versions d where staff_id=employee and uploaded_at is not null)d where rn=1 and expires_on<=today+30 loop
  bucket:=case when r.expires_on<today then 'expired' when r.expires_on<=today+7 then '7' when r.expires_on<=today+15 then '15' else '30' end;
  perform goya_private.staff_notice_emit(employee,'document:'||r.id||':'||r.expires_on||':'||bucket,'document','Document expiry reminder',
   coalesce(r.custom_title,initcap(replace(r.category,'-',' ')))||' · '||case when r.expires_on<today then 'Expired on ' when r.expires_on=today then 'Expires today: ' else 'Expires on ' end||r.expires_on::text,
   jsonb_build_object('view','document','id',r.id,'category',r.category));
 end loop;
 rules:=public.attendance_live_rules();
 for r in select d.* from public.attendance_live_days d where d.staff_id=employee and not d.is_deleted and d.operational_date between today-1 and today
 and exists(select 1 from public.attendance_live_sessions s where s.staff_id=employee and s.operational_date=d.operational_date and not s.is_deleted and s.check_out_at is null) loop
  select coalesce(sum(extract(epoch from coalesce(s.check_out_at,now())-s.check_in_at)),0) into work_seconds from public.attendance_live_sessions s where s.staff_id=employee and s.operational_date=r.operational_date and not s.is_deleted;
  target_minutes:=coalesce((r.ot_policy->>'regular_minutes')::int,(rules->>'regular_net_minutes')::int,480)+case when coalesce((rules->>'force_no_break')::boolean,false) or r.break_taken=false then 0 else coalesce((r.ot_policy->>'break_minutes')::int,(rules->>'break_minutes')::int,60) end;
  if work_seconds>=target_minutes*60 then perform goya_private.staff_notice_emit(employee,'checkout:'||r.operational_date,'reminder','Check-out reminder','Your duty target has been reached and you are still checked in. Please check out when your work is finished.',jsonb_build_object('view','attendance','date',r.operational_date));end if;
 end loop;
end $function$

;
do $preserve$ declare r record;n bigint;h text;begin for r in select * from goya_access_preservation loop
execute format('select count(*),md5(coalesce(string_agg(md5((to_jsonb(x)-''permissions'')::text),'''' order by md5((to_jsonb(x)-''permissions'')::text)),'''')) from %I.%I x',r.schema_name,r.table_name) into n,h;
if n<>r.row_count or h is distinct from r.fingerprint then raise exception 'Data preservation check failed for %.% — entire migration rolled back',r.schema_name,r.table_name;end if;end loop;end $preserve$;
notify pgrst,'reload schema';
commit;

