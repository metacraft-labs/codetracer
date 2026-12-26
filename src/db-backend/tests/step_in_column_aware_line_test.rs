//! Step In on a column-aware trace goes to the next line or into the call the
//! line makes, not to the next column of the same line.
//!
//! ## The defect this pins
//!
//! The Nim compile-time tracer records one step per statement and
//! sub-expression: `let name = counterName(prefix, i)` is five steps of the
//! macro (the `let`, the callee, `prefix`, `i`, the call) before
//! `counterName`'s first step. Step In moved one recorded step, so from that
//! line it landed on the same line again, and a user had to press it five
//! times to enter `counterName`. The compile-time debugging tour's "step into
//! the helper" beat failed on exactly that.
//!
//! ## What is asserted
//!
//! On the trace nimsuggest's `traceExpand` writes for the macro below,
//! opened the way the replay server opens a `.ct` (`CTFSTraceReader::open`)
//! and driven through the handler's Step In (the entry both DAP `stepIn` and
//! `ct/step` reach):
//!
//!   1. the steps of line 15 carry columns (the trace is column-aware), so
//!      the test exercises the column-aware path;
//!   2. Step In from line 15 (i = 1) lands on line 8, the first step of
//!      `counterName`, in the call the macro makes;
//!   3. Step In on line 16, which calls nothing the trace records, lands on
//!      line 17, the next line, in the same call;
//!   4. Step In backwards from line 16 lands on the last step of
//!      `counterName`'s call, the call that line 15 made;
//!   5. the replay session's own Step In (the primitive the flow preloader
//!      steps with) still moves exactly one recorded step.
//!
//! Regression arms: on a materialized trace without columns Step In is still
//! the replay's one step (`step_in_line_only_trace_is_one_step`), and rr and
//! MCR handlers keep their replay's own Step In even over column-carrying
//! steps (`step_in_on_rr_and_mcr_handlers_is_the_replays_own_step`).
//!
//! ## The fixture
//!
//! `fixtures/nim_compile_time/macro_trace_defineCounters.ct` is the file
//! `nimsuggest --v3 --stdin` wrote for `traceExpand main.nim:25:1` on
//! `fixtures/nim_compile_time/main.nim` (CodeTracer's
//! `test-programs/nim_compile_time_demo/main.nim`), with the Nim fork at
//! metacraft-labs/nim 1bfa82068. No stand-ins: the production reader,
//! replay session and handler.
//!
//! Compile/run:
//!   cd src/db-backend && cargo test --test step_in_column_aware_line_test

#![cfg(feature = "nim-reader")]
#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;

use codetracer_trace_types::{
    CallKey, FunctionId, FunctionRecord, Line, PathId, StepId, TypeId, TypeKind, TypeRecord, TypeSpecificInfo,
    ValueRecord,
};
use db_backend::ctfs_trace_reader::CTFSTraceReader;
use db_backend::dap_handler::Handler;
use db_backend::db::{Db, DbCall, DbStep, EndOfProgram, MaterializedReplaySession};
use db_backend::in_memory_trace_reader::InMemoryTraceReader;
use db_backend::recreator_session::RecreatorArgs;
use db_backend::task::{Action, TraceKind};
use db_backend::trace_reader::TraceReader;

fn fixture() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/nim_compile_time/macro_trace_defineCounters.ct")
}

fn handler_on(reader: Arc<dyn TraceReader>) -> Handler {
    Handler::construct_with_reader_reading_host(TraceKind::Materialized, RecreatorArgs::default(), reader, false)
}

fn at(handler: &mut Handler, step: StepId) {
    handler.replay.jump_to(step).unwrap();
    handler.step_id = handler.replay.current_step_id();
    assert_eq!(handler.step_id, step);
}

fn step_of(reader: &dyn TraceReader, id: StepId) -> DbStep {
    *reader
        .step(id)
        .unwrap_or_else(|| panic!("step {id:?} is not in the trace"))
}

