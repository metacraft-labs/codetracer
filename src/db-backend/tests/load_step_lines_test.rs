//! `ct/load-step-lines` answers the executed lines around a location.
//!
//! The Step List pane asks for the rows it shows, either side of the current
//! step (Viewport-Driven-Loading V1/V2: its measured height is sent as both
//! `backwardCount` and `forwardCount`). These tests pin what the answer is:
//! the steps in `[rrTicks - backwardCount, rrTicks + forwardCount)`, each with
//! its `delta` relative to the requested step and its source text, a
//! synthesised `Call` / `Return` row wherever the call depth changes, the
//! requested location echoed back, and the whole window in one response.
//!
//! The handler is built over an in-memory materialized trace — two calls,
//! five steps — because the property is the request handling and the line
//! walk, which need no recorded program; the source file is written to disk
//! because the loader reads each step's text from it, as it does for a real
//! recording. Nothing is mocked: the request goes through `Handler`'s real
//! `load_step_lines` and its real `StepLinesLoader`.
//!
//! # Where a row's text comes from
//!
//! Each line row also says where its text was read (`sourceOrigin`): the
//! recording's own copy of the VERSION its step ran (`payload`) when the
//! recording has one, otherwise the replay host's file at the row's path,
//! reported as unverified (`working-tree`), otherwise nothing (`unavailable`).
//! A hot code reload records one path in several versions while the working
//! tree holds at most one of them, and a working tree edited after recording
//! holds none, so the text a row shows is only trustworthy with its label.
//! The rule the hot-code-reload integration tests apply to real recordings
//! (`test_harness::step_lines`) is pinned here first, on rows whose every input
//! is known: a two-version path with each version bundled, a bundle missing a
//! version, an edited working tree, and a file that is gone.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

mod test_harness;

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, mpsc};

use codetracer_trace_types::{
    CallKey, FunctionId, FunctionRecord, Line, PathId, StepId, TypeId, TypeKind, TypeRecord, TypeSpecificInfo,
    ValueRecord,
};
use db_backend::dap::{DapMessage, ProtocolMessage, Request};
use db_backend::dap_handler::Handler;
use db_backend::db::{Db, DbCall, DbStep, EndOfProgram};
use db_backend::expr_loader::bundled_source_path;
use db_backend::in_memory_trace_reader::InMemoryTraceReader;
use db_backend::recreator_session::RecreatorArgs;
use db_backend::task::{LoadStepLinesArg, Location, RRTicks, TraceKind};
use db_backend::trace_reader::TraceReader;
use serde_json::Value as JsonValue;
use test_harness::step_lines::{
    ORIGIN_PAYLOAD, ORIGIN_WORKING_TREE, RowFailure, StepLineRow, check_recorded_or_unverified, edit_after_recording,
    host_line_now, line_of,
};

const SOURCE: &str = "a = 1\nb = helper(a)\nprint(b)\n\n\n\n\n\n\ndef helper(x):\n  y = x + 1\n  return y\n";

/// `main` runs lines 1, 2, then `helper` (depth 1) runs lines 11 and 12,
/// then `main` resumes on line 3:
///
/// | step | line | call      | depth |
/// |------|------|-----------|-------|
/// | 0    | 1    | main (0)  | 0     |
/// | 1    | 2    | main (0)  | 0     |
/// | 2    | 11   | helper (1)| 1     |
/// | 3    | 12   | helper (1)| 1     |
/// | 4    | 3    | main (0)  | 0     |
fn build_trace(dir: &std::path::Path) -> (Arc<dyn TraceReader>, String) {
    let recorded = dir.join("program.py").display().to_string();
    std::fs::write(&recorded, SOURCE).expect("write source");
    let mut db = Db::new(&dir.to_path_buf());
    db.paths.push(String::new());
    db.paths.push(recorded.clone());
    db.register_path_version(recorded.clone(), PathId(1));
    db.types.push(TypeRecord {
        kind: TypeKind::Int,
        lang_type: "int".to_string(),
        specific_info: TypeSpecificInfo::None,
    });
    db.functions.push(FunctionRecord {
        path_id: PathId(1),
        line: Line(1),
        name: "main".to_string(),
    });
    db.functions.push(FunctionRecord {
        path_id: PathId(1),
        line: Line(10),
        name: "helper".to_string(),
    });
    db.calls.push(DbCall {
        key: CallKey(0),
        function_id: FunctionId(0),
        args: Vec::new(),
        return_value: ValueRecord::None { type_id: TypeId(0) },
        step_id: StepId(0),
        depth: 0,
        parent_key: CallKey(-1),
        children_keys: vec![CallKey(1)],
    });
    db.calls.push(DbCall {
        key: CallKey(1),
        function_id: FunctionId(1),
        args: Vec::new(),
        return_value: ValueRecord::None { type_id: TypeId(0) },
        step_id: StepId(2),
        depth: 1,
        parent_key: CallKey(0),
        children_keys: Vec::new(),
    });
    let make_step = |id: i64, line: i64, call: i64| DbStep {
        step_id: StepId(id),
        path_id: PathId(1),
        line: Line(line),
        column: None,
        call_key: CallKey(call),
        global_call_key: CallKey(call),
    };
    let steps = [
        make_step(0, 1, 0),
        make_step(1, 2, 0),
        make_step(2, 11, 1),
        make_step(3, 12, 1),
        make_step(4, 3, 0),
    ];
    push_steps(&mut db, &steps);
    (Arc::new(InMemoryTraceReader::new(db)), recorded)
}

