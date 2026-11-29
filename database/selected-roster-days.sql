begin;
set local lock_timeout='5s';
-- Verify that every pre-existing business row remains unchanged in this transaction.
create temporary table goya_access_preservation(schema_name text,table_name text,row_count bigint,fingerprint text) on commit drop;
do $preserve$ declare r record;n bigint;h text;e text;begin for r in select schemaname,tablename from pg_tables where schemaname in('public','goya_private') and tablename not in('app_sessions','admin_credentials','push_config','push_subscriptions','admin_push_devices','staff_remembered_sessions','admin_remembered_sessions','staff_leave_email_settings') loop
e:='to_jsonb(x)';
execute format('select count(*),md5(coalesce(string_agg(md5(%s::text),'''' order by md5(%s::text)),'''')) from %I.%I x',e,e,r.schemaname,r.tablename) into n,h;
insert into goya_access_preservation values(r.schemaname,r.tablename,n,h);end loop;end $preserve$;
create function goya_private.roster_publish_days(p_days jsonb) returns integer[]
language plpgsql immutable set search_path='' as $function$
declare result integer[];
begin
 if p_days is null then return array[0,1,2,3,4,5,6];end if;
 if jsonb_typeof(p_days) is distinct from 'array' then raise exception 'Select one or more roster days';end if;
 if jsonb_array_length(p_days) not between 1 and 7 or exists(select 1 from jsonb_array_elements(p_days) x where x::text !~ '^[0-6]$') then raise exception 'Select valid roster days';end if;
 select array_agg(distinct x::text::integer order by x::text::integer) into result from jsonb_array_elements(p_days)x;
 if cardinality(result)<>jsonb_array_length(p_days) then raise exception 'Duplicate roster days';end if;
 return result;
end $function$;

create function goya_private.roster_selected_snapshot(p_week date,p_draft jsonb,p_days integer[]) returns jsonb
language plpgsql stable security invoker set search_path='' as $function$
declare previous jsonb;snapshot jsonb;member record;days jsonb;day jsonb;idx integer;eligible boolean;leave_row record;changed jsonb:='[]';old_days jsonb;
begin
 if p_week is null or extract(isodow from p_week)<>1 or jsonb_typeof(p_draft->'staff') is distinct from 'object' or jsonb_typeof(p_draft->'notes') is distinct from 'string' then raise exception 'Invalid roster';end if;
 select p.schedule into previous from goya_private.roster_weeks w join goya_private.roster_publications p on p.week_start=w.week_start and p.revision=w.published_revision where w.week_start=p_week;
 snapshot:=coalesce(previous,jsonb_build_object('staff','{}'::jsonb,'notes',''))-'changed_staff';
 snapshot:=jsonb_set(snapshot,'{notes}',to_jsonb(case when cardinality(p_days)=7 then p_draft->>'notes' else coalesce(previous->>'notes','') end));
 for member in select key from jsonb_object_keys(coalesce(previous->'staff','{}')||(p_draft->'staff')) key union select id::text from goya_private.branch_staff s where active and (goya_private.branch_access(s.id)->>'schedule')::boolean loop
  eligible:=exists(select 1 from goya_private.branch_staff s where s.id::text=member.key and s.active and (goya_private.branch_access(s.id)->>'schedule')::boolean);
  days:=coalesce(previous->'staff'->member.key,'[null,null,null,null,null,null,null]'::jsonb);
  foreach idx in array p_days loop
   day:=case when eligible then coalesce(p_draft->'staff'->member.key->idx,'null'::jsonb) else 'null'::jsonb end;
   if eligible and goya_private.employed_on(member.key::uuid,p_week+idx) then
    select r.* into leave_row from goya_private.staff_leave_requests r where r.staff_id=member.key::uuid and r.state='Approved' and r.kind<>'Resignation' and p_week+idx between r.approved_from and r.approved_to order by r.updated_at desc,r.id desc limit 1;
    if found then day:=jsonb_build_object('kind',case when leave_row.kind in('Pending Off','Advance Off') then 'Weekly Off' when leave_row.kind='Emergency Leave' then 'Other Leave' else leave_row.kind end,'segments','[]'::jsonb,'note','')||case when leave_row.kind in('Pending Off','Advance Off') then jsonb_build_object('off_source','request') else '{}'::jsonb end;end if;
   else day:='null'::jsonb;end if;
   days:=jsonb_set(days,array[idx::text],day);
  end loop;
  if exists(select 1 from jsonb_array_elements(days)d where d<>'null'::jsonb) or (cardinality(p_days)<7 and coalesce(previous->'staff','{}')?member.key) then snapshot:=jsonb_set(snapshot,array['staff',member.key],days);
  else snapshot:=snapshot#-array['staff',member.key];end if;
 end loop;
 for member in select key from jsonb_object_keys(coalesce(previous->'staff','{}')||(snapshot->'staff')) key loop
  old_days:=coalesce(previous->'staff'->member.key,'[null,null,null,null,null,null,null]'::jsonb);days:=coalesce(snapshot->'staff'->member.key,'[null,null,null,null,null,null,null]'::jsonb);
  if old_days is distinct from days or (coalesce(previous->>'notes','') is distinct from snapshot->>'notes' and exists(select 1 from jsonb_array_elements(days)d where d<>'null'::jsonb)) then changed:=changed||to_jsonb(member.key);end if;
 end loop;
 return snapshot||jsonb_build_object('published_days',to_jsonb(p_days),'changed_staff',changed,'visible_days',(select jsonb_agg(d order by d) from(select distinct value::integer d from jsonb_array_elements_text(coalesce(previous->'visible_days',case when previous is null then '[]'::jsonb else '[0,1,2,3,4,5,6]'::jsonb end)||to_jsonb(p_days))) all_days));
