//! The DAP handshake as `dap_server::handle_message` conducts it: what
//! `initialize` advertises, how the replay server numbers what it sends,
//! when an accepted `launch` reaches the stable task thread, which rename
//! list a launch ends up with, and how a request is answered once that
//! thread is gone.
//!
//! The order of the handshake is the Debug Adapter Protocol's
//! (<https://microsoft.github.io/debug-adapter-protocol/overview#initialization>):
//! the adapter answers `initialize` with its capabilities and then sends the
//! `initialized` event; the client configures (breakpoints and the like) and
//! ends with `configurationDone`. A client may send `launch` before or after
//! `configurationDone` — the specification fixes no order between the two —
//! so the replay server must start the trace exactly once in either order.
//!
//! The tests drive `handle_message` directly with a fresh [`Ctx`], the way
//! `tests/launch_trace_source_test.rs` does, and read what it sends from the
//! channel it was given. No trace is opened: the launch is only forwarded to
//! a channel standing in for the stable task thread.

use std::io::BufReader;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::thread;
use std::time::Duration;

use db_backend::dap::{self, DapClient, DapMessage, ProtocolMessage};
use db_backend::dap_server::{Ctx, handle_message};
use db_backend::transport::DapTransport;
use serde_json::{Value, json};

fn request(seq: i64, command: &str, arguments: Value) -> DapMessage {
    DapMessage::Request(dap::Request {
        base: ProtocolMessage {
            seq,
            type_: "request".to_string(),
        },
        command: command.to_string(),
        arguments,
    })
}

/// Send `message` through the protocol handler and return everything it
/// sent back, in order.
fn exchange(ctx: &mut Ctx, message: DapMessage) -> Vec<DapMessage> {
    let (sender, receiver) = channel::<DapMessage>();
    handle_message(&message, sender, ctx).expect("handle_message answers the request");
    receiver.try_iter().collect()
}

fn as_response(message: &DapMessage) -> &dap::Response {
    match message {
        DapMessage::Response(response) => response,
        other => panic!("expected a response, got {other:?}"),
    }
}

fn seq_of(message: &DapMessage) -> i64 {
    match message {
        DapMessage::Request(r) => r.base.seq,
        DapMessage::Response(r) => r.base.seq,
        DapMessage::Event(e) => e.base.seq,
    }
}

/// A `Ctx` whose stable task thread is the returned receiver.
fn ctx_with_stable_thread() -> (Ctx, Receiver<dap::Request>) {
    let (to_stable, from_dispatcher): (Sender<dap::Request>, Receiver<dap::Request>) = channel();
    let ctx = Ctx {
        to_stable_sender: Some(to_stable),
        ..Ctx::default()
    };
    (ctx, from_dispatcher)
}

/// `launch` arguments that open the trace in `folder`.
fn launch_folder(folder: &Path) -> Value {
    json!({ "traceFolder": folder })
}

// ---------------------------------------------------------------------------
// initialize
// ---------------------------------------------------------------------------

/// `initialize` is answered with the capabilities the replay server has
/// before any trace is loaded, and then — never before the response — the
/// `initialized` event tells the client it may start configuring.
///
/// The capabilities pinned here are the ones clients act on: stepping back
/// is the point of a recording; data breakpoints must be advertised or a
/// conforming client hides "break on value change"; `configurationDone`
/// must be advertised or a client never sends it and the launch is never
/// started. The per-column bits depend on the trace, so `initialize` leaves
/// them out.
#[test]
fn initialize_advertises_the_capabilities_then_announces_initialized() {
    let mut ctx = Ctx::default();
    let sent = exchange(&mut ctx, request(1, "initialize", json!({"adapterID": "codetracer"})));
    assert_eq!(sent.len(), 2, "a response and the initialized event: {sent:?}");

    let response = as_response(&sent[0]);
    assert_eq!(response.command, "initialize");
    assert_eq!(response.request_seq, 1);
    assert!(response.success);
    let body = &response.body;
    for (capability, advertised) in [
        ("supportsStepBack", true),
        ("supportsDataBreakpoints", true),
        ("supportsConfigurationDoneRequest", true),
        ("supportsLogPoints", true),
        ("supportsRestartRequest", true),
        ("supportsDisassembleRequest", true),
        ("supportsSteppingGranularity", false),
        ("supportsLoadedSourcesRequest", false),
    ] {
        assert_eq!(body[capability], json!(advertised), "{capability} in {body}");
    }
    for trace_dependent in ["supportsColumnBreakpoints", "supportsColumnMotions"] {
        assert!(
            body.get(trace_dependent).is_none(),
            "{trace_dependent} depends on the trace and is not known at initialize: {body}"
        );
    }

    match &sent[1] {
        DapMessage::Event(event) => assert_eq!(event.event, "initialized"),
        other => panic!("expected the initialized event after the response, got {other:?}"),
    }
}