/// Appends `steps` (in step-id order) with empty per-step value tables, and
/// indexes them by path id and line (`Db::step_map`, one entry per path id
/// from 0, which is the empty path).
fn push_steps(db: &mut Db, steps: &[DbStep]) {
    let mut by_path: Vec<HashMap<usize, Vec<DbStep>>> = vec![HashMap::new(); db.paths.len()];
    for step in steps {
        db.steps.push(*step);
        db.variables.push(Vec::new());
        db.instructions.push(Vec::new());
        db.compound.push(HashMap::new());
        db.cells.push(HashMap::new());
        db.variable_cells.push(HashMap::new());
        by_path[step.path_id.0]
            .entry(step.line.0 as usize)
            .or_default()
            .push(*step);
    }
    for path_steps in by_path {
        db.step_map.push(path_steps);
    }
    db.end_of_program = EndOfProgram::Normal;
}

/// Version 1 of the reloaded program, and version 2, which changes line 2:
/// the only line where the version a row is rendered against shows.
const RELOADED_V1: &str = "x = 1\ny = x * 2\nprint(y)\n";
const RELOADED_V2: &str = "x = 1\ny = x * 3\nprint(y)\n";

/// The steps of a recording that ran [`RELOADED_V1`] once, was hot-reloaded,
/// and ran [`RELOADED_V2`] once: `(path id, line)`, all in one call of `main`.
/// A reload records the new version under a path id of its own that carries
/// the same path string (`Db::register_path_version`), so path id 1 is
/// version 0 and path id 2 is version 1.
const RELOADED_STEPS: [(usize, i64); 6] = [(1, 1), (1, 2), (1, 3), (2, 1), (2, 2), (2, 3)];

/// A materialized trace of `steps` (`(path id, line)`, in order) over one
/// recorded path in `versions` versions — path ids `1..=versions`, all
/// carrying `recorded` — all in one call of `main`. Nothing is written to
/// disk.
fn single_call_trace(workdir: &Path, recorded: &str, versions: usize, steps: &[(usize, i64)]) -> Arc<dyn TraceReader> {
    let mut db = Db::new(&workdir.to_path_buf());
    db.paths.push(String::new());
    for version in 1..=versions {
        db.paths.push(recorded.to_string());
        db.register_path_version(recorded.to_string(), PathId(version));
    }
    db.types.push(TypeRecord {
        kind: TypeKind::Int,
        lang_type: "int".to_string(),
        specific_info: TypeSpecificInfo::None,
    });
    db.functions.push(FunctionRecord {
        path_id: PathId(1),
        line: Line(1),
        name: "main".to_string(),
    });
    db.calls.push(DbCall {
        key: CallKey(0),
        function_id: FunctionId(0),
        args: Vec::new(),
        return_value: ValueRecord::None { type_id: TypeId(0) },
        step_id: StepId(0),
        depth: 0,
        parent_key: CallKey(-1),
        children_keys: Vec::new(),
    });
    let steps: Vec<DbStep> = steps
        .iter()
        .enumerate()
        .map(|(id, &(path_id, line))| DbStep {
            step_id: StepId(id as i64),
            path_id: PathId(path_id),
            line: Line(line),
            column: None,
            call_key: CallKey(0),
            global_call_key: CallKey(0),
        })
        .collect();
    push_steps(&mut db, &steps);
    Arc::new(InMemoryTraceReader::new(db))
}

