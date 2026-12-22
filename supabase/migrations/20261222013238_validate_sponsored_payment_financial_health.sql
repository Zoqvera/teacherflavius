-- Validate consolidated responsibility payments separately from legacy same-student splits.
-- The immutable allocation and payment events are historical evidence; a subsequent
-- change to a student's financial responsibility must not invalidate a past payment.
create or replace function private.has_valid_financial_responsibility_payment(target_attempt_id uuid)
returns boolean
language sql
stable
security invoker
set search_path = ''
as $function$
  select exists (
    select 1
    from public.tuition_payment_attempts attempt
    join public.monthly_tuition primary_tuition on primary_tuition.id = attempt.tuition_id
    join private.financial_responsibility_payment_items item on item.attempt_id = attempt.id
    join public.monthly_tuition tuition on tuition.id = item.tuition_id
    where attempt.id = target_attempt_id
      and attempt.provider = 'mercado_pago'
      and nullif(btrim(attempt.provider_payment_id), '') is not null
      and attempt.status = 'approved'
      and attempt.applied_at is not null
      and attempt.reversed_at is null
      and primary_tuition.student_id = attempt.student_id
      and not exists (
        select 1 from private.mercado_pago_tuition_allocations legacy
        where legacy.attempt_id = attempt.id
      )
    group by attempt.id, attempt.amount
    having count(*) >= 2
      and count(*) filter (where item.tuition_id = attempt.tuition_id) = 1
      and count(distinct tuition.student_id) = count(*)
      and round(sum(item.allocated_amount), 2) = round(attempt.amount, 2)
      and bool_and(coalesce(
        item.reversed_at is null
        and item.allocated_amount > 0
        and tuition.reference_month = primary_tuition.reference_month
        and tuition.payment_date is not null
        and not tuition.is_exempt
        and round(tuition.amount_due, 2) = round(item.allocated_amount, 2)
        and round(tuition.amount_paid, 2) = round(item.allocated_amount, 2)
        and tuition.payment_method = attempt.payment_method
        and (
          (tuition.id = attempt.tuition_id
            and tuition.payment_provider = 'mercado_pago'
            and tuition.provider_payment_id = attempt.provider_payment_id)
          or (tuition.id <> attempt.tuition_id
            and tuition.payment_provider is null
            and tuition.provider_payment_id is null)
        )
        and exists (
          select 1 from public.monthly_tuition_events evidence
          where evidence.tuition_id = tuition.id
            and evidence.action = 'payment_recorded'
            and evidence.details ->> 'source' = 'financial_responsibility'
            and evidence.details ->> 'attempt_id' = attempt.id::text
            and evidence.details ->> 'payer_student_id' = attempt.student_id::text
            and evidence.details ->> 'provider_payment_id' = attempt.provider_payment_id
            and evidence.details ->> 'payment_method' = attempt.payment_method
            and evidence.details -> 'amount_paid' = to_jsonb(item.allocated_amount)
        ), false))
  );
$function$;

revoke all on function private.has_valid_financial_responsibility_payment(uuid)
  from public, anon, authenticated, service_role;

-- Preserve the remaining financial checks and notification behavior.
-- Fail closed if the previously deployed validation has changed.
do $migration$
declare
  original_definition text := pg_get_functiondef('private.run_payment_financial_health_check(boolean)'::regprocedure);
  old_rule text := $old$
          or (
            round(coalesce(tuition.amount_paid, 0), 2) is distinct from round(attempt.amount, 2)
            and not private.has_valid_mercado_pago_split(attempt.id)
          )
$old$;
  new_rule text := $new$
          or case
            when exists (
              select 1
              from private.financial_responsibility_payment_items item
              where item.attempt_id = attempt.id
            )
              then not private.has_valid_financial_responsibility_payment(attempt.id)
            else (
              round(coalesce(tuition.amount_paid, 0), 2) is distinct from round(attempt.amount, 2)
              and not private.has_valid_mercado_pago_split(attempt.id)
            )
          end
$new$;
begin
  if (length(original_definition) - length(replace(original_definition, old_rule, ''))) <> length(old_rule) then
    raise exception 'Expected exactly one original financial health amount rule';
  end if;
  execute replace(original_definition, old_rule, new_rule);
end;
$migration$;
