//! A line breakpoint and a line tracepoint on a JavaScript loop written on
//! one line, over a real recording.
//!
//! `for (let i = 0; i < 5; i++) { var a = i; }` runs five rounds without
//! leaving its line.  A line breakpoint there stops once per round, forwards
//! and backwards, and a line tracepoint `log(a)` logs one row per round with
//! the value of `a` the round has, at a step that records it, which is where
//! the row's jump goes.
//!
//! Both shapes the JavaScript recorder has written hold to it.  A recorder
//! that steps the loop's header on every round records the test `i < 5`
//! before each round, with only the loop's variable `i` captured (`a` reads
//! `"[not available]"` there), and the test once more when it ends the loop.
//! An older recorder records the body alone, once per round.  The test prints
//! which shape the recorder it ran wrote, so a log says which one it covered.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::sync::mpsc;

use codetracer_trace_types::StepId;
use db_backend::ctfs_trace_reader::CTFSTraceReader;
use db_backend::dap::{self, DapMessage};
use db_backend::dap_handler::Handler;
use db_backend::db::MaterializedReplaySession;
use db_backend::lang::Lang;
use db_backend::recreator_session::RecreatorArgs;
use db_backend::replay::ReplaySession;
use db_backend::task::{Action, RunTracepointsArg, TraceKind, TraceSession, Tracepoint, TracepointMode};
use db_backend::trace_reader::TraceReader;
use db_backend::value::ValueRecordWithType;

mod test_harness;
use test_harness::find_js_recorder;

const PROGRAM: &str = "for (let i = 0; i < 5; i++) { var a = i; }\nvar d = 1;\n";

