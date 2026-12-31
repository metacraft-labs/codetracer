//! A minified JavaScript source without a sourcemap is shown as recorded.
//!
//! Drives the server-side path: a synthetic trace whose only step references a
//! hand-crafted minified source (`oneliner.min.js`) without a companion
//! sourcemap, opened through the production `Handler`, and a DAP `stackTrace`
//! request whose frame must name the recorded file, whatever `CT_AUTOFORMAT`
//! says. No external formatter is started (`tests/no_external_formatter_test.rs`
//! holds the server program to it); the formatted view itself is covered by the
//! unit tests of `autoformat` and `sourcemap_cache`.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::path::PathBuf;
use std::sync::mpsc;
use std::sync::{Arc, Mutex, OnceLock};

/// Global lock serializing the tests that mutate `CT_AUTOFORMAT`.
/// `std::env::set_var` is process-global, and `cargo test` runs the
/// tests inside a single binary on multiple threads.
fn env_lock() -> &'static Mutex<()> {
    static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
    LOCK.get_or_init(|| Mutex::new(()))
}

use codetracer_trace_types::{
    CallRecord, FunctionId, FunctionRecord, Line, PathId, StepRecord, TraceLowLevelEvent, TypeKind, TypeRecord,
    TypeSpecificInfo,
};
use db_backend::autoformat::{autoformat_enabled, looks_minified, minified_threshold};
use db_backend::ctfs_trace_reader::CTFSTraceReader;
use db_backend::dap::{DapMessage, ProtocolMessage, Request, Response};
use db_backend::dap_handler::Handler;
use db_backend::dap_types::{StackTraceArguments, StackTraceResponseBody};
use db_backend::recreator_session::RecreatorArgs;
use db_backend::task::TraceKind;
use db_backend::trace_reader::TraceReader;

/// Locate the hand-crafted autoformat fixture relative to this test
/// crate's manifest dir.
fn fixture_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/autoformat")
}

/// Build a synthetic trace whose only step lands on the minified JS
/// fixture at line 1.  No sourcemap exists — so the P3 path skips.
fn build_trace_into_fixture(scratch: &std::path::Path) -> (Arc<dyn TraceReader>, PathBuf, String) {
    let src_dir = fixture_dir();
    let src_path = src_dir.join("oneliner.min.js");
    assert!(
        src_path.is_file(),
        "fixture oneliner.min.js missing at {}",
        src_path.display()
    );
    // The fixture must NOT have a companion sourcemap — make sure we
    // didn't accidentally commit one.
    let map_path = src_dir.join("oneliner.min.js.map");
    assert!(
        !map_path.is_file(),
        "fixture should not have a sourcemap sibling — found {}",
        map_path.display()
    );

    // Copy the fixture into the scratch dir so we exercise the
    // workdir-resolved path that the real CTFS trace uses, and so
    // each test sees an isolated copy.
    let working_src = scratch.join("oneliner.min.js");
    std::fs::copy(&src_path, &working_src).expect("copy fixture into scratch");
    let recorded = working_src.display().to_string();

    let events: Vec<TraceLowLevelEvent> = vec![
        TraceLowLevelEvent::Path(working_src.clone()),
        TraceLowLevelEvent::Type(TypeRecord {
            kind: TypeKind::Int,
            lang_type: "int".to_string(),
            specific_info: TypeSpecificInfo::None,
        }),
        TraceLowLevelEvent::Function(FunctionRecord {
            path_id: PathId(0),
            line: Line(1),
            name: "<top-level>".to_string(),
        }),
        TraceLowLevelEvent::Function(FunctionRecord {
            path_id: PathId(0),
            line: Line(1),
            name: "add".to_string(),
        }),
        TraceLowLevelEvent::Call(CallRecord {
            function_id: FunctionId(0),
            args: vec![],
        }),
        TraceLowLevelEvent::Step(StepRecord {
            path_id: PathId(0),
            line: Line(1),
        }),
        TraceLowLevelEvent::Call(CallRecord {
            function_id: FunctionId(1),
            args: vec![],
        }),
        TraceLowLevelEvent::Step(StepRecord {
            path_id: PathId(0),
            line: Line(1),
        }),
    ];

    let reader = CTFSTraceReader::from_events(events, scratch).expect("from_events");
    (Arc::new(reader), working_src, recorded)
}