end $function$;
revoke all on function goya_private.roster_publish_days(jsonb),goya_private.roster_selected_snapshot(date,jsonb,integer[]) from public,anon,authenticated;
grant execute on function goya_private.roster_publish_days(jsonb),goya_private.roster_selected_snapshot(date,jsonb,integer[]) to goya_operations;

-- Existing authenticated, branch-scoped roster functions are extended below.
CREATE OR REPLACE FUNCTION public.goya_roster_save(p_token text, p_week date, p_expected integer, p_schedule jsonb, p_publish boolean)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare next_revision integer; member record; day jsonb; segment jsonb; previous_end integer; start_min integer; end_min integer;
  snapshot jsonb; leave_day record; approval_actor text;publish_days integer[];draft_day_index integer;
begin
  perform public.require_session(p_token,true);
  publish_days:=goya_private.roster_publish_days(case when p_publish then p_schedule->'publish_days' else null end);approval_actor:=p_schedule->>'approval_actor';p_schedule:=p_schedule-'approval_actor'-'publish_days'-'published_days'-'changed_staff'-'expected_revision';
  if p_publish then
   perform 1 from goya_private.branch_staff where id::text in(select key from jsonb_each(p_schedule->'staff'))
    or id in(select staff_id from goya_private.roster_off_charges where charged and off_date between p_week and p_week+6) order by id for update;
  end if;
  if p_week is null or p_schedule is null or p_expected is null or p_publish is null
    or extract(isodow from p_week)<>1 or jsonb_typeof(p_schedule->'staff') is distinct from 'object'
    or jsonb_typeof(p_schedule->'notes') is distinct from 'string'
    or length(p_schedule->>'notes')>2000 or octet_length(p_schedule::text)>262144 then
    raise exception 'Invalid roster';
  end if;
  for member in select * from jsonb_each(p_schedule->'staff') loop
    if not exists(select 1 from goya_private.branch_staff s where s.id::text=member.key) and exists(select 1 from goya_private.roster_weeks w where w.week_start=p_week and w.draft->'staff'->member.key=member.value) then continue;end if;
    if not exists(select 1 from goya_private.branch_staff s where s.id::text=member.key)
      or jsonb_typeof(member.value) is distinct from 'array' then raise exception 'Invalid roster staff'; end if;
    if jsonb_array_length(member.value)<>7 then raise exception 'Enter all seven days'; end if;
    draft_day_index:=-1;for day in select value from jsonb_array_elements(member.value) loop
      draft_day_index:=draft_day_index+1;
      if day='null'::jsonb then continue; end if;
      if jsonb_typeof(day) is distinct from 'object'
        or coalesce(day->>'kind','') not in ('Shift','Event','Weekly Off','Annual Leave','Sick Leave','Other Leave')
        or jsonb_typeof(day->'segments') is distinct from 'array' then raise exception 'Invalid roster day'; end if;
      if day ? 'off_source' and (day->>'kind'<>'Weekly Off' or coalesce(day->>'off_source','') not in ('balance','advance')) then raise exception 'Invalid Paid Off source';end if;
      if day ? 'label' and (day->>'kind'<>'Shift' or jsonb_typeof(day->'label') is distinct from 'string'
        or length(btrim(day->>'label')) not between 1 and 60 or day->>'label' ~ '[[:cntrl:]]') then
        raise exception 'Enter a custom shift name of 1–60 characters';
      end if;
      if length(coalesce(day->>'note',''))>500 then raise exception 'Shift note is too long'; end if;
      if day->>'kind'='Event' then
 if jsonb_array_length(day->'segments')<>0 or ((not p_publish or draft_day_index=any(publish_days)) and not exists(select 1 from goya_private.branches b join goya_private.branch_members m on m.branch_id=b.id where b.id=nullif(day->>'event_branch','')::uuid and b.id<>goya_private.current_branch() and b.kind='event' and b.archived_at is null and m.staff_id=member.key::uuid and (goya_private.branch_access(m.staff_id,b.id)->>'schedule')::boolean)) then raise exception 'Choose an Event branch with schedule access for this staff';end if;
 elsif day->>'kind'='Shift' then
        if jsonb_array_length(day->'segments') not between 1 and 2 then raise exception 'A shift needs one or two time blocks'; end if;
        previous_end := -1;
        for segment in select value from jsonb_array_elements(day->'segments') loop
          if coalesce(segment->>'start','') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
            or coalesce(segment->>'end','') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
            or coalesce(segment->>'break','') !~ '^[0-9]{1,3}$' then raise exception 'Invalid shift time'; end if;
          start_min := extract(epoch from (segment->>'start')::time)::integer/60;
          end_min := extract(epoch from (segment->>'end')::time)::integer/60;
          if end_min<start_min then end_min := end_min+1440; end if;
          if start_min<previous_end or end_min<=start_min or (segment->>'break')::integer>=end_min-start_min then
            raise exception 'Shift blocks overlap or break exceeds the shift';
          end if;
          previous_end := end_min;
        end loop;
      elsif jsonb_array_length(day->'segments')<>0 then raise exception 'Off or leave days cannot contain a shift'; end if;
    end loop;
  end loop;
  snapshot:=case when p_publish then goya_private.roster_selected_snapshot(p_week,p_schedule,publish_days) else p_schedule end;
  if p_publish then perform goya_private.validate_branch_roster(goya_private.current_branch(),p_week,snapshot);end if;
  if p_publish and not exists(select 1 from jsonb_each(snapshot->'staff') m
    cross join lateral jsonb_array_elements(m.value) as days(value) where days.value<>'null'::jsonb) then
    raise exception 'Add at least one shift or day status before publishing';
  end if;
  if p_expected=0 then
    insert into goya_private.roster_weeks(week_start,draft) values(p_week,p_schedule)
      on conflict do nothing returning revision into next_revision;
  else
    update goya_private.roster_weeks set draft=p_schedule,revision=revision+1 where week_start=p_week and revision=p_expected
      returning revision into next_revision;
  end if;
  if next_revision is null then raise exception 'This roster changed. Reload before saving.'; end if;
  if p_publish then
    perform goya_private.reconcile_roster_off(p_token,p_week,snapshot,next_revision,approval_actor);
    insert into goya_private.roster_publications(week_start,revision,schedule) values(p_week,next_revision,snapshot);
    update goya_private.roster_weeks set published_revision=next_revision where week_start=p_week;
  end if;
  return next_revision;
