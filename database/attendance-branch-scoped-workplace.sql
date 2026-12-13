-- Route staff workplace verification through the selected branch context.
-- This keeps the existing GPS/network checks and stored attendance unchanged.
begin;

create or replace function public.attendance_live_verify_workplace_scoped(
  p_token text,
  p_lat double precision,
  p_lon double precision,
  p_public_ip text
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  staff_session public.app_sessions;
begin
  staff_session := public.require_session(p_token, false);
  if staff_session.is_admin then
    raise exception 'Staff attendance session required';
  end if;
  return public.attendance_live_verify_workplace(p_lat, p_lon, p_public_ip);
end
$function$;

alter function public.attendance_live_verify_workplace_scoped(text, double precision, double precision, text)
  owner to goya_operations;
revoke all on function public.attendance_live_verify_workplace_scoped(text, double precision, double precision, text)
  from public, anon, authenticated;
grant execute on function public.attendance_live_verify_workplace_scoped(text, double precision, double precision, text)
  to goya_operations;

insert into goya_private.branch_rpc_registry(name, identity_args, args, returns_set)
values (
  'attendance_live_verify_workplace_scoped',
  'p_token text, p_lat double precision, p_lon double precision, p_public_ip text',
  '[{"name":"p_token","type":"text"},{"name":"p_lat","type":"double precision"},{"name":"p_lon","type":"double precision"},{"name":"p_public_ip","type":"text"}]'::jsonb,
  false
)
on conflict (name, identity_args) do nothing;

notify pgrst, 'reload schema';
commit;