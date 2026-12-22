// Contract for the production hardening applied on 2026-11-04 (UTC).
// These checks prevent accidental permissive policies and missing migration files.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const { createHash } = require("node:crypto");
const path = require("node:path");

const MIGRATIONS = Object.freeze([
  "20261104013111_secure_private_billing_plan_rls.sql",
  "20261104013135_harden_private_rls_group_1_nov_2026.sql",
  "20261104013138_harden_private_rls_group_2_nov_2026.sql",
  "20261104013141_harden_private_rls_group_3_nov_2026.sql",
  "20261104013215_remove_browser_execute_grants_from_private_routines.sql",
]);


const EXPECTED_MIGRATION_SHA256 = Object.freeze({
  "20261104013111_secure_private_billing_plan_rls.sql": "ab71e00aac45b4fec4a6c1276b220c17c7c220e7fc8b8295f1b3362f89aab92f",
  "20261104013135_harden_private_rls_group_1_nov_2026.sql": "0a8104d60366a142854ae7e4b7398d7ff75ada96daf252d1556c0d2f7b8bd74a",
  "20261104013138_harden_private_rls_group_2_nov_2026.sql": "46484d5154301c9a8f3f7e9487ca165ba753d7f3008d7a9eeabaed4c81640322",
  "20261104013141_harden_private_rls_group_3_nov_2026.sql": "886c94285a5bc621b1594db8755fce2810016e47d64890fe2afc72a618a306a1",
  "20261104013215_remove_browser_execute_grants_from_private_routines.sql": "63159485bd9f37db4007ea9b31f93a53cd7b7845cedbb9281ebabbdfed981ad2"
});

const EXPECTED_TABLES = new Set([
  "academic_class_session_finalizations",
  "academic_lesson_occurrences",
  "academic_non_instructional_class_dates",
  "administrative_weekly_plans",
  "auth_account_health_runs",
  "billing_plans",
  "conversation_question_practice_log",
  "lesson_credits",
  "mercado_pago_tuition_allocations",
  "operational_data_quality_runs",
  "payment_creation_control",
  "payment_creation_control_events",
  "payment_financial_health_runs",
  "student_lesson_preparations",
  "student_policy_acceptances",
  "student_question_studies",
  "student_regular_lesson_restorations",
  "system_health_alerts",
  "system_health_monitor_config",
  "system_health_runs",
  "system_synthetic_probe_results",
  "teacher_administrative_enrollment_drafts",
  "web_push_configuration",
  "web_push_notification_deliveries",
  "web_push_subscriptions",
]);

function loadStatements() {
  return MIGRATIONS.flatMap((fileName) => {
    const migrationPath = path.join(
      __dirname, "..", "supabase", "migrations", fileName
    );
    const content = fs.readFileSync(migrationPath, "utf8");
    return content
      .replace(/^\s*--.*$/gm, "")
      .split(";")
      .map((statement) => statement.trim())
      .filter(Boolean);
  });
}

test("all 25 audited private tables have explicit RLS migrations", () => {
  const statements = loadStatements();
  const rlsStatements = statements.filter((statement) =>
    /^alter table private\./i.test(statement)
  );
  const tables = rlsStatements.map((statement) => {
    const match = statement.match(
      /^alter table private\.([a-z_]+) enable row level security$/i
    );
    assert.ok(match, "Unexpected table-altering statement");
    return match[1];
  });

  assert.equal(tables.length, EXPECTED_TABLES.size);
  assert.equal(new Set(tables).size, EXPECTED_TABLES.size);
  assert.deepEqual(new Set(tables), EXPECTED_TABLES);
});

