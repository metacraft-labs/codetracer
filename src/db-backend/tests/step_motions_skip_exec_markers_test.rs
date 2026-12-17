//! Source motions never stop on an exec record that has no source position.
//!
//! # The defect
//!
//! The step table is indexed by exec record, so besides real steps it holds
//! the records the trace format says are NOT steps: `Raise` and `Catch`
//! markers and thread records. They carry no source line, and the readers
//! give them line 0 to keep the index aligned with `values.dat` and the call
//! ranges. The depth-filtered walk behind Step Over / Reverse Step Over /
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
use std::sync::Arc;

use codetracer_trace_types::{
    CallKey, FunctionId, FunctionRecord, Line, PathId, StepId, TypeId, TypeKind, TypeRecord, TypeSpecificInfo,
    ValueRecord,
};
use db_backend::dap_handler::Handler;
use db_backend::db::{Db, DbCall, DbStep, EndOfProgram};
use db_backend::in_memory_trace_reader::InMemoryTraceReader;
use db_backend::recreator_session::RecreatorArgs;
use db_backend::task::TraceKind;
use db_backend::trace_reader::{TraceReader, has_source_position};

const NO_CALL: CallKey = CallKey(-1);
const CATCHER: CallKey = CallKey(0);
const THROWER: CallKey = CallKey(1);
const CATCH_RECORD: StepId = StepId(3);

fn build_trace(trace_dir: &PathBuf) -> Arc<dyn TraceReader> {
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
    let specs: [(i64, CallKey); 6] = [
        (10, CATCHER),
        (20, THROWER),
        (21, THROWER),
        (0, CATCHER), // the `Catch` exec record
        (12, CATCHER),
        (13, CATCHER),
    ];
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
    Arc::new(InMemoryTraceReader::new(db))
}

/// A handler at the trace's entry (step 0). Starting positions are reached
/// with real motions from there, never by assigning `handler.step_id`: the
/// handler and its replay session each keep a cursor, and only the motions
/// keep the two in step.
fn handler_at_entry(tag: &str) -> (Handler, Arc<dyn TraceReader>) {
    let dir = std::env::temp_dir().join(format!("exec_marker_{tag}_{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("create trace dir");
    let reader = build_trace(&dir);
    let mut handler =
        Handler::construct_with_reader(TraceKind::Materialized, RecreatorArgs::default(), reader.clone(), false);
    handler.step_id = StepId(0);
    (handler, reader)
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
