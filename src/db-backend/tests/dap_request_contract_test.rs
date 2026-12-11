//! DAP requests as the replay server's dispatch
//! ([`db_backend::dap_server::handle_request`]) answers them for a
//! materialized trace: threads, stack frames and scopes, source and data
//! breakpoints, the moves, and the seeks.
//!
//! The answers are held to the Debug Adapter Protocol
//! (<https://microsoft.github.io/debug-adapter-protocol/specification>)
//! and to what the CodeTracer clients rely on beyond it. Every test runs
//! the request through `handle_request`, as the stable task thread does, on
//! a small trace written in memory with the trace writer:
//!
//! ```text
//! step  line  frame              note
//!    0     1  <toplevel>         the entry step `start` emits
//!    1     2  <toplevel>
//!    2     3  <toplevel>         calls `outer` (declared at line 10)
//!    3    10  outer
//!    4    11  outer              calls `inner` (declared at line 20)
//!    5    20  inner
//!    6    21  inner              `total` = 42
//!    7    12  outer              after `inner` returned
//!    8     4  <toplevel>         after `outer` returned
//! ```

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::mpsc::channel;

use codetracer_trace_types::{
    CallKey, FunctionId, FunctionRecord, Line, NONE_VALUE, PathId, StepId, TypeId, TypeKind, TypeRecord,
    TypeSpecificInfo, ValueRecord,
};
use codetracer_trace_writer::non_streaming_trace_writer::NonStreamingTraceWriter;
use codetracer_trace_writer::trace_writer::TraceWriter;
use db_backend::dap::{self, DapMessage, ProtocolMessage};
use db_backend::dap_handler::{Handler, REPLAYED_THREAD_ID, SINGLE_PROCESS_THREAD_NAME};
use db_backend::dap_server::handle_request;
use db_backend::db::{Db, DbCall, DbStep, EndOfProgram};
use db_backend::recreator_session::RecreatorArgs;
use db_backend::task::TraceKind;
use db_backend::trace_processor::TraceProcessor;
use serde_json::{Value, json};

/// The recorded source file of the fixture trace.
const SOURCE: &str = "/test/workdir/calls.small";

/// The step inside `inner` that records `total`.
const STEP_IN_INNER: i64 = 6;
/// The step in `outer` that calls `inner`.
const STEP_CALLING_INNER: i64 = 4;
/// The last step of the trace, back at the top level.
const LAST_STEP: i64 = 8;

/// The fixture trace described in the module documentation.
fn calls_trace() -> Db {
    let path = Path::new(SOURCE);
    let mut tracer = NonStreamingTraceWriter::new("calls.small", &[]);
    tracer.start(path, Line(1));
    tracer.register_step(path, Line(2));
    tracer.register_step(path, Line(3));
    // A recorder writes a function's entry step and then its call: the
    // trace processor gives the step just before a `Call` to the callee.
    let outer = tracer.ensure_function_id("outer", path, Line(10));
    tracer.register_step(path, Line(10));
    tracer.register_call(outer, vec![]);
    tracer.register_step(path, Line(11));
    let inner = tracer.ensure_function_id("inner", path, Line(20));
    tracer.register_step(path, Line(20));
    tracer.register_call(inner, vec![]);
    tracer.register_step(path, Line(21));
    let int_type = tracer.ensure_type_id(TypeKind::Int, "int");
    tracer.register_variable_with_full_value(
        "total",
        ValueRecord::Int {
            i: 42,
            type_id: int_type,
        },
    );
    tracer.register_return(NONE_VALUE);
    tracer.register_step(path, Line(12));
    tracer.register_return(NONE_VALUE);
    tracer.register_step(path, Line(4));

    let mut db = Db::new(&PathBuf::from("/test/workdir"));
    TraceProcessor::new(&mut db)
        .postprocess(&tracer.events)
        .expect("the fixture trace post-processes");
    db
}

fn handler() -> Handler {
    Handler::new(
        TraceKind::Materialized,
        RecreatorArgs::default(),
        Box::new(calls_trace()),
    )
}

/// Move `handler` to `step`, as a seek leaves it.
fn seek(handler: &mut Handler, step: i64) {
    handler.replay.jump_to(StepId(step)).expect("the fixture step exists");
    handler.step_id = handler.replay.current_step_id();
    assert_eq!(handler.step_id, StepId(step), "fixture seek did not land");
}

