//! `FlowTestRunner` against a scripted engine (`common/mod.rs`).
//!
//! The runner is the harness db-backend's flow, stepping and call-stack tests
//! are written with, so what it accepts and what it refuses is what those
//! tests can and cannot catch. Each test here scripts an engine that answers
//! like db-backend does, and checks the runner's verdict and the requests it
//! sent: the launch it asked for, where it set breakpoints, where it loaded
//! flow, which steps it took.
//!
//! The runners that resolve `ct-native-replay` from the process environment
//! (`FlowTestRunner::new`, `new_with_target_pid`, `TracepointTestRunner`) are
//! tested in `environment_test.rs`, which serializes its changes to the
//! environment; the ones here take everything they need as arguments.

#![cfg(unix)]

mod common;

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use common::*;
use ct_dap_client::test_support::{
    BreakpointCheck, CallStackTestConfig, FlowTestConfig, FlowTestRunner,
    MultiBreakpointTestConfig, StepAction, SteppingTestConfig,
};
use serde_json::{json, Value};

const SOURCE: &str = "/src/calc.c";

/// What the scripted backend answers with, beyond the launch handshake.
#[derive(Default, Clone)]
struct Backend {
    /// Lines `continue` stops at, in order.
    stops: Vec<i64>,
    /// Lines `next` / `stepIn` / `stepOut` stop at, in order.
    steps: Vec<i64>,
    /// `ct/updated-flow` bodies, in order.
    flows: Vec<Value>,
    /// The `ct/load-locals` answer.
    locals: Value,
    /// The `stackTrace` answer.
    stack: Value,
}