/// Writes `text` as the recording's own copy of version `generation` of
/// `recorded`, under the bundle `root`, at the place the engine looks for it
/// (`bundled_source_path`, the mapping the bundle extraction writes through).
fn bundle(root: &Path, recorded: &str, generation: i64, text: &str) {
    let destination = bundled_source_path(root, Path::new(recorded), generation);
    std::fs::create_dir_all(destination.parent().expect("a bundled copy has a parent")).expect("bundle dir");
    std::fs::write(&destination, text).expect("write bundled copy");
}

fn materialized_handler(reader: &Arc<dyn TraceReader>) -> Handler {
    Handler::construct_with_reader(
        TraceKind::Materialized,
        RecreatorArgs::default(),
        Arc::clone(reader),
        false,
    )
}

/// Every row from step 0 to the end of a trace of `steps` steps.
fn whole_trace(handler: &mut Handler, steps: usize) -> Vec<StepLineRow> {
    let arg = LoadStepLinesArg {
        location: Location {
            rr_ticks: RRTicks(0),
            function_name: "main".to_string(),
            ..Location::default()
        },
        backward_count: 0,
        forward_count: steps,
    };
    let (success, message, body) = send(handler, &arg);
    assert!(success, "ct/load-step-lines failed: {message:?}");
    StepLineRow::rows_of(&body).expect("decode the rows")
}

/// `(step, text, sourceOrigin)` of every line row.
fn shown(rows: &[StepLineRow]) -> Vec<(i64, String, Option<String>)> {
    rows.iter()
        .filter(|row| row.is_line())
        .map(|row| (row.rr_ticks, row.source_line.clone(), row.source_origin.clone()))
        .collect()
}

fn labelled(step: i64, text: &str, origin: &str) -> (i64, String, Option<String>) {
    (step, text.to_string(), Some(origin.to_string()))
}

fn request(arg: &LoadStepLinesArg) -> Request {
    Request {
        base: ProtocolMessage {
            seq: 7,
            type_: "request".to_string(),
        },
        command: "ct/load-step-lines".to_string(),
        arguments: serde_json::to_value(arg).expect("serialize arg"),
    }
}

/// Sends the request through `Handler::load_step_lines` and returns the one
/// response's `(success, message, body)`.
fn send(handler: &mut Handler, arg: &LoadStepLinesArg) -> (bool, Option<String>, JsonValue) {
    let (tx, rx) = mpsc::channel::<DapMessage>();
    let req = request(arg);
    let parsed: LoadStepLinesArg = req.load_args().expect("the arm's own argument decode");
    handler.load_step_lines(req, parsed, tx).expect("load_step_lines");
    let mut found = None;
    while let Ok(msg) = rx.try_recv() {
        if let DapMessage::Response(resp) = msg
            && resp.command == "ct/load-step-lines"
        {
            assert!(found.is_none(), "more than one ct/load-step-lines response");
            found = Some((resp.success, resp.message.clone(), resp.body));
        }
    }
    found.expect("no ct/load-step-lines response")
}

fn location_at(reader: &Arc<dyn TraceReader>, step: i64, path: &str) -> Location {
    let step_record = reader.step(StepId(step)).expect("step");
    Location {
        path: path.to_string(),
        line: step_record.line.0,
        rr_ticks: RRTicks(step),
        callstack_depth: if step_record.call_key == CallKey(1) { 1 } else { 0 },
        function_name: if step_record.call_key == CallKey(1) {
            "helper".to_string()
        } else {
            "main".to_string()
        },
        ..Location::default()
    }
}

/// `(kind, delta, line, sourceLine)` of every answered row.
fn rows(body: &JsonValue) -> Vec<(i64, i64, i64, String)> {
    body["results"]
        .as_array()
        .expect("results")
        .iter()
        .map(|r| {
            (
                r["kind"].as_i64().expect("kind"),
                r["delta"].as_i64().expect("delta"),
                r["location"]["line"].as_i64().expect("line"),
                r["sourceLine"].as_str().expect("sourceLine").to_string(),
            )
        })
        .collect()
}

const LINE: i64 = 0;
const CALL: i64 = 1;
const RETURN: i64 = 2;