/// The first step on `line`, and the call it is in.
fn first_step_on(reader: &dyn TraceReader, line: i64) -> DbStep {
    (0..reader.step_count())
        .filter_map(|i| reader.step(StepId(i as i64)).copied())
        .find(|s| s.line.0 == line)
        .unwrap_or_else(|| panic!("no step on line {line}"))
}

fn function_of(reader: &dyn TraceReader, call_key: CallKey) -> String {
    let call = reader.call(call_key).unwrap();
    reader.function(call.function_id).unwrap().name.clone()
}

#[test]
fn step_in_enters_the_call_a_line_makes_and_otherwise_goes_to_the_next_line() {
    let reader: Arc<dyn TraceReader> = Arc::new(CTFSTraceReader::open(&fixture()).unwrap());
    let mut handler = handler_on(Arc::clone(&reader));

    // 1. Line 15 is several column steps of the macro, and carries columns.
    let line15 = first_step_on(&*reader, 15);
    assert!(
        line15.column.is_some(),
        "the trace's steps must carry columns, or this test does not exercise the column-aware Step In"
    );
    let same_line_steps = (line15.step_id.0..reader.step_count() as i64)
        .map(|i| step_of(&*reader, StepId(i)))
        .take_while(|s| s.line == line15.line && s.call_key == line15.call_key)
        .count();
    assert!(
        same_line_steps > 1,
        "line 15 should be several steps of the macro, got {same_line_steps}"
    );
    assert_eq!(function_of(&*reader, line15.call_key), "defineCounters");

    // 2. Step In from line 15 enters counterName at line 8.
    at(&mut handler, line15.step_id);
    handler.step_in(true).unwrap();
    let landed = step_of(&*reader, handler.step_id);
    assert_eq!(
        (landed.line.0, function_of(&*reader, landed.call_key)),
        (8, "counterName".to_string()),
        "Step In from line 15 should enter counterName at line 8, landed at step {:?}",
        landed
    );
    let callee = reader.call(landed.call_key).unwrap();
    assert_eq!(
        callee.parent_key, line15.call_key,
        "the call entered is the one line 15 makes"
    );
    assert_eq!(callee.step_id, landed.step_id, "Step In lands on the call's first step");

    // 3. Step In on line 16 (no recorded call) goes to line 17 in the macro.
    let line16 = (handler.step_id.0..reader.step_count() as i64)
        .map(|i| step_of(&*reader, StepId(i)))
        .find(|s| s.line.0 == 16 && s.call_key == line15.call_key)
        .expect("line 16 after the first call");
    at(&mut handler, line16.step_id);
    handler.step_in(true).unwrap();
    let landed = step_of(&*reader, handler.step_id);
    assert_eq!(
        (landed.line.0, landed.call_key),
        (17, line15.call_key),
        "Step In on a line without a call should go to the next line, landed at step {:?}",
        landed
    );

    // 4. Backwards from line 16: the last step of the call line 15 made.
    at(&mut handler, line16.step_id);
    handler.step_in(false).unwrap();
    let landed = step_of(&*reader, handler.step_id);
    assert_eq!(function_of(&*reader, landed.call_key), "counterName");
    assert_eq!(
        reader.call(landed.call_key).unwrap().parent_key,
        line15.call_key,
        "reverse Step In from line 16 should land in counterName's call, landed at step {:?}",
        landed
    );

    // 5. The replay primitive is still one recorded step.
    at(&mut handler, line15.step_id);
    handler.replay.step(Action::StepIn, true).unwrap();
    assert_eq!(handler.replay.current_step_id(), StepId(line15.step_id.0 + 1));
}