/// A handler over the fixture trace, positioned at `step`.
fn handler_at(step: i64) -> Handler {
    let mut handler = handler();
    seek(&mut handler, step);
    handler
}

fn request(seq: i64, command: &str, arguments: Value) -> dap::Request {
    dap::Request {
        base: ProtocolMessage {
            seq,
            type_: "request".to_string(),
        },
        command: command.to_string(),
        arguments,
    }
}

/// Run one request through the dispatch; return what it sent, in order.
fn dispatch(handler: &mut Handler, request: dap::Request) -> Vec<DapMessage> {
    let (sender, receiver) = channel::<DapMessage>();
    let command = request.command.clone();
    handle_request(handler, request, sender).unwrap_or_else(|e| panic!("`{command}` is answered: {e}"));
    receiver.try_iter().collect()
}

/// The one response among `sent`, which must answer `command` successfully.
fn response_body(sent: &[DapMessage], command: &str) -> Value {
    let responses: Vec<&dap::Response> = sent
        .iter()
        .filter_map(|m| match m {
            DapMessage::Response(r) => Some(r),
            _ => None,
        })
        .collect();
    assert_eq!(responses.len(), 1, "one response to `{command}`: {sent:?}");
    let response = responses[0];
    assert_eq!(response.command, command);
    assert!(response.success, "`{command}` failed: {response:?}");
    response.body.clone()
}

/// The events among `sent`, by name, in order.
fn events(sent: &[DapMessage]) -> Vec<(String, Value)> {
    sent.iter()
        .filter_map(|m| match m {
            DapMessage::Event(e) => Some((e.event.clone(), e.body.clone())),
            _ => None,
        })
        .collect()
}

// ---------------------------------------------------------------------------
// threads
// ---------------------------------------------------------------------------

/// A trace without process metadata is one thread: the replayed process,
/// thread `REPLAYED_THREAD_ID`, under the legacy name. A client addresses
/// `stackTrace` and the moves by this id, so it must be the one `stopped`
/// events name.
#[test]
fn threads_lists_the_replayed_thread() {
    let mut handler = handler();
    let body = response_body(&dispatch(&mut handler, request(5, "threads", json!({}))), "threads");
    assert_eq!(
        body,
        json!({"threads": [{"id": i64::from(REPLAYED_THREAD_ID), "name": SINGLE_PROCESS_THREAD_NAME}]})
    );
}

// ---------------------------------------------------------------------------
// stackTrace and scopes
// ---------------------------------------------------------------------------

fn stack_trace(handler: &mut Handler, thread_id: i64) -> Value {
    response_body(
        &dispatch(handler, request(9, "stackTrace", json!({"threadId": thread_id}))),
        "stackTrace",
    )
}

/// Inside `inner`, the replayed thread's stack is `inner`, `outer`, the top
/// level — innermost first — and `totalFrames` says how many there are, so a
/// client does not page for more.
#[test]
fn stack_trace_lists_the_frames_innermost_first_with_their_total() {
    let mut handler = handler_at(STEP_IN_INNER);
    let body = stack_trace(&mut handler, i64::from(REPLAYED_THREAD_ID));
    let frames = body["stackFrames"].as_array().expect("stackFrames").clone();
    let names: Vec<&str> = frames.iter().map(|f| f["name"].as_str().unwrap_or_default()).collect();
    assert_eq!(names.len(), 3, "{body}");
    assert_eq!(&names[..2], &["inner", "outer"], "{body}");
    assert_eq!(body["totalFrames"], json!(frames.len()), "{body}");
    assert_eq!(
        frames[0]["line"],
        json!(21),
        "the innermost frame is at the current line"
    );
    assert_eq!(frames[0]["source"]["path"], SOURCE);
}

/// A caller's frame shows where the caller is — the line that made the
/// call below it — not the line its function starts at. That is the line a
/// client highlights when the user selects the frame. It holds for every
/// caller, the first one included.
#[test]
fn every_caller_frame_shows_the_line_of_its_call() {
    let mut handler = handler_at(STEP_IN_INNER);
    let body = stack_trace(&mut handler, i64::from(REPLAYED_THREAD_ID));
    let lines: Vec<i64> = body["stackFrames"]
        .as_array()
        .expect("stackFrames")
        .iter()
        .map(|f| f["line"].as_i64().unwrap_or(-1))
        .collect();
    assert_eq!(
        lines,
        vec![21, 11, 3],
        "`outer` called `inner` at line 11 (it starts at 10), the top level called `outer` at line 3"
    );
}

