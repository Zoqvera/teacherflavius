
create table if not exists private.teacher_lesson_blackouts (
  lesson_date date primary key,
  reason text not null,
  created_at timestamptz not null default now()
);
insert into private.teacher_lesson_blackouts (lesson_date,reason)
values
  (date '2026-11-23','Professor indisponível; não haverá aulas nem reposições'),
  (date '2026-11-30','Professor indisponível; não haverá aulas nem reposições')
on conflict (lesson_date) do update set reason=excluded.reason;

create or replace function private.is_teacher_lesson_blocked(target_date date)
returns boolean language sql stable security definer set search_path = ''
as $block$
  select exists (
    select 1 from private.teacher_lesson_blackouts blocked
    where blocked.lesson_date = target_date
  );
$block$;

create or replace function private.enforce_teacher_blackout_makeup_slot()
returns trigger language plpgsql security definer set search_path = ''
as $guard$
begin
  if new.is_active and private.is_teacher_lesson_blocked(
    (new.starts_at at time zone 'America/Sao_Paulo')::date
  ) then
    raise exception 'Não é permitido oferecer reposição na data bloqueada pelo professor.'
      using errcode='23514';
  end if;
  return new;
end;
$guard$;
drop trigger if exists prevent_teacher_blackout_makeup_slot on public.makeup_class_slots;
create trigger prevent_teacher_blackout_makeup_slot
before insert or update of starts_at,is_active on public.makeup_class_slots
for each row execute function private.enforce_teacher_blackout_makeup_slot();

create or replace function private.enforce_teacher_blackout_booking()
returns trigger language plpgsql security definer set search_path = ''
as $guard$
begin
  if new.status = 'confirmed' and exists (
    select 1 from public.makeup_class_slots slot
    where slot.id = new.slot_id
      and private.is_teacher_lesson_blocked(
        (slot.starts_at at time zone 'America/Sao_Paulo')::date
      )
  ) then
    raise exception 'Não é permitido confirmar reposição na data bloqueada pelo professor.'
      using errcode='23514';
  end if;
  return new;
end;
$guard$;
drop trigger if exists prevent_teacher_blackout_booking on public.makeup_class_bookings;
create trigger prevent_teacher_blackout_booking
before insert or update of status,slot_id on public.makeup_class_bookings
for each row execute function private.enforce_teacher_blackout_booking();

CREATE OR REPLACE FUNCTION public.get_my_replacement_options()
 RETURNS TABLE(class_number integer, class_name text, starts_at timestamp with time zone, ends_at timestamp with time zone, available_spots integer)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  caller_id uuid := auth.uid();
begin
  if caller_id is null then
    raise exception 'Faça login para visualizar as reposições.' using errcode = '42501';
  end if;

  if not exists (
    select 1
    from private.lesson_credits credit
    where credit.student_id = caller_id
      and credit.revoked_at is null
      and credit.status = 'available'
      and private.is_student_replacement_credit_eligible(
        caller_id,
        credit.credit_origin,
        credit.cancelled_at,
        credit.regular_starts_at
      )
  ) then
    return;
  end if;

  return query
  with class_counts as (
    select
      class.class_number,
      count(membership.id) filter (
        where membership.invite_id is not null
           or (
             membership.user_id is not null
             and coalesce(profile.enrolled, false) = true
             and coalesce(profile.archived, false) = false
           )
      )::integer as regular_students
    from public.teacher_classes class
    left join public.class_students membership
      on membership.class_number = class.class_number
    left join public.profiles profile
      on profile.id = membership.user_id
    where class.is_active = true
      and class.class_type = private.student_replacement_target_type(caller_id)
    group by class.class_number
  ), occurrences as (
    select
      class.class_number,
      class.class_name,
      ((lesson_day::date + class.class_start_time) at time zone 'America/Sao_Paulo') as starts_at,
      (((lesson_day::date + class.class_start_time) + interval '1 hour') at time zone 'America/Sao_Paulo') as ends_at,
      private.get_class_operational_capacity(class.class_number)::integer as capacity_limit,
      counts.regular_students
    from public.teacher_classes class
    join class_counts counts
      on counts.class_number = class.class_number
    join public.class_resources resource
      on resource.class_number = class.class_number
     and nullif(trim(resource.video_lesson_url), '') ~* '^https?://'
    cross join generate_series(
      (now() at time zone 'America/Sao_Paulo')::date::timestamp,
      ((now() at time zone 'America/Sao_Paulo')::date + 29)::timestamp,
      interval '1 day'
    ) as lesson_day
    where class.is_active = true
      and class.class_type = private.student_replacement_target_type(caller_id)
      and class.class_weekday between 1 and 7
      and class.class_start_time is not null
      and extract(isodow from lesson_day)::integer = class.class_weekday
      and not private.is_teacher_lesson_blocked(lesson_day::date)
      and private.is_replacement_weekday_eligible(
        caller_id,
        class.class_weekday
      )
      and not exists (
        select 1
        from public.class_students own_membership
        where own_membership.user_id = caller_id
          and own_membership.class_number = class.class_number
      )
  ), capacity_snapshot as (
    select
      occurrence.*,
      (
        select count(*)::integer
        from private.student_regular_lesson_cancellations cancellation
        where cancellation.class_number = occurrence.class_number
          and cancellation.lesson_date = (occurrence.starts_at at time zone 'America/Sao_Paulo')::date
          and exists (
            select 1
            from public.class_students current_membership
            where current_membership.user_id = cancellation.student_id
              and current_membership.class_number = occurrence.class_number
          )
      ) as cancelled_regular_students,
      (
        select count(*)::integer
        from public.makeup_class_bookings booking
        join public.makeup_class_slots slot
          on slot.id = booking.slot_id
        where booking.status = 'confirmed'
          and slot.is_active = true
          and booking.class_number = occurrence.class_number
          and slot.starts_at = occurrence.starts_at
      ) as replacement_students
    from occurrences occurrence
    where occurrence.starts_at > now()
      and occurrence.capacity_limit is not null
      and not exists (
        select 1
        from private.lesson_credits own_credit
        left join public.makeup_class_bookings own_booking
          on own_booking.id = own_credit.makeup_booking_id
        left join public.makeup_class_slots own_slot
          on own_slot.id = own_booking.slot_id
        where own_credit.student_id = caller_id
          and own_credit.revoked_at is null
          and (
            (own_credit.status = 'scheduled' and own_credit.regular_starts_at = occurrence.starts_at)
            or
            (own_credit.status = 'used' and own_booking.status = 'confirmed' and own_slot.starts_at = occurrence.starts_at)
          )
      )
      and not exists (
        select 1
        from public.makeup_class_bookings caller_booking
        join public.makeup_class_slots caller_slot
          on caller_slot.id = caller_booking.slot_id
        where caller_booking.student_id = caller_id
          and caller_booking.status = 'confirmed'
          and caller_slot.is_active = true
          and caller_slot.starts_at = occurrence.starts_at
      )
  )
  select
    snapshot.class_number,
    snapshot.class_name,
    snapshot.starts_at,
    snapshot.ends_at,
    greatest(
      0,
      snapshot.capacity_limit
      - (snapshot.regular_students - snapshot.cancelled_regular_students + snapshot.replacement_students)
    )::integer as available_spots
  from capacity_snapshot snapshot
  where greatest(
          0,
          snapshot.capacity_limit
          - (snapshot.regular_students - snapshot.cancelled_regular_students + snapshot.replacement_students)
        ) > 0
    and (
      private.student_replacement_target_type(caller_id) = 'individual'
      or private.is_replacement_occurrence_eligible(
        greatest(
          0,
          snapshot.capacity_limit
          - (snapshot.regular_students - snapshot.cancelled_regular_students + snapshot.replacement_students)
        )::integer,
        greatest(
          0,
          snapshot.cancelled_regular_students - snapshot.replacement_students
        )::integer
      )
    )
  order by snapshot.starts_at asc, snapshot.class_name asc;
