//! Source motions never stop on an exec record that has no source position.
//!
//! # The defect
//!
//! The step table is indexed by exec record, so besides real steps it holds
//! the records the trace format says are NOT steps: `Raise` and `Catch`
//! markers and thread records. They carry no source line, and the readers
//! of line-only recordings give them line 0 to keep the index aligned with
//! `values.dat` and the call ranges. The depth-filtered walk behind Step Over / Reverse Step Over /
//! Step Out and the single-step walk behind Step Into / Reverse Step Into
//! treated them like any other step. A PHP recording, whose recorder writes
//! a `Catch` record in the catching function's frame when an exception
//! lands, showed it: Step Over across the call that threw stopped on the
//! `Catch` record, and the editor jumped to line 0 of the file.
//!
//! # What this file pins
//!
//! A synthetic trace shaped like that recording:
//!
//! ```text
//!   step  line  frame          what it models
//!   ----  ----  -------------  ----------------------------------------
//!     0    10   catcher  d=0   the call site that throws (`try { f(); }`)
//!     1    20   thrower  d=1   the callee's definition line
//!     2    21   thrower  d=1   `throw ...`
//!     3     0   catcher  d=0   the `Catch` exec record: no position
//!     4    12   catcher  d=0   the handler's first line
//!     5    13   catcher  d=0   the next line
//! ```
//!
//! * Step Over from the throwing call site lands on the handler (4), not 3.
//! * Reverse Step Over from the handler lands on the call site (0), not 3.
//! * Step Into from the throw (2) lands on the handler (4); Reverse Step
//!   Into from the handler lands on the throw (2).
//!
//! The vacuity guard checks that step 3 really has no position and sits in
//! the catcher's frame, at the depth both walks stop at: without that, the
//! old walk would have skipped it for another reason and these would pass
//! for the wrong one.
//!
//! A recording published without its sources has a position on NO step. There
//! the rule must not apply, or no motion could move:
//! `a_recording_without_any_source_position_still_steps` drives the same shape
//! with every line 0 and expects the depth rule alone.
//!
//! The boundaries of the record are where the motions can go no further: with
//! a marker before the first step or after the last one, arriving at that step
//! says so, and a further motion that way says the limit was already reached.
//!
//! # Mocking
//!
//! None: a real `Db` behind the real `InMemoryTraceReader`, driven through
//! the production `Handler`.
//!
//! Compile/run:
//!   cargo test --manifest-path src/db-backend/Cargo.toml --test step_motions_skip_exec_markers_test

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, mpsc};

use codetracer_trace_types::{
    CallKey, FunctionId, FunctionRecord, Line, PathId, StepId, TypeId, TypeKind, TypeRecord, TypeSpecificInfo,
    ValueRecord,
};
use db_backend::dap::{DapMessage, ProtocolMessage, Request};
use db_backend::dap_handler::Handler;
use db_backend::db::{Db, DbCall, DbStep, EndOfProgram};
use db_backend::in_memory_trace_reader::InMemoryTraceReader;
use db_backend::recreator_session::RecreatorArgs;
use db_backend::task::{Action, GoToTicksArguments, StepArg, TraceKind};
use db_backend::trace_reader::{TraceReader, has_source_position};

const NO_CALL: CallKey = CallKey(-1);
const CATCHER: CallKey = CallKey(0);
const THROWER: CallKey = CallKey(1);
const CATCH_RECORD: StepId = StepId(3);

/// `(line, frame)` per exec record: the trace drawn in the module header.
const WITH_CATCH_RECORD: [(i64, CallKey); 6] = [
    (10, CATCHER),
    (20, THROWER),
    (21, THROWER),
    (0, CATCHER), // the `Catch` exec record
    (12, CATCHER),
    (13, CATCHER),
];

/// The thrower's `Raise` record and the catcher's `Catch` record, both without
/// a position, between the throwing line and the handler.
const WITH_RAISE_AND_CATCH_RECORDS: [(i64, CallKey); 6] = [
    (10, CATCHER),
    (20, THROWER),
    (0, THROWER), // the `Raise` exec record
    (0, CATCHER), // the `Catch` exec record
    (12, CATCHER),
    (13, CATCHER),
];
const RAISE_RECORD: StepId = StepId(2);
const CATCH_AFTER_RAISE: StepId = StepId(3);

fn build_trace(trace_dir: &PathBuf, specs: &[(i64, CallKey)]) -> Arc<dyn TraceReader> {
    Arc::new(InMemoryTraceReader::new(build_db(trace_dir, specs)))
}