#[test]
fn the_window_around_a_step_is_its_lines_with_call_and_return_rows() {
    let dir = tempfile::tempdir().expect("tempdir");
    let (reader, path) = build_trace(dir.path());
    let mut handler = Handler::construct_with_reader(
        TraceKind::Materialized,
        RecreatorArgs::default(),
        Arc::clone(&reader),
        false,
    );

    // Two rows either side of step 2 (the first line of `helper`): steps
    // 0..=3 — the window is `[2 - 2, 2 + 2)`.
    let arg = LoadStepLinesArg {
        location: location_at(&reader, 2, &path),
        backward_count: 2,
        forward_count: 2,
    };
    let (success, message, body) = send(&mut handler, &arg);
    assert!(success, "ct/load-step-lines failed: {message:?}");

    // The request started inside `helper` (depth 1), so the walk first sees
    // `main`'s depth-0 lines as a return out of `helper`, then the call into
    // it again: a row per depth change, carrying its step's delta.
    assert_eq!(
        rows(&body),
        vec![
            (RETURN, -2, 1, "return from call helper".to_string()),
            (LINE, -2, 1, "a = 1".to_string()),
            (LINE, -1, 2, "b = helper(a)".to_string()),
            (CALL, 0, 11, "call helper".to_string()),
            (LINE, 0, 11, "  y = x + 1".to_string()),
            (LINE, 1, 12, "  return y".to_string()),
        ]
    );
    assert_eq!(body["argLocation"]["rrTicks"], 2, "the requested location is echoed");
    assert_eq!(body["finish"], true, "the whole window is one answer");
}

#[test]
fn the_window_is_clipped_at_both_ends_of_the_trace() {
    let dir = tempfile::tempdir().expect("tempdir");
    let (reader, path) = build_trace(dir.path());
    let mut handler = Handler::construct_with_reader(
        TraceKind::Materialized,
        RecreatorArgs::default(),
        Arc::clone(&reader),
        false,
    );

    // Ten rows either side of step 4 cannot go before step 0 or past the
    // last step; the deltas stay relative to the requested step.
    let arg = LoadStepLinesArg {
        location: location_at(&reader, 4, &path),
        backward_count: 10,
        forward_count: 10,
    };
    let (success, message, body) = send(&mut handler, &arg);
    assert!(success, "ct/load-step-lines failed: {message:?}");
    let lines: Vec<(i64, i64)> = rows(&body)
        .into_iter()
        .filter(|r| r.0 == LINE)
        .map(|r| (r.1, r.2))
        .collect();
    assert_eq!(lines, vec![(-4, 1), (-3, 2), (-2, 11), (-1, 12), (0, 3)]);
    let events: Vec<(i64, i64)> = rows(&body)
        .into_iter()
        .filter(|r| r.0 != LINE)
        .map(|r| (r.0, r.1))
        .collect();
    assert_eq!(
        events,
        vec![(CALL, -2), (RETURN, 0)],
        "one call into helper, one return"
    );
}

#[test]
fn a_trace_that_is_not_materialized_is_refused_by_name() {
    let dir = tempfile::tempdir().expect("tempdir");
    let (reader, path) = build_trace(dir.path());
    let mut handler = Handler::construct_with_reader(
        TraceKind::Recreator,
        RecreatorArgs::default(),
        Arc::clone(&reader),
        false,
    );
    let arg = LoadStepLinesArg {
        location: location_at(&reader, 0, &path),
        backward_count: 1,
        forward_count: 1,
    };
    let (success, message, _) = send(&mut handler, &arg);
    assert!(!success, "a non-materialized trace must not be answered");
    let message = message.unwrap_or_default();
    assert!(message.contains("materialized"), "unexpected refusal: {message}");
}

/// Control: a single-version recording whose working tree is untouched shows
/// each line's own text, and says it read it from the working tree. Nothing
/// ties that file to the recording, so a client shows it as unverified even
/// when, as here, it happens to be right. The synthesised call and return rows
/// carry a description, not source text, and no label.
#[test]
fn a_line_row_read_from_the_working_tree_says_so() {
    let dir = tempfile::tempdir().expect("tempdir");
    let (reader, _) = build_trace(dir.path());
    let mut handler = materialized_handler(&reader);

    let rows = whole_trace(&mut handler, reader.step_count());
    assert_eq!(
        shown(&rows),
        vec![
            labelled(0, "a = 1", ORIGIN_WORKING_TREE),
            labelled(1, "b = helper(a)", ORIGIN_WORKING_TREE),
            labelled(2, "  y = x + 1", ORIGIN_WORKING_TREE),
            labelled(3, "  return y", ORIGIN_WORKING_TREE),
            labelled(4, "print(b)", ORIGIN_WORKING_TREE),
        ]
    );
    let events: Vec<(u64, Option<String>)> = rows
        .iter()
        .filter(|row| !row.is_line())
        .map(|row| (row.kind, row.source_origin.clone()))
        .collect();
    assert_eq!(
        events,
        vec![(CALL as u64, None), (RETURN as u64, None)],
        "call and return rows carry no source origin"
    );
}