/// Every message the handshake sends takes the next `seq` of the replay
/// server's own numbering, which `ctx.seq` holds: the `initialize` response,
/// the `initialized` event and the responses after them are numbered one
/// after another, with no repeat.
#[test]
fn the_handshake_numbers_its_messages_one_after_another() {
    let mut ctx = Ctx::default();
    let first = ctx.seq;
    let initialize = exchange(&mut ctx, request(1, "initialize", json!({})));
    let configuration_done = exchange(&mut ctx, request(2, "configurationDone", json!({})));

    let seqs: Vec<i64> = initialize.iter().chain(configuration_done.iter()).map(seq_of).collect();
    assert_eq!(
        seqs,
        vec![first, first + 1, first + 2],
        "{initialize:?} {configuration_done:?}"
    );
    assert_eq!(ctx.seq, first + 3, "the next message takes the next seq");
    assert_eq!(as_response(&configuration_done[0]).request_seq, 2);
}

// ---------------------------------------------------------------------------
// launch and configurationDone, in either order
// ---------------------------------------------------------------------------

/// `launch` first: it is acknowledged at once but the trace is not started
/// until `configurationDone` says the client has set its breakpoints — then
/// the stored launch reaches the stable thread, once.
#[test]
fn a_launch_before_configuration_done_starts_when_configuration_is_done() {
    let folder = tempfile::tempdir().expect("a scratch trace folder");
    let (mut ctx, stable) = ctx_with_stable_thread();

    let launched = exchange(&mut ctx, request(3, "launch", launch_folder(folder.path())));
    let response = as_response(&launched[0]);
    assert!(response.success, "{response:?}");
    assert_eq!(response.request_seq, 3);
    assert!(
        stable.try_recv().is_err(),
        "the trace must not start before configurationDone: breakpoints set during configuration would be missed"
    );

    let done = exchange(&mut ctx, request(4, "configurationDone", json!({})));
    assert!(as_response(&done[0]).success);
    let forwarded: Vec<dap::Request> = stable.try_iter().collect();
    assert_eq!(forwarded.len(), 1, "the launch starts exactly once: {forwarded:?}");
    assert_eq!(forwarded[0].command, "launch");
    assert_eq!(forwarded[0].base.seq, 3);
}

/// `configurationDone` first: there is nothing to start yet; the `launch`
/// that follows starts the trace at once, once.
#[test]
fn a_launch_after_configuration_done_starts_at_once() {
    let folder = tempfile::tempdir().expect("a scratch trace folder");
    let (mut ctx, stable) = ctx_with_stable_thread();

    let done = exchange(&mut ctx, request(2, "configurationDone", json!({})));
    assert!(as_response(&done[0]).success);
    assert!(stable.try_recv().is_err(), "no launch has arrived yet");

    let launched = exchange(&mut ctx, request(3, "launch", launch_folder(folder.path())));
    assert!(as_response(&launched[0]).success);
    let forwarded: Vec<dap::Request> = stable.try_iter().collect();
    assert_eq!(forwarded.len(), 1, "the launch starts exactly once: {forwarded:?}");
    assert_eq!(forwarded[0].command, "launch");
    assert_eq!(forwarded[0].base.seq, 3);
}

// ---------------------------------------------------------------------------
// The rename list a launch ends up with
// ---------------------------------------------------------------------------

/// `replay-server dap-server --rename-list <path>` sets a default for every
/// trace the server opens; a launch that names no rename list of its own
/// gets that default.
#[test]
fn a_launch_without_a_rename_list_gets_the_command_line_default() {
    let folder = tempfile::tempdir().expect("a scratch trace folder");
    let cli_default = PathBuf::from("/etc/codetracer/renames.toml");
    let mut ctx = Ctx {
        cli_default_rename_list: Some(cli_default.clone()),
        ..Ctx::default()
    };

    exchange(&mut ctx, request(3, "launch", launch_folder(folder.path())));
    assert_eq!(ctx.launch_rename_list, Some(cli_default));
}

// ---------------------------------------------------------------------------
// Which launches open a multi-recording session
// ---------------------------------------------------------------------------

/// Where a test's trace folder may name the replay worker it wants.
const NAMED_REPLAY_WORKER: &str = "/opt/codetracer/bin/ct-native-replay";

