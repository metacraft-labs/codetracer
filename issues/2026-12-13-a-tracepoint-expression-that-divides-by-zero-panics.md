# A tracepoint expression that divides by zero panics the tracepoint thread

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-13 |
| Kind        | DEFECT, Medium: an expression the user types panics the thread, which serves nothing more until the client relaunches |
| Observed in | codetracer `agents` @ `5d83489f2`. `a_relaunch_after_a_tracepoint_panic_restores_the_tracepoints` (`src/db-backend/tests/handler_panic_is_answered_test.rs`, branch `claude/dap-breakpoint-restore-ylccwk`) uses it as its real panic |
| Area        | `src/db-backend/src/tracepoint_interpreter/operator_functions.rs` (`operator_div`, `operator_rem`) |

## Observed

A tracepoint whose expression is `log(1 / 0)` makes `ct/run-tracepoints`
panic with `attempt to divide by zero`: `operator_div` divides two `Int`
values (`i64`) with `i1 / i2`, unchecked. The panic net
(`run_answering_panics`) answers the request with the panic's text and
poisons the tracepoint thread, which then refuses every request until the
client relaunches.

By reading the code (not run), the same panic follows from:

- `operator_div` with `i64::MIN / -1` (`attempt to divide with overflow`);
- `operator_div` with a zero divisor in any of its `BigInt` arms;
- `operator_rem` (`i1 % i2`, and its `BigInt` arms) with a zero divisor, or
  with `i64::MIN % -1`.

`Float` division and remainder are not affected: they give an infinity or a
NaN.

## Proposed

Return the interpreter's error value instead, as these operators already do
for values they cannot combine (`Value::new(TypeKind::Error, …)` with a
message such as `division by zero`), so the run reports it for that
tracepoint and the thread keeps serving. `i64::checked_div` and
`i64::checked_rem` cover both the zero divisor and the overflow; the
`BigInt` arms need an explicit zero check.

When this is fixed, the test named above needs another real panic, or the
armed test hook (`CODETRACER_REPLAY_SERVER_TEST_PANIC_ON_COMMAND`), and its
module documentation, which names this panic, changes with it.
