//! The DAP wire vocabulary of `db_backend::dap`: the messages the replay
//! server builds ([`DapClient`]), how it reads one framed message off a
//! stream ([`read_dap_message_from_reader`]) and how it decodes one
//! ([`decode_inbound`]), plus the two argument helpers every request handler
//! leans on.
//!
//! Each test pins one promise a client relies on, taken from the Debug
//! Adapter Protocol specification
//! (<https://microsoft.github.io/debug-adapter-protocol/specification>) or
//! from CodeTracer's own extensions to it, so a change that breaks the
//! promise fails here by name instead of in a client that waits for a
//! message it can no longer read.
//!
//! This file is its own test binary on purpose: decoding bumps the
//! process-global `dap::INBOUND_PARSES` counter that `tests/dap_protocol.rs`
//! budgets, and a separate process keeps that budget undisturbed.

use std::io::Cursor;

use db_backend::dap::{
    self, DapClient, DapMessage, InboundFailureIdentity, ProtocolMessage, TRACE_SOURCE_KINDS, TraceSourceArgument,
    decode_inbound, read_dap_message_from_reader,
};
use db_backend::dap_handler::REPLAYED_THREAD_ID;
use db_backend::task::FlowUpdate;
use serde::Deserialize;
use serde_json::{Value, json};

/// The `seq` of any message.
fn seq_of(message: &DapMessage) -> i64 {
    match message {
        DapMessage::Request(r) => r.base.seq,
        DapMessage::Response(r) => r.base.seq,
        DapMessage::Event(e) => e.base.seq,
    }
}

/// The body of `message`, which must be the event `name`.
fn event_body(message: DapMessage, name: &str) -> Value {
    match message {
        DapMessage::Event(event) => {
            assert_eq!(event.base.type_, "event");
            assert_eq!(event.event, name, "unexpected event: {event:?}");
            event.body
        }
        other => panic!("expected the `{name}` event, got {other:?}"),
    }
}

/// `text` framed the way DAP frames every message: a `Content-Length`
/// header, a blank line, then exactly that many bytes of JSON.
fn frame(header_name: &str, text: &str) -> String {
    format!("{header_name}: {}\r\n\r\n{text}", text.len())
}

// ---------------------------------------------------------------------------
// DapClient: the messages the replay server sends
// ---------------------------------------------------------------------------

/// DAP: "The `seq` for the first message sent by a client or debug adapter
/// is 1, and for each subsequent message is 1 greater than the previous
/// message sent by that actor." Every builder of a [`DapClient`] draws from
/// the same counter, so requests and events interleave without a gap or a
/// repeat.
#[test]
fn a_client_numbers_its_messages_one_up_from_one() {
    let mut client = DapClient::default();
    let messages = [
        client.request("threads", json!({})),
        client.instruction_stepping_capabilities_event(false),
        client.stopped_event("step").expect("a stopped event serializes"),
        client.request("stackTrace", json!({"threadId": 1})),
    ];
    let seqs: Vec<i64> = messages.iter().map(seq_of).collect();
    assert_eq!(seqs, vec![1, 2, 3, 4]);
    assert_eq!(client.seq, 5, "the next message would be the fifth");
}

/// A `stopped` event names the thread that stopped — the replayed process
/// is DAP thread `REPLAYED_THREAD_ID` — and, because a recording stops as a
/// whole, says that every thread stopped (`allThreadsStopped`), with no
/// breakpoint ids unless a caller adds them.
#[test]
fn a_stopped_event_names_the_replayed_thread_and_stops_every_thread() {
    let mut client = DapClient::default();
    let body = event_body(client.stopped_event("breakpoint").expect("serializes"), "stopped");
    assert_eq!(body["reason"], "breakpoint");
    assert_eq!(body["threadId"], json!(i64::from(REPLAYED_THREAD_ID)));
    assert_eq!(body["allThreadsStopped"], json!(true));
    assert_eq!(body["hitBreakpointIds"], json!([]));
}

/// DAP capabilities events are partial updates: the event carries exactly
/// the one capability that changed, set to what the engine owning the next
/// stop supports — `true` for an engine with instruction history, `false`
/// for a source-only one.
#[test]
fn the_stepping_granularity_capability_event_reports_what_the_engine_supports() {
    for supported in [true, false] {
        let mut client = DapClient::default();
        let body = event_body(
            client.instruction_stepping_capabilities_event(supported),
            "capabilities",
        );
        assert_eq!(
            body,
            json!({"capabilities": {"supportsSteppingGranularity": supported}}),
            "for an engine that {} instruction stepping",
            if supported { "supports" } else { "lacks" }
        );
    }
}

/// An `output` event carries the category, the text and the source line it
/// came from. Its column is the first one of that line: DAP columns are
/// 1-based unless a client asks otherwise (`columnsStartAt1` defaults to
/// true), so column 1 is the start of the line, not column 0.
#[test]
fn an_output_event_points_at_the_first_column_of_its_line() {
    let mut client = DapClient::default();
    let body = event_body(
        client
            .output_event("stdout", "/src/main.py", 12, "hello\n")
            .expect("serializes"),
        "output",
    );
    assert_eq!(body["category"], "stdout");
    assert_eq!(body["output"], "hello\n");
    assert_eq!(body["source"]["path"], "/src/main.py");
    assert_eq!(body["line"], json!(12));
    assert_eq!(body["column"], json!(1));
}