/// An engine that answers like db-backend: the launch handshake (with the
/// entry `stopped` after `configurationDone`), verified breakpoints, and the
/// scripted stops, flows, locals and stack.
fn backend(script: Backend) -> ScriptedEngine {
    let mut stops = script.stops.into_iter();
    let mut steps = script.steps.into_iter();
    let mut flows = script.flows.into_iter();
    let (locals, stack) = (script.locals, script.stack);
    ScriptedEngine::new(
        move |request| match request["command"].as_str().unwrap_or_default() {
            "initialize" => vec![response(
                request,
                json!({ "supportsConfigurationDoneRequest": true }),
            )],
            "launch" | "disconnect" => vec![response(request, Value::Null)],
            "configurationDone" => vec![
                response(request, Value::Null),
                event("stopped", json!({ "reason": "entry", "threadId": 1 })),
            ],
            "setBreakpoints" => {
                let breakpoints: Vec<Value> = request["arguments"]["breakpoints"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(|bp| json!({ "verified": true, "line": bp["line"] }))
                    .collect();
                vec![response(request, json!({ "breakpoints": breakpoints }))]
            }
            "continue" => step_answer(request, SOURCE, stops.next().unwrap_or(-1)),
            "next" | "stepIn" | "stepOut" => {
                step_answer(request, SOURCE, steps.next().unwrap_or(-1))
            }
            "ct/load-flow" => vec![event(
                "ct/updated-flow",
                flows.next().unwrap_or_else(|| json!({ "viewUpdates": [] })),
            )],
            "ct/load-locals" => vec![response(request, locals.clone())],
            "stackTrace" => vec![response(request, stack.clone())],
            _ => vec![failure(request, "not scripted")],
        },
    )
}

/// A scratch directory of its own for each call.
fn scratch(name: &str) -> PathBuf {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
        .join("ct-dap-client-flow-runner")
        .join(format!(
            "{}-{name}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::SeqCst)
        ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("create a scratch directory");
    dir
}

fn touch(path: &Path) -> PathBuf {
    std::fs::create_dir_all(path.parent().expect("a parent")).expect("create the parent");
    std::fs::write(path, b"").expect("create the file");
    path.to_path_buf()
}

/// A stand-in `ct-native-replay`: the runner only checks that it is a file
/// and hands its path to the engine.
fn fake_worker() -> PathBuf {
    touch(&scratch("worker").join("ct-native-replay"))
}

/// A DB trace runner over `engine`.
fn db_trace_runner(engine: &ScriptedEngine) -> FlowTestRunner {
    FlowTestRunner::new_db_trace(&engine.program(), &scratch("db-trace"))
        .expect("the launch handshake succeeds")
}

/// A flow update with one step per `(line, values)`, values as `beforeValues`.
fn flow(steps: &[(i64, &[(&str, i64)])]) -> Value {
    let steps: Vec<Value> = steps
        .iter()
        .map(|(line, values)| {
            let names: Vec<&str> = values.iter().map(|(name, _)| *name).collect();
            let values: serde_json::Map<String, Value> = values
                .iter()
                .map(|(name, n)| {
                    (
                        name.to_string(),
                        json!({ "i": n.to_string(), "r": n.to_string() }),
                    )
                })
                .collect();
            json!({ "position": line, "exprOrder": names, "beforeValues": values })
        })
        .collect();
    json!({ "viewUpdates": [{ "steps": steps }] })
}

fn flow_config(line: usize, expected: &[(&str, i64)]) -> FlowTestConfig {
    FlowTestConfig {
        source_file: SOURCE.to_string(),
        breakpoint_line: line,
        expected_variables: expected.iter().map(|(name, _)| name.to_string()).collect(),
        excluded_identifiers: vec![],
        expected_values: expected
            .iter()
            .map(|(name, n)| (name.to_string(), *n))
            .collect(),
    }
}

// === Starting ===

#[test]
fn a_db_trace_runner_launches_the_trace_folder_and_waits_for_the_entry_stop() {
    let engine = backend(Backend::default());
    let trace = scratch("python-trace");
    let _runner = FlowTestRunner::new_db_trace(&engine.program(), &trace).expect("start");
    assert_eq!(
        engine.commands(),
        ["initialize", "launch", "configurationDone"]
    );
    assert_eq!(
        engine.the_request("launch")["arguments"],
        json!({ "traceFolder": trace.display().to_string() }),
        "a DB trace is launched from its folder, with no replay worker"
    );

    let engine = backend(Backend::default());
    let _runner = FlowTestRunner::new_db_trace_with_timeout(
        &engine.program(),
        &trace,
        Duration::from_secs(30),
    )
    .expect("start with a timeout");
    assert_eq!(
        engine.the_request("launch")["arguments"]["traceFolder"],
        trace.display().to_string()
    );
}

/// The launch fails as a whole when the engine never reaches the entry stop.
#[test]
fn a_runner_does_not_start_when_the_engine_refuses_the_launch() {
    let engine = ScriptedEngine::new(|request| match request["command"].as_str() {
        Some("launch") => vec![failure(request, "no trace at that path")],
        _ => vec![response(request, json!({}))],
    });
    let error = FlowTestRunner::new_db_trace(&engine.program(), &scratch("missing"))
        .err()
        .expect("a refused launch must not start a runner");
    assert!(
        error.to_string().contains("no trace at that path"),
        "{error}"
    );
}

/// The worker named in `CT_NATIVE_REPLAY_BIN` or
/// `CODETRACER_CT_NATIVE_REPLAY_CMD` among the runner's extra variables is the
/// one the launch names (and the variables reach the engine too).
#[test]
fn a_worker_named_among_the_extra_variables_is_the_one_launched() {
    let worker = fake_worker();
    for variable in ["CT_NATIVE_REPLAY_BIN", "CODETRACER_CT_NATIVE_REPLAY_CMD"] {
        let engine = backend(Backend::default());
        let trace = touch(&scratch("mcr").join("program.ct"));
        let worker_text = worker.display().to_string();
        let _runner = FlowTestRunner::new_with_envs(
            &engine.program(),
            &trace,
            &[(variable, worker_text.as_str())],
        )
        .unwrap_or_else(|e| panic!("start with {variable}: {e}"));
        assert_eq!(
            engine.the_request("launch")["arguments"],
            json!({ "traceFolder": trace.display().to_string(), "ctRRWorkerExe": worker_text }),
            "{variable}"
        );
        assert_eq!(engine.environment().get(variable), Some(&worker_text));
    }
}

/// The trace path a runner is given becomes the launch's `traceFolder` the
/// way `prepare_trace_folder` documents: a `.ct` file as itself, a `.run` file
/// as its directory, an `rr` directory as its parent, and any other directory
/// through a wrapper directory whose `rr` entry links to it.
///
/// One test, run in sequence, because a process has one wrapper directory.
#[test]
fn the_trace_path_becomes_the_launched_trace_folder() {
    let mut made = Wrappers(Vec::new());
    let worker = fake_worker();
    let worker_text = worker.display().to_string();
    let launched_folder = |trace: &Path| -> PathBuf {
        let engine = backend(Backend::default());
        let _runner = FlowTestRunner::new_with_envs(
            &engine.program(),
            trace,
            &[("CT_NATIVE_REPLAY_BIN", worker_text.as_str())],
        )
        .unwrap_or_else(|e| panic!("start with {}: {e}", trace.display()));
        PathBuf::from(
            engine.the_request("launch")["arguments"]["traceFolder"]
                .as_str()
                .expect("a traceFolder"),
        )
    };
    let mut wrapped = |trace: &Path| {
        let folder = launched_folder(trace);
        made.0.push((folder.clone(), trace.to_path_buf()));
        assert_ne!(folder, trace, "{} must be wrapped", trace.display());
        assert_ne!(
            Some(folder.as_path()),
            trace.parent(),
            "{}",
            trace.display()
        );
        assert_eq!(
            std::fs::read_link(folder.join("rr")).ok().as_deref(),
            Some(trace),
            "the wrapper of {} must link `rr` to it",
            trace.display()
        );
    };

    // MCR: a `.ct` file is the trace itself.
    let ct_file = touch(&scratch("ct").join("program.ct"));
    assert_eq!(launched_folder(&ct_file), ct_file);

    // TTD: a `.run` file is found by scanning its directory.
    let run_file = touch(&scratch("ttd").join("program01.run"));
    assert_eq!(launched_folder(&run_file), run_file.parent().unwrap());

    // The uncached rr layout: `<trace>/rr` is launched as `<trace>`.
    let rr_dir = scratch("rr-layout").join("rr");
    std::fs::create_dir_all(&rr_dir).unwrap();
    assert_eq!(launched_folder(&rr_dir), rr_dir.parent().unwrap());

    // Any other directory is wrapped...
    let recording = scratch("plain").join("recording");
    std::fs::create_dir_all(&recording).unwrap();
    wrapped(&recording);

    // ...even beside an `rr` directory that is not it,
    let beside = scratch("beside");
    std::fs::create_dir_all(beside.join("rr")).unwrap();
    std::fs::create_dir_all(beside.join("other")).unwrap();
    wrapped(&beside.join("other"));

    // ...and even when its name ends in `.ct` or `.run`: only a FILE with
    // that extension is a trace of that kind.
    for name in ["dir.ct", "dir.run"] {
        let dir = scratch("extension").join(name);
        std::fs::create_dir_all(&dir).unwrap();
        wrapped(&dir);
    }
}

/// The wrappers a test saw launched, each with the recording it wraps.
///
/// `prepare_trace_folder` leaves its wrapper for the life of the process, so
/// without this every run of the test would leave one more directory in the
/// system temporary directory. Dropping it, even from a failed assertion,
/// removes a wrapper's `rr` link only while it still links to the test's own
/// recording, and the wrapper only if that left it empty, so a wrong folder
/// from a broken runner cannot make it delete anything else.
struct Wrappers(Vec<(PathBuf, PathBuf)>);

impl Drop for Wrappers {
    fn drop(&mut self) {
        for (folder, recording) in &self.0 {
            let link = folder.join("rr");
            if std::fs::read_link(&link).ok().as_deref() == Some(recording.as_path()) {
                let _ = std::fs::remove_file(&link);
                let _ = std::fs::remove_dir(folder);
            }
        }
    }
}

// === Flow ===

#[test]
fn run_and_verify_loads_flow_where_the_breakpoint_stopped_and_accepts_the_expected_values() {
    let engine = backend(Backend {
        stops: vec![4],
        flows: vec![flow(&[(4, &[("x", 5), ("y", 7)])])],
        ..Backend::default()
    });
    let mut runner = db_trace_runner(&engine);
    runner
        .run_and_verify(&flow_config(4, &[("x", 5), ("y", 7)]))
        .expect("the flow holds the expected values");

    let breakpoints = engine.the_request("setBreakpoints")["arguments"].clone();
    assert_eq!(breakpoints["source"]["path"], SOURCE);
    assert_eq!(breakpoints["breakpoints"], json!([{ "line": 4 }]));
    let load_flow = engine.the_request("ct/load-flow")["arguments"].clone();
    assert_eq!(
        load_flow["location"]["line"], 4,
        "flow must load where the breakpoint stopped"
    );
    assert_eq!(load_flow["location"]["path"], SOURCE);
}

#[test]
fn run_and_verify_refuses_a_flow_with_another_value() {
    let engine = backend(Backend {
        stops: vec![4],
        flows: vec![flow(&[(4, &[("x", 6)])])],
        ..Backend::default()
    });
    let mut runner = db_trace_runner(&engine);
    let error = runner
        .run_and_verify(&flow_config(4, &[("x", 5)]))
        .expect_err("x is 6, not 5");
    assert!(
        error.to_string().contains("x should be 5, got 6"),
        "{error}"
    );
}

#[test]
fn run_multi_breakpoint_checks_each_stop_in_turn() {
    let script = Backend {
        stops: vec![4, 9],
        flows: vec![flow(&[(4, &[("x", 1)])]), flow(&[(9, &[("x", 2)])])],
        ..Backend::default()
    };
    let config = |second: i64| MultiBreakpointTestConfig {
        source_file: SOURCE.to_string(),
        breakpoints: vec![
            BreakpointCheck {
                line: 4,
                expected_variables: vec!["x".to_string()],
                expected_values: HashMap::from([("x".to_string(), 1)]),
            },
            BreakpointCheck {
                line: 9,
                expected_variables: vec!["x".to_string()],
                expected_values: HashMap::from([("x".to_string(), second)]),
            },
        ],
    };

    let engine = backend(script.clone());
    db_trace_runner(&engine)
        .run_multi_breakpoint(&config(2))
        .expect("both stops hold their values");
    assert_eq!(
        engine.the_request("setBreakpoints")["arguments"]["breakpoints"],
        json!([{ "line": 4 }, { "line": 9 }]),
        "all the breakpoints are set at once"
    );
    let flow_lines: Vec<Value> = engine
        .requests()
        .iter()
        .filter(|r| r["command"] == "ct/load-flow")
        .map(|r| r["arguments"]["location"]["line"].clone())
        .collect();
    assert_eq!(flow_lines, [json!(4), json!(9)]);

    let engine = backend(script);
    let error = db_trace_runner(&engine)
        .run_multi_breakpoint(&config(3))
        .expect_err("x is 2 at the second stop, not 3");
    assert!(
        error.to_string().contains("Breakpoint 2 (line 9)"),
        "the error must say which stop failed: {error}"
    );
}

// === Locals through ct/load-locals ===

fn locals(entries: &[(&str, Value)]) -> Value {
    let entries: Vec<Value> = entries
        .iter()
        .map(|(name, value)| json!({ "expression": name, "value": value }))
        .collect();
    json!({ "locals": entries })
}

fn variables_config(expected: &[(&str, i64)]) -> FlowTestConfig {
    flow_config(4, expected)
}

/// A local's value may be a flow-format value, a number, or a display string
/// with the integer in it; a name may carry a compiler's numeric suffix
/// (`x_1`, `x_p2`). The runner reads them all.
#[test]
fn run_and_verify_dap_variables_reads_values_and_suffixed_names() {
    let engine = backend(Backend {
        stops: vec![4],
        locals: locals(&[
            ("a", json!({ "kind": 7, "i": "42", "r": "42" })),
            ("b", json!("17")),
            ("c", json!("-17 (int)")),
            ("d", json!("Some(1234)")),
            ("e", json!(8)),
            ("total_1", json!({ "i": "30" })),
            ("count_p2", json!({ "i": "3" })),
        ]),
        ..Backend::default()
    });
    let mut runner = db_trace_runner(&engine);
    runner
        .run_and_verify_dap_variables(&variables_config(&[
            ("a", 42),
            ("b", 17),
            ("c", -17),
            ("d", 1234),
            ("e", 8),
            ("total", 30),
            ("count", 3),
        ]))
        .expect("every local holds its expected value");
    assert_eq!(
        engine.the_request("setBreakpoints")["arguments"]["breakpoints"],
        json!([{ "line": 4 }])
    );
}

/// A local `x` the engine reports, the values a test expects, and what the
/// runner's refusal must say.
struct Refusal {
    what: &'static str,
    x: Value,
    expected: &'static [(&'static str, i64)],
    message: &'static str,
}

#[test]
fn run_and_verify_dap_variables_refuses_a_wrong_or_missing_value() {
    let cases = [
        Refusal {
            what: "a wrong value",
            x: json!({ "i": "41" }),
            expected: &[("x", 42)],
            message: "expected 42, got 41",
        },
        Refusal {
            what: "a value that is no integer",
            x: json!("none"),
            expected: &[("x", 42)],
            message: "was not an integer",
        },
        Refusal {
            what: "a missing variable",
            x: json!({ "i": "1" }),
            expected: &[("y", 1)],
            message: "\"y\"",
        },
    ];
    for case in &cases {
        let engine = backend(Backend {
            stops: vec![4],
            locals: locals(&[("x", case.x.clone())]),
            ..Backend::default()
        });
        let error = db_trace_runner(&engine)
            .run_and_verify_dap_variables(&variables_config(case.expected))
            .expect_err(case.what);
        assert!(
            error.to_string().contains(case.message),
            "{}: {error}",
            case.what
        );
    }
}

/// Only a NUMERIC suffix is a compiler's: `my_var` and `my_point` are not `my`.
#[test]
fn run_and_verify_dap_variables_drops_only_numeric_suffixes() {
    for name in ["my_var", "my_point", "my_p2x"] {
        let engine = backend(Backend {
            stops: vec![4],
            locals: locals(&[(name, json!({ "i": "1" }))]),
            ..Backend::default()
        });
        let config = FlowTestConfig {
            expected_values: HashMap::new(),
            ..variables_config(&[("my", 1)])
        };
        let outcome = db_trace_runner(&engine).run_and_verify_dap_variables(&config);
        assert!(outcome.is_err(), "`{name}` must not stand in for `my`");
    }
}

// === Stepping ===

fn stepping_config(steps: Vec<(StepAction, i64)>) -> SteppingTestConfig {
    SteppingTestConfig {
        source_file: SOURCE.to_string(),
        breakpoint_line: 4,
        steps,
    }
}

#[test]
fn run_stepping_test_takes_each_step_and_checks_where_it_lands() {
    let engine = backend(Backend {
        stops: vec![4],
        steps: vec![5, 12, 6],
        ..Backend::default()
    });
    db_trace_runner(&engine)
        .run_stepping_test(&stepping_config(vec![
            (StepAction::Next, 5),
            (StepAction::StepIn, 12),
            (StepAction::StepOut, 6),
        ]))
        .expect("every step lands where expected");
    let commands: Vec<String> = engine
        .commands()
        .into_iter()
        .skip_while(|c| c != "continue")
        .collect();
    assert_eq!(
        commands,
        ["continue", "setBreakpoints", "next", "stepIn", "stepOut"],
        "the breakpoint is cleared before stepping"
    );
    let breakpoints: Vec<Value> = engine
        .requests()
        .iter()
        .filter(|r| r["command"] == "setBreakpoints")
        .map(|r| r["arguments"]["breakpoints"].clone())
        .collect();
    assert_eq!(breakpoints, [json!([{ "line": 4 }]), json!([])]);
}

#[test]
fn run_stepping_test_refuses_a_step_that_lands_elsewhere() {
    let engine = backend(Backend {
        stops: vec![4],
        steps: vec![5, 13],
        ..Backend::default()
    });
    let error = db_trace_runner(&engine)
        .run_stepping_test(&stepping_config(vec![
            (StepAction::Next, 5),
            (StepAction::StepIn, 12),
        ]))
        .expect_err("the second step lands on 13, not 12");
    assert!(error.to_string().contains("Step 2"), "{error}");
    assert!(error.to_string().contains("line 13"), "{error}");
}

// === Call stack ===

fn stack(names: &[&str]) -> Value {
    let frames: Vec<Value> = names
        .iter()
        .enumerate()
        .map(|(id, name)| json!({ "id": id, "name": name, "line": 10 + id }))
        .collect();
    json!({ "stackFrames": frames, "totalFrames": names.len() })
}

fn call_stack_outcome(
    frames: &[&str],
    expected: &[&str],
    count: Option<usize>,
) -> Result<(), String> {
    let engine = backend(Backend {
        stops: vec![4],
        stack: stack(frames),
        ..Backend::default()
    });
    let outcome = db_trace_runner(&engine).run_call_stack_test(&CallStackTestConfig {
        source_file: SOURCE.to_string(),
        breakpoint_line: 4,
        expected_frames: expected.iter().map(|s| s.to_string()).collect(),
        expected_frame_count: count,
    });
    outcome.map_err(|e| e.to_string())
}

#[test]
fn run_call_stack_test_accepts_a_stack_that_starts_with_the_expected_frames() {
    let frames = ["helper", "main", "_start"];
    call_stack_outcome(&frames, &["helper", "main"], Some(3)).expect("a matching prefix and count");
    call_stack_outcome(&frames, &["helper", "main", "_start"], None).expect("the whole stack");
    call_stack_outcome(&frames, &[], None).expect("no expectations");
}

#[test]
fn run_call_stack_test_refuses_another_stack() {
    let frames = ["helper", "main", "_start"];
    let cases = [
        (
            "another frame",
            vec!["helper", "other"],
            None,
            "expected 'other', got 'main'",
        ),
        (
            "another count",
            vec!["helper"],
            Some(2),
            "Expected 2 stack frames, got 3",
        ),
        (
            "too few frames",
            vec!["helper", "main", "_start", "more"],
            None,
            "at least 4",
        ),
    ];
    for (what, expected, count, message) in cases {
        let error = call_stack_outcome(&frames, &expected, count).expect_err(what);
        assert!(error.contains(message), "{what}: {error}");
    }
}

// === Finishing ===

/// `finish` asks the engine to disconnect, then reaps it. Through `/proc` the
/// test owns a reading end of the request pipe, so the request can be read
/// after the kill (see `common/mod.rs`).
#[cfg(target_os = "linux")]
#[test]
fn finish_disconnects_from_the_engine() {
    let engine = ScriptedEngine::with_options(
        EngineOptions {
            through_proc: true,
            ..EngineOptions::default()
        },
        |request| match request["command"].as_str() {
            Some("configurationDone") => vec![response(request, json!({})), stopped()],
            _ => vec![response(request, json!({}))],
        },
    );
    let runner = db_trace_runner(&engine);
    let engine_pid = engine.pid();
    runner.finish().expect("finish");
    engine.wait_until_closed();
    assert_eq!(
        engine.commands().last().map(String::as_str),
        Some("disconnect")
    );
    assert!(
        process_is_gone(engine_pid),
        "the engine {engine_pid} outlived finish"
    );
}
