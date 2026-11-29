begin;
set local lock_timeout='5s';
-- Verify that every pre-existing business row remains unchanged in this transaction.
create temporary table goya_access_preservation(schema_name text,table_name text,row_count bigint,fingerprint text) on commit drop;
do $preserve$ declare r record;n bigint;h text;e text;begin for r in select schemaname,tablename from pg_tables where schemaname in('public','goya_private') and tablename not in('app_sessions','admin_credentials','push_config','push_subscriptions','admin_push_devices','staff_remembered_sessions','admin_remembered_sessions','staff_leave_email_settings') loop
e:=case when r.schemaname='goya_private' and r.tablename='staff_notifications' then '(to_jsonb(x)-''archived_at''-''archive_restored_at'')' else 'to_jsonb(x)' end;
execute format('select count(*),md5(coalesce(string_agg(md5(%s::text),'''' order by md5(%s::text)),'''')) from %I.%I x',e,e,r.schemaname,r.tablename) into n,h;
insert into goya_access_preservation values(r.schemaname,r.tablename,n,h);end loop;end $preserve$;
alter table goya_private.staff_notifications add column archived_at timestamptz,add column archive_restored_at timestamptz;
create index staff_notifications_active_page on goya_private.staff_notifications(staff_id,id desc) where archived_at is null;
create index staff_notifications_archive_page on goya_private.staff_notifications(staff_id,id desc) where archived_at is not null;

create function goya_private.staff_notice_archive_read(employee uuid) returns void
language sql security definer set search_path='' as $function$
 update goya_private.staff_notifications set archived_at=clock_timestamp()
 where staff_id=employee and archived_at is null and read_at is not null
 and greatest(read_at,archive_restored_at)<=clock_timestamp()-interval '30 days';
$function$;
revoke all on function goya_private.staff_notice_archive_read(uuid) from public,anon,authenticated;
grant execute on function goya_private.staff_notice_archive_read(uuid) to goya_operations;

create function public.goya_staff_inbox_page(p_token text,p_filter text default 'unread',p_before bigint default null,p_through bigint default null)
returns jsonb language plpgsql security definer set search_path='' as $function$
declare employee uuid:=(goya_private.require_employee_session(p_token,false)).staff_id;watermark bigint;
begin
 if not exists(select 1 from public.staff where id=employee and active) then raise exception 'Unauthorized';end if;
 if p_filter not in('unread','all','archived') or p_filter is null or p_before<=0 or p_through<0 then raise exception 'Invalid notification page';end if;
 perform goya_private.staff_notice_archive_read(employee);
 select coalesce(p_through,max(id),0) into watermark from goya_private.staff_notifications where staff_id=employee;
 return (with page as(
  select id,event_key,kind,title,body,target,created_at,read_at,archived_at from goya_private.staff_notifications
  where staff_id=employee and id<=watermark and (p_before is null or id<p_before)
  and case p_filter when 'archived' then archived_at is not null when 'unread' then archived_at is null and read_at is null else archived_at is null end
  order by id desc limit 21
 ),visible as(select * from page order by id desc limit 20)
 select jsonb_build_object('staff_id',employee,'filter',p_filter,'through',watermark,
  'items',coalesce((select jsonb_agg(to_jsonb(v) order by id desc) from visible v),'[]'::jsonb),
  'has_more',(select count(*)>20 from page),'next_before',(select min(id) from visible),
  'unread',(select count(*) from goya_private.staff_notifications where staff_id=employee and archived_at is null and read_at is null),
  'read_count',(select count(*) from goya_private.staff_notifications where staff_id=employee and archived_at is null and read_at is not null),
  'archived_count',(select count(*) from goya_private.staff_notifications where staff_id=employee and archived_at is not null)));
end $function$;

create function public.goya_staff_notice_archive(p_token text,p_ids bigint[],p_archive boolean,p_through bigint default null) returns void
language plpgsql security definer set search_path='' as $function$
declare employee uuid:=(goya_private.require_employee_session(p_token,false)).staff_id;
begin
 if not exists(select 1 from public.staff where id=employee and active) or p_archive is null or coalesce(cardinality(p_ids),0)>200
 or (p_through is not null and (not p_archive or p_through<0)) then raise exception 'Invalid archive action';end if;
 if p_archive then
  update goya_private.staff_notifications set archived_at=coalesce(archived_at,clock_timestamp())
  where staff_id=employee and read_at is not null and (id=any(p_ids) or (p_through is not null and id<=p_through));
 else
  update goya_private.staff_notifications set archived_at=null,archive_restored_at=clock_timestamp()
  where staff_id=employee and archived_at is not null and id=any(p_ids);
 end if;