/// The recorded source of the hand-built traces.
const HAND_BUILT_SOURCE: &str = "/test/workdir/hand_built.js";

/// Which recorded call encloses a step of [`hand_built_trace`].
#[derive(Clone, Copy)]
enum Frame {
    /// No call at all, as in the trace of a Nim `static:` block, whose
    /// statements the compiler runs with no routine around them.
    Outside,
    /// The `<top-level>` call.
    TopLevel,
    /// `callee`, called from the top level.
    Callee,
}

/// A trace built step by step, for the shapes the trace processor cannot
/// produce (steps outside every call, steps with columns): each step is
/// `(line, column, frame)` in [`HAND_BUILT_SOURCE`].
fn hand_built_trace(steps: &[(i64, Option<i64>, Frame)]) -> Db {
    let mut db = Db::new(&PathBuf::from("/test/workdir"));
    // PathId(0) is the sentinel slot the CTFS loader reserves; the
    // recorded file is PathId(1).
    db.paths.push(String::new());
    db.paths.push(HAND_BUILT_SOURCE.to_string());
    db.register_path_version(HAND_BUILT_SOURCE.to_string(), PathId(1));
    db.types.push(TypeRecord {
        kind: TypeKind::None,
        lang_type: "None".to_string(),
        specific_info: TypeSpecificInfo::None,
    });
    // Only the calls some step is in are recorded: the top level when any
    // step is in a call, the callee when a step is in it.
    let in_frame = |wanted: fn(&Frame) -> bool| steps.iter().position(|(_, _, frame)| wanted(frame));
    let first_in_a_call = in_frame(|frame| !matches!(frame, Frame::Outside));
    let first_in_callee = in_frame(|frame| matches!(frame, Frame::Callee));
    let (top_level, callee) = (CallKey(0), CallKey(1));
    let calls = [
        (first_in_a_call, "<top-level>", top_level, CallKey(-1), 0),
        (first_in_callee, "callee", callee, top_level, 1),
    ];
    for (first_step, name, key, parent, depth) in calls {
        let Some(first_step) = first_step else { continue };
        let children = if key == top_level && first_in_callee.is_some() {
            vec![callee]
        } else {
            vec![]
        };
        db.functions.push(FunctionRecord {
            path_id: PathId(1),
            line: Line(1),
            name: name.to_string(),
        });
        db.calls.push(DbCall {
            key,
            function_id: FunctionId(key.0 as usize),
            args: Vec::new(),
            return_value: ValueRecord::None { type_id: TypeId(0) },
            step_id: StepId(first_step as i64),
            depth,
            parent_key: parent,
            children_keys: children,
        });
    }
    let mut steps_by_line: HashMap<usize, Vec<DbStep>> = HashMap::new();
    for (index, (line, column, frame)) in steps.iter().enumerate() {
        // `CallKey(-1)` names no call.
        let call_key = match frame {
            Frame::Outside => CallKey(-1),
            Frame::TopLevel => top_level,
            Frame::Callee => callee,
        };
        let step = DbStep {
            step_id: StepId(index as i64),
            path_id: PathId(1),
            line: Line(*line),
            column: column.map(Line),
            call_key,
            global_call_key: call_key,
        };
        db.steps.push(step);
        db.variables.push(Vec::new());
        db.instructions.push(Vec::new());
        db.compound.push(HashMap::new());
        db.cells.push(HashMap::new());
        db.variable_cells.push(HashMap::new());
        steps_by_line.entry(*line as usize).or_default().push(step);
    }
    db.step_map.push(HashMap::new());
    db.step_map.push(steps_by_line);
    db.end_of_program = EndOfProgram::Normal;
    db
}

/// A handler over [`hand_built_trace`], positioned at its first step.
fn hand_built_handler(steps: &[(i64, Option<i64>, Frame)]) -> Handler {
    let mut handler = Handler::new(
        TraceKind::Materialized,
        RecreatorArgs::default(),
        Box::new(hand_built_trace(steps)),
    );
    seek(&mut handler, 0);
    handler
}