/// A `traceFolder` that is a TOML file other than `session.toml` (a rename
/// list, a project's configuration) is not a session manifest: only a file
/// named `session.toml` is. The launch keeps the default trace file name,
/// so the error the trace open gives names the file it looked for, and it
/// keeps the replay worker the client named.
#[test]
fn a_toml_file_that_is_not_session_toml_is_not_a_session() {
    let dir = tempfile::tempdir().expect("a scratch folder");
    let config = dir.path().join("renames.toml");
    std::fs::write(&config, "[renames]\n").expect("write the TOML file");
    let mut ctx = Ctx::default();

    exchange(
        &mut ctx,
        request(
            3,
            "launch",
            json!({"traceFolder": config, "ctRRWorkerExe": NAMED_REPLAY_WORKER}),
        ),
    );
    assert_eq!(ctx.launch_trace_file, PathBuf::from("trace.ct"));
    assert_eq!(ctx.recreator_exe, PathBuf::from(NAMED_REPLAY_WORKER));
}

// ---------------------------------------------------------------------------
// A stable task thread that has gone
// ---------------------------------------------------------------------------

/// Once the stable task thread has exited, a request it would have served
/// is answered at once with `success: false` and a message saying why —
/// answering it as a success would leave the client waiting for a body or
/// a `stopped` event that never comes.
#[test]
fn a_request_after_the_stable_thread_has_exited_is_answered_as_a_failure() {
    let (mut ctx, stable) = ctx_with_stable_thread();
    drop(stable);
    let seq_before = ctx.seq;

    let sent = exchange(&mut ctx, request(7, "stackTrace", json!({"threadId": 1})));
    assert_eq!(sent.len(), 1, "{sent:?}");
    let response = as_response(&sent[0]);
    assert!(!response.success, "{response:?}");
    assert_eq!(response.request_seq, 7);
    assert_eq!(response.command, "stackTrace");
    let message = response.message.as_deref().unwrap_or_default();
    assert!(message.contains("stackTrace"), "{message}");
    assert!(message.contains("stable task-thread has exited"), "{message}");
    assert_eq!(response.base.seq, seq_before);
    assert_eq!(ctx.seq, seq_before + 1);
}

// ---------------------------------------------------------------------------
// The numbering on the wire
// ---------------------------------------------------------------------------

/// How long the stdio test waits for any one message before it gives up.
/// A guard against hanging the suite, not a measurement: every message
/// here is answered without opening a trace.
const MESSAGE_WAIT: Duration = Duration::from_secs(10);

/// What the real server writes on stdout is numbered by one counter, one up
/// per message: DAP numbers "each subsequent message 1 greater than the
/// previous message sent by that actor", and a client that matches or
/// orders messages by `seq` must never see two messages share one. The
/// responses made in the dispatcher and the events made beside them are
/// numbered together.
#[test]
fn the_server_numbers_what_it_writes_one_up_per_message() {
    let home = tempfile::tempdir().expect("a scratch CODETRACER_HOME");
    let mut child = Command::new(env!("CARGO_BIN_EXE_replay-server"))
        .args(["dap-server", "--stdio"])
        .env("CODETRACER_HOME", home.path())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("the replay server starts");
    let mut stdin = child.stdin.take().expect("the server's stdin");
    let stdout = child.stdout.take().expect("the server's stdout");

    let (to_test, from_server) = channel::<DapMessage>();
    let reader = thread::spawn(move || {
        let mut stdout = BufReader::new(stdout);
        while let Ok(message) = dap::read_dap_message_from_reader(&mut stdout) {
            if to_test.send(message).is_err() {
                break;
            }
        }
    });

    let mut client = DapClient::default();
    let mut written = Vec::new();
    for (command, answers_before_next) in [("initialize", 2), ("configurationDone", 1), ("disconnect", 1)] {
        stdin
            .send(&client.request(command, json!({})))
            .unwrap_or_else(|e| panic!("`{command}` is written to the server: {e}"));
        for _ in 0..answers_before_next {
            let message = from_server
                .recv_timeout(MESSAGE_WAIT)
                .unwrap_or_else(|e| panic!("the server answers `{command}`: {e}"));
            written.push(message);
        }
    }
    // `disconnect` ends the server; one that lingers is stopped so the
    // reader thread sees its stdout close.
    drop(stdin);
    let deadline = std::time::Instant::now() + MESSAGE_WAIT;
    while matches!(child.try_wait(), Ok(None)) && std::time::Instant::now() < deadline {
        thread::sleep(Duration::from_millis(20));
    }
    let _ = child.kill();
    let _ = child.wait();
    let _ = reader.join();

    let kinds: Vec<String> = written
        .iter()
        .map(|m| match m {
            DapMessage::Response(r) => format!("response {}", r.command),
            DapMessage::Event(e) => format!("event {}", e.event),
            DapMessage::Request(r) => format!("request {}", r.command),
        })
        .collect();
    assert_eq!(
        kinds,
        vec![
            "response initialize",
            "event initialized",
            "response configurationDone",
            "response disconnect"
        ]
    );
    let seqs: Vec<i64> = written.iter().map(seq_of).collect();
    for pair in seqs.windows(2) {
        assert_eq!(pair[1], pair[0] + 1, "messages are numbered one up: {seqs:?}");
    }
}