fn build_db(trace_dir: &PathBuf, specs: &[(i64, CallKey)]) -> Db {
    let recorded = trace_dir.join("program.php").display().to_string();
    let mut db = Db::new(trace_dir);
    db.paths.push(String::new());
    db.paths.push(recorded.clone());
    db.register_path_version(recorded, PathId(1));
    db.types.push(TypeRecord {
        kind: TypeKind::Int,
        lang_type: "int".to_string(),
        specific_info: TypeSpecificInfo::None,
    });
    for (name, line) in [("catcher", 9), ("thrower", 20)] {
        db.functions.push(FunctionRecord {
            path_id: PathId(1),
            line: Line(line),
            name: name.to_string(),
        });
    }
    for (key, function_id, step_id, depth, parent) in [(0, 0, 0, 0, NO_CALL), (1, 1, 1, 1, CATCHER)] {
        db.calls.push(DbCall {
            key: CallKey(key),
            function_id: FunctionId(function_id),
            args: Vec::new(),
            return_value: ValueRecord::None { type_id: TypeId(0) },
            step_id: StepId(step_id),
            depth,
            parent_key: parent,
            children_keys: Vec::new(),
        });
    }
    let mut step_map_for_path: HashMap<usize, Vec<DbStep>> = HashMap::new();
    for (index, (line, call)) in specs.iter().enumerate() {
        let step = DbStep {
            step_id: StepId(index as i64),
            path_id: PathId(1),
            line: Line(*line),
            column: None,
            call_key: *call,
            global_call_key: *call,
        };
        db.steps.push(step);
        db.variables.push(Vec::new());
        db.instructions.push(Vec::new());
        db.compound.push(HashMap::new());
        db.cells.push(HashMap::new());
        db.variable_cells.push(HashMap::new());
        if *line > 0 {
            step_map_for_path.entry(*line as usize).or_default().push(step);
        }
    }
    db.step_map.push(HashMap::new());
    db.step_map.push(step_map_for_path);
    db.end_of_program = EndOfProgram::Normal;
    db
}

/// A handler at the trace's entry (step 0). Starting positions are reached
/// with real motions or jumps from there, never by assigning
/// `handler.step_id`: the handler and its replay session each keep a cursor,
/// and only the motions and jumps keep the two in step. (`handler_over` sets
/// step 0, where the session starts too.)
fn handler_at_entry(tag: &str) -> (Handler, Arc<dyn TraceReader>) {
    handler_over(tag, &WITH_CATCH_RECORD)
}