/// Drain a single `Response` from the mpsc channel the Handler
/// publishes DAP responses through.
fn drain_response(rx: &mpsc::Receiver<DapMessage>) -> Response {
    let raw = rx.recv().expect("dap response sent");
    match raw {
        DapMessage::Response(r) => r,
        other => panic!("expected DAP Response, got {other:?}"),
    }
}

/// Decode the `body` field of a stackTrace response.
fn decode_stack_trace_body(resp: &Response) -> StackTraceResponseBody {
    serde_json::from_value(resp.body.clone()).expect("stackTrace body decodes")
}

/// Issue a DAP stackTrace request against `handler`.
fn issue_stack_trace(handler: &mut Handler) -> StackTraceResponseBody {
    let (tx, rx) = mpsc::channel::<DapMessage>();
    let request = Request {
        base: ProtocolMessage {
            seq: 1,
            type_: "request".to_string(),
        },
        command: "stackTrace".to_string(),
        arguments: serde_json::json!({"threadId": 1}),
    };
    let args = StackTraceArguments {
        thread_id: 1,
        start_frame: None,
        levels: None,
        format: None,
    };
    handler.stack_trace(request, args, tx).expect("stack_trace responds");
    let msg = drain_response(&rx);
    decode_stack_trace_body(&msg)
}

/// Restore an env var to its original value.  Used to keep the test
/// environment clean across CT_AUTOFORMAT toggles.
fn restore_env(key: &str, orig: Option<String>) {
    match orig {
        Some(v) => unsafe { std::env::set_var(key, v) },
        None => unsafe { std::env::remove_var(key) },
    }
}

#[test]
fn p4_fixture_passes_minified_heuristic() {
    // The hand-crafted fixture's single line is intentionally long
    // enough to clear the default 500-char threshold.  If a future
    // edit accidentally shortens it, this test fires loud and the
    // §P4 fallback would never trigger in the acceptance case below.
    let body = std::fs::read_to_string(fixture_dir().join("oneliner.min.js")).expect("read fixture");
    assert!(
        looks_minified(&body, minified_threshold()),
        "fixture must clear the minified heuristic for §P4 to fire (avg len > {})",
        minified_threshold()
    );
}

#[test]
fn p4_minified_javascript_is_shown_as_recorded() {
    let _guard = env_lock().lock().expect("env lock not poisoned");
    let orig = std::env::var("CT_AUTOFORMAT").ok();
    for switch in [None, Some("1"), Some("0")] {
        restore_env("CT_AUTOFORMAT", switch.map(str::to_string));
        assert_eq!(autoformat_enabled(), switch != Some("0"));

        let scratch = tempfile::tempdir().expect("scratch tempdir");
        let (reader, src_path, recorded_min_path) = build_trace_into_fixture(scratch.path());
        let original = std::fs::read_to_string(&src_path).expect("read original");
        let mut handler = Handler::construct_with_reader_reading_host(
            TraceKind::Materialized,
            RecreatorArgs::default(),
            reader,
            false,
        );
        handler.load_sourcemaps(scratch.path());
        assert!(
            handler.sourcemap_cache.is_empty(),
            "no sourcemap should be discovered for the autoformat fixture"
        );

        let body = issue_stack_trace(&mut handler);
        let first = body
            .stack_frames
            .first()
            .expect("stackTrace returned at least one frame");
        let source_path = first.source.as_ref().and_then(|source| source.path.as_ref());
        assert_eq!(source_path, Some(&recorded_min_path), "CT_AUTOFORMAT={switch:?}");
        assert_eq!(first.line, 1, "the recorded line");
        let after = std::fs::read_to_string(&src_path).expect("read original");
        assert_eq!(after, original, "the source is untouched");
    }
    restore_env("CT_AUTOFORMAT", orig);
}
