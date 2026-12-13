# A relaunch is forwarded before it is answered, so its stop can come first

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-13 |
| Kind        | DEFECT, Low: a race. A client that waits for the `launch` response and only then for `stopped` can lose the stop |
| Observed in | codetracer `claude/dap-breakpoint-restore-ylccwk` @ `acfe8eee1`, with the restore's code reverted: `a_handler_panic_is_answered_and_the_thread_refuses_until_relaunched` timed out after 120 s waiting for `stopped` (events received: `ct/complete-move`, `ct/listProcesses`) |
| Area        | `src/db-backend/src/dap_server.rs` (`handle_message`, its `launch` arm), `libs/ct-dap-client/src/client.rs` (`DapStdioClient::launch`, `recv_response`) |

## Observed

Once `configurationDone` has arrived, `handle_message` forwards a `launch`
to the stable task thread (`to_stable_sender.send(req.clone())`) before it
builds and sends the `launch` response. A fast reload can then send its
`stopped` event before that response. `DapStdioClient::launch` waits for the
response with `recv_response`, which logs and drops every event that comes
before it, so a caller that next calls `wait_for_stopped` never sees the
stop and times out.

The tests in `src/db-backend/tests/handler_panic_is_answered_test.rs` now
wait for the response and the `stopped` in either order
(`relaunch_and_stop`). That is the safe reading for any client.

## Proposed

In the server, send the `launch` response first and forward the request to
the stable thread after it, so a relaunch's events always follow its answer.
Optionally, have `DapStdioClient::recv_response` keep the events it reads
while it waits, for the next `wait_for_stopped`, instead of dropping them.
