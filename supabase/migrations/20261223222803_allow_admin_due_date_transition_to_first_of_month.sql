alter table private.student_billing_due_date_overrides
drop constraint student_billing_due_overrides_interval_check,
add constraint student_billing_due_overrides_interval_check check (
  second_due_date = first_due_date + 30
  or (second_due_date = first_due_date + 31 and extract(day from second_due_date) = 1)
);