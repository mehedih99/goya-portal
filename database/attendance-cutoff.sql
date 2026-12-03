-- Transactional release guard: preserve every original punch and existing completed session.
create temporary table goya_cutoff_release_sessions on commit drop as select id,to_jsonb(s) payload from public.attendance_live_sessions s;
create temporary table goya_cutoff_release_days on commit drop as select id,to_jsonb(d) payload from public.attendance_live_days d;
-- Branch-aware, audited automatic checkout. No historical rows are deleted.
create or replace function public.attendance_live_auto_close_stale_sessions(p_staff_id uuid default null)
returns integer language plpgsql security definer set search_path='' as $$
declare candidate record;r public.attendance_live_sessions;cutoff_at timestamptz;closed_count integer:=0;
begin
 for candidate in select x.id,x.staff_id from public.attendance_live_sessions x
  where x.branch_id=goya_private.current_branch() and x.check_out_at is null and not coalesce(x.is_deleted,false)
   and (p_staff_id is null or x.staff_id=p_staff_id)
   and public.attendance_live_cutoff_at(x.operational_date)<=now()
  order by x.staff_id,x.operational_date,x.session_no
 loop
  -- Match the punch functions' staff-first lock order. Busy punches retry next tick.
  if not pg_try_advisory_xact_lock(hashtext(candidate.staff_id::text)) then continue;end if;
  select x.* into r from public.attendance_live_sessions x where x.id=candidate.id
   and x.branch_id=goya_private.current_branch() and x.check_out_at is null and not coalesce(x.is_deleted,false)
   for update skip locked;
  if not found then continue;end if;
  cutoff_at:=public.attendance_live_cutoff_at(r.operational_date);
  -- Impossible timestamps and deliberately deleted days require management review.
  if cutoff_at<r.check_in_at or cutoff_at>now() or exists(select 1 from public.attendance_live_days d
    where d.branch_id=r.branch_id and d.staff_id=r.staff_id and d.operational_date=r.operational_date and coalesce(d.is_deleted,false)) then continue;end if;
  update public.attendance_live_sessions set check_out_at=cutoff_at,check_out_location_name='Auto Day Close',
   check_out_verified=false,updated_at=now() where id=r.id and branch_id=r.branch_id and check_out_at is null;
  if not found then continue;end if;
  insert into public.attendance_live_audit(branch_id,staff_id,operational_date,session_id,actor_type,action,before_data,after_data)
   values(r.branch_id,r.staff_id,r.operational_date,r.id,'system','AUTO_DAY_CLOSE',to_jsonb(r),
    jsonb_build_object('session_id',r.id,'check_out_at',cutoff_at,'reason','Operational day cutoff'));
  perform public.attendance_live_recalculate_day_internal(r.staff_id,r.operational_date);
  closed_count:=closed_count+1;
 end loop;
 return closed_count;
end $$;
alter function public.attendance_live_auto_close_stale_sessions(uuid) owner to goya_operations;
revoke all on function public.attendance_live_auto_close_stale_sessions(uuid) from public,anon,authenticated,service_role;

-- Private scheduler entry point: all branches, including archived branches with open duty.
create or replace function goya_private.attendance_cutoff_tick() returns integer
language plpgsql security definer set search_path='' as $$
declare b record;closed_count integer:=0;previous_branch text:=current_setting('goya.branch_id',true);
begin
 if not pg_try_advisory_xact_lock(726491,20261203) then return 0;end if;
 for b in select id from goya_private.branches order by id loop
  perform set_config('goya.branch_id',b.id::text,true);
  closed_count:=closed_count+public.attendance_live_auto_close_stale_sessions(null);
 end loop;
 perform set_config('goya.branch_id',coalesce(previous_branch,''),true);
 return closed_count;
end $$;
revoke all on function goya_private.attendance_cutoff_tick() from public,anon,authenticated,service_role,goya_operations;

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
         and x.operational_date=active_od
         and coalesce(x.is_deleted,false)=false
    ),'[]'::jsonb)
  );
end;
$function$;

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

  select count(*) into prior_count
    from public.attendance_live_sessions
   where staff_id=s.id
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
   where staff_id=s.id and operational_date=r.operational_date;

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

-- Existing API ownership and authorization remain unchanged.
alter function public.staff_live_attendance_status(text) owner to goya_operations;
alter function public.staff_live_attendance_check_in(text,double precision,double precision,text,boolean) owner to goya_operations;
alter function public.staff_live_attendance_check_out(text,double precision,double precision,text,boolean) owner to goya_operations;

-- Idempotent named pg_cron job. Stored checkout is exact even if a run is delayed.
select cron.schedule('goya-attendance-cutoff','* * * * *','select goya_private.attendance_cutoff_tick();');

-- Catch up only eligible open sessions. All closures retain their original timestamp provenance in audit.
select goya_private.attendance_cutoff_tick();
do $$begin
 if (select count(*) from public.attendance_live_sessions)<>(select count(*) from goya_cutoff_release_sessions) then raise exception 'Attendance preservation check: session count changed';end if;
 if exists(select 1 from goya_cutoff_release_sessions b left join public.attendance_live_sessions s on s.id=b.id
  where s.id is null or (b.payload->>'check_out_at' is not null and b.payload<>to_jsonb(s))
   or (b.payload-array['check_out_at','check_out_location_name','check_out_verified','updated_at'])<>(to_jsonb(s)-array['check_out_at','check_out_location_name','check_out_verified','updated_at'])) then
  raise exception 'Attendance preservation check: original punch data changed';end if;
 if exists(select 1 from goya_cutoff_release_days b left join public.attendance_live_days d on d.id=b.id
  where d.id is null or (b.payload-array['scheduled_start','late_minutes','updated_at'])<>(to_jsonb(d)-array['scheduled_start','late_minutes','updated_at'])) then
  raise exception 'Attendance preservation check: original day policy changed';end if;
 if exists(select 1 from goya_cutoff_release_sessions b join public.attendance_live_sessions s on s.id=b.id
  where b.payload->>'check_out_at' is null and s.check_out_at is not null and not exists(select 1 from public.attendance_live_audit a
   where a.session_id=s.id and a.action='AUTO_DAY_CLOSE' and a.before_data=b.payload and (a.after_data->>'check_out_at')::timestamptz=s.check_out_at)) then
  raise exception 'Attendance preservation check: closure audit missing';end if;
end $$;