fn handler_over(tag: &str, specs: &[(i64, CallKey)]) -> (Handler, Arc<dyn TraceReader>) {
    let dir = std::env::temp_dir().join(format!("exec_marker_{tag}_{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("create trace dir");
    let reader = build_trace(&dir, specs);
    let mut handler =
        Handler::construct_with_reader(TraceKind::Materialized, RecreatorArgs::default(), reader.clone(), false);
    // The replay session starts at step 0; the handler's cursor is set to
    // the same step.
    handler.step_id = StepId(0);
    (handler, reader)
}

/// Put the session on `record` as a jump does (`ct/goto-ticks`, which an
/// event or a history row sends): the way a session comes to stand on a
/// marker.
fn jump_to_record(handler: &mut Handler, record: StepId) {
    let (tx, _rx) = mpsc::channel::<DapMessage>();
    let request = Request {
        base: ProtocolMessage {
            seq: 1,
            type_: "request".to_string(),
        },
        command: "ct/goto-ticks".to_string(),
        arguments: serde_json::json!({ "threadId": 1 }),
    };
    handler
        .goto_ticks(
            request,
            GoToTicksArguments {
                thread_id: 0,
                ticks: record.0,
            },
            tx,
        )
        .expect("the jump runs");
    assert_eq!(handler.step_id, record, "the jump lands on the record itself");
}

/// Step Into one step at a time until the cursor reaches `target`. Step
/// Into visits every positioned step, so it reaches any of them.
fn step_into_until(handler: &mut Handler, target: StepId) {
    for _ in 0..10 {
        if handler.step_id == target {
            return;
        }
        handler.step_in(true).expect("step into");
    }
    panic!("never reached {target:?}; stopped at {:?}", handler.step_id);
}

/// The vacuity guard: the `Catch` record is position-less and in the
/// catcher's frame, so a depth-only walk from the call site would stop on it.
fn assert_catch_record_is_a_trap(reader: &Arc<dyn TraceReader>) {
    let record = reader.step(CATCH_RECORD).expect("the Catch record exists");
    assert!(
        !has_source_position(record),
        "the Catch record must have no source position"
    );
    assert_eq!(
        record.call_key, CATCHER,
        "the Catch record must sit in the catcher's frame, at the depth Step Over stops at"
    );
}

#[test]
fn step_over_across_a_throwing_call_lands_on_the_handler() {
    let (mut handler, reader) = handler_at_entry("next");
    assert_catch_record_is_a_trap(&reader);
    handler.next(true).expect("step over");
    assert_eq!(
        handler.step_id,
        StepId(4),
        "Step Over from the throwing call site must land on the handler's first line, \
         not on the position-less Catch record"
    );
}

#[test]
fn reverse_step_over_from_the_handler_lands_on_the_call_site() {
    let (mut handler, reader) = handler_at_entry("back");
    assert_catch_record_is_a_trap(&reader);
    step_into_until(&mut handler, StepId(4));
    handler.next(false).expect("reverse step over");
    assert_eq!(
        handler.step_id,
        StepId(0),
        "Reverse Step Over from the handler must land on the throwing call site, \
         not on the position-less Catch record"
    );
}

#[test]
fn step_into_from_the_throw_lands_on_the_handler_and_back() {
    let (mut handler, reader) = handler_at_entry("in");
    assert_catch_record_is_a_trap(&reader);
    step_into_until(&mut handler, StepId(2));
    handler.step_in(true).expect("step into");
    assert_eq!(
        handler.step_id,
        StepId(4),
        "Step Into from the throw must land on the handler, not on the Catch record"
    );
    handler.step_in(false).expect("reverse step into");
    assert_eq!(
        handler.step_id,
        StepId(2),
        "Reverse Step Into from the handler must land back on the throw, not on the Catch record"
    );
}

/// A recording whose steps all lack a source position (its sources were
/// withheld) still steps: into, by one record both ways, and out of a call.
#[test]
fn a_recording_without_any_source_position_still_steps() {
    let specs = WITH_CATCH_RECORD.map(|(_, frame)| (0, frame));
    let (mut handler, reader) = handler_over("unpositioned", &specs);
    assert!(
        (0..specs.len() as i64).all(|id| reader.step(StepId(id)).is_some_and(|s| !has_source_position(s))),
        "no step of this recording may have a source position"
    );
    handler.step_in(true).expect("step into");
    assert_eq!(handler.step_id, StepId(1), "Step Into must enter the callee");
    handler.step_in(false).expect("reverse step into");
    assert_eq!(
        handler.step_id,
        StepId(0),
        "Reverse Step Into must return to the call site"
    );
    handler.step_in(true).expect("step into");
    handler.step_out(true).expect("step out");
    assert_eq!(handler.step_id, StepId(3), "Step Out must leave the callee's frame");
}

/// One motion as a client's request runs it, and the notifications it sent.
fn motion(handler: &mut Handler, action: Action, reverse: bool) -> Vec<String> {
    let (tx, rx) = mpsc::channel::<DapMessage>();
    let request = Request {
        base: ProtocolMessage {
            seq: 1,
            type_: "request".to_string(),
        },
        command: "motion".to_string(),
        arguments: serde_json::json!({ "threadId": 1 }),
    };
    let arg = StepArg {
        action,
        reverse,
        repeat: 1,
        complete: false,
        skip_internal: false,
        skip_no_source: false,
    };
    handler.step(request, arg, tx).expect("the motion runs");
    rx.try_iter()
        .filter_map(|message| match message {
            DapMessage::Event(event) => event.body.get("text").and_then(|t| t.as_str()).map(str::to_string),
            _ => None,
        })
        .collect()
}

#[test]
fn the_record_limits_are_the_first_and_last_steps_with_a_position() {
    let specs = [(0, CATCHER), (10, CATCHER), (11, CATCHER), (12, CATCHER), (0, CATCHER)];
    let (mut handler, reader) = handler_over("limits", &specs);
    for marker in [reader.first_step_id(), reader.last_step_id()] {
        let marker = reader.step(marker.expect("a boundary record")).expect("its step");
        assert!(
            !has_source_position(marker),
            "both boundary records must be markers, or this test shows nothing"
        );
    }
    handler.step_in(true).expect("step into");
    assert_eq!(handler.step_id, StepId(1));

    let none: Vec<String> = Vec::new();
    assert_eq!(motion(&mut handler, Action::Next, false), none, "not at a limit yet");
    assert_eq!(handler.step_id, StepId(2));
    assert_eq!(motion(&mut handler, Action::Next, false), ["End of record reached"]);
    assert_eq!(handler.step_id, StepId(3));
    assert_eq!(
        motion(&mut handler, Action::StepIn, false),
        ["Limit of record at the end already reached!"]
    );
    assert_eq!(handler.step_id, StepId(3), "the trailing marker is no place to stop");

    assert_eq!(motion(&mut handler, Action::Next, true), none);
    assert_eq!(
        motion(&mut handler, Action::Next, true),
        ["Beginning of record reached"]
    );
    assert_eq!(handler.step_id, StepId(1));
    assert_eq!(
        motion(&mut handler, Action::StepIn, true),
        ["Limit of record at the beginning already reached!"]
    );
    assert_eq!(handler.step_id, StepId(1), "the leading marker is no place to stop");
}

/// A session can stand on a marker: a jump to an event or a tick puts it on
/// the `Raise` record. A motion from there still stops only on a step with a
/// position, because one follows; it does not go from marker to marker.
#[test]
fn step_out_from_a_raise_record_lands_on_the_handler() {
    let (mut handler, _reader) = handler_over("raise_out", &WITH_RAISE_AND_CATCH_RECORDS);
    jump_to_record(&mut handler, RAISE_RECORD);
    handler.step_out(true).expect("step out");
    assert_eq!(
        handler.step_id,
        StepId(4),
        "Step Out from the Raise record must land on the handler's first line, not on the Catch record"
    );
}

#[test]
fn step_into_from_a_raise_record_passes_over_the_catch_record() {
    let (mut handler, _reader) = handler_over("raise_in", &WITH_RAISE_AND_CATCH_RECORDS);
    jump_to_record(&mut handler, RAISE_RECORD);
    handler.step_in(true).expect("step into");
    assert_eq!(
        handler.step_id,
        StepId(4),
        "Step Into from the Raise record must pass over the Catch record to the handler"
    );
}

#[test]
fn reverse_step_into_from_a_catch_record_passes_over_the_raise_record() {
    let (mut handler, _reader) = handler_over("catch_back", &WITH_RAISE_AND_CATCH_RECORDS);
    jump_to_record(&mut handler, CATCH_AFTER_RAISE);
    handler.step_in(false).expect("reverse step into");
    assert_eq!(
        handler.step_id,
        StepId(1),
        "Reverse Step Into from the Catch record must pass over the Raise record to the throwing line"
    );
}

/// Step Out and Reverse Step Out pass over the `Catch` record as Step Over
/// does: from the thrower's last line forward to the handler, backward to the
/// call site.
#[test]
fn step_out_of_the_thrower_lands_on_the_handler() {
    let (mut handler, reader) = handler_at_entry("out");
    assert_catch_record_is_a_trap(&reader);
    step_into_until(&mut handler, StepId(2));
    handler.step_out(true).expect("step out");
    assert_eq!(
        handler.step_id,
        StepId(4),
        "Step Out of the thrower must land on the handler's first line, not on the Catch record"
    );
}

#[test]
fn reverse_step_out_of_the_thrower_lands_on_the_call_site() {
    let (mut handler, reader) = handler_at_entry("out_back");
    assert_catch_record_is_a_trap(&reader);
    step_into_until(&mut handler, StepId(2));
    handler.step_out(false).expect("reverse step out");
    assert_eq!(
        handler.step_id,
        StepId(0),
        "Reverse Step Out of the thrower must land on its call site"
    );
}

/// On a trailing marker with no step with a position after it, Step Over
/// has nowhere to go: it keeps its place and says the end is reached. It
/// starts on the first of two trailing markers, so a motion that would go
/// from marker to marker has somewhere to go.
#[test]
fn step_over_from_a_trailing_marker_stays_and_says_the_end_is_reached() {
    let specs = [(10, CATCHER), (11, CATCHER), (12, CATCHER), (0, CATCHER), (0, CATCHER)];
    let (mut handler, reader) = handler_over("trailing", &specs);
    let first_marker = StepId(3);
    for marker in [first_marker, reader.last_step_id().expect("a last record")] {
        assert!(
            !has_source_position(reader.step(marker).expect("its step")),
            "the last two records must be markers"
        );
    }
    jump_to_record(&mut handler, first_marker);
    assert_eq!(
        motion(&mut handler, Action::Next, false),
        ["Limit of record at the end already reached!"]
    );
    assert_eq!(
        handler.step_id, first_marker,
        "nothing with a position follows, so Step Over keeps its place"
    );
}

/// Whether a recording has any step with a position is worked out once and
/// kept; a "no" is asked again when the recording grows, as a live recording
/// does.
#[test]
fn a_recording_without_positions_is_asked_again_when_it_grows() {
    let dir = std::env::temp_dir().join(format!("exec_marker_grows_{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("create trace dir");
    let mut reader = InMemoryTraceReader::new(build_db(&dir, &[(0, CATCHER), (0, CATCHER)]));
    assert!(!reader.source_positions_recorded(), "two markers: no position");
    let step = DbStep {
        step_id: StepId(2),
        path_id: PathId(1),
        line: Line(10),
        column: None,
        call_key: CATCHER,
        global_call_key: CATCHER,
    };
    reader.db.steps.push(step);
    assert!(
        reader.source_positions_recorded(),
        "the recording grew by a step with a position, so the kept \"no\" no longer holds"
    );
}