/// Record [`PROGRAM`] and open the recording.  Returns the directory that
/// holds both, the reader and the recorded path of the program; `None` when
/// the recorder is missing and the lane allows that
/// (`CT_PROVIDERS_ALLOW_MISSING`), as the other JavaScript suites do.
fn record() -> Option<(tempfile::TempDir, Arc<dyn TraceReader>, String)> {
    let Some(recorder) = find_js_recorder() else {
        if std::env::var("CT_PROVIDERS_ALLOW_MISSING").is_ok() {
            test_harness::skip_or_fail_missing_prerequisite(
                "javascript_one_line_loop_visits_test",
                "the JavaScript recorder is not built (skipping allowed by CT_PROVIDERS_ALLOW_MISSING=1)",
                "check out codetracer-js-recorder and run `just build` there, or set CODETRACER_JS_RECORDER_PATH",
            );
            return None;
        }
        panic!(
            "codetracer-js-recorder not found -- it is a REQUIRED sibling for this suite. \
             Set CODETRACER_JS_RECORDER_PATH, put codetracer-js-recorder on PATH, or set \
             CT_PROVIDERS_ALLOW_MISSING=1 to skip."
        );
    };
    let dir = tempfile::tempdir().expect("a temporary directory");
    let program = dir.path().join("program.js");
    std::fs::write(&program, PROGRAM).expect("the program is written");
    let out = dir.path().join("out");
    let output = Command::new("node")
        .arg(&recorder)
        .arg("record")
        .arg(&program)
        .arg("--out-dir")
        .arg(&out)
        .output()
        .expect("node runs the recorder");
    assert!(
        output.status.success(),
        "the recording must succeed:\n{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    let ct = find_ct(&out).expect("the recording holds a .ct container");
    let reader: Arc<dyn TraceReader> =
        Arc::new(CTFSTraceReader::open(&ct).unwrap_or_else(|e| panic!("the recording must open: {e}")));
    let path = (0..reader.path_count())
        .filter_map(|id| reader.path(codetracer_trace_types::PathId(id)))
        .find(|path| path.ends_with("program.js"))
        .expect("the recording names the program")
        .to_string();
    Some((dir, reader, path))
}

fn find_ct(dir: &Path) -> Option<PathBuf> {
    for entry in std::fs::read_dir(dir).ok()?.flatten() {
        let path = entry.path();
        if path.is_dir() {
            if let Some(found) = find_ct(&path) {
                return Some(found);
            }
        } else if path.extension().is_some_and(|e| e == "ct") {
            return Some(path);
        }
    }
    None
}

/// The steps of the program's line 1 in the frame of the module, with their
/// columns, to say which shape the recording has.
fn shape(reader: &dyn TraceReader, path: &str) -> String {
    let columns: Vec<String> = (0..reader.step_count() as i64)
        .filter_map(|id| reader.step(StepId(id)))
        .filter(|step| step.line.0 == 1 && reader.path(step.path_id) == Some(path))
        .map(|step| step.column.map_or("-".to_string(), |c| c.0.to_string()))
        .collect();
    let header_steps = columns.iter().filter(|c| *c == "17").count();
    format!(
        "{} steps on line 1 at columns [{}]: {}",
        columns.len(),
        columns.join(","),
        if header_steps > 0 {
            "the loop's header is stepped on every round"
        } else {
            "no header steps between the rounds (older recorder)"
        }
    )
}

fn int(value: &ValueRecordWithType) -> Option<i64> {
    match value {
        ValueRecordWithType::Int { i, .. } => Some(*i),
        _ => None,
    }
}

#[test]
fn a_line_breakpoint_on_a_one_line_javascript_loop_stops_once_per_round_both_ways() {
    let Some((_dir, reader, path)) = record() else {
        return;
    };
    eprintln!("{}", shape(&*reader, &path));
    let mut session = MaterializedReplaySession::new(Arc::clone(&reader));
    session
        .add_breakpoint(&path, 1, None, None)
        .expect("a breakpoint on line 1");

    let mut forward = Vec::new();
    while session.step(Action::Continue, true).expect("Continue") {
        let i = session.load_value("i", None, Lang::Javascript).ok();
        forward.push((session.step_id.0, i.as_ref().and_then(int)));
        assert!(forward.len() <= 10, "Continue must come to an end: {forward:?}");
    }
    assert_eq!(forward.len(), 5, "one stop per round: {forward:?}");
    // The first round's visit begins where the line does, before `i`
    // exists; every later round's stop has that round's `i`.
    assert_eq!(
        forward[1..].iter().map(|(_, i)| *i).collect::<Vec<_>>(),
        vec![Some(1), Some(2), Some(3), Some(4)],
        "{forward:?}"
    );

    let mut reverse = Vec::new();
    while session.step(Action::Continue, false).expect("reverse Continue") {
        reverse.push(session.step_id.0);
        assert!(reverse.len() <= 10, "reverse Continue must come to an end: {reverse:?}");
    }
    let mut retraced: Vec<i64> = forward.iter().map(|(step, _)| *step).collect();
    retraced.reverse();
    // The replay opens on the program's first step, which is on line 1 and
    // starts a visit of its own: the recorder steps that position again once
    // `i` is declared, and a position run again with a value changed is a new
    // visit.  Forward Continue starts on it and so never reports it; reverse
    // Continue ends on it.
    let start = reader.first_step_id().expect("a first step").0;
    retraced.push(start);
    assert_eq!(
        reverse, retraced,
        "reverse Continue must retrace the forward stops, then stop where the replay opened"
    );
}

#[test]
fn a_line_tracepoint_on_a_one_line_javascript_loop_logs_each_round_with_its_value() {
    let Some((_dir, reader, path)) = record() else {
        return;
    };
    eprintln!("{}", shape(&*reader, &path));
    let mut handler =
        Handler::construct_with_reader_reading_host(TraceKind::Materialized, RecreatorArgs::default(), reader, false);
    let (sender, receiver) = mpsc::channel();
    handler
        .event_load(dap::Request::default(), sender.clone())
        .expect("event load");
    let args = RunTracepointsArg {
        session: TraceSession {
            tracepoints: vec![Tracepoint {
                tracepoint_id: 0,
                mode: TracepointMode::TracInlineCode,
                line: 1,
                offset: -1,
                is_changed: true,
                name: path.clone(),
                expression: "log(a)".to_string(),
                last_render: 0,
                is_disabled: false,
                results: vec![],
                tracepoint_error: String::new(),
                column: None,
                log_message: None,
            }],
            found: vec![],
            last_count: 0,
            results: Default::default(),
            id: 0,
        },
        stop_after: 0,
        with_locals: true,
    };
    handler
        .run_tracepoints(dap::Request::default(), args, sender)
        .expect("the tracepoint run");

    let mut rows = Vec::new();
    for message in receiver.try_iter() {
        if let DapMessage::Event(event) = message
            && event.event == "ct/tracepoint-results"
        {
            rows = event.body["results"].as_array().cloned().unwrap_or_default();
        }
    }
    let logged: Vec<(i64, String)> = rows
        .iter()
        .map(|row| {
            let value = &row["locals"][0]["Field1"];
            // `kind` is a number on the wire; an Int carries its digits in `i`.
            let text = match value["i"].as_str() {
                Some(digits) if !digits.is_empty() => digits.to_string(),
                _ => format!("{value}"),
            };
            (row["rrTicks"].as_i64().unwrap_or(-1), text)
        })
        .collect();
    assert_eq!(
        logged.iter().map(|(_, a)| a.as_str()).collect::<Vec<_>>(),
        vec!["0", "1", "2", "3", "4"],
        "one row per round, each with the round's a: {logged:?}"
    );

    // Each row's jump lands on a step that records the value it logged.
    let mut session = MaterializedReplaySession::new(handler_reader(&handler));
    for (step, a) in &logged {
        session.jump_to(StepId(*step)).expect("the row's step is a step");
        let value = session
            .load_value("a", None, Lang::Javascript)
            .expect("a is recorded there");
        assert_eq!(
            int(&value).map(|i| i.to_string()).as_deref(),
            Some(a.as_str()),
            "at step {step}"
        );
    }
}

fn handler_reader(handler: &Handler) -> Arc<dyn TraceReader> {
    Arc::clone(&handler.reader)
}