/// A stop that no recorded call encloses still has one frame, at the step:
/// a client that draws the stop from the stack (VS Code) shows no stop at
/// all for an empty one.
#[test]
fn a_step_outside_every_call_still_has_a_frame() {
    // Step 0 is line 2, step 1 line 3; no call encloses either.
    let mut handler = hand_built_handler(&[(2, None, Frame::Outside), (3, None, Frame::Outside)]);
    let body = stack_trace(&mut handler, i64::from(REPLAYED_THREAD_ID));
    let frames = body["stackFrames"].as_array().expect("stackFrames");
    assert_eq!(frames.len(), 1, "{body}");
    assert_eq!(frames[0]["line"], json!(2), "{body}");
    assert_eq!(frames[0]["source"]["path"], HAND_BUILT_SOURCE, "{body}");
    assert_eq!(body["totalFrames"], json!(1), "{body}");
}

/// Only the replayed process has a stack: a thread this replay is not
/// executing gets no frames (and a total of zero), not the replayed one's.
#[test]
fn stack_trace_of_another_thread_is_empty() {
    let mut handler = handler_at(STEP_IN_INNER);
    let body = stack_trace(&mut handler, 4242);
    assert_eq!(body["stackFrames"], json!([]), "{body}");
    assert_eq!(body["totalFrames"], json!(0), "{body}");
}

/// `scopes` for a frame names the frame's function and gives the frame id as
/// the `variablesReference` a client passes back to `variables`; the scope
/// starts at the function's line.
#[test]
fn scopes_of_a_frame_point_back_at_the_frame() {
    let mut handler = handler_at(STEP_IN_INNER);
    let body = stack_trace(&mut handler, i64::from(REPLAYED_THREAD_ID));
    let inner_frame_id = body["stackFrames"][0]["id"].as_i64().expect("a frame id");
    assert_ne!(inner_frame_id, 0, "the fixture's inner frame is not the first call");

    let sent = dispatch(&mut handler, request(10, "scopes", json!({"frameId": inner_frame_id})));
    let scopes = response_body(&sent, "scopes")["scopes"].clone();
    assert_eq!(scopes.as_array().map(Vec::len), Some(1), "{scopes}");
    let scope = &scopes[0];
    assert_eq!(scope["name"], "inner");
    assert_eq!(scope["presentationHint"], "locals");
    assert_eq!(scope["variablesReference"], json!(inner_frame_id));
    assert_eq!(scope["line"], json!(20), "`inner` is declared at line 20");
}

// ---------------------------------------------------------------------------
// The moves
// ---------------------------------------------------------------------------

/// `next` is answered (for its own `seq`), and the move is reported the way
/// clients wait for it: a `ct/complete-move` with the new location, then a
/// `stopped` event for the replayed thread whose reason is `step` — `entry`
/// is reserved for the stop at the program's entry.
#[test]
fn next_answers_and_reports_a_step_stop() {
    let mut handler = handler();
    let sent = dispatch(&mut handler, request(31, "next", json!({"threadId": 1})));

    let response = sent
        .iter()
        .find_map(|m| match m {
            DapMessage::Response(r) => Some(r),
            _ => None,
        })
        .expect("`next` is answered");
    assert_eq!(response.request_seq, 31, "the response answers the request that asked");
    assert!(response.success);

    let names: Vec<String> = events(&sent).into_iter().map(|(name, _)| name).collect();
    assert!(
        names.contains(&"ct/complete-move".to_string()),
        "the move's new location is reported: {names:?}"
    );
    let (_, stopped) = events(&sent)
        .into_iter()
        .find(|(name, _)| name == "stopped")
        .unwrap_or_else(|| panic!("`next` ends in a stopped event: {names:?}"));
    assert_eq!(stopped["reason"], "step");
    assert_eq!(stopped["threadId"], json!(i64::from(REPLAYED_THREAD_ID)));
    assert_eq!(handler.step_id, StepId(1), "one line forward");
}

