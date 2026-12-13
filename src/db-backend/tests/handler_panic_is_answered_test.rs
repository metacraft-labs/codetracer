//! Every request is answered: a client-supplied id that names nothing is
//! refused by name, and a handler that panics is answered too.
//!
//! The Debug Adapter Protocol requires a response to every request
//! (<https://microsoft.github.io/debug-adapter-protocol/overview#requests>):
//! a request that cannot be carried out is answered with `success: false`
//! and a `message`. The replay server dispatches each request on a task
//! thread. A panic inside a handler used to end that thread: the request that
//! panicked got no response at all, so its client waited out its own timeout,
//! and only *later* requests were refused (by `handle_message`'s dead-channel
//! arm). `scopes` with a `frameId` no call has was one way to get there: the
//! handler `expect()`ed the frame to exist.
//!
//! The contract these tests hold the shipping `replay-server` to:
//!
//! * a request carrying an id that names nothing (a frame, a call key) is
//!   refused with a message that names the id, and the session goes on
//!   serving as before;
//! * a request that succeeds is answered exactly once even when it has
//!   nothing to return, including the ones whose outcome travels in events
//!   (the moves, the tracepoint commands, the call-trace expansions);
//! * a request whose handler panics is answered `success: false` with a
//!   message naming the command, its `seq` and the panic. The panic may have
//!   left the thread's session half-changed, so the thread refuses every later
//!   request by name until a `launch` loads the trace again, after which it
//!   serves exactly as it did before the panic;
//! * that reload keeps what the client had set on the thread: its
//!   breakpoints and watchpoints on the `stable` thread, its tracepoints
//!   (and which of them it switched off) on the `tracepoint` thread. The
//!   client still shows them, so a `continue` after the reload must stop
//!   where it stopped before the panic. The same holds for the other reload,
//!   the one of a `launch` that carries a `restoreLocation`, which reloads
//!   every thread;
//! * a `launch` whose setup panics reports the failure with the
//!   `ct/launch-failed` event, as a failed launch does, and the requests after
//!   it are answered rather than left waiting.
//!
//! # The panic path
//!
//! Every panic a client could provoke with a bad argument is now refused
//! before it happens, so no real request is guaranteed to panic. The panic
//! tests therefore set `CODETRACER_REPLAY_SERVER_TEST_PANIC_ON_COMMAND`, which
//! makes the shipping binary panic inside the handler run of the command it
//! names (`dap_server::TEST_PANIC_ON_COMMAND_ENV`). The panic is raised under
//! the same `catch_unwind` the real handlers run under, so it exercises the
//! code path a defect in any handler would take. Without that variable the
//! binary never panics on purpose, which `named_refusals_*` relies on.
//!
//! One real panic is still there, and
//! `a_relaunch_after_a_tracepoint_panic_restores_the_tracepoints` uses it, as
//! a client would meet it: a tracepoint expression that divides an integer by
//! zero (`log(1 / 0)`) panics the `ct/run-tracepoints` sweep in the
//! tracepoint interpreter's `operator_div`. That test says what to arm
//! instead once the interpreter refuses it by name.
//!
//! # No mocks
//!
//! The server is the `replay-server` binary this crate builds, spoken to over
//! stdio by the shipping `ct-dap-client`, and the trace is the committed
//! materialized fixture
//! `tests/fixtures/stylus-fund-trace/stylus_fund_tracking_demo.ct`, so this
//! runs on any host. Its entry stop has a non-empty call stack, which is what
//! makes "answers exactly as before" a comparison of something.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::path::PathBuf;
use std::time::{Duration, Instant};

use ct_dap_client::client::DapStdioClient;
use ct_dap_client::protocol::{DapMessage, Event, Response};
use ct_dap_client::types::launch::LaunchRequestArguments;
use serde_json::json;

/// The variable that makes the binary panic on purpose in one command's
/// handler. Spelled out rather than imported so a rename on the server side
/// fails here by name instead of silently disarming the panic tests.
const TEST_PANIC_ON_COMMAND_ENV: &str = "CODETRACER_REPLAY_SERVER_TEST_PANIC_ON_COMMAND";

/// A frame id / call key no call in the fixture has: the fixture records a
/// few hundred calls at most.
const UNKNOWN_ID: i64 = 987_654_321;

/// How long an answer may take. A refusal or a panic answers at once; the
/// bound only has to be far below the 20-120 s client timeouts a missing
/// answer used to run into, and far above scheduling noise.
const ANSWER_BUDGET: Duration = Duration::from_secs(15);

fn fixture() -> PathBuf {
    let trace =
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/stylus-fund-trace/stylus_fund_tracking_demo.ct");
    assert!(trace.is_file(), "the committed fixture {} is missing", trace.display());
    trace
}

fn launch_args() -> LaunchRequestArguments {
    LaunchRequestArguments {
        trace_folder: Some(fixture()),
        ..Default::default()
    }
}

/// A `replay-server` over stdio, with a scratch `CODETRACER_HOME` (kept alive
/// by the returned guard) and, when `panic_on` names a command, the test
/// panic armed for it.
fn spawn(panic_on: Option<&str>) -> (DapStdioClient, tempfile::TempDir) {
    let home = tempfile::tempdir().expect("scratch CODETRACER_HOME");
    let home_str = home.path().to_string_lossy().to_string();
    let mut envs: Vec<(&str, &str)> = vec![("CODETRACER_HOME", home_str.as_str())];
    if let Some(command) = panic_on {
        envs.push((TEST_PANIC_ON_COMMAND_ENV, command));
    }
    let mut client = DapStdioClient::spawn_with_envs(&PathBuf::from(env!("CARGO_BIN_EXE_replay-server")), &envs)
        .expect("spawn replay-server");
    client.initialize().expect("initialize");
    (client, home)
}