/// The defect this guards against: every version of a hot-reloaded path used
/// to be rendered against the replay host's one file at that path. Here the
/// recording bundles both versions and the working tree was edited after
/// recording, so it holds neither. Each step's row must show the text of the
/// version THAT step ran, read from the recording's copy and labelled so.
#[test]
fn each_version_of_a_reloaded_path_shows_its_own_recorded_text() {
    let dir = tempfile::tempdir().expect("tempdir");
    let workdir = dir.path().join("work");
    let root = dir.path().join("bundle");
    std::fs::create_dir_all(&workdir).expect("workdir");
    let recorded = workdir.join("program.py").display().to_string();
    std::fs::write(&recorded, "# edited\n# edited\n# edited\n").expect("write the edited working tree");
    bundle(&root, &recorded, 0, RELOADED_V1);
    bundle(&root, &recorded, 1, RELOADED_V2);
    let reader = single_call_trace(&workdir, &recorded, 2, &RELOADED_STEPS);
    assert_eq!(
        reader.path_version_ordinal(PathId(2)),
        1,
        "path id 2 is the second version"
    );
    let mut handler = materialized_handler(&reader);
    handler.bundled_sources_root = Some(root);

    assert_eq!(
        shown(&whole_trace(&mut handler, RELOADED_STEPS.len())),
        vec![
            labelled(0, "x = 1", ORIGIN_PAYLOAD),
            labelled(1, "y = x * 2", ORIGIN_PAYLOAD),
            labelled(2, "print(y)", ORIGIN_PAYLOAD),
            labelled(3, "x = 1", ORIGIN_PAYLOAD),
            labelled(4, "y = x * 3", ORIGIN_PAYLOAD),
            labelled(5, "print(y)", ORIGIN_PAYLOAD),
        ]
    );
}

/// A bundle that holds the first version only (the second was never copied)
/// must not lend that copy to the second version's steps: they fall back to
/// the working tree, which an in-place reload left holding the second version,
/// and are labelled unverified rather than presented as the recording's.
#[test]
fn a_version_the_bundle_lacks_is_read_from_the_working_tree_and_labelled_so() {
    let dir = tempfile::tempdir().expect("tempdir");
    let workdir = dir.path().join("work");
    let root = dir.path().join("bundle");
    std::fs::create_dir_all(&workdir).expect("workdir");
    let recorded = workdir.join("program.py").display().to_string();
    std::fs::write(&recorded, RELOADED_V2).expect("write the reloaded working tree");
    bundle(&root, &recorded, 0, RELOADED_V1);
    let reader = single_call_trace(&workdir, &recorded, 2, &RELOADED_STEPS);
    let mut handler = materialized_handler(&reader);
    handler.bundled_sources_root = Some(root);

    assert_eq!(
        shown(&whole_trace(&mut handler, RELOADED_STEPS.len())),
        vec![
            labelled(0, "x = 1", ORIGIN_PAYLOAD),
            labelled(1, "y = x * 2", ORIGIN_PAYLOAD),
            labelled(2, "print(y)", ORIGIN_PAYLOAD),
            labelled(3, "x = 1", ORIGIN_WORKING_TREE),
            labelled(4, "y = x * 3", ORIGIN_WORKING_TREE),
            labelled(5, "print(y)", ORIGIN_WORKING_TREE),
        ]
    );
}

/// A working tree edited after recording, with no recorded copy to prefer:
/// the rows can only show the edited text, and each must say it is the
/// working tree's (which it is), so that no client presents an edit nobody
/// ran as the recording.
#[test]
fn a_working_tree_edited_after_recording_is_shown_as_unverified() {
    let dir = tempfile::tempdir().expect("tempdir");
    let workdir = dir.path().join("work");
    std::fs::create_dir_all(&workdir).expect("workdir");
    let recorded = workdir.join("program.py").display().to_string();
    std::fs::write(&recorded, RELOADED_V1).expect("write the recorded source");
    edit_after_recording(Path::new(&recorded)).expect("edit the working tree");
    let reader = single_call_trace(&workdir, &recorded, 1, &RELOADED_STEPS[..3]);
    let mut handler = materialized_handler(&reader);

    let rows = whole_trace(&mut handler, 3);
    assert_eq!(rows.iter().filter(|row| row.is_line()).count(), 3, "one row per step");
    for row in rows.iter().filter(|row| row.is_line()) {
        let ran = line_of(RELOADED_V1, row.line).expect("the step's line is in the recorded source");
        assert_eq!(
            Some(row.source_line.as_str()),
            host_line_now(row).as_deref(),
            "the row shows the working tree as it is: {}",
            row.describe()
        );
        assert_ne!(row.source_line, ran, "the edit replaced the line: {}", row.describe());
        assert_eq!(
            check_recorded_or_unverified(row, ran, host_line_now(row).as_deref()),
            Ok(()),
            "an edited line must be labelled unverified"
        );
    }
}

