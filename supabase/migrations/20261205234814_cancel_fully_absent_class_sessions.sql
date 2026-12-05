
-- Reclassify only a fully absent session, never an entire calendar day.
create or replace function private.academic_session_all_absent(roster jsonb)
returns boolean
language sql immutable set search_path = ''
as $$
  select exists (
    select 1 from jsonb_array_elements(coalesce(roster, '[]'::jsonb)) student
    where student->>'attendance_status' = 'absent'
  ) and not exists (
    select 1 from jsonb_array_elements(coalesce(roster, '[]'::jsonb)) student
    where coalesce(student->>'attendance_status','scheduled') not in ('absent','cancelled','cancelled_finalized')
  );
$$;

create or replace function private.reclassify_fully_absent_session()
returns trigger
language plpgsql set search_path = ''
as $$
declare
  expected_absences integer;
  occurrence_ids uuid[];
  frequency_ids uuid[];
  booking_ids uuid[];
  reason_text constant text := 'Aula cancelada pelo professor: todos os participantes previstos receberam falta no encerramento. Regra automática de cancelamento coletivo; sem criação de créditos novos.';
begin
  if not private.academic_session_all_absent(new.students) then
    return new;
  end if;

  if exists (
    select 1 from private.academic_non_instructional_class_dates d
    where d.class_number=new.class_number and d.class_date=new.class_date
  ) then
    return new;
  end if;

  select count(*) into expected_absences
  from jsonb_array_elements(new.students) student
  where student->>'attendance_status'='absent';

  select array_agg(o.id), array_agg(distinct o.attendance_record_id)
    filter (where o.attendance_record_id is not null),
    array_agg(distinct o.source_entry_id) filter (where o.lesson_kind='makeup')
  into occurrence_ids, frequency_ids, booking_ids
  from private.academic_lesson_occurrences o
  join jsonb_array_elements(new.students) student
    on o.source_entry_id=(student->>'entry_id')::uuid
    and o.student_id=(student->>'student_id')::uuid
    and o.lesson_kind=student->>'lesson_kind'
  where o.class_number=new.class_number and o.starts_at=new.starts_at
    and student->>'attendance_status'='absent'
    and o.attendance_status='absent'
    and o.presented_lesson_number is null
    and not exists (select 1 from private.conversation_question_practice_log p where p.occurrence_id=o.id);

  -- Fail closed: do not annul any records unless the complete roster agrees.
  if coalesce(cardinality(occurrence_ids),0)<>expected_absences
    or exists (
      select 1 from private.academic_lesson_occurrences o
      where o.class_number=new.class_number and o.starts_at=new.starts_at
        and (o.attendance_status='present' or o.presented_lesson_number is not null
          or exists (select 1 from private.conversation_question_practice_log p where p.occurrence_id=o.id))
    ) then
    return new;
  end if;

  insert into private.academic_non_instructional_class_dates(class_number,class_date,reason)
  values(new.class_number,new.class_date,reason_text)
  on conflict (class_number,class_date) do nothing;
  if not found then return new; end if;

  delete from public.class_lesson_records r
  using private.academic_lesson_occurrences o
  where o.id=any(occurrence_ids)
    and r.user_id=o.student_id and r.class_number=o.class_number
    and r.class_date=new.class_date and r.lesson_code='Não compareceu'
    and not exists (
      select 1 from private.academic_lesson_occurrences other
      where other.student_id=o.student_id and other.class_number=o.class_number
        and (other.starts_at at time zone 'America/Sao_Paulo')::date=new.class_date
        and other.attendance_status='absent' and not(other.id=any(occurrence_ids))
    );

  delete from private.academic_lesson_occurrences where id=any(occurrence_ids);
  delete from public.student_frequency f
  where f.id=any(frequency_ids) and f.attendance_status='Faltou'
    and not exists(select 1 from private.academic_lesson_occurrences o where o.attendance_record_id=f.id);

  -- Existing cancellation trigger releases a previously consumed credit.
  update public.makeup_class_bookings b
  set status='cancelled',cancelled_at=now()
  where b.id=any(booking_ids) and b.status='confirmed';

  update public.makeup_class_slots s set is_active=false
  where s.class_number=new.class_number and s.starts_at=new.starts_at and s.is_active
    and not exists(select 1 from public.makeup_class_bookings b where b.slot_id=s.id and b.status='confirmed');

  select jsonb_agg(
    case when student->>'attendance_status'='absent'
      then jsonb_set(student,'{attendance_status}','"cancelled"'::jsonb)
      else student end order by position
  ) into new.students
  from jsonb_array_elements(new.students) with ordinality r(student,position);
  return new;
end;
$$;

revoke all on function private.academic_session_all_absent(jsonb) from public,anon,authenticated;
revoke all on function private.reclassify_fully_absent_session() from public,anon,authenticated;

drop trigger if exists reclassify_fully_absent_session on private.academic_v2_closed_session_snapshots;
create trigger reclassify_fully_absent_session
before insert or update of students on private.academic_v2_closed_session_snapshots
for each row execute function private.reclassify_fully_absent_session();

-- Manual closure now captures the same roster snapshot as automatic closure.
create or replace function public.finalize_teacher_lesson_session(
  target_class_number integer,target_starts_at timestamptz,target_date date
) returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  session_class_name text;
  session_count integer := 0;
  unresolved_names text[];
  snapshot_students jsonb;
