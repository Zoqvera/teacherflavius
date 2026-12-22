create function private.normalize_profile_archive_state()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $function$
begin
  if new.archived is not true then
    new.archived_at := null;
  elsif new.archived_at is null then
    if tg_op = 'UPDATE' and old.archived is true then
      new.archived_at := coalesce(old.archived_at, pg_catalog.now());
    else
      new.archived_at := pg_catalog.now();
    end if;
  end if;
  return new;
end;
$function$;

revoke all on function private.normalize_profile_archive_state() from public, anon, authenticated;

create trigger zzzzz_normalize_profile_archive_state
before insert or update on public.profiles
for each row execute function private.normalize_profile_archive_state();

alter table public.profiles
  add constraint profiles_archive_state_consistent
  check (archived = (archived_at is not null));

comment on function private.normalize_profile_archive_state() is 'Keep archive timestamp consistent with archive status, preserving an existing timestamp when omitted.';
comment on constraint profiles_archive_state_consistent on public.profiles is 'Archived profiles must have an archive timestamp; non-archived profiles must not.';