end $function$
;
CREATE OR REPLACE FUNCTION goya_private.reconcile_roster_off(p_token text, p_week date, p_snapshot jsonb, p_revision integer, p_actor text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare employee uuid;b jsonb;day_index integer;d date;want text;old goya_private.roster_off_charges;
 refunds integer;debits integer;normal_debits integer;next_balance integer;changes jsonb;
begin
 for employee in select id from goya_private.branch_staff where id::text in(select key from jsonb_each(p_snapshot->'staff'))
 or id in(select staff_id from goya_private.roster_off_charges where off_date between p_week and p_week+6 and charged) order by id loop
  perform goya_private.apply_off_credits(employee);b:=goya_private.off_snapshot(employee);refunds:=0;debits:=0;normal_debits:=0;changes:='[]';
  for day_index in 0..6 loop
   if p_snapshot ? 'published_days' and not exists(select 1 from jsonb_array_elements_text(p_snapshot->'published_days') x where x::integer=day_index) then continue;end if;
   d:=p_week+day_index;want:=p_snapshot->'staff'->employee::text->day_index->>'off_source';
   select * into old from goya_private.roster_off_charges where staff_id=employee and off_date=d;
   if want in ('balance','advance') and not coalesce(old.charged,false) then
    debits:=debits+1;if want='balance' then normal_debits:=normal_debits+1;end if;
    changes:=changes||jsonb_build_array(jsonb_build_object('date',d,'delta',-1,'mode',want));
   elsif coalesce(old.charged,false) and (want is null or want not in ('balance','advance')) then
    refunds:=refunds+1;changes:=changes||jsonb_build_array(jsonb_build_object('date',d,'delta',1,'mode',old.mode));
   end if;
  end loop;
  if debits+refunds>0 then
   if length(btrim(coalesce(p_actor,''))) not between 1 and 100 then raise exception 'Management name is required for Paid Off publication';end if;
   if normal_debits>0 and (b->>'balance')::integer+refunds<normal_debits then raise exception 'Insufficient Paid Off balance. Choose Advance Off explicitly or correct the balance.';end if;
   next_balance:=(b->>'balance')::integer+refunds-debits;
   perform public.goya_management_save_balance(p_token,employee,next_balance,(b->>'revision')::integer,'Published Paid Off adjustment for week '||p_week,p_actor);
   for day_index in 0..jsonb_array_length(changes)-1 loop
    d:=(changes->day_index->>'date')::date;
    insert into goya_private.roster_off_charges(staff_id,off_date,mode,charged,revision)
    values(employee,d,changes->day_index->>'mode',(changes->day_index->>'delta')::integer=-1,p_revision)
    on conflict(branch_id,staff_id,off_date) do update set mode=excluded.mode,charged=excluded.charged,revision=excluded.revision,updated_at=clock_timestamp();
    insert into goya_private.off_balance_events(staff_id,delta,balance_after,effective_on,source,source_id,notice,actor)
    values(employee,(changes->day_index->>'delta')::integer,next_balance,d,'roster',p_week::text,
     case when (changes->day_index->>'delta')::integer=-1 then 'Paid Off used for ' else 'Paid Off returned for ' end||d::text,p_actor);
   end loop;
  end if;
 end loop;
end $function$
;
CREATE OR REPLACE FUNCTION public.goya_off_roster_preview(p_token text, p_week date, p_schedule jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare result jsonb:='[]';employee record;b jsonb;debits int;refunds int;normal_debits int;begin
 perform public.require_session(p_token,true);
 if p_schedule ? 'publish_days' then
  if p_schedule ? 'expected_revision' and (p_schedule->>'expected_revision')::integer<>coalesce((select revision from goya_private.roster_weeks where week_start=p_week),0) then raise exception 'This roster changed. Reload before previewing.';end if;
  p_schedule:=goya_private.roster_selected_snapshot(p_week,p_schedule,goya_private.roster_publish_days(p_schedule->'publish_days'));
 else p_schedule:=p_schedule-'published_days';end if;
 for employee in select id,name from goya_private.branch_staff where id::text in(select key from jsonb_each(p_schedule->'staff')) or id in(select staff_id from goya_private.roster_off_charges where charged and off_date between p_week and p_week+6) order by id loop
  b:=goya_private.off_snapshot(employee.id);
  select count(*) filter(where want in ('balance','advance') and not charged),count(*) filter(where charged and (want is null or want not in ('balance','advance'))),count(*) filter(where want='balance' and not charged)
  into debits,refunds,normal_debits from (select p_schedule->'staff'->employee.id::text->d->>'off_source' want,coalesce(c.charged,false) charged from generate_series(0,6)d left join goya_private.roster_off_charges c on c.staff_id=employee.id and c.off_date=p_week+d where not(p_schedule ? 'published_days') or exists(select 1 from jsonb_array_elements_text(p_schedule->'published_days') selected where selected::integer=d))q;
  result:=result||jsonb_build_array(jsonb_build_object('id',employee.id,'name',employee.name,'balance',(b->>'balance')::int,'debit',debits,'refund',refunds,'projected',(b->>'balance')::int+refunds-debits,'insufficient',normal_debits>0 and (b->>'balance')::int+refunds<normal_debits));
 end loop;return result;
end $function$
;
CREATE OR REPLACE FUNCTION public.goya_roster_admin_week(p_token text, p_week date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform public.require_session(p_token,true);
  return jsonb_build_object(
    'draft',(select to_jsonb(w)||jsonb_build_object('published_staff',p.schedule->'staff','published_notes',p.schedule->>'notes','published_days',p.schedule->'published_days','visible_days',p.schedule->'visible_days')
      from goya_private.roster_weeks w left join goya_private.roster_publications p
      on p.week_start=w.week_start and p.revision=w.published_revision where w.week_start=p_week),
    'event_targets',coalesce((select jsonb_object_agg(s.id::text,(select coalesce(jsonb_agg(jsonb_build_object('id',b.id,'name',b.name) order by b.name),'[]') from goya_private.branches b join goya_private.branch_members m on m.branch_id=b.id where m.staff_id=s.id and b.kind='event' and b.id<>goya_private.current_branch() and b.archived_at is null and (goya_private.branch_access(s.id,b.id)->>'schedule')::boolean)) from goya_private.branch_staff s),'{}'), 'off_balances',public.goya_management_balances(p_token),'staff',coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'name',s.name,'employee_code',hp.employee_code,'sections',s.sections,'roster_group',hp.roster_group,'eligible_days',(select jsonb_agg(goya_private.employed_on(s.id,p_week+i) order by i) from generate_series(0,6) i),'joining_date',hp.joining_date,'last_day',coalesce(hp.last_day,(select r.last_working_day from goya_private.staff_resignations r where r.staff_id=s.id and r.cancelled_at is null))) order by s.name,s.id)
      from goya_private.branch_staff s left join goya_private.staff_hr_profiles hp on hp.staff_id=s.id where (hp.joining_date is null or hp.joining_date<=p_week+6) and s.active and (goya_private.branch_access(s.id)->>'schedule')::boolean and not exists(select 1 from goya_private.staff_resignations x where x.staff_id=s.id and x.cancelled_at is null and x.last_working_day<p_week)),'[]'::jsonb),
    'approved_leave',public.goya_hr_week_leave(p_token,p_week),
    'history',coalesce((select jsonb_agg(to_jsonb(h) order by h.revision desc) from
      (select revision,published_at,coalesce(schedule->'published_days','[0,1,2,3,4,5,6]'::jsonb) published_days from goya_private.roster_publications where week_start=p_week order by revision desc limit 30) h),'[]'::jsonb)
  );