end;
$function$
;

CREATE OR REPLACE FUNCTION private.flexible_occurrences()
 RETURNS TABLE(class_number integer, class_name text, starts_at timestamp with time zone, ends_at timestamp with time zone, available_spots integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with occurrences as (
    select c.class_number,c.class_name,
      (d.day::date + c.class_start_time) at time zone 'America/Sao_Paulo' as starts_at,
      private.get_class_operational_capacity(c.class_number)
        - private.count_class_seat_members(c.class_number)
        - private.count_class_seat_holds(c.class_number) as base_spots
    from public.teacher_classes c
    join public.class_resources r on r.class_number=c.class_number
    cross join generate_series((now() at time zone 'America/Sao_Paulo')::date::timestamp,
      (now() at time zone 'America/Sao_Paulo')::date::timestamp + interval '13 days',interval '1 day') d(day)
    where c.is_active and c.class_type in ('quintet','individual')
      and extract(isodow from d.day)=c.class_weekday
      and not private.is_teacher_lesson_blocked(d.day::date)
      and (c.first_lesson_date is null or d.day::date >= c.first_lesson_date)
      and r.video_lesson_url ~* '^https://' and r.lesson_material_url ~* '^https://'
      and r.recorded_lessons_url ~* '^https://'
  ), availability as (
    select o.*,
      o.base_spots + (
        select count(*)::integer from private.student_regular_lesson_cancellations x
        join public.class_students m on m.user_id=x.student_id and m.class_number=x.class_number
        join public.profiles p on p.id=m.user_id and p.enrolled and not p.archived
        where x.class_number=o.class_number
          and x.lesson_date=(o.starts_at at time zone 'America/Sao_Paulo')::date
      ) - (
        select count(*)::integer from public.makeup_class_bookings b
        join public.makeup_class_slots s on s.id=b.slot_id and s.is_active
        where b.class_number=o.class_number and s.starts_at=o.starts_at and b.status='confirmed'
      ) as spots
    from occurrences o
    where o.starts_at >= now() + interval '1 hour'
      and not exists(select 1 from private.academic_class_session_finalizations f
        where f.class_number=o.class_number and f.starts_at=o.starts_at)
  )
  select a.class_number,a.class_name,a.starts_at,a.starts_at + interval '1 hour',a.spots
  from availability a where a.spots>0 order by a.starts_at,a.class_number;
$function$
;

CREATE OR REPLACE FUNCTION public.sync_auto_makeup_slots_30_days()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  deleted_count integer := 0;
  inserted_count integer := 0;
begin
  delete from public.makeup_class_slots s
  where s.is_auto_generated = true
    and s.starts_at > now()
    and not exists (
      select 1
      from public.makeup_class_bookings b
      where b.slot_id = s.id
    );
  get diagnostics deleted_count = row_count;

  with student_counts as (
    select
      tc.class_number,
      count(cs.id) filter (
        where cs.invite_id is not null
           or (
             cs.user_id is not null
             and coalesce(p.enrolled, false) = true
             and coalesce(p.archived, false) = false
           )
      )::integer as student_count
    from public.teacher_classes tc
    left join public.class_students cs on cs.class_number = tc.class_number
    left join public.profiles p on p.id = cs.user_id
    where tc.is_active = true
    group by tc.class_number
  ), desired as (
    select
      tc.class_number,
      coalesce(nullif(trim(tc.class_name), ''), 'Turma ' || tc.class_number)::text as class_name,
      nullif(trim(cr.video_lesson_url), '')::text as meeting_url,
      d::date as class_date,
      ((d::date + tc.class_start_time) at time zone 'America/Sao_Paulo') as starts_at,
      (((d::date + tc.class_start_time) + interval '1 hour') at time zone 'America/Sao_Paulo') as ends_at,
      case
        when sc.student_count between 2 and 4
          then (5 - sc.student_count) + 3
        else 0
      end::integer as capacity
    from public.teacher_classes tc
    join student_counts sc on sc.class_number = tc.class_number
    left join public.class_resources cr on cr.class_number = tc.class_number
    cross join generate_series(
      (now() at time zone 'America/Sao_Paulo')::date,
      (now() at time zone 'America/Sao_Paulo')::date + 29,
      interval '1 day'
    ) as d
    where tc.is_active = true
      and coalesce(tc.makeup_slots_enabled, true) = true
      and tc.class_weekday between 1 and 7
      and tc.class_start_time is not null
      and extract(isodow from d)::integer = tc.class_weekday
      and not private.is_national_holiday(d::date)
      and not private.is_teacher_lesson_blocked(d::date)
      and (tc.first_lesson_date is null or d::date >= tc.first_lesson_date)
      and sc.student_count in (2, 3, 4)
      and nullif(trim(cr.video_lesson_url), '') ~* '^https?://'
  )
  insert into public.makeup_class_slots (
    class_number, class_name, meeting_url, starts_at, ends_at,
    capacity, notes, is_active, created_by, is_auto_generated
  )
  select
    d.class_number, d.class_name, d.meeting_url, d.starts_at, d.ends_at,
    d.capacity, null, true, null, true
  from desired d
  where d.starts_at > now()
    and not exists (
      select 1
      from public.makeup_class_slots existing
      where existing.class_number = d.class_number
        and existing.starts_at = d.starts_at
        and existing.is_active = true
    );
  get diagnostics inserted_count = row_count;

  return jsonb_build_object(
    'ok', true,
    'window_days', 30,
    'deleted_unbooked_auto_slots', deleted_count,
    'inserted_auto_slots', inserted_count,
    'generated_at', now()
  );
end;
$function$
;

CREATE OR REPLACE FUNCTION public.get_available_makeup_slots()
 RETURNS TABLE(id text, class_number integer, class_name text, starts_at timestamp with time zone, ends_at timestamp with time zone, remaining_spots integer, notes text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if auth.uid() is null then
    raise exception 'Faca login para visualizar os horarios.';
  end if;

  if not exists (
    select 1
    from public.class_students cs
    join public.teacher_classes tc
      on tc.class_number = cs.class_number
     and tc.is_active = true
    where cs.user_id = auth.uid()
  ) then
    raise exception 'Voce ainda nao foi inscrito em uma turma pelo professor.';
  end if;

  return query
  select
    s.id::text,
    s.class_number,
    s.class_name,
    s.starts_at,
    s.ends_at,
    (s.capacity - count(b.id))::integer as remaining_spots,
    coalesce(s.notes, '')::text
  from public.makeup_class_slots s
  left join public.makeup_class_bookings b
    on b.slot_id = s.id
   and b.status = 'confirmed'
  where s.is_active = true
    and not private.is_national_holiday((s.starts_at at time zone 'America/Sao_Paulo')::date)
    and not private.is_teacher_lesson_blocked((s.starts_at at time zone 'America/Sao_Paulo')::date)
    and s.starts_at > now()
    and s.class_number is not null
    and coalesce(trim(s.meeting_url), '') ~* '^https?://'
  group by
    s.id,
    s.class_number,
    s.class_name,
    s.starts_at,
    s.ends_at,
    s.capacity,
    s.notes
  having count(b.id) < s.capacity
  order by s.starts_at asc;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.book_my_lesson_replacement(target_credit_id uuid, target_class_number integer, target_starts_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  caller_id uuid := auth.uid();
  credit_row private.lesson_credits%rowtype;
  class_row public.teacher_classes%rowtype;
  class_resource_url text;
  local_start timestamp without time zone;
  capacity_limit integer;
  regular_students integer := 0;
  cancelled_regular_students integer := 0;
  replacement_students integer := 0;
  available_spots integer := 0;
  cancellation_spots_available integer := 0;
  target_slot_id uuid;
  target_booking_id uuid;
  student_name text;
  student_email text;
begin
  if caller_id is null then
    raise exception 'Faça login para marcar uma reposição.' using errcode = '42501';
  end if;
  if private.is_teacher_lesson_blocked((target_starts_at at time zone 'America/Sao_Paulo')::date) then
    raise exception 'Esta data está indisponível para reposições e aulas FLEXÍVEIS por ausência do professor.' using errcode = '22023';
  end if;

  select credit.*
  into credit_row
  from private.lesson_credits credit
  join public.monthly_tuition tuition
    on tuition.id = credit.tuition_id
  where credit.id = target_credit_id
    and credit.student_id = caller_id
    and credit.revoked_at is null
    and (
      credit.credit_origin = 'manual_grant'
      or tuition.payment_date is not null
      or coalesce(tuition.is_exempt, false) = true
    )
  for update of credit;

  if not found then
    raise exception 'Crédito disponível não encontrado.';
  end if;

  if credit_row.status <> 'available' then
    raise exception 'Este crédito não está disponível para reposição.';
  end if;

  if not private.is_student_replacement_credit_eligible(
    caller_id,
    credit_row.credit_origin,
    credit_row.cancelled_at,
    credit_row.regular_starts_at
  ) then
    raise exception 'Este crédito não está elegível para reposição.';
  end if;

  select class.*
  into class_row
  from public.teacher_classes class
  where class.class_number = target_class_number
    and class.is_active = true
    and class.class_type = private.student_replacement_target_type(caller_id)
  for update;

  if not found then
    raise exception 'A turma selecionada não está disponível para reposição.';
  end if;

  if not private.is_replacement_weekday_eligible(
    caller_id,
    class_row.class_weekday
  ) then
    raise exception 'Escolha uma reposição em outro dia da semana. Você já possui aula regular neste dia.';
  end if;

  if exists (
    select 1
    from public.class_students membership
    where membership.user_id = caller_id
      and membership.class_number = target_class_number
  ) then
    raise exception 'Escolha outra turma para a reposição.';
  end if;

  if target_starts_at <= now() then
    raise exception 'Escolha uma aula futura.';
  end if;

  local_start := target_starts_at at time zone 'America/Sao_Paulo';
  if class_row.class_weekday is null
     or class_row.class_start_time is null
     or extract(isodow from local_start)::integer <> class_row.class_weekday
     or local_start::time <> class_row.class_start_time
  then
    raise exception 'O horário selecionado não corresponde à agenda atual da turma.';
  end if;

  select nullif(trim(resource.video_lesson_url), '')
  into class_resource_url
  from public.class_resources resource
  where resource.class_number = target_class_number;

  if coalesce(class_resource_url, '') !~* '^https?://' then
    raise exception 'A turma selecionada ainda não possui um link de aula válido.';
  end if;

  if exists (
    select 1
    from private.lesson_credits own_credit
    left join public.makeup_class_bookings own_booking
      on own_booking.id = own_credit.makeup_booking_id
    left join public.makeup_class_slots own_slot
      on own_slot.id = own_booking.slot_id
    where own_credit.student_id = caller_id
      and own_credit.revoked_at is null
      and own_credit.id <> credit_row.id
      and (
        (own_credit.status = 'scheduled' and own_credit.regular_starts_at = target_starts_at)
        or
        (own_credit.status = 'used' and own_booking.status = 'confirmed' and own_slot.starts_at = target_starts_at)
      )
  ) then
    raise exception 'Você já possui outra aula confirmada neste mesmo horário.';
  end if;

  if exists (
    select 1
    from public.makeup_class_bookings caller_booking
    join public.makeup_class_slots caller_slot
      on caller_slot.id = caller_booking.slot_id
    where caller_booking.student_id = caller_id
      and caller_booking.status = 'confirmed'
      and caller_slot.is_active = true
      and caller_slot.starts_at = target_starts_at
  ) then
    raise exception 'Você já possui uma reposição confirmada neste horário.';
  end if;

  capacity_limit := private.get_class_operational_capacity(target_class_number);
  if capacity_limit is null then
    raise exception 'Não foi possível determinar a capacidade desta turma.';
  end if;

  select count(membership.id) filter (
    where membership.invite_id is not null
       or (
         membership.user_id is not null
         and coalesce(profile.enrolled, false) = true
         and coalesce(profile.archived, false) = false
       )
  )::integer
  into regular_students
  from public.class_students membership
  left join public.profiles profile
    on profile.id = membership.user_id
  where membership.class_number = target_class_number;

  select count(*)::integer
  into cancelled_regular_students
  from private.student_regular_lesson_cancellations cancellation
  where cancellation.class_number = target_class_number
    and cancellation.lesson_date = (target_starts_at at time zone 'America/Sao_Paulo')::date
    and exists (
      select 1
      from public.class_students current_membership
      where current_membership.user_id = cancellation.student_id
        and current_membership.class_number = target_class_number
    );

  select count(*)::integer
  into replacement_students
  from public.makeup_class_bookings booking
  join public.makeup_class_slots slot
    on slot.id = booking.slot_id
  where booking.status = 'confirmed'
    and slot.is_active = true
    and booking.class_number = target_class_number
    and slot.starts_at = target_starts_at;

  available_spots := capacity_limit
    - (regular_students - cancelled_regular_students + replacement_students);
  cancellation_spots_available := greatest(
    0,
    cancelled_regular_students - replacement_students
  );

  if available_spots <= 0 then
    raise exception 'Esta turma não possui vaga disponível para reposição. Escolha outra turma.';
  end if;

  if class_row.class_type <> 'individual'
     and not private.is_replacement_occurrence_eligible(
       available_spots,
       cancellation_spots_available
     ) then
    raise exception 'Esta turma precisa ter pelo menos 4 vagas disponíveis ou uma vaga liberada por cancelamento nesta ocorrência. Escolha outra turma.';
  end if;

  select slot.id
  into target_slot_id
  from public.makeup_class_slots slot
  where slot.class_number = target_class_number
    and slot.starts_at = target_starts_at
    and slot.is_active = true
  for update;

  if target_slot_id is null then
    begin
      insert into public.makeup_class_slots (
        class_number,
        class_name,
        meeting_url,
        starts_at,
        ends_at,
        capacity,
        notes,
        is_active,
        created_by,
        is_auto_generated
      ) values (
        target_class_number,
        class_row.class_name,
        class_resource_url,
        target_starts_at,
        target_starts_at + interval '1 hour',
        capacity_limit,
        'Reposição por crédito de aula',
        true,
        null,
        false
      )
      returning id into target_slot_id;
    exception when unique_violation then
      select slot.id
      into target_slot_id
      from public.makeup_class_slots slot
      where slot.class_number = target_class_number
        and slot.starts_at = target_starts_at
        and slot.is_active = true
      for update;
    end;
  end if;

  select
    coalesce(nullif(trim(profile.name), ''), nullif(trim(user_account.raw_user_meta_data ->> 'name'), ''), user_account.email, 'Aluno'),
    coalesce(nullif(trim(profile.email), ''), user_account.email, '')
  into student_name, student_email
  from auth.users user_account
  left join public.profiles profile
    on profile.id = user_account.id
  where user_account.id = caller_id;

  if coalesce(student_email, '') = '' then
    raise exception 'Seu cadastro não possui e-mail. Atualize o perfil antes de marcar a reposição.';
  end if;

  insert into public.makeup_class_bookings (
    slot_id,
    student_id,
    class_number,
    class_name,
    student_name,
    student_email,
    meeting_url
  ) values (
    target_slot_id,
    caller_id,
    target_class_number,
    class_row.class_name,
    student_name,
    student_email,
    class_resource_url
  )
  returning id into target_booking_id;

  update private.lesson_credits credit
  set
    status = 'used',
    makeup_booking_id = target_booking_id,
    used_at = now()
  where credit.id = credit_row.id;

  insert into public.makeup_class_email_notifications (booking_id, notification_type)
  values (target_booking_id, 'booking_confirmation')
  on conflict (booking_id, notification_type) do nothing;

  return jsonb_build_object(
    'ok', true,
    'credit_id', credit_row.id,
    'booking_id', target_booking_id,
    'class_number', target_class_number,
    'starts_at', target_starts_at
  );
end;
$function$
;

CREATE OR REPLACE FUNCTION public.book_makeup_class(target_slot_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
declare
  target_slot public.makeup_class_slots%rowtype;
  target_class_number integer;
  target_class_name text;
  target_meeting_url text;
  target_student_name text;
  target_student_email text;
  confirmed_count integer;
  existing_booking_id uuid;
  inserted_booking_id uuid;
begin
  if auth.uid() is null then
    raise exception 'Faca login para agendar uma reposicao.';
  end if;

  select *
  into target_slot
  from public.makeup_class_slots s
  where s.id = target_slot_id
  for update;

  if target_slot.id is null then
    raise exception 'Horario nao encontrado.';
  end if;
  if private.is_teacher_lesson_blocked((target_slot.starts_at at time zone 'America/Sao_Paulo')::date) then
    raise exception 'Esta data está indisponível para reposições e aulas FLEXÍVEIS por ausência do professor.' using errcode = '22023';
  end if;

  if not target_slot.is_active
    or target_slot.starts_at <= now()
  then
    raise exception 'Este horario nao esta mais disponivel.';
  end if;

  select b.id
  into existing_booking_id
  from public.makeup_class_bookings b
  where b.slot_id = target_slot.id
    and b.student_id = auth.uid()
    and b.status = 'confirmed'
  limit 1;

  if existing_booking_id is not null then
    return jsonb_build_object(
      'ok', true,
      'booking_id', existing_booking_id,
      'already_booked', true
    );
  end if;

  if target_slot.class_number is null
    or coalesce(trim(target_slot.class_name), '') = ''
  then
    raise exception 'Este horario nao possui uma turma definida. Escolha outro horario.';
  end if;

  if not exists (
    select 1
    from public.class_students cs
    join public.teacher_classes tc
      on tc.class_number = cs.class_number
     and tc.is_active = true
    where cs.user_id = auth.uid()
  ) then
    raise exception 'Voce ainda nao foi inscrito em uma turma pelo professor.';
  end if;

  if coalesce(trim(target_slot.meeting_url), '') !~* '^https?://' then
    raise exception 'O link da videoaula deste horario e invalido. Avise o professor.';
  end if;

  target_class_number := target_slot.class_number;
  target_class_name := target_slot.class_name;
  target_meeting_url := target_slot.meeting_url;

  select
    coalesce(
      nullif(trim(p.name), ''),
      nullif(trim(u.raw_user_meta_data ->> 'name'), ''),
      u.email,
      'Aluno'
    ),
    coalesce(
      nullif(trim(p.email), ''),
      u.email,
      ''
    )
  into
    target_student_name,
    target_student_email
  from auth.users u
  left join public.profiles p
    on p.id = u.id
  where u.id = auth.uid();

  if coalesce(target_student_email, '') = '' then
    raise exception 'Seu cadastro nao possui e-mail. Atualize o perfil antes de agendar.';
  end if;

  select count(*)::integer
  into confirmed_count
  from public.makeup_class_bookings b
  where b.slot_id = target_slot.id
    and b.status = 'confirmed';

  if confirmed_count >= target_slot.capacity then
    raise exception 'A ultima vaga deste horario acabou de ser reservada. Escolha outro horario.';
  end if;

  insert into public.makeup_class_bookings (
    slot_id,
    student_id,
    class_number,
    class_name,
    student_name,
    student_email,
    meeting_url
  )
  values (
    target_slot.id,
    auth.uid(),
    target_class_number,
    target_class_name,
    target_student_name,
    target_student_email,
    target_meeting_url
  )
  returning id into inserted_booking_id;

  insert into public.makeup_class_email_notifications (
    booking_id,
    notification_type
  )
  values (
    inserted_booking_id,
    'booking_confirmation'
  );

  return jsonb_build_object(
    'ok', true,
    'booking_id', inserted_booking_id,
    'email_queued', true
  );
end;
$function$
;

CREATE OR REPLACE FUNCTION public.book_my_flexible_lesson(target_class_number integer, target_starts_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  caller_id uuid := auth.uid();
  target_credit_id uuid;
  target_week date;
  credit_row private.lesson_credits%rowtype;
  class_row public.teacher_classes%rowtype;
  class_resource_url text;
  local_start timestamp without time zone;
  capacity_limit integer;
  regular_students integer := 0;
  cancelled_regular_students integer := 0;
  replacement_students integer := 0;
  available_spots integer := 0;

  target_slot_id uuid;
  target_booking_id uuid;
  student_name text;
  student_email text;
begin
  if caller_id is null then
    raise exception 'Faça login para marcar uma aula FLEXIVEL.' using errcode = '42501';
  end if;

  if target_class_number is null or target_starts_at is null then
    raise exception 'Selecione uma aula válida.';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(caller_id::text, 0));
  if private.is_teacher_lesson_blocked((target_starts_at at time zone 'America/Sao_Paulo')::date) then
    raise exception 'Esta data está indisponível para reposições e aulas FLEXÍVEIS por ausência do professor.' using errcode = '22023';
  end if;
  if not private.is_flexible_student(caller_id) or not exists (
    select 1 from public.profiles where id=caller_id and enrolled and not archived
  ) then raise exception 'Modalidade FLEXIVEL não autorizada.' using errcode='42501'; end if;
  target_week := date_trunc('week', target_starts_at at time zone 'America/Sao_Paulo')::date;
  if exists(select 1 from public.makeup_class_bookings where student_id=caller_id
    and booking_kind='flexible' and booking_week=target_week and status='confirmed') then
    raise exception 'Você já reservou uma aula nesta semana.';
  end if;
  -- Use the same class row lock as the replacement RPC; recheck the shared seat pool.
  perform 1 from public.teacher_classes where class_number=target_class_number for update;
  if not exists(select 1 from private.flexible_occurrences() o
    where o.class_number=target_class_number and o.starts_at=target_starts_at) then
    raise exception 'Esta aula não possui vagas disponíveis ou está fora do prazo de reserva.';
  end if;
  target_credit_id := private.flexible_credit_for_date(caller_id,
    (target_starts_at at time zone 'America/Sao_Paulo')::date);
  select credit.*
  into credit_row
  from private.lesson_credits credit
  join public.monthly_tuition tuition
    on tuition.id = credit.tuition_id
  where credit.id = target_credit_id
    and credit.student_id = caller_id
    and credit.revoked_at is null
    and (
      credit.credit_origin = 'manual_grant'
      or tuition.payment_date is not null
      or coalesce(tuition.is_exempt, false) = true
    )
  for update of credit;

  if not found then
    raise exception 'Crédito disponível não encontrado.';
  end if;

  if credit_row.status <> 'available' then
    raise exception 'Este crédito não está disponível para aula FLEXIVEL.';
  end if;

  select class.*
  into class_row
  from public.teacher_classes class
  where class.class_number = target_class_number
    and class.is_active = true
    and class.class_type in ('quintet','individual')
  for update;

  if not found then
    raise exception 'A turma selecionada não está disponível para aula FLEXIVEL.';
  end if;

  if exists (
    select 1
    from public.class_students membership
    where membership.user_id = caller_id
      and membership.class_number = target_class_number
  ) then
    raise exception 'Escolha outra turma para a aula FLEXIVEL.';
  end if;

  if target_starts_at <= now() then
    raise exception 'Escolha uma aula futura.';
  end if;

  local_start := target_starts_at at time zone 'America/Sao_Paulo';
  if class_row.class_weekday is null
     or class_row.class_start_time is null
     or extract(isodow from local_start)::integer <> class_row.class_weekday
     or local_start::time <> class_row.class_start_time
  then
    raise exception 'O horário selecionado não corresponde à agenda atual da turma.';
  end if;

  select nullif(trim(resource.video_lesson_url), '')
  into class_resource_url
  from public.class_resources resource
  where resource.class_number = target_class_number;

  if coalesce(class_resource_url, '') !~* '^https?://' then
    raise exception 'A turma selecionada ainda não possui um link de aula válido.';
  end if;

  if exists (
    select 1
    from private.lesson_credits own_credit
    left join public.makeup_class_bookings own_booking
      on own_booking.id = own_credit.makeup_booking_id
    left join public.makeup_class_slots own_slot
      on own_slot.id = own_booking.slot_id
    where own_credit.student_id = caller_id
      and own_credit.revoked_at is null
      and own_credit.id <> credit_row.id
      and (
        (own_credit.status = 'scheduled' and own_credit.regular_starts_at = target_starts_at)
        or
        (own_credit.status = 'used' and own_booking.status = 'confirmed' and own_slot.starts_at = target_starts_at)
      )
  ) then
    raise exception 'Você já possui outra aula confirmada neste mesmo horário.';
  end if;

  if exists (
    select 1
    from public.makeup_class_bookings caller_booking
    join public.makeup_class_slots caller_slot
      on caller_slot.id = caller_booking.slot_id
    where caller_booking.student_id = caller_id
      and caller_booking.status = 'confirmed'
      and caller_slot.is_active = true
      and caller_slot.starts_at = target_starts_at
  ) then
    raise exception 'Você já possui uma aula FLEXIVEL confirmada neste horário.';
  end if;

  capacity_limit := private.get_class_operational_capacity(target_class_number);
  if capacity_limit is null then
    raise exception 'Não foi possível determinar a capacidade desta turma.';
  end if;

  select count(membership.id) filter (
    where membership.invite_id is not null
       or (
         membership.user_id is not null
         and coalesce(profile.enrolled, false) = true
         and coalesce(profile.archived, false) = false
       )
  )::integer
  into regular_students
  from public.class_students membership
  left join public.profiles profile
    on profile.id = membership.user_id
  where membership.class_number = target_class_number;

  select count(*)::integer
  into cancelled_regular_students
  from private.student_regular_lesson_cancellations cancellation
  where cancellation.class_number = target_class_number
    and cancellation.lesson_date = (target_starts_at at time zone 'America/Sao_Paulo')::date
    and exists (
      select 1
      from public.class_students current_membership
      where current_membership.user_id = cancellation.student_id
        and current_membership.class_number = target_class_number
    );

  select count(*)::integer
  into replacement_students
  from public.makeup_class_bookings booking
  join public.makeup_class_slots slot
    on slot.id = booking.slot_id
  where booking.status = 'confirmed'
    and slot.is_active = true
    and booking.class_number = target_class_number
    and slot.starts_at = target_starts_at;

  available_spots := capacity_limit
    - (regular_students - cancelled_regular_students + replacement_students);
  if available_spots <= 0 then
    raise exception 'Esta turma não possui vaga disponível para aula FLEXIVEL. Escolha outra turma.';
  end if;

  select slot.id
  into target_slot_id
  from public.makeup_class_slots slot
  where slot.class_number = target_class_number
    and slot.starts_at = target_starts_at
    and slot.is_active = true
  for update;

  if target_slot_id is null then
    begin
      insert into public.makeup_class_slots (
        class_number,
        class_name,
        meeting_url,
        starts_at,
        ends_at,
        capacity,
        notes,
        is_active,
        created_by,
        is_auto_generated
      ) values (
        target_class_number,
        class_row.class_name,
        class_resource_url,
        target_starts_at,
        target_starts_at + interval '1 hour',
        capacity_limit,
        'Reserva FLEXIVEL',
        true,
        null,
        false
      )
      returning id into target_slot_id;
    exception when unique_violation then
      select slot.id
      into target_slot_id
      from public.makeup_class_slots slot
      where slot.class_number = target_class_number
        and slot.starts_at = target_starts_at
        and slot.is_active = true
      for update;
    end;
  end if;

  select
    coalesce(nullif(trim(profile.name), ''), nullif(trim(user_account.raw_user_meta_data ->> 'name'), ''), user_account.email, 'Aluno'),
    coalesce(user_account.email, '')
  into student_name, student_email
  from auth.users user_account
  left join public.profiles profile
    on profile.id = user_account.id
  where user_account.id = caller_id;

  if coalesce(student_email, '') = '' then
    raise exception 'Seu cadastro não possui e-mail. Atualize o perfil antes de marcar a aula FLEXIVEL.';
  end if;

  insert into public.makeup_class_bookings (
    slot_id,
    student_id,
    class_number,
    class_name,
    student_name,
    student_email,
    meeting_url,
    booking_kind,
    booking_week
  ) values (
    target_slot_id,
    caller_id,
    target_class_number,
    class_row.class_name,
    student_name,
    student_email,
    class_resource_url,
    'flexible',
    target_week
  )
  returning id into target_booking_id;

  update private.lesson_credits credit
  set
    status = 'used',
    makeup_booking_id = target_booking_id,
    used_at = now()
  where credit.id = credit_row.id;

  insert into public.makeup_class_email_notifications (booking_id, notification_type)
  values (target_booking_id, 'booking_confirmation')
  on conflict (booking_id, notification_type) do nothing;

  return jsonb_build_object(
    'ok', true,
    'credit_id', credit_row.id,
    'booking_id', target_booking_id,
    'class_number', target_class_number,
    'starts_at', target_starts_at
  );
end;
$function$
;

CREATE OR REPLACE FUNCTION public.create_makeup_class_slot__mfa_inner(target_class_number integer, target_date date, target_start_time time without time zone, target_end_time time without time zone, target_capacity integer DEFAULT 1, target_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  target_starts_at timestamptz;
  target_ends_at timestamptz;
  target_class_name text;
  target_meeting_url text;
  inserted_id uuid;
begin
  if not public.is_teacher_admin() then
    raise exception 'Acesso negado: usuario nao cadastrado como professor.';
  end if;

  if target_date is null
    or target_start_time is null
    or target_end_time is null
  then
    raise exception 'Informe a data, o inicio e o termino.';
  end if;

  if target_class_number is null then
    raise exception 'Escolha a turma deste horario.';
  end if;
  if private.is_teacher_lesson_blocked(target_date) then
    raise exception 'Esta data está indisponível para reposições e aulas FLEXÍVEIS por ausência do professor.' using errcode = '22023';
  end if;

  select
    coalesce(
      nullif(trim(tc.class_name), ''),
      'Turma ' || tc.class_number
    ),
    coalesce(
      nullif(trim(cr.video_lesson_url), ''),
      ''
    )
  into
    target_class_name,
    target_meeting_url
  from public.teacher_classes tc
  left join public.class_resources cr
    on cr.class_number = tc.class_number
  where tc.class_number = target_class_number
    and tc.is_active = true;

  if target_class_name is null then
    raise exception 'Turma nao encontrada ou inativa.';
  end if;

  if target_meeting_url = '' then
    raise exception 'Cadastre o link da videoaula desta turma antes de publicar o horario.';
  end if;

  if target_meeting_url !~* '^https?://' then
    raise exception 'O link da videoaula desta turma e invalido.';
  end if;

  if target_end_time <= target_start_time then
    raise exception 'O termino precisa ser depois do inicio.';
  end if;

  if target_capacity is null
    or target_capacity < 1
    or target_capacity > 50
  then
    raise exception 'A quantidade de vagas deve estar entre 1 e 50.';
  end if;

  target_starts_at :=
    (target_date + target_start_time)
    at time zone 'America/Sao_Paulo';

  target_ends_at :=
    (target_date + target_end_time)
    at time zone 'America/Sao_Paulo';

  if target_starts_at <= now() then
    raise exception 'Publique somente horarios futuros.';
  end if;

  insert into public.makeup_class_slots (
    class_number,
    class_name,
    meeting_url,
    starts_at,
    ends_at,
    capacity,
    notes,
    created_by
  )
  values (
    target_class_number,
    target_class_name,
    target_meeting_url,
    target_starts_at,
    target_ends_at,
    target_capacity,
    nullif(trim(target_notes), ''),
    auth.uid()
  )
  returning id into inserted_id;

  return jsonb_build_object(
    'ok', true,
    'id', inserted_id,
    'class_number', target_class_number,
    'class_name', target_class_name,
    'starts_at', target_starts_at,
    'ends_at', target_ends_at
  );
end;
$function$
;

CREATE OR REPLACE FUNCTION private.run_teacher_v2_auto_finalizations()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  control record;
  session_day date;
  due_class record;
  student record;
  old_status text;
  new_status text;
  snapshot_students jsonb;
  processed integer := 0;
begin
  select * into control
  from private.academic_v2_automation_control
  where singleton = true;

  if not coalesce(control.enabled, false) or control.enabled_from is null then
    return 0;
  end if;
  if not pg_catalog.pg_try_advisory_xact_lock(20261022, 4) then
    return 0;
  end if;

  for session_day in
    select ((now() at time zone 'America/Sao_Paulo')::date - days.number)::date
    from generate_series(0, 2) as days(number)
  loop
    for due_class in
      with candidates as (
        select
          class.class_number,
          class.class_name::text as class_name,
          ((session_day + class.class_start_time) at time zone 'America/Sao_Paulo') as starts_at
        from public.teacher_classes class
        where class.is_active is true
          and class.class_start_time is not null
          and class.class_weekday = extract(isodow from session_day)::smallint
          and (class.first_lesson_date is null or session_day >= class.first_lesson_date)
          and exists (
            select 1
            from public.class_students membership
            join public.profiles profile on profile.id = membership.user_id
            where membership.class_number = class.class_number
              and profile.enrolled is true and profile.archived is false
              and (membership.first_lesson_date is null
                or session_day >= membership.first_lesson_date)
          )

        union

        select
          booking.class_number, booking.class_name::text, slot.starts_at
        from public.makeup_class_bookings booking
        join public.makeup_class_slots slot on slot.id = booking.slot_id
        join public.profiles profile on profile.id = booking.student_id
        where booking.status = 'confirmed'
          and slot.is_active is true
          and profile.enrolled is true and profile.archived is false
          and (slot.starts_at at time zone 'America/Sao_Paulo')::date = session_day
      )
      select distinct candidate.class_number, candidate.class_name, candidate.starts_at
      from candidates candidate
      where not private.is_national_holiday(session_day)
        and not private.is_teacher_lesson_blocked(session_day)
        and candidate.starts_at >= control.enabled_from
        and candidate.starts_at + interval '90 minutes' <= now()
        and not exists (
          select 1 from private.academic_class_session_finalizations closed
          where closed.class_number = candidate.class_number
            and closed.starts_at = candidate.starts_at
        )
      order by candidate.starts_at, candidate.class_number
    loop
      snapshot_students := '[]'::jsonb;

      for student in
        with roster as (
          select
            'regular'::text as lesson_kind,
            membership.id as entry_id,
            profile.id as student_id,
            coalesce(nullif(btrim(profile.name), ''), 'Aluno') as student_name,
            exists (
              select 1 from private.student_regular_lesson_cancellations cancellation
              where cancellation.student_id = profile.id
                and cancellation.class_number = due_class.class_number
                and cancellation.lesson_date = session_day
            ) as is_cancelled
          from public.class_students membership
          join public.teacher_classes class
            on class.class_number = membership.class_number
          join public.profiles profile on profile.id = membership.user_id
          where class.class_number = due_class.class_number
            and class.is_active is true
            and class.class_weekday = extract(isodow from session_day)::smallint
            and ((session_day + class.class_start_time)
              at time zone 'America/Sao_Paulo') = due_class.starts_at
            and profile.enrolled is true and profile.archived is false
            and (class.first_lesson_date is null
              or session_day >= class.first_lesson_date)
            and (membership.first_lesson_date is null
              or session_day >= membership.first_lesson_date)

          union all

          select 'makeup'::text, booking.id, profile.id,
            coalesce(nullif(btrim(profile.name), ''), 'Aluno'), false
          from public.makeup_class_bookings booking
          join public.makeup_class_slots slot on slot.id = booking.slot_id
          join public.profiles profile on profile.id = booking.student_id
          where booking.class_number = due_class.class_number
            and slot.starts_at = due_class.starts_at
            and booking.status = 'confirmed'
            and slot.is_active is true
            and profile.enrolled is true and profile.archived is false
        )
        select * from roster order by student_name, student_id
      loop
        old_status := null;
        new_status := 'cancelled';

        if not student.is_cancelled then
          select occurrence.attendance_status into old_status
          from private.academic_lesson_occurrences occurrence
          where occurrence.occurrence_key = private.academic_occurrence_key(
            student.lesson_kind, student.entry_id, session_day
          );

          if old_status = 'present' then
            new_status := 'present';
          elsif exists (
            select 1 from private.academic_lesson_occurrences occurrence
            where occurrence.occurrence_key = private.academic_occurrence_key(
              student.lesson_kind, student.entry_id, session_day
            ) and (
              occurrence.presented_lesson_number is not null
              or exists (
                select 1 from private.conversation_question_practice_log practice
                where practice.occurrence_id = occurrence.id
              )
            )
          ) then
            new_status := 'present';
            perform private.sync_academic_attendance(
              student.lesson_kind, student.entry_id, session_day, new_status
            );
          else
            new_status := 'absent';
            if old_status is distinct from 'absent' then
              perform private.sync_academic_attendance(
                student.lesson_kind, student.entry_id, session_day, new_status
              );
              insert into private.academic_v2_attendance_audit (
                lesson_kind, entry_id, student_id, class_number, starts_at,
                previous_status, new_status, change_reason, action
              ) values (
                student.lesson_kind, student.entry_id, student.student_id,
                due_class.class_number, due_class.starts_at, old_status, new_status,
                'Sem apresentação, avaliação ou participação até 90 minutos após o início.',
                'automatic_absence'
              );
            end if;
          end if;
        end if;

        snapshot_students := snapshot_students || jsonb_build_array(
          jsonb_build_object(
            'entry_id', student.entry_id,
            'student_id', student.student_id,
            'student_name', student.student_name,
            'lesson_kind', student.lesson_kind,
            'attendance_status', new_status
          )
        );
      end loop;

      if jsonb_array_length(snapshot_students) > 0 then
        insert into private.academic_class_session_finalizations (
          class_number, class_name, starts_at, class_date, finalized_by
        ) values (
          due_class.class_number, due_class.class_name,
          due_class.starts_at, session_day, null
        ) on conflict (class_number, starts_at) do nothing;

        insert into private.academic_v2_closed_session_snapshots (
          class_number, class_name, starts_at, class_date, students
        ) values (
          due_class.class_number, due_class.class_name,
          due_class.starts_at, session_day, snapshot_students
        ) on conflict (class_number, starts_at) do nothing;

        processed := processed + 1;
      end if;
    end loop;
  end loop;
  return processed;
end;
$function$
;