/// `next` with `granularity: "statement"` steps over one statement, even
/// to another statement on the same line: the client asked for it on the
/// wire, and the dispatch must hand it to the statement runner. Without
/// it, `next` steps over the whole line.
#[test]
fn next_honours_a_statement_granularity() {
    // `var a = 1; var b = 2; var c = a + b;` on line 1, then line 2.
    let statements = [
        (1, Some(1), Frame::TopLevel),
        (1, Some(12), Frame::TopLevel),
        (1, Some(23), Frame::TopLevel),
        (2, Some(1), Frame::TopLevel),
    ];

    let mut by_statement = hand_built_handler(&statements);
    dispatch(
        &mut by_statement,
        request(32, "next", json!({"threadId": 1, "granularity": "statement"})),
    );
    assert_eq!(by_statement.step_id, StepId(1), "the next statement, on the same line");

    let mut by_line = hand_built_handler(&statements);
    dispatch(&mut by_line, request(33, "next", json!({"threadId": 1})));
    assert_eq!(
        by_line.step_id,
        StepId(3),
        "control: a plain `next` steps over the line"
    );
}

/// `stepIn` while the user reads a formatted view of minified code goes
/// by the formatted view: it passes the steps that show on the same
/// formatted line and stops at the first that moves the cursor. The
/// formatted view is installed and turned on over DAP, as the clients do.
#[test]
fn step_in_follows_the_active_formatted_view() {
    // Minified line 1 holds the call (column 1) and the callee's two
    // statements (columns 12 and 23); line 2 resumes the caller.
    let steps = [
        (1, Some(1), Frame::TopLevel),
        (1, Some(12), Frame::Callee),
        (1, Some(23), Frame::Callee),
        (2, Some(1), Frame::TopLevel),
    ];
    // The formatted view shows the call and the callee's first statement
    // on formatted line 1, the second statement on line 6 and the caller's
    // resumption on line 10: (1,1)->(1,1), (1,12)->(1,1), (1,23)->(6,1),
    // (2,1)->(10,1). As V3 `mappings` (0-based generated columns, each
    // field a delta, base64 VLQ: A=0, I=4, K=5, W=11), see
    // <https://sourcemaps.info/spec.html>.
    let sourcemap = json!({
        "version": 3,
        "file": "hand_built.js",
        "sources": ["hand_built.formatted.js"],
        "names": [],
        "mappings": "AAAA,WAAA,WAKA;AAIA",
    })
    .to_string();
    let view = "/test/workdir/sourcemap-translate/hand_built.formatted.js";

    let mut formatted = hand_built_handler(&steps);
    dispatch(
        &mut formatted,
        request(
            91,
            "ct/install-source-view",
            json!({"recordedPath": HAND_BUILT_SOURCE, "formattedViewPath": view, "sourcemapV3Json": sourcemap}),
        ),
    );
    dispatch(
        &mut formatted,
        request(92, "ct/set-active-source-view", json!({"viewPath": view})),
    );
    dispatch(&mut formatted, request(93, "stepIn", json!({"threadId": 1})));
    assert_eq!(
        formatted.step_id,
        StepId(2),
        "the callee's first step shows on the call's formatted line, so stepIn passes it"
    );

    let mut minified = hand_built_handler(&steps);
    dispatch(&mut minified, request(94, "stepIn", json!({"threadId": 1})));
    assert_eq!(
        minified.step_id,
        StepId(1),
        "control: without the view, stepIn stops at the callee's first step"
    );
}

/// Every response a handler sends carries the `seq` of the request it
/// answers in `request_seq` — that is how a client matches the two.
#[test]
fn a_response_answers_the_request_that_asked() {
    let mut handler = handler();
    for (seq, command) in [(41, "threads"), (42, "stackTrace")] {
        let sent = dispatch(&mut handler, request(seq, command, json!({"threadId": 1})));
        let response = match &sent[..] {
            [DapMessage::Response(r)] => r,
            other => panic!("one response to `{command}`, got {other:?}"),
        };
        assert_eq!(response.request_seq, seq, "{command}");
    }
}

/// `reverseContinue` with no breakpoint runs backwards to the start of the
/// recording.
#[test]
fn reverse_continue_runs_back_to_the_start() {
    let mut handler = handler_at(LAST_STEP);
    dispatch(&mut handler, request(51, "reverseContinue", json!({"threadId": 1})));
    assert_eq!(handler.step_id, StepId(0));
}

/// `ct/reverseStepOut` from inside `inner` goes back to where `inner` was
/// called: the step in `outer` that made the call.
#[test]
fn reverse_step_out_goes_back_to_the_call() {
    let mut handler = handler_at(STEP_IN_INNER);
    dispatch(&mut handler, request(52, "ct/reverseStepOut", json!({"threadId": 1})));
    assert_eq!(handler.step_id, StepId(STEP_CALLING_INNER));
}