end $function$
;
CREATE OR REPLACE FUNCTION public.goya_roster_my_week(p_token text, p_week date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_staff_id uuid;
begin perform goya_private.check_capability(p_token,'schedule',null);
  v_staff_id := (public.require_session(p_token,false)).staff_id;
  if not exists(select 1 from goya_private.branch_staff s where s.id=v_staff_id and s.active) then
    raise exception using message='Not authorized',errcode='28000';
  end if;
  return jsonb_build_object('week',(select jsonb_build_object(
      'days',(select jsonb_agg(case when goya_private.employed_on(v_staff_id,p_week+ord::int-1) then value else 'null'::jsonb end order by ord) from jsonb_array_elements(p.schedule->'staff'->v_staff_id::text) with ordinality days(value,ord)),'notes',p.schedule->>'notes','published_days',coalesce(p.schedule->'visible_days','[0,1,2,3,4,5,6]'::jsonb),'published_at',p.published_at)
    from goya_private.roster_weeks w join goya_private.roster_publications p
      on p.week_start=w.week_start and p.revision=w.published_revision
    where w.week_start=p_week and (p.schedule->'staff')?v_staff_id::text),
    'latest_publication',(select jsonb_build_object('week',w.week_start,'published_at',p.published_at,'revision',p.revision)
      from goya_private.roster_weeks w join goya_private.roster_publications p
      on p.week_start=w.week_start and p.revision=w.published_revision
      where w.week_start+6 >= (now() at time zone 'Asia/Dubai')::date and (p.schedule->'staff') ? v_staff_id::text and (not(p.schedule ? 'changed_staff') or p.schedule->'changed_staff' ? v_staff_id::text)
      order by p.published_at desc limit 1),
    'weeks',coalesce((select jsonb_agg(w.week_start order by w.week_start desc)
    from goya_private.roster_weeks w join goya_private.roster_publications p
      on p.week_start=w.week_start and p.revision=w.published_revision
    where (p.schedule->'staff')?v_staff_id::text),'[]'::jsonb));
end $function$
;
create or replace function goya_private.queue_roster_push() returns trigger language plpgsql security definer set search_path='' as $function$
declare previous jsonb;
begin
 if new.week_start+6<(now() at time zone 'Asia/Dubai')::date then return new;end if;
 select schedule into previous from goya_private.roster_publications where week_start=new.week_start and revision<new.revision order by revision desc limit 1;
 insert into goya_private.roster_push_deliveries(week_start,revision,subscription_id,staff_id)
 select new.week_start,new.revision,p.id,p.staff_id from goya_private.push_subscriptions p join goya_private.branch_staff s on s.id=p.staff_id and s.active
 where p.active and (goya_private.branch_access(s.id)->>'schedule')::boolean and case when new.schedule ? 'changed_staff' then new.schedule->'changed_staff' ? s.id::text else
 exists(select 1 from generate_series(0,6)d where coalesce(new.schedule->'staff'->s.id::text->d,'null'::jsonb) is distinct from coalesce(previous->'staff'->s.id::text->d,'null'::jsonb)) end;
 return new;
end $function$;
CREATE OR REPLACE FUNCTION goya_private.staff_notice_events()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare previous jsonb;has_day_change boolean;member record;i integer;before_day jsonb;after_day jsonb;before_value jsonb;after_value jsonb;label text;details text;request_row goya_private.staff_leave_requests;off_row goya_private.off_balance_events;
begin
 if tg_table_name='staff_leave_requests' then
  request_row:=new;
  if tg_op='INSERT' then perform goya_private.staff_notice_request(request_row);
  elsif (new.state,new.approved_from,new.approved_to,new.review_note) is distinct from (old.state,old.approved_from,old.approved_to,old.review_note) then perform goya_private.staff_notice_request(request_row);end if;
 elsif tg_table_name='off_balance_events' then off_row:=new;perform goya_private.staff_notice_off(off_row);
 elsif tg_table_name='staff_document_versions' then
  if new.uploaded_at is null then return new;end if;
  if tg_op='UPDATE' then if old.uploaded_at is not null then return new;end if;end if;
  label:=coalesce(nullif(new.custom_title,''),initcap(replace(new.category,'-',' ')));
  perform goya_private.staff_notice_emit(new.staff_id,'upload:'||new.id,'document','Document available: '||label,'A current version of your '||label||' is available in My Journey.',jsonb_build_object('view','document','id',new.id,'category',new.category),new.uploaded_at);
 elsif tg_table_name='roster_publications' then
  select schedule into previous from goya_private.roster_publications where week_start=new.week_start and revision<new.revision order by revision desc limit 1;
  for member in select s.id from public.staff s where s.active and (new.schedule->'staff' ? s.id::text or previous->'staff' ? s.id::text) loop
   has_day_change:=false;for i in 0..6 loop
    if new.schedule ? 'published_days' and not exists(select 1 from jsonb_array_elements_text(new.schedule->'published_days') selected where selected::integer=i) then continue;end if;
    if not goya_private.employed_on(member.id,new.week_start+i) then continue;end if;
    before_day:=previous->'staff'->member.id::text->i;after_day:=new.schedule->'staff'->member.id::text->i;
    if coalesce(before_day,'null') is not distinct from coalesce(after_day,'null') then continue;end if;has_day_change:=true;
    perform goya_private.staff_notice_emit(member.id,'roster:'||new.week_start||':'||new.revision||':'||i,'roster',case when previous is null then 'Your schedule published' else 'Your schedule changed' end||' · '||(new.week_start+i)::text,
     'Before: '||goya_private.staff_notice_day(before_day)||E'\nNow: '||goya_private.staff_notice_day(after_day)||case when coalesce(after_day->>'note','')<>'' then E'\n'||(after_day->>'note') else '' end||E'\nManagement',
     jsonb_build_object('view','roster','week',new.week_start,'date',new.week_start+i),new.published_at);
   end loop;
   if not has_day_change and coalesce(previous->>'notes','') is distinct from coalesce(new.schedule->>'notes','') and exists(select 1 from jsonb_array_elements(new.schedule->'staff'->member.id::text)d where d<>'null'::jsonb) then
    perform goya_private.staff_notice_emit(member.id,'roster-note:'||new.week_start||':'||new.revision,'roster','Weekly roster note updated',coalesce(new.schedule->>'notes','')||E'\nManagement',jsonb_build_object('view','roster','week',new.week_start),new.published_at);
   end if;
  end loop;
 elsif tg_table_name='attendance_live_audit' and new.actor_type='admin' then
  before_value:=coalesce(new.before_data->'session',new.before_data,'{}');after_value:=coalesce(new.after_data->'session',new.after_data,'{}');
  details:='Date: '||new.operational_date::text;
  foreach label in array array['check_in_at','check_out_at','classification','break_taken','is_deleted'] loop
   if before_value->label is distinct from after_value->label then
    details:=details||E'\n'||initcap(replace(label,'_',' '))||': '||coalesce(before_value->>label,'—')||' → '||coalesce(after_value->>label,'—');
   end if;
  end loop;
  perform goya_private.staff_notice_emit(new.staff_id,'attendance:'||new.id,'attendance','Attendance updated by Management',details||E'\nManagement',jsonb_build_object('view','attendance','date',new.operational_date),new.created_at);
 end if;
 return new;
exception when others then
 -- Notification failure must never cancel attendance, uploads, requests or publishing.
 raise warning 'Staff notification unavailable (SQLSTATE %)',sqlstate;return new;
end $function$
;
create function goya_private.roster_push_content_current(p_week date,p_revision integer,p_subscription uuid) returns boolean
language sql stable security invoker set search_path='' as $function$
 select exists(select 1 from goya_private.roster_push_deliveries d
  join goya_private.push_subscriptions device on device.id=d.subscription_id and device.staff_id=d.staff_id and device.active
  join goya_private.branch_staff employee on employee.id=d.staff_id and employee.active
  join goya_private.roster_publications sent on sent.week_start=d.week_start and sent.revision=d.revision
  join goya_private.roster_weeks w on w.week_start=d.week_start
  join goya_private.roster_publications latest on latest.week_start=w.week_start and latest.revision=w.published_revision
  where (d.week_start,d.revision,d.subscription_id)=(p_week,p_revision,p_subscription)
   and (goya_private.branch_access(employee.id)->>'schedule')::boolean
   and sent.schedule->'staff'->d.staff_id::text is not null
   and sent.schedule->'staff'->d.staff_id::text is not distinct from latest.schedule->'staff'->d.staff_id::text
   and coalesce(sent.schedule->>'notes','')=coalesce(latest.schedule->>'notes','')
   and not exists(select 1 from goya_private.roster_push_deliveries newer where newer.week_start=d.week_start and newer.subscription_id=d.subscription_id and newer.revision>d.revision));
$function$;
revoke all on function goya_private.roster_push_content_current(date,integer,uuid) from public,anon,authenticated;
grant execute on function goya_private.roster_push_content_current(date,integer,uuid) to goya_operations;

CREATE OR REPLACE FUNCTION public.goya_roster_push_claim()
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with jobs as (
    select d.week_start,d.revision,d.subscription_id,p.subscription
    from goya_private.roster_push_deliveries d
    join goya_private.push_subscriptions p on p.id=d.subscription_id and p.staff_id=d.staff_id and p.active
    join goya_private.branch_staff s on s.id=d.staff_id and s.active
    join goya_private.roster_weeks w on w.week_start=d.week_start and goya_private.roster_push_content_current(d.week_start,d.revision,d.subscription_id)
    where d.sent_at is null and d.attempts<3 and d.created_at>now()-interval '1 day'
      and (d.claimed_at is null or d.claimed_at<now()-interval '3 minutes')
    order by d.created_at for update of d skip locked limit 30
  ), claimed as (
    update goya_private.roster_push_deliveries d set claimed_at=now(),attempts=attempts+1 from jobs j
    where (d.week_start,d.revision,d.subscription_id)=(j.week_start,j.revision,j.subscription_id)
    returning j.*
  ) select coalesce(jsonb_agg(to_jsonb(claimed)),'[]'::jsonb) from claimed;
$function$
;
CREATE OR REPLACE FUNCTION public.goya_roster_push_check(p_week date, p_revision integer, p_subscription uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists(select 1 from goya_private.roster_push_deliveries d
    join goya_private.push_subscriptions p on p.id=d.subscription_id and p.staff_id=d.staff_id and p.active
    join goya_private.branch_staff s on s.id=d.staff_id and s.active
    join goya_private.roster_weeks w on w.week_start=d.week_start and goya_private.roster_push_content_current(d.week_start,d.revision,d.subscription_id)
    where (d.week_start,d.revision,d.subscription_id)=(p_week,p_revision,p_subscription) and d.sent_at is null);
$function$
;
CREATE OR REPLACE FUNCTION goya_private.run_roster_notifications()
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare token text; result bigint;
begin
 if not exists (
   select 1 from goya_private.roster_push_deliveries d
   join goya_private.roster_weeks w on w.week_start=d.week_start and goya_private.roster_push_content_current(d.week_start,d.revision,d.subscription_id)
   where d.sent_at is null and d.attempts<3 and d.created_at>now()-interval '1 day'
     and (d.claimed_at is null or d.claimed_at<now()-interval '3 minutes')
 ) then return null; end if;
 select worker_token into token from goya_private.push_config where id;
 if token is null then return null; end if;
 select net.http_post(
   url:='https://yudrsojnfucvdigehkku.supabase.co/functions/v1/roster-notifications',
   headers:=jsonb_build_object('Content-Type','application/json','x-goya-worker',token),
   body:='{}'::jsonb,timeout_milliseconds:=15000
 ) into result;
 return result;
end $function$
;


do $preserve$ declare r record;n bigint;h text;e text;begin for r in select * from goya_access_preservation loop
e:='to_jsonb(x)';
execute format('select count(*),md5(coalesce(string_agg(md5(%s::text),'''' order by md5(%s::text)),'''')) from %I.%I x',e,e,r.schema_name,r.table_name) into n,h;
if n<>r.row_count or h is distinct from r.fingerprint then raise exception 'Data preservation check failed for %.% — entire migration rolled back',r.schema_name,r.table_name;end if;end loop;end $preserve$;
notify pgrst,'reload schema';commit;
