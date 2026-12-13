# A reload loses client state that the restore does not cover

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-13 |
| Kind        | DEFECT, Low: after a reload the panels show state the new session does not have, until the client sets it again |
| Observed in | codetracer `claude/dap-breakpoint-restore-ylccwk` @ `14e616c82` (by reading the code) |
| Area        | `src/db-backend/src/client_settings.rs` (`ClientSettings::note`), `src/db-backend/src/dap_handler.rs`, `src/db-backend/src/event_db.rs` |

## Observed

A reload replaces a task thread's session with a fresh `Handler`. The
restore (`client_settings::ClientSettings`) sends the client's breakpoints,
watchpoints and tracepoint requests to it again. These requests also leave
state on the session, and are not sent again:

| Request | Where the state lives | After a reload |
| --- | --- | --- |
| `ct/expand-calls`, `ct/collapse-calls` | `Handler::expand_calls` and `Handler::collapse_calls` change the expansion of `Handler::calltrace` | the calltrace is back to its default expansion; the next section the client loads does not show the calls the user expanded or collapsed |
| `ct/set-active-source-view` | `Handler::set_active_source_view` stores `active_source_view_path` | no active source view, until the client sets one again |
| `ct/update-table` | `EventDb::update_table` stores the client's `selected_kinds` | the default kinds, until the next `ct/update-table`, which carries the client's kinds again |

Not lost, or lost by design:

- `ct/event-load` only fills caches (`ensure_events_loaded`,
  `ensure_marker_rows`), which the next request fills again.
- The position, when the reloaded thread is the stable one: a relaunch
  without `restoreLocation` starts it again from the entry. A client that
  wants its place back sends `restoreLocation`.

## Proposed

Keep these requests in `ClientSettings` too: `ct/expand-calls` and
`ct/collapse-calls` in order (each changes one call, and they undo each
other), and only the newest `ct/set-active-source-view` and `ct/update-table`
per trace of the session. Give each a test like the restore's own tests in
`src/db-backend/tests/handler_panic_is_answered_test.rs`.