end $function$;
revoke all on function public.goya_staff_inbox_page(text,text,bigint,bigint),public.goya_staff_notice_archive(text,bigint[],boolean,bigint) from public;
grant execute on function public.goya_staff_inbox_page(text,text,bigint,bigint),public.goya_staff_notice_archive(text,bigint[],boolean,bigint) to anon,authenticated;

-- Existing inbox, read-state and reminder functions are extended below.
CREATE OR REPLACE FUNCTION goya_private.staff_notice_refresh(employee uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r record;request_row goya_private.staff_leave_requests;off_row goya_private.off_balance_events;today date:=(now() at time zone 'Asia/Dubai')::date;bucket text;rules jsonb;work_seconds numeric;target_minutes integer;
begin
 perform goya_private.staff_notice_archive_read(employee);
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
CREATE OR REPLACE FUNCTION public.goya_staff_inbox(p_token text, p_before bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare employee uuid:=(goya_private.require_employee_session(p_token,false)).staff_id;settings jsonb;begin
 if not exists(select 1 from public.staff where id=employee and active) then raise exception 'Unauthorized';end if;
 perform goya_private.staff_notice_refresh(employee);
 select jsonb_build_object('value',preferences,'revision',revision) into settings from goya_private.staff_appearance where staff_id=employee;
 return jsonb_build_object('staff_id',employee,'preferences',coalesce(settings,'{"value":{"mode":"auto","accent":"default","text_size":"normal"},"revision":0}'),
 'unread',(select count(*) from goya_private.staff_notifications where staff_id=employee and read_at is null and archived_at is null),
 'read_count',(select count(*) from goya_private.staff_notifications where staff_id=employee and read_at is not null and archived_at is null),
 'archived_count',(select count(*) from goya_private.staff_notifications where staff_id=employee and archived_at is not null),
 'max_id',(select max(id) from goya_private.staff_notifications where staff_id=employee),
 'items',coalesce((select jsonb_agg(to_jsonb(q) order by q.id desc) from (select id,event_key,kind,title,body,target,created_at,read_at,archived_at from goya_private.staff_notifications where staff_id=employee and archived_at is null and (p_before is null or id<p_before) order by id desc limit 20)q),'[]'::jsonb));
end $function$
;
CREATE OR REPLACE FUNCTION public.goya_staff_notice_read(p_token text, p_ids bigint[], p_read boolean, p_through bigint DEFAULT NULL::bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare employee uuid:=(goya_private.require_employee_session(p_token,false)).staff_id;begin
 if not exists(select 1 from public.staff where id=employee and active) or p_read is null or coalesce(cardinality(p_ids),0)>200 or (p_through is not null and not p_read) then raise exception 'Invalid notification update';end if;
 update goya_private.staff_notifications set read_at=case when p_read then coalesce(read_at,clock_timestamp()) else null end,archived_at=case when p_read then archived_at else null end,archive_restored_at=case when p_read then archive_restored_at else null end
 where staff_id=employee and (id=any(p_ids) or (p_through is not null and id<=p_through));
end $function$

;
do $preserve$ declare r record;n bigint;h text;e text;begin for r in select * from goya_access_preservation loop
e:=case when r.schema_name='goya_private' and r.table_name='staff_notifications' then '(to_jsonb(x)-''archived_at''-''archive_restored_at'')' else 'to_jsonb(x)' end;
execute format('select count(*),md5(coalesce(string_agg(md5(%s::text),'''' order by md5(%s::text)),'''')) from %I.%I x',e,e,r.schema_name,r.table_name) into n,h;
if n<>r.row_count or h is distinct from r.fingerprint then raise exception 'Data preservation check failed for %.% — entire migration rolled back',r.schema_name,r.table_name;end if;end loop;end $preserve$;
notify pgrst,'reload schema';
commit;