/// Two steps on line 1, then line 2, in one call; with or without columns.
fn two_step_line_trace(columns: bool) -> Arc<dyn TraceReader> {
    let mut db = Db::new(&PathBuf::from("/two-step-line"));
    let recorded = "/two-step-line/main.py".to_string();
    // PathId(0) is the reserved sentinel slot the CTFS loader also keeps.
    db.paths.push(String::new());
    db.paths.push(recorded.clone());
    db.register_path_version(recorded, PathId(1));
    db.types.push(TypeRecord {
        kind: TypeKind::Int,
        lang_type: "int".to_string(),
        specific_info: TypeSpecificInfo::None,
    });
    db.functions.push(FunctionRecord {
        path_id: PathId(1),
        line: Line(1),
        name: "<toplevel>".to_string(),
    });
    let call_key = CallKey(0);
    db.calls.push(DbCall {
        key: call_key,
        function_id: FunctionId(0),
        args: Vec::new(),
        return_value: ValueRecord::None { type_id: TypeId(0) },
        step_id: StepId(0),
        depth: 0,
        parent_key: CallKey(-1),
        children_keys: Vec::new(),
    });
    let make_step = |id: i64, line: i64, column: i64| DbStep {
        step_id: StepId(id),
        path_id: PathId(1),
        line: Line(line),
        column: if columns { Some(Line(column)) } else { None },
        call_key,
        global_call_key: call_key,
    };
    let steps = [make_step(0, 1, 1), make_step(1, 1, 9), make_step(2, 2, 1)];
    for step in steps.iter() {
        db.steps.push(*step);
        db.variables.push(Vec::new());
        db.instructions.push(Vec::new());
        db.compound.push(HashMap::new());
        db.cells.push(HashMap::new());
        db.variable_cells.push(HashMap::new());
    }
    db.step_map.push(HashMap::new()); // sentinel slot
    let mut path1_map: HashMap<usize, Vec<DbStep>> = HashMap::new();
    path1_map.insert(1, vec![steps[0], steps[1]]);
    path1_map.insert(2, vec![steps[2]]);
    db.step_map.push(path1_map);
    db.end_of_program = EndOfProgram::Normal;
    Arc::new(InMemoryTraceReader::new(db))
}

/// A materialized trace whose steps carry no column (a line-only recorder):
/// Step In is the replay's one step, so it stops on the line's second step,
/// as it always has. With columns, the same trace steps to line 2.
#[test]
fn step_in_line_only_trace_is_one_step() {
    let mut handler = handler_on(two_step_line_trace(false));
    at(&mut handler, StepId(0));
    handler.step_in(true).unwrap();
    assert_eq!(
        handler.step_id,
        StepId(1),
        "a trace without columns keeps one-step Step In"
    );

    let mut handler = handler_on(two_step_line_trace(true));
    at(&mut handler, StepId(0));
    handler.step_in(true).unwrap();
    assert_eq!(
        handler.step_id,
        StepId(2),
        "with columns, Step In goes to the next line"
    );
}

/// rr (`TraceKind::Recreator`) and MCR (`TraceKind::Emulator`) sessions keep
/// the replay's own Step In, even over steps that carry columns: their
/// replays already step by source line, and the column-aware handling runs
/// for `TraceKind::Materialized` only.
///
/// The one stand-in, and why it is not a mock: the replay under the rr / MCR
/// handler is the production `MaterializedReplaySession` over the
/// column-aware two-step trace, because an rr or MCR replay needs a recorded
/// process to run. What is under test is the handler's dispatch on the trace
/// kind, which is the same whichever replay sits below it; the replay's
/// Step In is the real one-step primitive.
#[test]
fn step_in_on_rr_and_mcr_handlers_is_the_replays_own_step() {
    for kind in [TraceKind::Recreator, TraceKind::Emulator] {
        let reader = two_step_line_trace(true);
        let replay = Box::new(MaterializedReplaySession::new(Arc::clone(&reader)));
        let mut handler =
            Handler::construct_with_replay_reading_host(kind, RecreatorArgs::default(), reader, replay, false);
        at(&mut handler, StepId(0));
        handler.step_in(true).unwrap();
        assert_eq!(
            handler.step_id,
            StepId(1),
            "{kind:?}: Step In must stay the replay's own step"
        );
    }
}