/// `spawn`, then launch the fixture and wait for the entry stop.
fn launched(panic_on: Option<&str>) -> (DapStdioClient, tempfile::TempDir) {
    let (mut client, home) = spawn(panic_on);
    client.launch(launch_args()).expect("launch");
    client.configuration_done().expect("configurationDone");
    client
        .wait_for_stopped(Duration::from_secs(120))
        .expect("the launch stops at the entry");
    (client, home)
}

/// How long a relaunch may take to load the fixture again and stop at its
/// entry (the bound `launched` gives the first launch).
const RELAUNCH_BUDGET: Duration = Duration::from_secs(120);

/// `launch_args`, as the JSON a `launch` request carries.
fn relaunch_args() -> serde_json::Value {
    serde_json::to_value(launch_args()).expect("launch arguments serialize")
}

/// Send a `launch` again, after `configurationDone`, and wait for its answer
/// and for the `stopped` of the `stable` thread's reload, in whichever order
/// they come.
///
/// After `configurationDone` the server forwards a `launch` to the stable
/// thread before it answers it (`handle_message`), so a quick reload's
/// `stopped` can come before the answer. `DapStdioClient::launch` reads up
/// to the answer and drops what comes before it, and a `wait_for_stopped`
/// after it then waits out its timeout for a `stopped` that already came.
fn relaunch_and_stop(client: &mut DapStdioClient, arguments: serde_json::Value, what: &str) {
    let seq = client
        .send_request("launch", arguments)
        .unwrap_or_else(|e| panic!("send {what}: {e}"));
    let deadline = Instant::now() + RELAUNCH_BUDGET;
    let (mut answered, mut stopped) = (false, false);
    while !(answered && stopped) {
        let now = Instant::now();
        assert!(
            now < deadline,
            "{what}: no {} within {RELAUNCH_BUDGET:?}; server stderr:\n{}",
            if answered { "`stopped`" } else { "answer" },
            client.recent_stderr(40).join("\n")
        );
        match client.recv_message(deadline - now) {
            Ok(DapMessage::Response(r)) if r.request_seq == seq => {
                assert!(r.success, "{what} must be accepted: {:?}", r.message);
                answered = true;
            }
            Ok(DapMessage::Event(e)) if e.event == "stopped" => stopped = true,
            Ok(DapMessage::Event(e)) if e.event == "ct/launch-failed" => {
                panic!("{what} failed: {}", e.body)
            }
            Ok(_) => {}
            Err(e) => panic!("{what}: {e}; server stderr:\n{}", client.recent_stderr(40).join("\n")),
        }
    }
}

/// Read until the response to `seq` arrives, or fail after `ANSWER_BUDGET`.
fn response_to(client: &mut DapStdioClient, seq: i64, what: &str) -> Response {
    let deadline = Instant::now() + ANSWER_BUDGET;
    loop {
        let now = Instant::now();
        if now >= deadline {
            panic!(
                "no response to {what} (seq {seq}) within {ANSWER_BUDGET:?}; server stderr:\n{}",
                client.recent_stderr(40).join("\n")
            );
        }
        match client.recv_message(deadline - now) {
            Ok(DapMessage::Response(r)) if r.request_seq == seq => return r,
            Ok(_) => {}
            Err(e) => panic!(
                "no response to {what} (seq {seq}): {e}; server stderr:\n{}",
                client.recent_stderr(40).join("\n")
            ),
        }
    }
}

/// Send `command` and wait for its response.
fn ask(client: &mut DapStdioClient, command: &str, arguments: serde_json::Value, what: &str) -> Response {
    let seq = client
        .send_request(command, arguments)
        .unwrap_or_else(|e| panic!("send {command}: {e}"));
    response_to(client, seq, what)
}

/// `stackTrace` and `threads`, which the stable task thread serves: what the
/// session answers, to compare before and after.
fn control_answers(client: &mut DapStdioClient, when: &str) -> Vec<Response> {
    let answers = vec![
        ask(
            client,
            "stackTrace",
            json!({ "threadId": 1 }),
            &format!("`stackTrace` {when}"),
        ),
        ask(client, "threads", json!({}), &format!("`threads` {when}")),
    ];
    for answer in &answers {
        assert!(answer.success, "{} {when} failed: {:?}", answer.command, answer.message);
    }
    assert!(
        answers[0].body["stackFrames"].as_array().is_some_and(|f| !f.is_empty()),
        "the fixture's session reports no stack frames: {}",
        answers[0].body
    );
    assert!(
        answers[1].body["threads"].as_array().is_some_and(|t| !t.is_empty()),
        "the fixture's session reports no threads: {}",
        answers[1].body
    );
    answers
}

fn assert_same_answers(before: &[Response], after: &[Response], when: &str) {
    for (b, a) in before.iter().zip(after) {
        assert_eq!(
            a.body, b.body,
            "{} must answer {when} exactly as it did before",
            a.command
        );
    }
}

/// A failed answer, with its message.
fn refusal(answer: &Response, what: &str) -> String {
    assert!(
        !answer.success,
        "{what} must be refused, but succeeded: {}",
        answer.body
    );
    answer.message.clone().unwrap_or_default()
}