test("the hardening grants no new browser access", () => {
  const statements = loadStatements();
  const revocations = statements.filter((statement) =>
    /^revoke execute /i.test(statement)
  );

  assert.equal(statements.length, EXPECTED_TABLES.size + 1);
  assert.deepEqual(revocations, [
    "revoke execute on all functions in schema private from public, anon, authenticated",
  ]);
  assert.ok(
    statements.every((statement) =>
      /^alter table private\.[a-z_]+ enable row level security$/i.test(statement) ||
      /^revoke execute on all functions in schema private from public, anon, authenticated$/i.test(statement)
    ),
    "Hardening must not introduce a policy, a GRANT, or a data mutation"
  );
});

test("normalized committed migration checksums remain immutable", () => {
  for (const fileName of MIGRATIONS) {
    const filePath = path.join(
      __dirname, "..", "supabase", "migrations", fileName
    );
    const sql = fs.readFileSync(filePath, "utf8");
    const digest = createHash("sha256").update(sql.trim()).digest("hex");
    assert.equal(digest, EXPECTED_MIGRATION_SHA256[fileName], fileName);
  }
});

test("comment-only checksum exception requires an independent live catalog gate", () => {
  const driftScript = fs.readFileSync(
    path.join(__dirname, "..", "scripts", "check_supabase_migration_drift.sh"),
    "utf8"
  );
  const attestation = fs.readFileSync(
    path.join(
      __dirname, "..", "scripts", "sql",
      "private_schema_security_catalog_attestation.sql"
    ),
    "utf8"
  );

  assert.match(driftScript, /verify_private_schema_hardening_catalog/);
  assert.match(driftScript, /679cbd483d1bd1b0a80062bf21b4dbac9f2eed63ac6e2187db46ccf894f7ade9/);
  assert.match(driftScript, /ab71e00aac45b4fec4a6c1276b220c17c7c220e7fc8b8295f1b3362f89aab92f/);
  assert.match(attestation, /not has_schema_privilege\('anon', 'private', 'USAGE'\)/);
  assert.match(attestation, /not has_schema_privilege\('authenticated', 'private', 'USAGE'\)/);
  assert.match(attestation, /not exists \(/);
});

const BLACKOUT_MIGRATION = "20261222013847_harden_teacher_lesson_blackout_rls.sql";

function loadBlackoutHardening() {
  return fs.readFileSync(
    path.join(__dirname, "..", "supabase", "migrations", BLACKOUT_MIGRATION),
    "utf8"
  ).replace(/^\s*--.*$/gm, "");
}

test("teacher blackout hardening enables RLS without changing schedule data", () => {
  const sql = loadBlackoutHardening();
  assert.match(sql, /alter table private\.teacher_lesson_blackouts enable row level security;/i);
  assert.match(sql, /revoke all on table private\.teacher_lesson_blackouts\s+from public, anon, authenticated, service_role;/i);
  assert.doesNotMatch(sql, /\b(?:insert into|update private\.|delete from|truncate|drop table|create policy|grant execute|force row level security)\b/i);
  assert.match(sql, /set_config\('lock_timeout', '5s', true\)/);
});

test("only internal callers may execute the three blackout routines", () => {
  const sql = loadBlackoutHardening();
  for (const signature of [
    "is_teacher_lesson_blocked\\(date\\)",
    "enforce_teacher_blackout_makeup_slot\\(\\)",
    "enforce_teacher_blackout_booking\\(\\)"
  ]) {
    assert.match(sql, new RegExp(
      "revoke all on function private\\." + signature +
      "\\s+from public, anon, authenticated, service_role;", "i"
    ));
  }
  assert.match(sql, /has_function_privilege\(permission_role\.role_name, guard\.routine_oid, 'EXECUTE'\)/);
  assert.doesNotMatch(sql, /create or replace function|alter function|drop trigger/i);
});

test("blackout hardening skips an entirely absent optional feature but rejects partial installation", () => {
  const sql = loadBlackoutHardening();
  assert.match(sql, /if blackout_table is null and date_guard is null\s+and slot_guard is null and booking_guard is null then[\s\S]*?return;/);
  assert.match(sql, /if blackout_table is null or date_guard is null\s+or slot_guard is null or booking_guard is null then\s+raise exception/);
});
