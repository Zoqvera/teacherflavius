-- The blackout feature is internal to postgres-owned scheduling routines.
-- Its browser-facing RPCs keep their existing authorization and behavior.
-- The original feature was deployed separately; a clean database without
-- that entire feature must not fail this targeted hardening migration.
do $hardening$
declare
  blackout_table regclass := to_regclass('private.teacher_lesson_blackouts');
  date_guard regprocedure := to_regprocedure('private.is_teacher_lesson_blocked(date)');
  slot_guard regprocedure := to_regprocedure('private.enforce_teacher_blackout_makeup_slot()');
  booking_guard regprocedure := to_regprocedure('private.enforce_teacher_blackout_booking()');
begin
  if blackout_table is null and date_guard is null
     and slot_guard is null and booking_guard is null then
    raise notice 'Teacher blackout feature is not installed; no privileges to harden';
    return;
  end if;

  if blackout_table is null or date_guard is null
     or slot_guard is null or booking_guard is null then
    raise exception 'Teacher blackout feature is partially installed; review before hardening';
  end if;

  -- Bound the lock wait rather than blocking the scheduling system.
  perform set_config('lock_timeout', '5s', true);

  -- No browser or direct service-role access: internal definer routines and
  -- the table owner retain their existing access. No public policy is needed.
  alter table private.teacher_lesson_blackouts enable row level security;
  revoke all on table private.teacher_lesson_blackouts
    from public, anon, authenticated, service_role;

  revoke all on function private.is_teacher_lesson_blocked(date)
    from public, anon, authenticated, service_role;
  revoke all on function private.enforce_teacher_blackout_makeup_slot()
    from public, anon, authenticated, service_role;
  revoke all on function private.enforce_teacher_blackout_booking()
    from public, anon, authenticated, service_role;

  if not (
    select relrowsecurity from pg_catalog.pg_class where oid = blackout_table
  ) or exists (
    select 1
    from unnest(array[date_guard, slot_guard, booking_guard]) guard(routine_oid)
    cross join (values ('anon'), ('authenticated'), ('service_role')) permission_role(role_name)
    where has_function_privilege(permission_role.role_name, guard.routine_oid, 'EXECUTE')
  ) then
    raise exception 'Teacher blackout RLS or execution privileges are not hardened';
  end if;
end;
$hardening$;