#[test]
fn named_refusals_for_ids_that_name_nothing_leave_the_session_serving() {
    let (mut client, _home) = launched(None);
    let before = control_answers(&mut client, "before the refusals");

    let key = UNKNOWN_ID.to_string();
    let cases = [
        (
            "scopes",
            json!({ "frameId": UNKNOWN_ID }),
            format!("no frame has frameId {UNKNOWN_ID}"),
        ),
        (
            "ct/load-asm-function",
            json!({ "path": "", "name": "", "key": key, "forceReload": false }),
            format!("no call has key {UNKNOWN_ID}"),
        ),
        (
            "ct/expand-calls",
            json!({ "callKey": key, "nonExpandedKind": 1, "count": 1 }),
            format!("no call has key {UNKNOWN_ID}"),
        ),
        (
            "ct/expand-calls",
            json!({ "callKey": "-5", "nonExpandedKind": 4, "count": 1 }),
            "no call has key -5".to_string(),
        ),
        (
            "ct/collapse-calls",
            json!({ "callKey": key, "nonExpandedKind": 1, "count": 0 }),
            format!("no call has key {UNKNOWN_ID}"),
        ),
    ];
    // Each case runs against a server of its own, and every failing case is
    // reported, so one case that panics (and poisons its thread) cannot hide
    // what the others do.
    let _ = client.disconnect();
    let mut failures: Vec<String> = Vec::new();
    for (command, arguments, expected) in cases {
        let what = format!("`{command}` {arguments}");
        let (mut client, _home) = launched(None);
        let answer = ask(&mut client, command, arguments, &what);
        let message = answer.message.clone().unwrap_or_default();
        if answer.success || !message.contains(&expected) || message.contains("panicked") {
            failures.push(format!(
                "{what} must be refused naming the id ({expected:?}), before anything panics. \
                 Got success={} {message:?}",
                answer.success
            ));
            let _ = client.disconnect();
            continue;
        }
        let after = control_answers(&mut client, &format!("after {what}"));
        for (b, a) in before.iter().zip(&after) {
            if a.body != b.body {
                failures.push(format!(
                    "{} after {what} answered differently: {} (before: {})",
                    a.command, a.body, b.body
                ));
            }
        }
        let _ = client.disconnect();
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

#[test]
fn a_handler_panic_is_answered_and_the_thread_refuses_until_relaunched() {
    let (mut client, _home) = launched(Some("scopes"));
    let before = control_answers(&mut client, "before the panic");

    // The request whose handler panics is answered, naming what panicked.
    let seq = client
        .send_request("scopes", json!({ "frameId": 0 }))
        .expect("send scopes");
    let answer = response_to(&mut client, seq, "the panicking `scopes`");
    assert_eq!(answer.command, "scopes", "the answer names the request's command");
    let message = refusal(&answer, "the panicking `scopes`");
    assert!(
        message.contains("panicked") && message.contains("scopes") && message.contains(&format!("seq {seq}")),
        "the answer must say that the handler for this command and seq panicked. Got: {message:?}"
    );

    // The session may be half-changed: every later request is refused by
    // name, and told how to recover, instead of being served from it.
    for (command, arguments) in [("stackTrace", json!({ "threadId": 1 })), ("threads", json!({}))] {
        let what = format!("`{command}` after the panic");
        let answer = ask(&mut client, command, arguments, &what);
        let message = refusal(&answer, &what);
        assert!(
            message.contains("panicked") && message.contains(&format!("seq {seq}")) && message.contains("launch"),
            "{what} must be refused naming the panic and the relaunch. Got: {message:?}"
        );
    }

    // A launch of the same trace reloads it, and the thread serves again,
    // exactly as before the panic.
    relaunch_and_stop(&mut client, relaunch_args(), "the relaunch");
    let after = control_answers(&mut client, "after the relaunch");
    assert_same_answers(&before, &after, "after the relaunch");
    let _ = client.disconnect();
}

#[test]
fn a_launch_whose_setup_panics_is_reported_and_later_requests_are_answered() {
    let (mut client, _home) = spawn(Some("launch"));
    client
        .launch(launch_args())
        .expect("the protocol-level launch response");
    client.configuration_done().expect("configurationDone");
    let failed = client
        .recv_event("ct/launch-failed", ANSWER_BUDGET)
        .unwrap_or_else(|e| {
            panic!(
                "a launch whose setup panicked must be reported with ct/launch-failed: {e}; stderr:\n{}",
                client.recent_stderr(40).join("\n")
            )
        });
    let text = failed.body["message"].as_str().unwrap_or_default().to_string();
    assert!(
        text.contains("panicked") && text.contains("launch"),
        "the launch failure must say that the launch handler panicked. Got: {text:?}"
    );

    let answer = ask(&mut client, "threads", json!({}), "`threads` after the failed launch");
    let message = refusal(&answer, "`threads` after the failed launch");
    assert!(
        message.contains("panicked"),
        "a request after a panicked launch must be refused naming the panic. Got: {message:?}"
    );
    let _ = client.disconnect();
}

/// How long to keep listening after the last answer for a second answer to
/// any request. A duplicate would be sent by the same handler call that sent
/// the first, so it follows at once; the window only has to outlast pipe and
/// scheduling latency.
const SECOND_ANSWER_WINDOW: Duration = Duration::from_secs(2);

/// One request sent by an exactly-once check, and what its answer must be.
struct Sent {
    seq: i64,
    what: String,
    command: &'static str,
    /// `None`: the request must succeed. `Some(text)`: it must be refused
    /// with a message containing `text`, and not by a panic.
    refusal: Option<&'static str>,
}

/// Everything the server sent while an exactly-once check ran: every
/// response, whichever request it answers, and every event.
#[derive(Default)]
struct Transcript {
    sent: Vec<Sent>,
    answers: Vec<Response>,
    events: Vec<Event>,
}

impl Transcript {
    /// Send one request and read until it is answered (within
    /// `ANSWER_BUDGET`), keeping every message seen on the way, an extra
    /// answer to an earlier request among them.
    fn send(
        &mut self,
        client: &mut DapStdioClient,
        command: &'static str,
        arguments: serde_json::Value,
        refusal: Option<&'static str>,
    ) {
        let what = format!("`{command}` {arguments}");
        let seq = client
            .send_request(command, arguments)
            .unwrap_or_else(|e| panic!("send {what}: {e}"));
        let deadline = Instant::now() + ANSWER_BUDGET;
        loop {
            let now = Instant::now();
            assert!(
                now < deadline,
                "no response to {what} (seq {seq}) within {ANSWER_BUDGET:?}; server stderr:\n{}",
                client.recent_stderr(40).join("\n")
            );
            match client.recv_message(deadline - now) {
                Ok(DapMessage::Response(r)) => {
                    let done = r.request_seq == seq;
                    self.answers.push(r);
                    if done {
                        break;
                    }
                }
                Ok(DapMessage::Event(e)) => self.events.push(e),
                Ok(_) => {}
                Err(e) => panic!(
                    "no response to {what} (seq {seq}): {e}; server stderr:\n{}",
                    client.recent_stderr(40).join("\n")
                ),
            }
        }
        self.sent.push(Sent {
            seq,
            what,
            command,
            refusal,
        });
    }

    /// The body of the latest event named `name`.
    fn last_event(&self, name: &str) -> serde_json::Value {
        self.events
            .iter()
            .rev()
            .find(|e| e.event == name)
            .map(|e| e.body.clone())
            .unwrap_or_else(|| panic!("no `{name}` event was sent"))
    }

    /// Read on for `SECOND_ANSWER_WINDOW` (anything still to come is a
    /// second answer), then check that every request was answered exactly
    /// once, as its case says.
    fn assert_each_answered_once(mut self, client: &mut DapStdioClient) {
        let quiet_until = Instant::now() + SECOND_ANSWER_WINDOW;
        loop {
            let now = Instant::now();
            if now >= quiet_until {
                break;
            }
            match client.recv_message(quiet_until - now) {
                Ok(DapMessage::Response(r)) => self.answers.push(r),
                Ok(_) => {}
                Err(_) => break,
            }
        }

        let mut failures: Vec<String> = Vec::new();
        for sent in &self.sent {
            let Sent {
                seq,
                what,
                command,
                refusal,
            } = sent;
            let mine: Vec<&Response> = self.answers.iter().filter(|r| r.request_seq == *seq).collect();
            if mine.len() != 1 {
                failures.push(format!(
                    "{what} (seq {seq}) was answered {} times, not once",
                    mine.len()
                ));
                continue;
            }
            let answer = mine[0];
            let message = answer.message.clone().unwrap_or_default();
            if answer.command != *command {
                failures.push(format!("{what}: the answer names `{}`", answer.command));
            }
            match refusal {
                None if !answer.success => failures.push(format!("{what} must succeed, but was refused: {message:?}")),
                Some(expected) if answer.success || !message.contains(expected) || message.contains("panicked") => {
                    failures.push(format!(
                        "{what} must be refused, naming {expected:?}. Got success={} {message:?}",
                        answer.success
                    ))
                }
                _ => {}
            }
        }
        assert!(failures.is_empty(), "{}", failures.join("\n"));
    }
}

/// `ct/expand-calls` and `ct/collapse-calls` are answered exactly once, on
/// success as well as on refusal.
///
/// Both commands change the call trace's expansion state and carry no data
/// back, and until this test they answered nothing when they succeeded: the
/// handler changed the state and returned, so a client that awaited the
/// response (the native `BackendService.send`, which blocks on it) never got
/// one. A call key that does not parse as an integer was only logged, and
/// was not answered either; an expansion kind the command does not make is
/// refused rather than answered as a success that changed nothing.
///
/// Every response the server sends is recorded, keyed by `request_seq`, and
/// the stream is read on for `SECOND_ANSWER_WINDOW` after the last one, so a
/// second answer to any request fails the test as surely as a missing one.
#[test]
fn calltrace_expand_and_collapse_are_answered_exactly_once() {
    let (mut client, _home) = launched(None);
    let mut transcript = Transcript::default();

    // Key 0 is the fixture's first call, which every recording with calls
    // has; the session's own call stack is non-empty (`control_answers`).
    let cases: [(&'static str, serde_json::Value, Option<&'static str>); 7] = [
        (
            "ct/collapse-calls",
            json!({ "callKey": "0", "nonExpandedKind": 1, "count": 0 }),
            None,
        ),
        (
            "ct/expand-calls",
            json!({ "callKey": "0", "nonExpandedKind": 1, "count": 0 }),
            None,
        ),
        (
            "ct/expand-calls",
            json!({ "callKey": "0", "nonExpandedKind": 4, "count": 1 }),
            None,
        ),
        (
            "ct/collapse-calls",
            json!({ "callKey": "not-a-key", "nonExpandedKind": 1, "count": 0 }),
            Some("not-a-key"),
        ),
        (
            "ct/expand-calls",
            json!({ "callKey": "not-a-key", "nonExpandedKind": 1, "count": 0 }),
            Some("not-a-key"),
        ),
        (
            "ct/expand-calls",
            json!({ "callKey": "", "nonExpandedKind": 1, "count": 0 }),
            Some("call key"),
        ),
        // A kind that names no expansion `ct/expand-calls` makes (`Siblings`).
        (
            "ct/expand-calls",
            json!({ "callKey": "0", "nonExpandedKind": 2, "count": 0 }),
            Some("Siblings"),
        ),
    ];
    for (command, arguments, refusal) in cases {
        transcript.send(&mut client, command, arguments, refusal);
    }
    transcript.assert_each_answered_once(&mut client);

    // The session goes on serving.
    control_answers(&mut client, "after the expansions");
    let _ = client.disconnect();
}

/// The arguments of `ct/setup-trace-session` / `ct/run-tracepoints` for the
/// tracepoints `(tracepoint_id, line, expression)`, each at `path:line`.
fn trace_session(path: &str, tracepoints: &[(u64, i64, &str)]) -> serde_json::Value {
    let tracepoints: Vec<serde_json::Value> = tracepoints
        .iter()
        .map(|(tracepoint_id, line, expression)| {
            json!({
                "tracepointId": tracepoint_id,
                "mode": 0,
                "line": (*line).max(1),
                "offset": 0,
                "name": path,
                "expression": expression,
                "lastRender": 0,
                "isDisabled": false,
                "isChanged": true,
                "results": [],
                "tracepointError": "",
            })
        })
        .collect();
    json!({
        "session": {
            "id": 1,
            "tracepoints": tracepoints,
            "found": [],
            "lastCount": 0,
            "results": {},
        },
        "stopAfter": -1,
        "withLocals": false,
    })
}

/// The arguments of `ct/setup-trace-session` / `ct/run-tracepoints` for one
/// tracepoint, `tracepoint_id`, logging at `path:line`.
fn session_with_tracepoint(path: &str, line: i64, tracepoint_id: u64) -> serde_json::Value {
    trace_session(path, &[(tracepoint_id, line, "log(1)")])
}

/// The commands that move the session or change its tracepoints are each
/// answered exactly once, after the events that report what they did.
///
/// `restart`, `ct/run-to-entry`, `ct/history-jump` and `ct/local-step-jump`
/// report the move with `stopped` / `ct/complete-move`; the tracepoint
/// commands report with `ct/updated-trace` (and `ct/run-tracepoints` with
/// `ct/tracepoint-results`). Until this test none of them answered the
/// request itself when it succeeded, so a client that awaited the response
/// (a DAP client's `restart`, which the server advertises with
/// `supportsRestartRequest`) waited out its own timeout. A tracepoint id
/// with no table panicked `ct/tracepoint-delete`; it is refused by name now.
///
/// The arguments are the ones the front ends send: the location a
/// `ct/history-jump` or `ct/local-step-jump` names is the stop `restart`
/// reported, so it is a step the fixture has.
#[test]
fn moves_and_tracepoint_commands_are_answered_exactly_once() {
    let (mut client, _home) = launched(None);
    let mut transcript = Transcript::default();

    transcript.send(&mut client, "restart", json!({}), None);
    transcript.send(&mut client, "ct/run-to-entry", json!({}), None);
    let entry = transcript.last_event("ct/complete-move")["location"].clone();
    let rr_ticks = entry["rrTicks"].as_i64().expect("the entry stop names its rrTicks");
    let path = entry["path"].as_str().unwrap_or("").to_string();
    let line = entry["line"].as_i64().unwrap_or(0);

    transcript.send(&mut client, "ct/history-jump", entry.clone(), None);
    transcript.send(
        &mut client,
        "ct/local-step-jump",
        json!({
            "path": path,
            "line": line,
            "stepCount": 0,
            "targetIteration": 0,
            "firstLoopLine": line,
            "rrTicks": rr_ticks,
            "reverse": false,
            "activeIteration": 0,
        }),
        None,
    );

    let session = session_with_tracepoint(&path, line, 0);
    transcript.send(&mut client, "ct/setup-trace-session", session.clone(), None);
    transcript.send(&mut client, "ct/run-tracepoints", session, None);
    transcript.send(&mut client, "ct/tracepoint-toggle", json!({ "id": 0 }), None);
    transcript.send(&mut client, "ct/tracepoint-toggle", json!({ "id": 0 }), None);
    transcript.send(&mut client, "ct/tracepoint-delete", json!({ "id": 0 }), None);

    // Refusals, each named and each before anything changes.
    transcript.send(
        &mut client,
        "ct/tracepoint-delete",
        json!({ "id": UNKNOWN_ID }),
        Some("no tracepoint has id 987654321"),
    );
    // A tracepoint id is a label, not a position: the largest one is as
    // good as any, and costs one table, made for it alone. It used to be
    // refused as out of range by `ct/tracepoint-toggle`, and to overflow
    // `ct/setup-trace-session`, which made a table for every smaller id.
    transcript.send(
        &mut client,
        "ct/setup-trace-session",
        session_with_tracepoint(&path, line, u64::MAX),
        None,
    );
    transcript.send(&mut client, "ct/tracepoint-toggle", json!({ "id": u64::MAX }), None);
    transcript.send(&mut client, "ct/history-jump", json!({ "rrTicks": -5 }), Some("-5"));
    // `ct/run-tracepoints` reported its results before it answered.
    transcript.last_event("ct/tracepoint-results");
    transcript.assert_each_answered_once(&mut client);

    // The session goes on serving.
    control_answers(&mut client, "after the moves and the tracepoint commands");
    let _ = client.disconnect();
}

/// How long a move (`continue`, `ct/run-to-entry`) may take over the
/// fixture's fourteen steps: a move is work, not a refusal, so it gets more
/// room than `ANSWER_BUDGET`.
const MOVE_BUDGET: Duration = Duration::from_secs(60);

/// The line of the fixture's `fund` that stores `new_fund` (its step 9):
/// where the breakpoint goes.
const BREAKPOINT_LINE: i64 = 60;

/// A variable the fixture's host call writes: `0` where it is first seen,
/// another value at step 8, on a line before `BREAKPOINT_LINE` is reached.
/// The watchpoint watches it.
const WATCHED: &str = "root";

/// Where a move came to rest, as its `ct/complete-move` event reports it.
#[derive(Debug, Clone, PartialEq)]
struct Stop {
    path: String,
    line: i64,
    rr_ticks: i64,
}

/// Send a move and wait for its answer. Where it came to rest is the
/// `location` of the last `ct/complete-move` sent before that answer: a move
/// answers after the events that report it (`Handler::step`).
fn move_to_location(
    client: &mut DapStdioClient,
    command: &str,
    arguments: serde_json::Value,
    what: &str,
) -> serde_json::Value {
    let seq = client
        .send_request(command, arguments)
        .unwrap_or_else(|e| panic!("send {what}: {e}"));
    let deadline = Instant::now() + MOVE_BUDGET;
    let mut location: Option<serde_json::Value> = None;
    loop {
        let now = Instant::now();
        assert!(
            now < deadline,
            "no response to {what} (seq {seq}) within {MOVE_BUDGET:?}; server stderr:\n{}",
            client.recent_stderr(40).join("\n")
        );
        match client.recv_message(deadline - now) {
            Ok(DapMessage::Event(e)) if e.event == "ct/complete-move" => location = Some(e.body["location"].clone()),
            Ok(DapMessage::Response(r)) if r.request_seq == seq => {
                assert!(r.success, "{what} must succeed, but was refused: {:?}", r.message);
                return location.unwrap_or_else(|| {
                    panic!("{what} was answered without a `ct/complete-move` saying where it stopped")
                });
            }
            Ok(_) => {}
            Err(e) => panic!(
                "no response to {what} (seq {seq}): {e}; server stderr:\n{}",
                client.recent_stderr(40).join("\n")
            ),
        }
    }
}

/// The place a comparison of stops looks at, in a `ct/complete-move`
/// `location`.
fn stop_at(location: &serde_json::Value) -> Stop {
    Stop {
        path: location["path"].as_str().unwrap_or_default().to_string(),
        line: location["line"].as_i64().unwrap_or_default(),
        rr_ticks: location["rrTicks"].as_i64().unwrap_or_default(),
    }
}

/// [`move_to_location`], as the place a comparison of stops looks at.
fn move_and_stop(client: &mut DapStdioClient, command: &str, arguments: serde_json::Value, what: &str) -> Stop {
    stop_at(&move_to_location(client, command, arguments, what))
}

/// `continue` the session's thread, and return where it stopped.
fn continue_to_stop(client: &mut DapStdioClient, what: &str) -> Stop {
    move_and_stop(client, "continue", json!({ "threadId": 1 }), what)
}

/// Send `command`; it must succeed. Its answer.
fn served(client: &mut DapStdioClient, command: &str, arguments: serde_json::Value, what: &str) -> Response {
    let answer = ask(client, command, arguments, what);
    assert!(
        answer.success,
        "{what} must succeed, but was refused: {:?}",
        answer.message
    );
    answer
}

/// Set a breakpoint at `path:BREAKPOINT_LINE` and a watchpoint on `WATCHED`,
/// as a client does (`setBreakpoints`, `setDataBreakpoints`), and check that
/// the server took both: a breakpoint or a watchpoint it refused would make
/// every comparison of stops after it prove nothing.
fn set_breakpoint_and_watchpoint(client: &mut DapStdioClient, path: &str) {
    let answer = served(
        client,
        "setBreakpoints",
        json!({ "source": { "path": path }, "breakpoints": [{ "line": BREAKPOINT_LINE }] }),
        "`setBreakpoints`",
    );
    assert_eq!(
        answer.body["breakpoints"][0]["verified"],
        json!(true),
        "the breakpoint at {path}:{BREAKPOINT_LINE} must be verified: {}",
        answer.body
    );
    let answer = served(
        client,
        "setDataBreakpoints",
        json!({ "breakpoints": [{ "dataId": WATCHED, "accessType": "write" }] }),
        "`setDataBreakpoints`",
    );
    assert_eq!(
        answer.body["breakpoints"][0]["verified"],
        json!(true),
        "the watchpoint on `{WATCHED}` must be verified: {}",
        answer.body
    );
}

/// From the entry, the two stops the breakpoint and the watchpoint make: the
/// first `continue` stops where `WATCHED` changes, the second on the
/// breakpoint. Checked, because a comparison of stops tells a lost
/// watchpoint from a lost breakpoint only if each makes a stop of its own.
fn stops_from_the_entry(client: &mut DapStdioClient, when: &str) -> (Stop, Stop) {
    let watch_stop = continue_to_stop(client, &format!("the first `continue` {when}"));
    let break_stop = continue_to_stop(client, &format!("the second `continue` {when}"));
    assert!(
        watch_stop.line != BREAKPOINT_LINE && break_stop.line == BREAKPOINT_LINE,
        "{when}, the first `continue` must stop where `{WATCHED}` changes, before line {BREAKPOINT_LINE}, \
         and the second on the breakpoint at line {BREAKPOINT_LINE}. Stops: {watch_stop:?}, {break_stop:?}"
    );
    (watch_stop, break_stop)
}

/// `ct/update-table` arguments for the first rows of a table: the global
/// event log (`tracepoint: None`) or the results of one tracepoint.
fn table_rows(tracepoint: Option<u64>) -> serde_json::Value {
    use db_backend::task::{EVENT_KINDS_COUNT, SearchValue, TableArgs, UpdateTableArgs};
    serde_json::to_value(UpdateTableArgs {
        table_args: TableArgs {
            columns: vec![],
            draw: 1,
            length: 1_000,
            order: vec![],
            search: SearchValue {
                value: String::new(),
                regex: false,
            },
            start: 0,
        },
        selected_kinds: [true; EVENT_KINDS_COUNT],
        is_trace: tracepoint.is_some(),
        event_slot: tracepoint.map_or(0, |id| usize::try_from(id).expect("a tracepoint id the test chose")),
    })
    .expect("ct/update-table arguments serialize")
}

/// What the `tracepoint` thread serves of the tracepoints `ids`: the global
/// event log, then each tracepoint's own results, as `(what, answer body)`.
/// `when` only names the requests in a failure.
fn tracepoint_tables(client: &mut DapStdioClient, ids: &[u64], when: &str) -> Vec<(String, serde_json::Value)> {
    std::iter::once(None)
        .chain(ids.iter().copied().map(Some))
        .map(|tracepoint| {
            let what = match tracepoint {
                None => "the event log".to_string(),
                Some(id) => format!("the results of tracepoint {id}"),
            };
            let body = served(
                client,
                "ct/update-table",
                table_rows(tracepoint),
                &format!("`ct/update-table` for {what} {when}"),
            )
            .body;
            (what, body)
        })
        .collect()
}

/// The client's tracepoints, `(id, line, expression)`: 7 logs `pari` on the
/// line `fund` reads it, 8 logs on the breakpoint's line (and is switched off
/// before it runs, by `run_the_tracepoints`).
const TRACEPOINTS: [(u64, i64, &str); 2] = [(7, 59, "log(pari)"), (8, BREAKPOINT_LINE, "log(1)")];

/// Set up `TRACEPOINTS` at `path`, switch tracepoint 8 off and run them, as
/// a client does, and return what the `tracepoint` thread then serves (see
/// `tracepoint_tables`). Checked: both tracepoints log, and the event log
/// holds tracepoint 7's rows and not those of tracepoint 8, so a comparison
/// with these tables tells a lost tracepoint, lost results and a lost
/// switching off apart.
fn run_the_tracepoints(client: &mut DapStdioClient, path: &str) -> Vec<(String, serde_json::Value)> {
    let session = trace_session(path, &TRACEPOINTS);
    served(
        client,
        "ct/setup-trace-session",
        session.clone(),
        "`ct/setup-trace-session`",
    );
    served(
        client,
        "ct/tracepoint-toggle",
        json!({ "id": 8 }),
        "`ct/tracepoint-toggle` of 8",
    );
    served(client, "ct/run-tracepoints", session, "`ct/run-tracepoints`");
    let tables = tracepoint_tables(client, &[7, 8], "after the run");
    let (log, seven, eight) = (
        row_count(&tables[0].1),
        row_count(&tables[1].1),
        row_count(&tables[2].1),
    );
    assert!(
        seven > 0 && eight > 0 && log == seven,
        "both tracepoints must log, and the event log must hold tracepoint 7's rows and not the rows of \
         tracepoint 8, which is switched off (event log {log}, tracepoint 7 {seven}, tracepoint 8 {eight}); \
         otherwise a comparison with these tables proves nothing"
    );
    tables
}

/// Check that the `tracepoint` thread serves the event log and the results
/// of tracepoints 7 and 8 exactly as it did `before` (`run_the_tracepoints`).
fn assert_same_tables(client: &mut DapStdioClient, before: &[(String, serde_json::Value)], when: &str) {
    let after = tracepoint_tables(client, &[7, 8], when);
    for ((what, before), (_, after)) in before.iter().zip(&after) {
        assert_eq!(
            after, before,
            "{when}, {what} must be served exactly as before: the reload must restore the client's \
             tracepoints, their results, and the switching off of tracepoint 8"
        );
    }
}

/// The rows a `ct/update-table` answer holds.
fn row_count(body: &serde_json::Value) -> usize {
    body["tableUpdate"]["data"]["data"].as_array().map_or(0, Vec::len)
}

/// A handler panic on the `stable` thread, then the relaunch the refusals
/// ask for: the reload must keep the client's breakpoint and watchpoint, so
/// each `continue` stops where it stopped before the panic.
///
/// The client set them once and still shows them; nothing tells it the
/// reload dropped them, and a DAP client sends its breakpoints at
/// configuration time, not after every `launch`. Until the reload re-applied
/// them, the relaunched thread had none, and the first `continue` ran to the
/// end of the trace past a breakpoint the client still showed.
#[test]
fn a_relaunch_after_a_panic_keeps_the_clients_breakpoints_and_watchpoints() {
    let (mut client, _home) = launched(Some("scopes"));
    let entry = move_and_stop(&mut client, "ct/run-to-entry", json!({}), "`ct/run-to-entry`");
    set_breakpoint_and_watchpoint(&mut client, &entry.path);
    let (watch_stop, break_stop) = stops_from_the_entry(&mut client, "before the panic");

    let answer = ask(&mut client, "scopes", json!({ "frameId": 0 }), "the panicking `scopes`");
    let message = refusal(&answer, "the panicking `scopes`");
    assert!(
        message.contains("panicked"),
        "the armed `scopes` must panic and poison the stable thread. Got: {message:?}"
    );

    // The relaunch the refusals ask for reloads the stable thread, which
    // stops at the entry again.
    relaunch_and_stop(&mut client, relaunch_args(), "the relaunch");
    let entry_after = move_and_stop(
        &mut client,
        "ct/run-to-entry",
        json!({}),
        "`ct/run-to-entry` after the relaunch",
    );
    assert_eq!(
        entry_after, entry,
        "the relaunched session must start where the first did"
    );

    let first = continue_to_stop(&mut client, "the first `continue` after the relaunch");
    assert_eq!(
        first, watch_stop,
        "after the relaunch, the first `continue` must stop where `{WATCHED}` changes, as it did before \
         the panic: the reload must re-apply the client's watchpoint and breakpoint (stopping at the \
         breakpoint instead means the watchpoint was dropped; at the end of the trace, both)"
    );
    let second = continue_to_stop(&mut client, "the second `continue` after the relaunch");
    assert_eq!(
        second, break_stop,
        "after the relaunch, the second `continue` must stop on the breakpoint at line {BREAKPOINT_LINE}, \
         as it did before the panic"
    );
    let _ = client.disconnect();
}

/// A real panic, in a tracepoint's expression (`1 / 0`, an integer division
/// by zero in the tracepoint interpreter), then the relaunch: the reload of
/// the `tracepoint` thread must restore the client's tracepoints, their
/// results and which of them it switched off, and the breakpoint and
/// watchpoint the client set still stop each `continue`.
///
/// The client still lists the tracepoints with their results. Until the
/// reload restored them, the relaunched thread had none: the event log came
/// back empty and `ct/tracepoint-delete` refused an id the client showed.
#[test]
fn a_relaunch_after_a_tracepoint_panic_restores_the_tracepoints() {
    let (mut client, _home) = launched(None);
    let entry = move_and_stop(&mut client, "ct/run-to-entry", json!({}), "`ct/run-to-entry`");
    set_breakpoint_and_watchpoint(&mut client, &entry.path);
    let stops = stops_from_the_entry(&mut client, "before the panic");

    let before = run_the_tracepoints(&mut client, &entry.path);

    // The panic: the client adds a tracepoint whose expression divides by
    // zero, and runs the tracepoints again.
    let mut with_division_by_zero = TRACEPOINTS.to_vec();
    with_division_by_zero.push((9, 59, "log(1 / 0)"));
    let answer = ask(
        &mut client,
        "ct/run-tracepoints",
        trace_session(&entry.path, &with_division_by_zero),
        "`ct/run-tracepoints` with `log(1 / 0)`",
    );
    let message = refusal(&answer, "`ct/run-tracepoints` with `log(1 / 0)`");
    assert!(
        message.contains("panicked"),
        "`log(1 / 0)` must panic the sweep (an integer division by zero), poisoning the tracepoint thread. \
         If the interpreter refuses it by name now, arm {TEST_PANIC_ON_COMMAND_ENV}=ct/run-tracepoints \
         for this test instead. Got: {message:?}"
    );
    let answer = ask(
        &mut client,
        "ct/update-table",
        table_rows(None),
        "`ct/update-table` after the panic",
    );
    let message = refusal(&answer, "`ct/update-table` after the panic");
    assert!(
        message.contains("panicked"),
        "the poisoned tracepoint thread must refuse until relaunched. Got: {message:?}"
    );

    // The relaunch the refusals ask for reloads the poisoned thread. The
    // requests below queue behind it on that thread.
    client.launch(launch_args()).expect("relaunch");
    assert_same_tables(&mut client, &before, "after the relaunch");
    served(
        &mut client,
        "ct/tracepoint-delete",
        json!({ "id": 7 }),
        "`ct/tracepoint-delete` of tracepoint 7 after the relaunch",
    );

    // The breakpoint and the watchpoint stop each `continue` as before.
    let entry_after = move_and_stop(
        &mut client,
        "ct/run-to-entry",
        json!({}),
        "`ct/run-to-entry` after the relaunch",
    );
    assert_eq!(entry_after, entry, "the session must start where it did");
    assert_eq!(
        stops_from_the_entry(&mut client, "after the relaunch"),
        stops,
        "after the relaunch, each `continue` must stop where it stopped before the panic"
    );
    let _ = client.disconnect();
}

/// A launch that carries a `restoreLocation` reloads every task thread,
/// panic or not: `task_thread` takes no same-trace shortcut for it, so that
/// the location is applied. That reload must keep what the client set as
/// well: the breakpoint and the watchpoint on the `stable` thread, the
/// tracepoints (their results, and the switching off of one) on the
/// `tracepoint` thread. Until the reload re-applied them, the first
/// `continue` after it ran to the end of the trace and the event log came
/// back empty.
#[test]
fn a_relaunch_that_restores_the_location_keeps_what_the_client_set() {
    let (mut client, _home) = launched(None);
    let entry_location = move_to_location(&mut client, "ct/run-to-entry", json!({}), "`ct/run-to-entry`");
    let entry = stop_at(&entry_location);
    set_breakpoint_and_watchpoint(&mut client, &entry.path);
    let stops = stops_from_the_entry(&mut client, "before the relaunch");
    let before = run_the_tracepoints(&mut client, &entry.path);

    let relaunch = json!({
        "traceFolder": fixture().to_string_lossy(),
        "restoreLocation": entry_location,
    });
    relaunch_and_stop(&mut client, relaunch, "the relaunch with a `restoreLocation`");

    let entry_after = move_and_stop(
        &mut client,
        "ct/run-to-entry",
        json!({}),
        "`ct/run-to-entry` after the relaunch",
    );
    assert_eq!(
        entry_after, entry,
        "the relaunched session must start where the first did"
    );
    assert_eq!(
        stops_from_the_entry(&mut client, "after the relaunch"),
        stops,
        "after a relaunch that restores the location, each `continue` must stop where it stopped \
         before: the reload must re-apply the client's watchpoint and breakpoint"
    );
    assert_same_tables(&mut client, &before, "after the relaunch");
    let _ = client.disconnect();
}