/// A row whose source cannot be read from anywhere says so: a placeholder
/// labelled `unavailable`, never an empty or stale line passed off as read.
#[test]
fn a_row_whose_source_is_gone_says_it_is_unavailable() {
    let dir = tempfile::tempdir().expect("tempdir");
    let workdir = dir.path().join("work");
    std::fs::create_dir_all(&workdir).expect("workdir");
    let recorded = workdir.join("program.py").display().to_string();
    let reader = single_call_trace(&workdir, &recorded, 1, &RELOADED_STEPS[..3]);
    let mut handler = materialized_handler(&reader);

    assert_eq!(
        shown(&whole_trace(&mut handler, 3)),
        (0..3)
            .map(|step| labelled(step, "<not readable>", "unavailable"))
            .collect::<Vec<_>>()
    );
}

/// The rule the hot-code-reload integration tests apply to every row
/// (`check_recorded_or_unverified`), on rows built by hand: the recording's
/// text under any label but `working-tree` must say `payload`; text the step
/// did not run passes only under `working-tree`, and only when it is the
/// working tree's.
#[test]
fn the_provenance_rule_takes_the_recording_or_an_unverified_label() {
    let row = |text: &str, origin: Option<&str>| StepLineRow {
        kind: StepLineRow::LINE,
        delta: 0,
        rr_ticks: 7,
        path: "/nonexistent/program.py".to_string(),
        line: 2,
        source_line: text.to_string(),
        source_origin: origin.map(str::to_string),
    };
    let ran = "y = x * 2";
    let is_wrong_text = |result: Result<(), RowFailure>| matches!(result, Err(RowFailure::WrongText(_)));

    // The recording's own copy, labelled so; a `\r` line end does not decide.
    assert_eq!(
        check_recorded_or_unverified(&row(ran, Some(ORIGIN_PAYLOAD)), ran, None),
        Ok(())
    );
    assert_eq!(
        check_recorded_or_unverified(&row("y = x * 2\r", Some(ORIGIN_PAYLOAD)), ran, None),
        Ok(())
    );
    // Another version's text presented as the recording's.
    assert!(is_wrong_text(check_recorded_or_unverified(
        &row("y = x * 3", Some(ORIGIN_PAYLOAD)),
        ran,
        None
    )));
    // Another version's text, labelled unverified: allowed, and must be what
    // the working tree holds when that is known.
    assert_eq!(
        check_recorded_or_unverified(&row("y = x * 3", Some(ORIGIN_WORKING_TREE)), ran, None),
        Ok(())
    );
    assert_eq!(
        check_recorded_or_unverified(&row("y = x * 3", Some(ORIGIN_WORKING_TREE)), ran, Some("y = x * 3")),
        Ok(())
    );
    assert!(is_wrong_text(check_recorded_or_unverified(
        &row("y = x * 3", Some(ORIGIN_WORKING_TREE)),
        ran,
        Some("# edited")
    )));
    // No label: wrong text is the defect itself; the right text still cannot
    // be told from a working-tree read that happens to match.
    assert!(is_wrong_text(check_recorded_or_unverified(
        &row("y = x * 3", None),
        ran,
        None
    )));
    assert!(matches!(
        check_recorded_or_unverified(&row(ran, None), ran, None),
        Err(RowFailure::Unlabelled(_))
    ));
    // A placeholder is not the step's line, whatever it is labelled.
    assert!(is_wrong_text(check_recorded_or_unverified(
        &row("<not readable>", Some("unavailable")),
        ran,
        None
    )));

    // Lines are 1-based and split on `\n` only.
    assert_eq!(line_of(RELOADED_V1, 2), Some("y = x * 2"));
    assert_eq!(line_of("a\r\nb", 1), Some("a\r"));
    assert_eq!(line_of(RELOADED_V1, 0), None);
    assert_eq!(line_of("a\nb", 3), None);
}
