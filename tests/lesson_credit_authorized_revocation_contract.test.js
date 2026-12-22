const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const root = path.resolve(__dirname, "..");
const migration = fs.readFileSync(path.join(root,
  "supabase/migrations/20261222193811_recognize_teacher_authorized_credit_revocations.sql"), "utf8");
const adminScript = fs.readFileSync(path.join(root, "lesson_credit_admin.js"), "utf8");

test("administrative justification requires a current, unused, unbooked revocation", () => {
  assert.match(migration, /check \(reason_code in \('attended_original_class', 'teacher_authorized_revocation'\)\)/);
  assert.match(migration, /credit\.revoked_at is not null\s+and justified\.reason_code = 'teacher_authorized_revocation'\s+and justified\.recorded_at >= credit\.revoked_at\s+and credit\.status in \('available', 'forfeited'\)\s+and credit\.used_at is null\s+and credit\.makeup_booking_id is null\s+then 'revoked_teacher_authorized'/);
  const approved = migration.indexOf("then 'revoked_teacher_authorized'");
  for (const classification of ["revoked_confirmed_booking", "revoked_unpaid", "revoked_excess", "revoked_attended_original_class"]) {
    const prior = migration.indexOf("then '" + classification + "'");
    assert.ok(prior >= 0 && prior < approved, classification);
  }
  assert.ok(approved < migration.indexOf("then 'revoked_review'"));
  assert.match(migration, /'revoked_teacher_authorized', totals\.revoked_teacher_authorized/);
  assert.match(migration, /revoke all on private\.lesson_credit_revocation_justifications from public, anon, authenticated/);
  assert.doesNotMatch(migration, /(?:insert into|update|delete from) private\.lesson_credits/i);
});

test("the teacher dashboard displays authorized revocation without treating it as unresolved", async () => {
  const elements = Object.fromEntries(
    ["lessonCreditAudit", "lessonCreditAuditContent", "refreshCreditAuditButton"]
      .map((id) => [id, { hidden: true, disabled: false, textContent: "", innerHTML: "", addEventListener() {} }])
  );
  const Auth = {
    isConfigured: () => true,
    getSession: async () => ({ user: { id: "teacher" } }),
    getClient: () => ({
      rpc: async (name) => name === "is_teacher_admin"
        ? { data: true }
        : { data: {
          summary: { revoked_total: 1, revoked_teacher_authorized: 1, revoked_review: 0, active_excess: 0 },
          credits: [{
            student_name: "Example student",
            reference_month: "2026-12-01", credit_number: 1, original_status: "forfeited",
            revoked_at: "2026-12-22T19:00:00Z", classification: "revoked_teacher_authorized",
            revocation_justification: "<img src=x onerror=alert(1)>"
          }]
        }}
    })
  };
  vm.runInNewContext(adminScript, {
    document: { getElementById: (id) => elements[id] }, window: { Auth },
    Auth, Date, Intl, Number, String, Boolean, Object, Array, Error
  });
  for (let retry = 0; retry < 20 && !elements.lessonCreditAuditContent.innerHTML; retry++) {
    await new Promise((resolve) => setImmediate(resolve));
  }
  const html = elements.lessonCreditAuditContent.innerHTML;
  assert.match(html, /<strong>1<\/strong><span>Revogações justificadas: decisão do professor/);
  assert.match(html, /<strong>0<\/strong><span>Exigem revisão/);
  assert.match(html, /Revogação justificada: decisão administrativa do professor/);
  assert.match(html, /status-pill success/);
  assert.match(html, /&lt;img src=x onerror=alert\(1\)&gt;/);
  assert.doesNotMatch(html, /<img/);
});