// ---------------------------------------------------------------------------
// Seeks
// ---------------------------------------------------------------------------

/// `ct/timeline-seek` takes the position as `rrTicks`, or as `ticks` from
/// clients that send the event log's name for it.
#[test]
fn timeline_seek_takes_rr_ticks_or_ticks() {
    let mut handler = handler();
    dispatch(&mut handler, request(61, "ct/timeline-seek", json!({"rrTicks": 3})));
    assert_eq!(handler.step_id, StepId(3));
    dispatch(&mut handler, request(62, "ct/timeline-seek", json!({"ticks": 5})));
    assert_eq!(handler.step_id, StepId(5));
}

/// `ct/set-active-source-view` turns the formatted-view runner on for a
/// non-empty `viewPath`, and off for an empty or absent one.
#[test]
fn set_active_source_view_turns_the_formatted_view_on_and_off() {
    let mut handler = handler();
    let view = "/test/workdir/sourcemap-translate/calls.formatted.small";
    dispatch(
        &mut handler,
        request(71, "ct/set-active-source-view", json!({"viewPath": view})),
    );
    assert_eq!(handler.active_source_view_path.as_deref(), Some(view));
    dispatch(
        &mut handler,
        request(72, "ct/set-active-source-view", json!({"viewPath": ""})),
    );
    assert_eq!(
        handler.active_source_view_path, None,
        "an empty path turns the view off"
    );
}

// ---------------------------------------------------------------------------
// setBreakpoints
// ---------------------------------------------------------------------------

fn set_breakpoints(handler: &mut Handler, source: Value, breakpoints: Value) -> Vec<Value> {
    let sent = dispatch(
        handler,
        request(
            81,
            "setBreakpoints",
            json!({"source": source, "breakpoints": breakpoints}),
        ),
    );
    response_body(&sent, "setBreakpoints")["breakpoints"]
        .as_array()
        .expect("breakpoints")
        .clone()
}

/// A breakpoint whose source has no path cannot be bound: it is answered
/// unverified, with the reason, so the client shows it greyed out.
#[test]
fn a_breakpoint_without_a_source_path_is_unverified() {
    let mut handler = handler();
    let installed_before: Vec<_> = handler.breakpoints.keys().cloned().collect();
    let answered = set_breakpoints(&mut handler, json!({"name": "calls.small"}), json!([{"line": 2}]));
    assert_eq!(answered.len(), 1);
    assert_eq!(answered[0]["verified"], json!(false));
    assert_eq!(answered[0]["message"], "missing source path");
    assert_eq!(answered[0]["line"], json!(2));
    let installed_after: Vec<_> = handler.breakpoints.keys().cloned().collect();
    assert_eq!(installed_after, installed_before, "nothing is installed for it");
}

/// DAP columns start at 1, so `column: 0` — which clients that cannot omit
/// the key send for "no column" — is a line breakpoint, not one at column 0.
#[test]
fn a_breakpoint_at_column_zero_is_a_line_breakpoint() {
    let mut handler = handler();
    let answered = set_breakpoints(&mut handler, json!({"path": SOURCE}), json!([{"line": 2, "column": 0}]));
    assert_eq!(answered.len(), 1);
    assert!(answered[0].get("column").is_none(), "{:?}", answered[0]);
    assert!(
        handler.breakpoints.contains_key(&(SOURCE.to_string(), 2, None)),
        "{:?}",
        handler.breakpoints.keys()
    );
}

/// An empty `condition` means "no condition" (clients ship `""` as a
/// placeholder), not a condition to evaluate.
#[test]
fn an_empty_condition_is_no_condition() {
    let mut handler = handler();
    set_breakpoints(
        &mut handler,
        json!({"path": SOURCE}),
        json!([{"line": 2, "condition": ""}]),
    );
    let stored = &handler.breakpoints[&(SOURCE.to_string(), 2, None)];
    assert_eq!(stored.len(), 1);
    assert_eq!(stored[0].condition, None);
}

/// An empty `logMessage` means "not a logpoint": the entry is a breakpoint
/// that stops, not a logpoint that logs nothing and runs on.
#[test]
fn an_empty_log_message_is_a_breakpoint_not_a_logpoint() {
    let mut handler = handler();
    set_breakpoints(
        &mut handler,
        json!({"path": SOURCE}),
        json!([{"line": 2, "logMessage": ""}]),
    );
    assert!(handler.breakpoints.contains_key(&(SOURCE.to_string(), 2, None)));
    assert!(handler.tracepoints.is_empty(), "{:?}", handler.tracepoints.keys());
}