/// A `ct/updated-flow` event says how its step values are encoded: the
/// replay server always elides their default-valued fields and marks the
/// update so, and a reader that sees no marker reads the values as whole —
/// so an update that went out without the marker would be misread.
#[test]
fn a_flow_update_is_marked_as_eliding_its_default_fields() {
    let mut client = DapClient::default();
    let body = event_body(
        client.updated_flow_event(FlowUpdate::default()).expect("serializes"),
        "ct/updated-flow",
    );
    assert_eq!(
        body[ct_flow_wire::ENCODING_FIELD],
        json!(ct_flow_wire::ELIDED_DEFAULTS_V1),
        "body: {body}"
    );
}

// ---------------------------------------------------------------------------
// Framing: one message off a byte stream
// ---------------------------------------------------------------------------

/// The header part is "comparable to HTTP", and HTTP header names are
/// case-insensitive (RFC 9110 §5.1), so a client that writes
/// `content-length` is read like one that writes `Content-Length`.
#[test]
fn the_content_length_header_name_is_read_in_any_case() {
    let text = r#"{"seq":5,"type":"request","command":"threads"}"#;
    for header_name in ["content-length", "CONTENT-LENGTH", "Content-length"] {
        let mut reader = Cursor::new(frame(header_name, text).into_bytes());
        let message = read_dap_message_from_reader(&mut reader)
            .unwrap_or_else(|e| panic!("a `{header_name}` header must be accepted: {e}"));
        assert_eq!(seq_of(&message), 5);
    }
}

// ---------------------------------------------------------------------------
// Decoding: one message from its text
// ---------------------------------------------------------------------------

/// A request without a `seq` is refused, and the failure identity says what
/// can be said: the command it named, and `seq` 0 — the same identity a
/// payload that is not JSON at all gets.
#[test]
fn a_request_without_a_seq_is_refused_as_seq_zero() {
    let (identity, _) =
        decode_inbound(r#"{"type":"request","command":"stackTrace"}"#).expect_err("a request needs a seq");
    assert_eq!(
        identity,
        InboundFailureIdentity {
            request_seq: 0,
            command: "stackTrace".to_string(),
        }
    );

    let (not_json, _) = decode_inbound("not json").expect_err("not JSON at all");
    assert_eq!(not_json, InboundFailureIdentity::default());
    assert_eq!(not_json.request_seq, identity.request_seq);
}

// ---------------------------------------------------------------------------
// Request arguments
// ---------------------------------------------------------------------------

/// Arguments of a command whose every field is optional.
#[derive(Debug, Default, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
struct Page {
    limit: Option<u32>,
}

fn request_with(arguments: Value) -> dap::Request {
    dap::Request {
        base: ProtocolMessage {
            seq: 1,
            type_: "request".to_string(),
        },
        command: "ct/page".to_string(),
        arguments,
    }
}

/// No `arguments` member at all means "the defaults": that is the one case
/// `load_args_or_default` turns into `T::default()`.
#[test]
fn absent_arguments_load_as_the_defaults() {
    let page: Page = request_with(Value::Null)
        .load_args_or_default()
        .expect("absent arguments are legitimate");
    assert_eq!(page, Page::default());
}

/// Arguments that were sent are read, not replaced by the defaults.
#[test]
fn arguments_that_were_sent_are_read() {
    let page: Page = request_with(json!({"limit": 5}))
        .load_args_or_default()
        .expect("well-formed arguments load");
    assert_eq!(page, Page { limit: Some(5) });
}

/// Malformed arguments are a parse failure, never silently the defaults: a
/// client typo must not turn "one page" into "everything".
#[test]
fn malformed_arguments_are_refused_not_defaulted() {
    assert!(
        request_with(json!({"limit": "five"}))
            .load_args_or_default::<Page>()
            .is_err()
    );
    assert!(request_with(json!({"limt": 5})).load_args_or_default::<Page>().is_err());
}

// ---------------------------------------------------------------------------
// `launch.traceSource`
// ---------------------------------------------------------------------------

fn source(kind: &str) -> TraceSourceArgument {
    TraceSourceArgument {
        kind: kind.to_string(),
        ..TraceSourceArgument::default()
    }
}

/// A browser source the engine knows but cannot open from launch arguments
/// alone is refused with the remedy: push the container into the virtual
/// file system and launch it by folder.
#[test]
fn a_known_but_unopenable_source_is_refused_with_the_remedy() {
    for kind in TRACE_SOURCE_KINDS.iter().filter(|kind| **kind != "local-folder") {
        let reason = source(kind)
            .unsupported_reason()
            .unwrap_or_else(|| panic!("`{kind}` cannot be opened from launch arguments"));
        assert!(reason.contains(&format!("`{kind}`")), "{reason}");
        assert!(reason.contains("vfs_write_file"), "the remedy is missing: {reason}");
        assert!(reason.contains("traceFolder"), "the remedy is missing: {reason}");
        assert!(
            !reason.contains("unrecognised kind"),
            "`{kind}` is a known kind: {reason}"
        );
    }
}

/// A kind outside the vocabulary is called unrecognised — the remedy for a
/// known kind would send the caller after the wrong fix.
#[test]
fn an_unknown_source_kind_is_refused_as_unrecognised() {
    let reason = source("zip-archive")
        .unsupported_reason()
        .expect("an unknown kind cannot be opened");
    assert!(reason.contains("`zip-archive`"), "{reason}");
    assert!(reason.contains("unrecognised kind"), "{reason}");
    assert!(!reason.contains("vfs_write_file"), "{reason}");
    assert!(
        reason.contains("unsupported"),
        "the SDK classifies on this word: {reason}"
    );
}
