const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");

const migration = fs.readFileSync(
  path.join(__dirname, "..", "supabase/migrations/20261222013238_validate_sponsored_payment_financial_health.sql"),
  "utf8"
);
const validator = migration.split("$function$")[1];
const replacement = migration.split("$new$")[1];

test("financial health validates every sponsored payment before accepting its amount", () => {
  assert.match(replacement, /when exists\s*\(\s*select 1\s+from private\.financial_responsibility_payment_items item\s+where item\.attempt_id = attempt\.id\s*\)\s*then not private\.has_valid_financial_responsibility_payment\(attempt\.id\)/);
  assert.match(replacement, /else \([\s\S]*round\(attempt\.amount, 2\)[\s\S]*and not private\.has_valid_mercado_pago_split\(attempt\.id\)/);
  assert.match(migration, /Expected exactly one original financial health amount rule/);
});

test("the sponsored validator requires complete nonreversed allocations and exact invoice amounts", () => {
  for (const invariant of [
    "attempt.status = 'approved'",
    "attempt.applied_at is not null",
    "attempt.reversed_at is null",
    "primary_tuition.student_id = attempt.student_id",
    "from private.mercado_pago_tuition_allocations legacy",
    "count(*) >= 2",
    "count(*) filter (where item.tuition_id = attempt.tuition_id) = 1",
    "count(distinct tuition.student_id) = count(*)",
    "round(sum(item.allocated_amount), 2) = round(attempt.amount, 2)",
    "bool_and(coalesce(",
    "item.reversed_at is null",
    "item.allocated_amount > 0",
    "tuition.reference_month = primary_tuition.reference_month",
    "tuition.payment_date is not null",
    "not tuition.is_exempt",
    "round(tuition.amount_due, 2) = round(item.allocated_amount, 2)",
    "round(tuition.amount_paid, 2) = round(item.allocated_amount, 2)",
    "tuition.payment_method = attempt.payment_method",
    "tuition.payment_provider = 'mercado_pago'",
    "tuition.provider_payment_id = attempt.provider_payment_id",
    "tuition.payment_provider is null",
    "tuition.provider_payment_id is null"
  ]) {
    assert.ok(validator.includes(invariant), invariant);
  }
  assert.match(validator, /, false\)\)/);
});

test("every invoice requires historical settlement evidence, not a currently active sponsor", () => {
  for (const invariant of [
    "evidence.tuition_id = tuition.id",
    "evidence.action = 'payment_recorded'",
    "evidence.details ->> 'source' = 'financial_responsibility'",
    "evidence.details ->> 'attempt_id' = attempt.id::text",
    "evidence.details ->> 'payer_student_id' = attempt.student_id::text",
    "evidence.details ->> 'provider_payment_id' = attempt.provider_payment_id",
    "evidence.details ->> 'payment_method' = attempt.payment_method",
    "evidence.details -> 'amount_paid' = to_jsonb(item.allocated_amount)"
  ]) {
    assert.ok(validator.includes(invariant), invariant);
  }
  assert.doesNotMatch(validator, /student_financial_responsibilities/);
});

test("the validation helper adds no callable browser or service-role endpoint", () => {
  assert.match(migration, /security invoker\s+set search_path = ''/);
  assert.match(migration, /revoke all on function private\.has_valid_financial_responsibility_payment\(uuid\)\s+from public, anon, authenticated, service_role/);
});