begin
  if not coalesce(public.is_teacher_admin(),false) then
    raise exception 'Acesso administrativo do professor obrigatório.' using errcode='42501';
  end if;
  if target_class_number is null or target_starts_at is null or target_date is null then
    raise exception 'Turma, horário e data da aula são obrigatórios.' using errcode='22023';
  end if;
  if (target_starts_at at time zone 'America/Sao_Paulo')::date is distinct from target_date then
    raise exception 'O horário informado não pertence à data selecionada.' using errcode='22023';
  end if;
  perform pg_advisory_xact_lock(20261022,4);
  if exists(select 1 from private.academic_class_session_finalizations f
    where f.class_number=target_class_number and f.starts_at=target_starts_at) then
    return jsonb_build_object('ok',true,'already_finalized',true,'class_number',target_class_number,'starts_at',target_starts_at);
  end if;
  select count(*)::integer,min(plan.class_name),
    coalesce(array_agg(plan.student_name order by plan.student_name)
      filter(where coalesce(plan.attendance_status,'scheduled') not in ('present','absent','cancelled','cancelled_finalized')),'{}'::text[]),
    coalesce(jsonb_agg(jsonb_build_object(
      'entry_id',plan.entry_id,'student_id',plan.student_id,'student_name',plan.student_name,
      'lesson_kind',plan.lesson_kind,'attendance_status',
      case when plan.attendance_status='cancelled_finalized' then 'cancelled' else plan.attendance_status end
    ) order by plan.student_name,plan.student_id),'[]'::jsonb)
  into session_count,session_class_name,unresolved_names,snapshot_students
  from public.get_teacher_lesson_plan(target_date) plan
  where plan.class_number=target_class_number and plan.starts_at=target_starts_at;
  if session_count=0 then raise exception 'Aula não encontrada ou já finalizada.' using errcode='P0002'; end if;
  if cardinality(unresolved_names)>0 then
    raise exception 'Falta definir presença ou ausência de: %.',array_to_string(unresolved_names,', ');
  end if;
  insert into private.academic_class_session_finalizations(class_number,class_name,starts_at,class_date,finalized_by)
  values(target_class_number,coalesce(session_class_name,'Turma '||target_class_number::text),target_starts_at,target_date,auth.uid())
  on conflict(class_number,starts_at) do nothing;
  insert into private.academic_v2_closed_session_snapshots(class_number,class_name,starts_at,class_date,students)
  values(target_class_number,coalesce(session_class_name,'Turma '||target_class_number::text),target_starts_at,target_date,snapshot_students)
  on conflict(class_number,starts_at) do nothing;
  return jsonb_build_object('ok',true,'already_finalized',false,'class_number',target_class_number,
    'class_name',session_class_name,'starts_at',target_starts_at,'class_date',target_date);
end;
$$;

-- Re-evaluate a closed snapshot when a teacher explicitly corrects an absence.
create or replace function private.recheck_absent_session_after_correction()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if new.action<>'admin_correction' or new.new_status<>'absent' then return new; end if;
  update private.academic_v2_closed_session_snapshots s
  set students = (
    select jsonb_agg(
      case when student->>'attendance_status' in ('cancelled','cancelled_finalized') then student
      else jsonb_set(student,'{attendance_status}',to_jsonb(coalesce(o.attendance_status,student->>'attendance_status','scheduled'))) end
      order by position
    )
    from jsonb_array_elements(s.students) with ordinality r(student,position)
    left join private.academic_lesson_occurrences o
      on o.class_number=s.class_number and o.starts_at=s.starts_at
      and o.source_entry_id=(student->>'entry_id')::uuid
      and o.lesson_kind=student->>'lesson_kind'
  )
  where s.class_number=new.class_number and s.starts_at=new.starts_at
    and not exists(select 1 from private.academic_non_instructional_class_dates d
      where d.class_number=s.class_number and d.class_date=s.class_date);
  return new;
end;
$$;
revoke all on function private.recheck_absent_session_after_correction() from public,anon,authenticated;
drop trigger if exists recheck_absent_session_after_correction on private.academic_v2_attendance_audit;
create trigger recheck_absent_session_after_correction
after insert on private.academic_v2_attendance_audit
for each row execute function private.recheck_absent_session_after_correction();

-- Deterministic tests of the classification rule; migration rolls back on failure.
do $test$
begin
  if not private.academic_session_all_absent('[{"attendance_status":"absent"},{"attendance_status":"absent"}]')
    or not private.academic_session_all_absent('[{"attendance_status":"absent"},{"attendance_status":"cancelled"}]')
    or not private.academic_session_all_absent('[{"attendance_status":"absent"}]')
    or private.academic_session_all_absent('[{"attendance_status":"absent"},{"attendance_status":"present"}]')
    or private.academic_session_all_absent('[{"attendance_status":"absent"},{"attendance_status":"scheduled"}]')
    or private.academic_session_all_absent('[{"attendance_status":"cancelled"}]')
    or private.academic_session_all_absent('[]') then
    raise exception 'Falha nos testes de cancelamento coletivo';
  end if;
end;
$test$;
