# A reload runs the client's last tracepoint run again, over the whole trace

| field       | value |
| ----------- | ----- |
| Status      | open: a decision kept open. The restore stays as it is for now (see "Decision") |
| Recorded    | 2026-12-13 |
| Kind        | OPEN DECISION, performance: a reload of the tracepoint thread costs one more sweep of the trace |
| Observed in | codetracer `claude/dap-breakpoint-restore-ylccwk` @ `14e616c82`, the change that sends what the client set again when a reload replaces a task thread's session |
| Area        | `src/db-backend/src/client_settings.rs` (`ClientSettings::note`, `sweep_only_in_the_newest_run`), `src/db-backend/src/dap_server.rs` (`reapply_client_settings`) |

## What the restore does

When a `launch` replaces a task thread's session (the relaunch after a
handler panic poisoned the thread, or any launch that carries
`restoreLocation`), the thread sends the client's kept requests to the new
session again. On the tracepoint thread these include the newest
`ct/run-tracepoints`, which makes its tracepoints' tables and fills them with
a sweep over the whole trace. An older run that the newest one covers is kept
only as the `ct/setup-trace-session` it starts with, so a reload sweeps once,
not once per run the client made.

## The cost

The sweep runs inside the relaunch, before the thread serves its next
request. On a large trace it takes as long as the client's own run took. The
client did not ask for it this time: it already holds the results, and the
answer and events of the run sent again are dropped. Only the tables it
fills are kept.

## The alternative

Send every kept run again as the `ct/setup-trace-session` it starts with
(the same arguments make the same tables), keep the toggles and deletes, and
sweep nothing. The tables would exist, switched on or off as the client left
them, but empty until the client runs its tracepoints again. The relaunch is
then fast, but the client has to know that it must run them again: see
`2026-12-13-a-reload-does-not-tell-the-client-what-it-could-not-restore.md`.

## Decision

Keep the full run for now (2026-12-13): it gives the client back exactly the
results it was showing. Revisit it when a relaunch on a large trace is
reported slow, and measure the sweep then.
