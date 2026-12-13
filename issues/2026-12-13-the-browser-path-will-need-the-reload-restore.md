# The browser path will need the reload restore once it can reload

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-13 |
| Kind        | FOLLOW-UP, Low: the browser path does not reload a session today, so it loses nothing yet |
| Observed in | codetracer `claude/dap-breakpoint-restore-ylccwk` @ `14e616c82` (by reading the code) |
| Area        | `src/db-backend/src/dap_server.rs` (`handle_message_browser`, `browser_setup_from_vfs_when_ready`), `src/db-backend/src/dap.rs` (the browser transport's message loop), `src/db-backend/src/client_settings.rs` |

## Observed

The native server keeps what the client set on each task thread
(`client_settings::ClientSettings`) and sends it again when a `launch`
replaces that thread's session (`dap_server::task_thread`). The browser path
does not run task threads: `handle_message_browser` serves every request on
one `Handler`, which `browser_setup_from_vfs_when_ready` builds once and then
keeps: on a second `launch` it returns at once, because a handler exists. So
a relaunch neither reloads nor loses anything, and a `restoreLocation` in it
is not acted on (only the first build passes `ctx.restore_location` on). A
handler panic is not caught there either: the browser transport
in `dap.rs` calls `handle_message_browser` with no `catch_unwind`, so there
is no recovery by relaunch.

## Proposed

When the browser path gains a reload (recovery after a panic, or a relaunch
that builds the handler again, for example for `restoreLocation`), give it
the same restore: note each successful request in a `ClientSettings`, and
send the kept requests to the new handler once it is built, dropping their
answers, as `reapply_client_settings` does. `ClientSettings` does not depend
on `task_thread` and can be used as it is. Test it on the browser transport
the way `src/db-backend/tests/handler_panic_is_answered_test.rs` tests the
native one.