/// `setBreakpoints` replaces the source's whole set: breakpoints from the
/// previous request for the same source are gone.
#[test]
fn set_breakpoints_replaces_the_sources_breakpoints() {
    let mut handler = handler();
    set_breakpoints(&mut handler, json!({"path": SOURCE}), json!([{"line": 2}]));
    set_breakpoints(&mut handler, json!({"path": SOURCE}), json!([{"line": 3}]));
    let keys: Vec<_> = handler.breakpoints.keys().cloned().collect();
    assert_eq!(keys, vec![(SOURCE.to_string(), 3, None)]);
}

/// The replacement covers logpoints too: a logpoint the previous request
/// set is gone once a request for the same source no longer names it.
#[test]
fn set_breakpoints_replaces_the_sources_logpoints() {
    let mut handler = handler();
    set_breakpoints(
        &mut handler,
        json!({"path": SOURCE}),
        json!([{"line": 2, "logMessage": "at two"}]),
    );
    assert!(
        handler.tracepoints.contains_key(&(SOURCE.to_string(), 2, None)),
        "control: the logpoint is set"
    );
    set_breakpoints(&mut handler, json!({"path": SOURCE}), json!([{"line": 3}]));
    assert!(handler.tracepoints.is_empty(), "{:?}", handler.tracepoints.keys());
}

// ---------------------------------------------------------------------------
// Data breakpoints (watchpoints)
// ---------------------------------------------------------------------------

/// `setDataBreakpoints` with `entries`; the per-entry answers.
fn set_data_breakpoints(handler: &mut Handler, entries: Value) -> Vec<Value> {
    let body = response_body(
        &dispatch(
            handler,
            request(21, "setDataBreakpoints", json!({"breakpoints": entries})),
        ),
        "setDataBreakpoints",
    );
    body["breakpoints"].as_array().expect("one answer per entry").clone()
}

/// Each watchpoint the request admits gets an id, counted from 1 in the
/// request's order over the admitted entries; a refused entry gets none.
/// Clients pair each verdict with the watchpoint that asked for it by
/// these ids.
#[test]
fn admitted_watchpoints_are_numbered_from_one() {
    let mut handler = handler();
    let answers = set_data_breakpoints(
        &mut handler,
        json!([{"dataId": "total"}, {"dataId": "not_recorded"}, {"dataId": "total", "accessType": "write"}]),
    );
    assert_eq!(answers.len(), 3, "{answers:?}");
    assert_eq!(answers[0]["verified"], json!(true), "{answers:?}");
    assert_eq!(answers[0]["id"], json!(1), "{answers:?}");
    assert_eq!(answers[1]["verified"], json!(false), "{answers:?}");
    assert!(answers[1].get("id").is_none(), "a refused entry has no id: {answers:?}");
    assert_eq!(answers[2]["verified"], json!(true), "{answers:?}");
    assert_eq!(answers[2]["id"], json!(2), "{answers:?}");
}

/// A watchpoint `condition` of `""` is no condition, as for source
/// breakpoints: a client that cannot leave the key out sends it empty,
/// and reading it as a condition would refuse every watchpoint that
/// client sets (the recording cannot evaluate watchpoint conditions).
#[test]
fn an_empty_watchpoint_condition_is_no_condition() {
    let mut handler = handler();
    let answers = set_data_breakpoints(&mut handler, json!([{"dataId": "total", "condition": ""}]));
    assert_eq!(answers.len(), 1, "{answers:?}");
    assert_eq!(answers[0]["verified"], json!(true), "{answers:?}");
}

/// `dataBreakpointInfo` for a recorded variable says the watchpoint can
/// persist: its `dataId` is the variable's name, which means the same
/// thing in every session over this recording, so a client may keep it
/// across sessions.
#[test]
fn a_watchable_variable_can_persist() {
    let mut handler = handler();
    let body = response_body(
        &dispatch(
            &mut handler,
            request(22, "dataBreakpointInfo", json!({"name": "total"})),
        ),
        "dataBreakpointInfo",
    );
    assert_eq!(body["dataId"], json!("total"), "{body}");
    assert_eq!(body["canPersist"], json!(true), "{body}");
}
