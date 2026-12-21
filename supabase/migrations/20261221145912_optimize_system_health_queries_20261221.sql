-- Reduce monitoring I/O without modifying the Supabase-owned cron schema.
-- Tested against production history: equivalent recent probe and job states.
-- Apply this targeted script only; do not replay the historical migration chain.
-- Existing alert thresholds, notification flags, grants and retention stay intact.
-- The guards make reapplication safe and reject unexpected function revisions.

do $patch$
declare
  current_definition text;
  updated_definition text;
  patch_record record;
begin
  for patch_record in
    select * from (values
      ('private.run_system_health_check(boolean)', 'latest synthetic targets', $old$  with expected(target_key) as (
    values ('home'), ('health'), ('login'), ('student_access')
  ), latest as (
    select distinct on (p.target_key)
      p.target_key, p.ok, p.checked_at
    from private.system_synthetic_probe_results p
    order by p.target_key, p.checked_at desc
  )
  select
    count(*) filter (where latest.target_key is not null and latest.checked_at >= now() - interval '12 minutes' and latest.ok = false)::integer,
    count(*) filter (where latest.target_key is null or latest.checked_at < now() - interval '12 minutes')::integer
  into probe_failed_count, probe_stale_count
  from expected
  left join latest using (target_key);

$old$, $new$  with expected(target_key) as (
    values ('home'), ('health'), ('login'), ('student_access')
  )
  select
    count(*) filter (where latest.target_key is not null and latest.checked_at >= now() - interval '12 minutes' and latest.ok = false)::integer,
    count(*) filter (where latest.target_key is null or latest.checked_at < now() - interval '12 minutes')::integer
  into probe_failed_count, probe_stale_count
  from expected e
  left join lateral (
    select p.target_key, p.ok, p.checked_at
    from private.system_synthetic_probe_results p
    where p.target_key = e.target_key
    order by p.checked_at desc
    limit 1
  ) latest on true;

$new$),
      ('private.run_system_health_check(boolean)', 'scheduled job history', $old$  with monitored(jobname, max_age_minutes) as (
    values
      ('mercado-pago-reconciliation', 15),
      ('payment-alert-health-scan', 15),
      ('payment-financial-health-check', 15),
      ('mercado-pago-chargeback-reconciliation', 90),
      ('sync-auto-makeup-slots-30-days', 1560),
      ('daily-data-retention-maintenance', 1560)
  ), job_state as (
    select m.jobname, m.max_age_minutes, j.jobid,
      latest.status as last_status,
      latest.end_time as last_end_time
    from monitored m
    left join cron.job j on j.jobname = m.jobname and j.active = true
    left join lateral (
      select d.status, d.end_time
      from cron.job_run_details d
      where d.jobid = j.jobid
      order by d.start_time desc
      limit 1
    ) latest on true
  )
  select
    count(*) filter (where last_status = 'failed')::integer,
    count(*) filter (
      where jobid is null
         or last_end_time is null
         or last_end_time < now() - make_interval(mins => max_age_minutes)
    )::integer
  into cron_failed_count, cron_stale_count
  from job_state;

$old$, $new$  with monitored(jobname, max_age_minutes) as (
    values
      ('mercado-pago-reconciliation', 15),
      ('payment-alert-health-scan', 15),
      ('payment-financial-health-check', 15),
      ('mercado-pago-chargeback-reconciliation', 90),
      ('sync-auto-makeup-slots-30-days', 1560),
      ('daily-data-retention-maintenance', 1560)
  ), active_jobs as materialized (
    select m.jobname, m.max_age_minutes, j.jobid
    from monitored m
    left join cron.job j on j.jobname = m.jobname and j.active = true
  ), latest as materialized (
    select distinct on (d.jobid) d.jobid, d.status, d.end_time
    from cron.job_run_details d
    join active_jobs j on j.jobid = d.jobid
    order by d.jobid, d.start_time desc
  ), job_state as (
    select j.jobname, j.max_age_minutes, j.jobid,
      latest.status as last_status,
      latest.end_time as last_end_time
    from active_jobs j
    left join latest on latest.jobid = j.jobid
  )
  select
    count(*) filter (where last_status = 'failed')::integer,
    count(*) filter (
      where jobid is null
         or last_end_time is null
         or last_end_time < now() - make_interval(mins => max_age_minutes)
    )::integer
  into cron_failed_count, cron_stale_count
  from job_state;

$new$),
      ('private.inspect_transactional_email_health()', 'email retry history', $old$  select j.jobid, j.active, j.schedule,
         (select max(d.end_time)
          from cron.job_run_details d
          where d.jobid = j.jobid and d.status = 'succeeded') as last_success,
         (select d.status
          from cron.job_run_details d
          where d.jobid = j.jobid
          order by d.start_time desc
          limit 1) as last_status
    into retry_record
  from (values (1)) as target(dummy)
  left join cron.job j on j.jobname = 'transactional-email-retry-10m';

$old$, $new$  select j.jobid, j.active, j.schedule,
         history.last_success, history.last_status
    into retry_record
  from (values (1)) as target(dummy)
  left join cron.job j on j.jobname = 'transactional-email-retry-10m'
  left join lateral (
    select max(d.end_time) filter (where d.status = 'succeeded') as last_success,
           (array_agg(d.status order by d.start_time desc))[1] as last_status
    from cron.job_run_details d
    where d.jobid = j.jobid
  ) history on true;

$new$)
    ) as patches(signature, label, old_fragment, new_fragment)
  loop
    current_definition := pg_get_functiondef(patch_record.signature::regprocedure);
    if position(patch_record.old_fragment in current_definition) = 0 then
      if position(patch_record.new_fragment in current_definition) > 0 then
        continue;
      end if;
      raise exception 'Unexpected function revision: % (%)', patch_record.signature, patch_record.label;
    end if;

    updated_definition := replace(current_definition, patch_record.old_fragment, patch_record.new_fragment);
    if length(current_definition) - length(replace(current_definition, patch_record.old_fragment, ''))
        <> length(patch_record.old_fragment) then
      raise exception 'Expected exactly one match: % (%)', patch_record.signature, patch_record.label;
    end if;

    execute updated_definition;
  end loop;
end;
$patch$;
