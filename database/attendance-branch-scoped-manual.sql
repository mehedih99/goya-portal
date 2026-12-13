-- Scope live attendance reads and actions to the selected branch.
-- Archived Event attendance remains unchanged; active cross-branch duty stays guarded.
begin;

drop index if exists public.attendance_live_one_open_session_idx;
create unique index if not exists attendance_live_one_open_session_branch_idx
  on public.attendance_live_sessions(branch_id,staff_id)
  where check_out_at is null and coalesce(is_deleted,false)=false;

CREATE OR REPLACE FUNCTION public.goya_branch_call(p_branch uuid, p_operation text, p_args jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$declare sess public.app_sessions;reg record;arg jsonb;pieces text[]:='{}';expr text;result jsonb;archived boolean;begin
 if p_operation ~ '^goya_(push|notice_push|roster_push|admin_push)_(claim|check|result)$' then raise exception 'Unsupported branch operation';end if;
 if jsonb_typeof(p_args) is distinct from 'object' then raise exception 'Invalid request';end if;
 select archived_at is not null into archived from goya_private.branches where id=p_branch;
 if not found then raise exception 'Branch unavailable';end if;
 if p_operation in('attendance_live_public_dashboard','attendance_live_public_month') then null;
 elsif p_operation like 'attendance_live_management_%' then if not goya_private.branch_management_key(p_args->>'p_key') then raise exception 'Invalid management link';end if;
 else
 select * into sess from public.app_sessions where token=p_args->>'p_token' and expires_at>now();
 if sess.token is null then raise exception 'Session expired or unauthorized';end if;
 if not sess.is_admin and (not exists(select 1 from public.staff where id=sess.staff_id and active) or not exists(select 1 from goya_private.branch_members where branch_id=p_branch and staff_id=sess.staff_id)) then raise exception 'You do not have access to this branch';end if;
 end if;
 if p_operation='staff_live_attendance_check_in' and exists(select 1 from public.attendance_live_sessions x join goya_private.branches b on b.id=x.branch_id where x.staff_id=sess.staff_id and x.branch_id<>p_branch and b.archived_at is null and x.check_out_at is null and not coalesce(x.is_deleted,false)) then raise exception 'You are checked in at another active branch. Check out there before starting this duty.';end if;
 if archived and (p_operation ~ '^(submit_|goya_equipment_submit|save_inventory_count|inventory_(submit|save)|goya_inventory_(shared_)?(save|submit)|staff_live_attendance_(check|set)|admin_inventory_save)' or (p_operation='goya_roster_save' and coalesce((p_args->>'p_publish')::boolean,false))) then raise exception 'This branch is archived. History is available; restore the branch before new operations';end if;
 select * into reg from goya_private.branch_rpc_registry r where name=p_operation and not exists(select 1 from jsonb_object_keys(p_args) k where not exists(select 1 from jsonb_array_elements(r.args) a where a->>'name'=k)) order by jsonb_array_length(args) limit 1;
 if not found then raise exception 'Unsupported branch operation';end if;
 for arg in select value from jsonb_array_elements(reg.args) loop
 if p_args ? (arg->>'name') then
 if arg->>'type' in('json','jsonb') then expr:=format('($1->%L)::%s',arg->>'name',arg->>'type');
 elsif right(arg->>'type',2)='[]' then expr:=format('case when jsonb_typeof($1->%L)=''array'' then array(select jsonb_array_elements_text($1->%L))::%s end',arg->>'name',arg->>'name',arg->>'type');
 else expr:=format('($1->>%L)::%s',arg->>'name',arg->>'type');end if;
 pieces:=array_append(pieces,format('%I := %s',arg->>'name',expr));end if;end loop;
 perform set_config('goya.branch_id',p_branch::text,true);
 if reg.returns_set then execute format('select coalesce(jsonb_agg(to_jsonb(x)),''[]''::jsonb) from public.%I(%s) x',p_operation,array_to_string(pieces,',')) into result using p_args;
 else execute format('select to_jsonb(public.%I(%s))',p_operation,array_to_string(pieces,',')) into result using p_args;end if;
 return result;end$function$;

CREATE OR REPLACE FUNCTION public.attendance_live_admin_manual_action(p_token text, p_staff_id uuid, p_action text, p_at timestamp with time zone, p_break_taken boolean DEFAULT true, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  s public.staff; od date; action_name text:=upper(trim(coalesce(p_action,''))); active_count int:=0; next_no int:=1;
  r public.attendance_live_sessions; open_row public.attendance_live_sessions; d public.attendance_live_days; sh jsonb; before_row jsonb;
begin
  perform public.require_session(p_token,true);
  if p_at is null then raise exception 'Attendance date/time is required'; end if;
  select * into s from public.staff where id=p_staff_id;
  if s.id is null then raise exception 'Staff record not found'; end if;
  od:=public.attendance_live_operational_date(p_at);
  perform pg_advisory_xact_lock(hashtext(s.id::text));

  if action_name in ('CHECK_IN','REJOIN') and not goya_private.employed_on(s.id,od) then raise exception 'The day is outside employment dates'; end if;
  if action_name in ('CHECK_IN','REJOIN') then
    select * into open_row from public.attendance_live_sessions
      where staff_id=s.id and branch_id=goya_private.current_branch() and check_out_at is null and coalesce(is_deleted,false)=false order by check_in_at desc limit 1;
    if exists(select 1 from public.attendance_live_sessions x join goya_private.branches b on b.id=x.branch_id where x.staff_id=s.id and x.branch_id<>goya_private.current_branch() and b.archived_at is null and x.check_out_at is null and coalesce(x.is_deleted,false)=false) then raise exception 'Staff is already checked in at another active branch'; end if;
    if open_row.id is not null then raise exception 'Staff is already checked in'; end if;
    select count(*) into active_count from public.attendance_live_sessions
      where staff_id=s.id and branch_id=goya_private.current_branch() and operational_date=od and coalesce(is_deleted,false)=false;
    if action_name='REJOIN' and active_count=0 then raise exception 'No earlier session exists for Rejoin'; end if;
    if action_name='CHECK_IN' and active_count>0 then raise exception 'A session already exists for this operational day. Use Rejoin.'; end if;
    select coalesce(max(session_no),0)+1 into next_no from public.attendance_live_sessions where staff_id=s.id and branch_id=goya_private.current_branch() and operational_date=od;
    sh:=public.attendance_live_shift_info(p_at);
    insert into public.attendance_live_sessions(staff_id,operational_date,session_no,check_in_at,check_in_location_name,check_in_verified,is_deleted)
    values(s.id,od,next_no,p_at,'Admin',true,false) returning * into r;
    insert into public.attendance_live_days(staff_id,operational_date,break_taken,classification,scheduled_start,late_minutes,classification_note,is_deleted,deleted_at,deleted_reason)
    values(s.id,od,coalesce(p_break_taken,true),'Duty',nullif(sh->>'scheduled_start','')::time,case when active_count=0 then coalesce((sh->>'late_minutes')::int,0) else 0 end,nullif(trim(coalesce(p_note,'')),''),false,null,null)
    on conflict(branch_id,staff_id,operational_date) do update set
      break_taken=excluded.break_taken,classification='Duty',is_deleted=false,deleted_at=null,deleted_reason=null,
      classification_note=coalesce(excluded.classification_note,public.attendance_live_days.classification_note),updated_at=now()
    returning * into d;
    perform public.attendance_live_recalculate_day_internal(s.id,od);
    select * into d from public.attendance_live_days where staff_id=s.id and branch_id=goya_private.current_branch() and operational_date=od;
    insert into public.attendance_live_audit(staff_id,operational_date,session_id,actor_type,action,after_data)
    values(s.id,od,r.id,'admin','MANUAL_'||action_name,jsonb_build_object('session',to_jsonb(r),'break_taken',p_break_taken,'note',p_note));

  elsif action_name='CHECK_OUT' then
    select * into open_row from public.attendance_live_sessions
      where staff_id=s.id and branch_id=goya_private.current_branch() and operational_date=od and check_out_at is null and coalesce(is_deleted,false)=false
      order by check_in_at desc limit 1;
    if open_row.id is null then raise exception 'No active Check In found for this staff on the selected date'; end if;
    if p_at<=open_row.check_in_at then raise exception 'Check Out must be after Check In'; end if;
    before_row:=to_jsonb(open_row);
    update public.attendance_live_sessions set
      check_out_at=p_at,check_out_location_name='Admin',check_out_verified=true,updated_at=now()
      where id=open_row.id returning * into r;
    update public.attendance_live_days set
      break_taken=coalesce(p_break_taken,true),classification='Duty',is_deleted=false,deleted_at=null,deleted_reason=null,
      classification_note=coalesce(nullif(trim(coalesce(p_note,'')),''),classification_note),updated_at=now()
      where staff_id=s.id and branch_id=goya_private.current_branch() and operational_date=od returning * into d;
    perform public.attendance_live_recalculate_day_internal(s.id,od);
    select * into d from public.attendance_live_days where staff_id=s.id and branch_id=goya_private.current_branch() and operational_date=od;
    insert into public.attendance_live_audit(staff_id,operational_date,session_id,actor_type,action,before_data,after_data)
    values(s.id,od,r.id,'admin','MANUAL_CHECK_OUT',before_row,jsonb_build_object('session',to_jsonb(r),'break_taken',p_break_taken,'note',p_note));
  else
    raise exception 'Invalid manual attendance action';
  end if;

  return jsonb_build_object('ok',true,'action',action_name,'session',to_jsonb(r),'day',to_jsonb(d),'server_now',now());
end $function$;

CREATE OR REPLACE FUNCTION public.attendance_live_recalculate_day_internal(p_staff_id uuid, p_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  first_in timestamptz;
  sh jsonb;
  d public.attendance_live_days;
begin
  select min(check_in_at) into first_in
  from public.attendance_live_sessions
  where staff_id=p_staff_id and branch_id=goya_private.current_branch() and operational_date=p_date and coalesce(is_deleted,false)=false;

  if first_in is null then
    update public.attendance_live_days
       set scheduled_start=null,
           late_minutes=0,
           updated_at=now()
     where staff_id=p_staff_id and branch_id=goya_private.current_branch() and operational_date=p_date
     returning * into d;
    return to_jsonb(d);
  end if;

  sh:=public.attendance_live_shift_info(first_in);
  insert into public.attendance_live_days(
    staff_id,operational_date,break_taken,classification,scheduled_start,late_minutes
  ) values(
    p_staff_id,p_date,true,'Duty',nullif(sh->>'scheduled_start','')::time,
    coalesce((sh->>'late_minutes')::int,0)
  )
  on conflict(branch_id,staff_id,operational_date) do update set
    scheduled_start=excluded.scheduled_start,
    late_minutes=excluded.late_minutes,
    is_deleted=false,
    deleted_at=null,
    deleted_reason=null,
    updated_at=now()
  returning * into d;
  return to_jsonb(d);
end $function$;

CREATE OR REPLACE FUNCTION public.staff_live_attendance_check_in(p_token text, p_lat double precision, p_lon double precision, p_public_ip text, p_rejoin boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  sess public.app_sessions;
  s public.staff;
  od date := public.attendance_live_operational_date(now());
  verify jsonb;
  sh jsonb;
  open_row public.attendance_live_sessions;
  prior_count int := 0;
  next_no int := 1;
  new_row public.attendance_live_sessions;
  d public.attendance_live_days;
  cutoff_at timestamptz;
begin perform goya_private.check_capability(p_token,'attendance',null);
  sess := public.require_session(p_token,false);
  select * into s from goya_private.branch_staff_effective where id=sess.staff_id and active=true;
  if s.id is null then raise exception 'Staff account is inactive or unavailable'; end if;
  if not goya_private.employed_on(s.id,od) then raise exception 'Attendance is available only within your employment dates'; end if;
  perform pg_advisory_xact_lock(hashtext(s.id::text));

  select * into open_row
    from public.attendance_live_sessions
   where staff_id=s.id
     and branch_id=goya_private.current_branch()
     and check_out_at is null
     and coalesce(is_deleted,false)=false
   order by check_in_at desc
   limit 1;

  if open_row.id is not null then
    cutoff_at := public.attendance_live_cutoff_at(open_row.operational_date);
    if now() < cutoff_at then
      return jsonb_build_object(
        'ok',true,'duplicate',true,'message','Already checked in',
        'session',to_jsonb(open_row),'server_now',now()
      );
    elsif cutoff_at >= open_row.check_in_at then
      perform public.attendance_live_auto_close_stale_sessions(s.id);
      if exists(select 1 from public.attendance_live_sessions where id=open_row.id and check_out_at is null) then
        raise exception 'An older live session needs Admin review before a new Check In.';
      end if;
      open_row := null;
    else
      raise exception 'An older live session needs Admin review before a new Check In.';
    end if;
  end if;

  if exists(select 1 from public.attendance_live_sessions x join goya_private.branches b on b.id=x.branch_id where x.staff_id=s.id and x.branch_id<>goya_private.current_branch() and b.archived_at is null and x.check_out_at is null and coalesce(x.is_deleted,false)=false) then raise exception 'Staff is already checked in at another active branch'; end if;

  select count(*) into prior_count
    from public.attendance_live_sessions
   where staff_id=s.id
     and branch_id=goya_private.current_branch()
     and operational_date=od
     and coalesce(is_deleted,false)=false;

  if p_rejoin and prior_count=0 then
    raise exception 'No completed duty session found to rejoin';
  end if;
  if not p_rejoin and prior_count>0 then
    raise exception 'You already worked today. Use Rejoin for a new split-shift session.';
  end if;

  verify := public.attendance_live_verify_workplace(p_lat,p_lon,p_public_ip);
  if not coalesce((verify->>'ok')::boolean,false) then
    raise exception '%',coalesce(verify->>'reason','Workplace verification failed');
  end if;

  sh := public.attendance_live_shift_info(now());
  next_no := prior_count+1;

  insert into public.attendance_live_sessions(
    staff_id,operational_date,session_no,check_in_at,
    check_in_lat,check_in_lon,check_in_public_ip,check_in_location_name,
    check_in_distance_m,check_in_verified,is_deleted
  ) values(
    s.id,od,next_no,now(),p_lat,p_lon,p_public_ip,verify->>'location_name',
    nullif(verify->>'distance_m','')::numeric,true,false
  ) returning * into new_row;

  insert into public.attendance_live_days(
    staff_id,operational_date,break_taken,classification,scheduled_start,
    late_minutes,is_deleted,deleted_at,deleted_reason
  ) values(
    s.id,od,true,'Duty',nullif(sh->>'scheduled_start','')::time,
    case when next_no=1 then coalesce((sh->>'late_minutes')::int,0) else 0 end,
    false,null,null
  )
  on conflict(branch_id,staff_id,operational_date) do update set
    classification='Duty',
    is_deleted=false,
    deleted_at=null,
    deleted_reason=null,
    scheduled_start=case when next_no=1 then excluded.scheduled_start else coalesce(public.attendance_live_days.scheduled_start,excluded.scheduled_start) end,
    late_minutes=case when next_no=1 then excluded.late_minutes else public.attendance_live_days.late_minutes end,
    updated_at=now()
  returning * into d;

  insert into public.attendance_live_audit(staff_id,operational_date,session_id,actor_type,action,after_data)
  values(
    s.id,od,new_row.id,'staff',case when p_rejoin then 'REJOIN' else 'CHECK_IN' end,
    jsonb_build_object('session',to_jsonb(new_row),'verification',verify)
  );

  return jsonb_build_object(
    'ok',true,'duplicate',false,'session',to_jsonb(new_row),
    'day',to_jsonb(d),'verification',verify,'server_now',now()
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.staff_live_attendance_check_out(p_token text, p_lat double precision, p_lon double precision, p_public_ip text, p_break_taken boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  sess public.app_sessions;
  s public.staff;
  verify jsonb;
  r public.attendance_live_sessions;
  before_row jsonb;
  cutoff_at timestamptz;
begin perform goya_private.check_capability(p_token,'attendance',null);
  sess := public.require_session(p_token,false);
  select * into s from goya_private.branch_staff_effective where id=sess.staff_id;
  perform pg_advisory_xact_lock(hashtext(s.id::text));

  select * into r
    from public.attendance_live_sessions
   where staff_id=s.id
     and branch_id=goya_private.current_branch()
     and check_out_at is null
     and coalesce(is_deleted,false)=false
   order by check_in_at desc
   limit 1 for update;

  if r.id is null then
    raise exception 'No active Check In found';
  end if;

  cutoff_at := public.attendance_live_cutoff_at(r.operational_date);
  if now() >= cutoff_at then
    if cutoff_at < r.check_in_at then raise exception 'This live session needs Admin review';end if;
    perform public.attendance_live_auto_close_stale_sessions(s.id);
    select * into r from public.attendance_live_sessions where id=r.id;
    if r.check_out_at is null then raise exception 'This live session needs Admin review';end if;
    return jsonb_build_object('ok',true,'auto_closed',true,'session',to_jsonb(r),'server_now',now(),
      'message','Automatically checked out at the operational cutoff');
  end if;

  verify := public.attendance_live_verify_workplace(p_lat,p_lon,p_public_ip);
  if not coalesce((verify->>'ok')::boolean,false) then
    raise exception '%',coalesce(verify->>'reason','Workplace verification failed');
  end if;

  before_row := to_jsonb(r);

  update public.attendance_live_sessions
     set check_out_at=now(),
         check_out_lat=p_lat,
         check_out_lon=p_lon,
         check_out_public_ip=p_public_ip,
         check_out_location_name=verify->>'location_name',
         check_out_distance_m=nullif(verify->>'distance_m','')::numeric,
         check_out_verified=true,
         updated_at=now()
   where id=r.id
   returning * into r;

  update public.attendance_live_days
     set break_taken=coalesce(p_break_taken,true),
         is_deleted=false,
         deleted_at=null,
         deleted_reason=null,
         updated_at=now()
   where staff_id=s.id and branch_id=goya_private.current_branch() and operational_date=r.operational_date;

  begin
    perform public.attendance_live_recalculate_day_internal(s.id,r.operational_date);
  exception when undefined_function then
    null;
  end;

  insert into public.attendance_live_audit(
    staff_id,operational_date,session_id,actor_type,action,before_data,after_data
  ) values(
    s.id,r.operational_date,r.id,'staff','CHECK_OUT',before_row,
    jsonb_build_object('session',to_jsonb(r),'verification',verify,'break_taken',p_break_taken)
  );

  return jsonb_build_object('ok',true,'session',to_jsonb(r),'verification',verify,'server_now',now());
end;
$function$;

CREATE OR REPLACE FUNCTION public.staff_live_attendance_set_break(p_token text, p_break_taken boolean)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  sess public.app_sessions;
  open_row public.attendance_live_sessions;
  target_date date;
begin perform goya_private.check_capability(p_token,'attendance',null);
  sess := public.require_session(p_token,false);

  select * into open_row
    from public.attendance_live_sessions
   where staff_id=sess.staff_id
     and branch_id=goya_private.current_branch()
     and check_out_at is null
     and coalesce(is_deleted,false)=false
   order by check_in_at desc
   limit 1;

  target_date := coalesce(open_row.operational_date,public.attendance_live_operational_date(now()));

  update public.attendance_live_days
     set break_taken=coalesce(p_break_taken,true),updated_at=now()
   where staff_id=sess.staff_id
     and branch_id=goya_private.current_branch()
     and operational_date=target_date
     and coalesce(is_deleted,false)=false;

  return found;
end;
$function$;

CREATE OR REPLACE FUNCTION public.staff_live_attendance_set_split(p_token text, p_split_shift boolean)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  sess public.app_sessions;
  od date:=public.attendance_live_operational_date(now());
  rules jsonb:=public.attendance_live_rules();
begin perform goya_private.check_capability(p_token,'attendance',null);
  sess:=public.require_session(p_token,false);

  if coalesce(p_split_shift,false)
     and coalesce((rules->>'split_shift_enabled')::boolean,true)=false then
    raise exception 'Split Shift is disabled by Admin';
  end if;

  update public.attendance_live_days
     set split_shift_allowed=coalesce(p_split_shift,false),
         updated_at=now()
   where staff_id=sess.staff_id
     and branch_id=goya_private.current_branch()
     and operational_date=od
     and coalesce(is_deleted,false)=false;

  -- If today's day row does not exist yet, create it safely so the staff choice
  -- can be stored before/around the duty flow without deleting any existing data.
  if not found then
    insert into public.attendance_live_days(
      staff_id,
      operational_date,
      break_taken,
      classification,
      split_shift_allowed
    )
    values(
      sess.staff_id,
      od,
      true,
      'Duty',
      coalesce(p_split_shift,false)
    )
    on conflict(branch_id,staff_id, operational_date) do update
      set split_shift_allowed=excluded.split_shift_allowed,
          updated_at=now();
  end if;

  return true;
end $function$;

CREATE OR REPLACE FUNCTION public.staff_live_attendance_status(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  sess public.app_sessions;
  s public.staff;
  od date := public.attendance_live_operational_date(now());
  active_od date := od;
  rules jsonb := public.attendance_live_rules();
  open_row public.attendance_live_sessions;
  cutoff_at timestamptz;
  d public.attendance_live_days;
begin perform goya_private.check_capability(p_token,'attendance',null);
  sess := public.require_session(p_token,false);
  select * into s from goya_private.branch_staff_effective where id=sess.staff_id;

  -- Find the real active session regardless of midnight rollover.
  select * into open_row
    from public.attendance_live_sessions x
   where x.staff_id=s.id
     and x.branch_id=goya_private.current_branch()
     and x.check_out_at is null
     and coalesce(x.is_deleted,false)=false
   order by x.check_in_at desc
   limit 1;

  if open_row.id is not null then
    cutoff_at := public.attendance_live_cutoff_at(open_row.operational_date);

    if now() < cutoff_at then
      active_od := open_row.operational_date;
    else
      perform public.attendance_live_auto_close_stale_sessions(s.id);
      open_row := null;
    end if;
  end if;

  select * into d
    from public.attendance_live_days x
   where x.staff_id=s.id
     and x.branch_id=goya_private.current_branch()
     and x.operational_date=active_od
     and coalesce(x.is_deleted,false)=false;

  return jsonb_build_object(
    'server_now',now(),
    'operational_date',active_od,
    'staff',jsonb_build_object('id',s.id,'name',s.name,'sections',s.sections,'active',s.active),
    'rules',rules,
    'day',to_jsonb(d),
    'sessions',coalesce((
      select jsonb_agg(to_jsonb(x) order by x.session_no)
        from public.attendance_live_sessions x
       where x.staff_id=s.id
         and x.branch_id=goya_private.current_branch()
         and x.operational_date=active_od
         and coalesce(x.is_deleted,false)=false
    ),'[]'::jsonb)
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.staff_live_attendance_history(p_token text, p_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  sess public.app_sessions;
  sd date:=date_trunc('month',p_month)::date;
  ed date:=(date_trunc('month',p_month)+interval '1 month - 1 day')::date;
  rules jsonb:=public.attendance_live_rules();
  sys_start date:=coalesce((rules->>'system_start_date')::date,sd);
  today_local date:=timezone(coalesce(rules->>'timezone','Asia/Dubai'),now())::date;
begin perform goya_private.check_capability(p_token,'attendance',null);
  sess:=public.require_session(p_token,false);
  ed:=least(ed,today_local);
  if ed<sd then return jsonb_build_object('server_now',now(),'rows','[]'::jsonb,'rules',rules); end if;
  return jsonb_build_object('server_now',now(),'rules',rules,'rows',coalesce((
    with dates as (
      select g::date operational_date from generate_series(greatest(sd,sys_start),ed,interval '1 day') g
      union select d.operational_date from public.attendance_live_days d where d.staff_id=sess.staff_id and d.branch_id=goya_private.current_branch() and d.operational_date between sd and ed and coalesce(d.is_deleted,false)=false
      union select x.operational_date from public.attendance_live_sessions x where x.staff_id=sess.staff_id and x.branch_id=goya_private.current_branch() and x.operational_date between sd and ed and coalesce(x.is_deleted,false)=false
    )
    select jsonb_agg(to_jsonb(q) order by q.operational_date desc) from (
      select z.operational_date,coalesce(d.break_taken,true) break_taken,coalesce(d.split_shift_allowed,false) split_shift_allowed,
        case when exists(select 1 from public.attendance_live_sessions sx where sx.staff_id=sess.staff_id and sx.branch_id=goya_private.current_branch() and sx.operational_date=z.operational_date and coalesce(sx.is_deleted,false)=false)
             then coalesce(nullif(d.classification,'Day Off - Pending Review'),'Duty') else coalesce(d.classification,'Day Off - Pending Review') end classification,
        d.classification_note,d.ot_policy,d.scheduled_start,coalesce(d.late_minutes,0) late_minutes,
        coalesce((select jsonb_agg(to_jsonb(x) order by x.check_in_at,x.created_at) from public.attendance_live_sessions x
          where x.staff_id=sess.staff_id and x.branch_id=goya_private.current_branch() and x.operational_date=z.operational_date and coalesce(x.is_deleted,false)=false),'[]'::jsonb) sessions
      from dates z left join public.attendance_live_days d on d.staff_id=sess.staff_id and d.branch_id=goya_private.current_branch() and d.operational_date=z.operational_date and coalesce(d.is_deleted,false)=false
      where goya_private.employed_on(sess.staff_id,z.operational_date)
    ) q
  ),'[]'::jsonb));
end $function$;

CREATE OR REPLACE FUNCTION public.attendance_live_admin_dashboard(p_token text, p_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare d date:=coalesce(p_date,public.attendance_live_operational_date(now())); begin
  perform public.require_session(p_token,true);
  return jsonb_build_object(
    'server_now',now(),'operational_date',d,'rules',public.attendance_live_rules(),
    'staff',coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'name',s.name,'sections',s.sections,'active',s.active) order by s.name) from goya_private.branch_staff_history s where s.active=true and goya_private.employed_on(s.id,d) and goya_private.branch_employee_on(s.id,d)),'[]'::jsonb),
    'days',coalesce((select jsonb_agg(to_jsonb(x)) from public.attendance_live_days x where x.branch_id=goya_private.current_branch() and x.operational_date=d and goya_private.employed_on(x.staff_id,d) and coalesce(x.is_deleted,false)=false),'[]'::jsonb),
    'sessions',coalesce((select jsonb_agg(to_jsonb(x) order by x.staff_id,x.session_no) from public.attendance_live_sessions x where x.branch_id=goya_private.current_branch() and x.operational_date=d and goya_private.employed_on(x.staff_id,d) and coalesce(x.is_deleted,false)=false),'[]'::jsonb)
  );
end $function$;

CREATE OR REPLACE FUNCTION public.attendance_live_admin_history(p_token text, p_start date, p_end date, p_staff_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  rules jsonb:=public.attendance_live_rules();
  sys_start date:=coalesce((rules->>'system_start_date')::date,p_start);
  e date:=least(p_end,timezone(coalesce(rules->>'timezone','Asia/Dubai'),now())::date);
begin
  perform public.require_session(p_token,true);
  if p_start is null or p_end is null or p_end<p_start then raise exception 'Invalid date range'; end if;
  if e<p_start then return jsonb_build_object('server_now',now(),'rules',rules,'rows','[]'::jsonb); end if;
  return jsonb_build_object('server_now',now(),'rules',rules,'rows',coalesce((
    with base as (
      select s.id staff_id,s.name staff_name,s.sections,g::date operational_date from public.staff s cross join generate_series(greatest(p_start,sys_start),e,interval '1 day') g where (s.active=true or exists(select 1 from goya_private.staff_hr_profiles hp where hp.staff_id=s.id and hp.last_day is not null)) and (p_staff_id is null or s.id=p_staff_id) and goya_private.branch_employee_on(s.id,g::date)
      union select s.id,s.name,s.sections,d.operational_date from public.staff s join public.attendance_live_days d on d.staff_id=s.id where d.branch_id=goya_private.current_branch() and (s.active=true or exists(select 1 from goya_private.staff_hr_profiles hp where hp.staff_id=s.id and hp.last_day is not null)) and (p_staff_id is null or s.id=p_staff_id) and d.operational_date between p_start and e and coalesce(d.is_deleted,false)=false
      union select s.id,s.name,s.sections,x.operational_date from public.staff s join public.attendance_live_sessions x on x.staff_id=s.id where x.branch_id=goya_private.current_branch() and (s.active=true or exists(select 1 from goya_private.staff_hr_profiles hp where hp.staff_id=s.id and hp.last_day is not null)) and (p_staff_id is null or s.id=p_staff_id) and x.operational_date between p_start and e and coalesce(x.is_deleted,false)=false
    )
    select jsonb_agg(to_jsonb(q) order by q.operational_date desc,q.staff_name) from (
      select b.operational_date,b.staff_id,b.staff_name,b.sections,(select st.active from public.staff st where st.id=b.staff_id) staff_active,coalesce(d.break_taken,true) break_taken,coalesce(d.split_shift_allowed,false) split_shift_allowed,
        case when exists(select 1 from public.attendance_live_sessions sx where sx.staff_id=b.staff_id and sx.branch_id=goya_private.current_branch() and sx.operational_date=b.operational_date and coalesce(sx.is_deleted,false)=false)
             then coalesce(nullif(d.classification,'Day Off - Pending Review'),'Duty') else coalesce(d.classification,'Day Off - Pending Review') end classification,
        d.classification_note,goya_private.employment_note(b.staff_id,b.operational_date) employment_note,d.ot_policy,d.scheduled_start,coalesce(d.late_minutes,0) late_minutes,
        coalesce((select jsonb_agg(to_jsonb(x) order by x.check_in_at,x.created_at) from public.attendance_live_sessions x
          where x.staff_id=b.staff_id and x.branch_id=goya_private.current_branch() and x.operational_date=b.operational_date and coalesce(x.is_deleted,false)=false),'[]'::jsonb) sessions
      from base b left join public.attendance_live_days d on d.staff_id=b.staff_id and d.branch_id=goya_private.current_branch() and d.operational_date=b.operational_date and coalesce(d.is_deleted,false)=false
      where goya_private.employed_on(b.staff_id,b.operational_date)
    ) q
  ),'[]'::jsonb));
end $function$;

notify pgrst, 'reload schema';
commit;
