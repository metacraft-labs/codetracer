# A reload does not tell the client what it could not restore

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-13 |
| Kind        | FOLLOW-UP, Low: the restore covers every request the new session accepts; this is about the ones it refuses |
| Observed in | codetracer `claude/dap-breakpoint-restore-ylccwk` @ `14e616c82` (by reading the code) |
| Area        | `src/db-backend/src/dap_server.rs` (`reapply_client_settings`, `task_thread`) |

## Observed

After a reload, `reapply_client_settings` sends the client's kept requests
(breakpoints, watchpoints, tracepoint requests) to the new session again.
Their answers go to a channel of their own and are dropped, so the client
never sees a second answer to an old `seq`. A request that the new session
refuses is only logged (`warn!`), and the restore goes on with the next one.
The client goes on showing that breakpoint or tracepoint, and nothing tells
it that the session no longer has it.

A request that panics again is not silent: the thread sends
`ct/launch-failed`, is poisoned again, and forgets that request.

## Proposed

After the restore, send one `ct/notification` (`NotificationKind::Warning`)
that names every request the new session refused, each with what it set (for
`setBreakpoints` the source path and lines, for `setDataBreakpoints` the data
ids, for the tracepoint requests the tracepoint ids) and the refusal's
message. Nothing is sent when every request was accepted.

Test it like the restore's own tests in
`src/db-backend/tests/handler_panic_is_answered_test.rs`: set a breakpoint
the reloaded session will refuse, relaunch, and expect the notification.
