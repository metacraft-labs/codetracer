//! What the client and the runners take from the process environment.
//!
//! * `CODETRACER_DAP_CLIENT_TIMEOUT_SCALE` scales every DAP timeout
//!   (`client::scaled`): 6x by default, and any value that is not a finite
//!   positive number falls back to that default.
//! * The engine is started with a replay-query budget
//!   (`CODETRACER_REPLAY_QUERY_TIMEOUT_SECS`) matching the client's own
//!   scaled ten-second budget in whole seconds, rounded up, unless the
//!   variable is already set; and with its license state isolated in a
//!   per-process directory (`XDG_DATA_HOME`, `HOME`).
//! * The runners that are not handed a `ct-native-replay` find one through
//!   the override variables (`test_support::CT_NATIVE_REPLAY_OVERRIDE_VARS`).
//!
//! These tests change the process environment, so every test in this binary
//! holds [`EnvGuard`]'s lock for its whole run, and puts back what it changed.

#![cfg(unix)]

mod common;

use std::ffi::OsString;
use std::path::PathBuf;
use std::sync::{Mutex, MutexGuard};
use std::time::Duration;

use common::*;
use ct_dap_client::client::{scaled, DapStdioClient};
use ct_dap_client::test_support::{
    ExpectedTrace, FlowTestRunner, TracepointSpec, TracepointTestRunner,
};
use ct_dap_client::types::{
    ProgramEvent, Stop, StringAndValueTuple, TracepointResultsAggregate, TypeKind, Value as CtValue,
};
use serde_json::{json, Value};

const SCALE: &str = "CODETRACER_DAP_CLIENT_TIMEOUT_SCALE";
const QUERY_TIMEOUT: &str = "CODETRACER_REPLAY_QUERY_TIMEOUT_SECS";

/// Holds the environment lock, and restores every variable it changed.
struct EnvGuard {
    saved: Vec<(String, Option<OsString>)>,
    _lock: MutexGuard<'static, ()>,
}

impl EnvGuard {
    fn lock() -> Self {
        static LOCK: Mutex<()> = Mutex::new(());
        EnvGuard {
            saved: Vec::new(),
            _lock: LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner()),
        }
    }

    /// Set `name` to `value`, or remove it for `None`, until the guard drops.
    fn set(&mut self, name: &str, value: Option<&str>) -> &mut Self {
        if !self.saved.iter().any(|(saved, _)| saved == name) {
            self.saved.push((name.to_string(), std::env::var_os(name)));
        }
        match value {
            Some(value) => std::env::set_var(name, value),
            None => std::env::remove_var(name),
        }
        self
    }
}

impl Drop for EnvGuard {
    fn drop(&mut self) {
        for (name, value) in self.saved.drain(..).rev() {
            match value {
                Some(value) => std::env::set_var(&name, value),
                None => std::env::remove_var(&name),
            }
        }
    }
}

// === The timeout scale ===

#[test]
fn timeouts_scale_six_fold_by_default_and_by_a_valid_override() {
    let mut env = EnvGuard::lock();
    let ten = Duration::from_secs(10);
    env.set(SCALE, None);
    assert_eq!(
        scaled(ten),
        Duration::from_secs(60),
        "the default scale is 6"
    );
    for (value, expected) in [("2.5", 25.0), (" 3 ", 30.0), ("0.5", 5.0), ("12", 120.0)] {
        env.set(SCALE, Some(value));
        assert_eq!(
            scaled(ten),
            Duration::from_secs_f64(expected),
            "scale {value:?}"
        );
    }
}

#[test]
fn a_scale_that_is_not_a_finite_positive_number_falls_back_to_the_default() {
    let mut env = EnvGuard::lock();
    let ten = Duration::from_secs(10);
    for value in ["0", "-2", "-0.5", "NaN", "inf", "-inf", "fast", ""] {
        env.set(SCALE, Some(value));
        assert_eq!(scaled(ten), Duration::from_secs(60), "scale {value:?}");
    }
}

// === What the engine is started with ===

fn engine_environment(extra: &[(&str, &str)]) -> std::collections::HashMap<String, String> {
    let engine = ScriptedEngine::new(|_| vec![]);
    let _client = DapStdioClient::spawn_with_envs(&engine.program(), extra)
        .expect("spawn the client against the scripted engine");
    engine.environment()
}

#[test]
fn the_engines_query_budget_is_the_scaled_budget_in_whole_seconds_rounded_up() {
    let mut env = EnvGuard::lock();
    env.set(QUERY_TIMEOUT, None);
    for (scale, seconds) in [
        (None, "60"),
        (Some("0.123"), "2"),
        (Some("0.01"), "1"),
        (Some("2.5"), "25"),
    ] {
        env.set(SCALE, scale);
        assert_eq!(
            engine_environment(&[])
                .get(QUERY_TIMEOUT)
                .map(String::as_str),
            Some(seconds),
            "scale {scale:?}"
        );
    }
}

#[test]
fn a_query_budget_already_set_is_kept_and_a_spawn_override_wins() {
    let mut env = EnvGuard::lock();
    env.set(SCALE, None).set(QUERY_TIMEOUT, Some("7"));
    assert_eq!(
        engine_environment(&[])
            .get(QUERY_TIMEOUT)
            .map(String::as_str),
        Some("7")
    );
    assert_eq!(
        engine_environment(&[(QUERY_TIMEOUT, "9")])
            .get(QUERY_TIMEOUT)
            .map(String::as_str),
        Some("9")
    );
}

/// The engine (and the replay worker it starts) keeps its license counter in
/// a directory of this test process's own, never in the developer's home.
#[test]
fn the_engine_keeps_its_license_state_in_a_directory_of_its_own() {
    let _env = EnvGuard::lock();
    let environment = engine_environment(&[]);
    let data_home = environment
        .get("XDG_DATA_HOME")
        .expect("XDG_DATA_HOME is set");
    assert_eq!(environment.get("HOME"), Some(data_home));
    assert!(PathBuf::from(data_home).is_dir(), "{data_home} must exist");
    assert_ne!(
        Some(data_home.as_str()),
        std::env::var("HOME").ok().as_deref(),
        "the engine must not share this process's home"
    );
}

// === Finding ct-native-replay ===

/// A stand-in `ct-native-replay`; the runners only check that it is a file.
fn fake_worker() -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
        .join("ct-dap-client-environment")
        .join(std::process::id().to_string());
    std::fs::create_dir_all(&dir).expect("create the worker's directory");
    let worker = dir.join("ct-native-replay");
    std::fs::write(&worker, b"").expect("create the stand-in worker");
    worker
}

/// A `.ct` trace file, launched as itself.
fn mcr_trace() -> PathBuf {
    let trace = fake_worker().with_file_name("program.ct");
    std::fs::write(&trace, b"").expect("create the trace file");
    trace
}

/// An engine that completes the launch handshake and answers everything else
/// with `rest`.
fn launching_engine(
    options: EngineOptions,
    mut rest: impl FnMut(&Value) -> Vec<Value> + Send + 'static,
) -> ScriptedEngine {
    ScriptedEngine::with_options(options, move |request| match request["command"].as_str() {
        Some("initialize") => vec![response(request, json!({}))],
        Some("launch") | Some("disconnect") => vec![response(request, Value::Null)],
        Some("configurationDone") => vec![response(request, Value::Null), stopped()],
        _ => rest(request),
    })
}

#[test]
fn the_runners_launch_the_worker_an_override_variable_names() {
    let mut env = EnvGuard::lock();
    let worker = fake_worker();
    let trace = mcr_trace();
    env.set(
        "CT_NATIVE_REPLAY_PATH",
        Some(worker.to_str().expect("a UTF-8 path")),
    );
    let expected_launch = json!({
        "traceFolder": trace.display().to_string(),
        "ctRRWorkerExe": worker.display().to_string(),
    });

    let engine = launching_engine(EngineOptions::default(), |_| vec![]);
    let _runner = FlowTestRunner::new(&engine.program(), &trace).expect("FlowTestRunner::new");
    assert_eq!(engine.the_request("launch")["arguments"], expected_launch);

    let engine = launching_engine(EngineOptions::default(), |_| vec![]);
    let _runner =
        TracepointTestRunner::new(&engine.program(), &trace).expect("TracepointTestRunner::new");
    assert_eq!(engine.the_request("launch")["arguments"], expected_launch);
}

/// `new_with_target_pid` tells the replay worker which process of a
/// multi-process recording to follow.
#[test]
fn a_target_pid_reaches_the_engine_as_ct_native_replay_target_pid() {
    let mut env = EnvGuard::lock();
    let worker = fake_worker();
    env.set(
        "CT_NATIVE_REPLAY_PATH",
        Some(worker.to_str().expect("a UTF-8 path")),
    )
    .set("CT_NATIVE_REPLAY_TARGET_PID", None);
    let trace = mcr_trace();

    let engine = launching_engine(EngineOptions::default(), |_| vec![]);
    let _runner = FlowTestRunner::new_with_target_pid(&engine.program(), &trace, Some(4242))
        .expect("start with a target pid");
    assert_eq!(
        engine
            .environment()
            .get("CT_NATIVE_REPLAY_TARGET_PID")
            .map(String::as_str),
        Some("4242")
    );

    let engine = launching_engine(EngineOptions::default(), |_| vec![]);
    let _runner = FlowTestRunner::new_with_target_pid(&engine.program(), &trace, None)
        .expect("start without a target pid");
    assert_eq!(
        engine.environment().get("CT_NATIVE_REPLAY_TARGET_PID"),
        None
    );
}

// === The tracepoint runner ===

fn int(n: i64) -> CtValue {
    CtValue {
        kind: TypeKind::Int,
        i: n.to_string(),
        ..CtValue::default()
    }
}

fn hit(rr_ticks: usize, x: i64) -> Stop {
    Stop {
        tracepoint_id: 1,
        rr_ticks,
        locals: vec![StringAndValueTuple {
            field0: "x".to_string(),
            field1: int(x),
        }],
        ..Stop::default()
    }
}

fn terminal(lines: &[(&str, bool)]) -> Value {
    let events: Vec<ProgramEvent> = lines
        .iter()
        .map(|(content, stdout)| ProgramEvent {
            content: content.to_string(),
            stdout: *stdout,
            ..ProgramEvent::default()
        })
        .collect();
    serde_json::to_value(events).expect("serialize terminal events")
}

/// An engine whose recording printed `TRACE:x=1` and `TRACE:x=2` to stdout
/// (and a `TRACE:` line to stderr, which is not stdout), and whose tracepoint
/// on `x` hits twice with `hits`.
fn tracepoint_engine(hits: [i64; 2]) -> ScriptedEngine {
    launching_engine(EngineOptions::default(), move |request| {
        match request["command"].as_str() {
            Some("ct/load-terminal") => vec![event(
                "ct/loaded-terminal",
                terminal(&[
                    ("hello\nTRACE:x=1\n", true),
                    ("TRACE:x=9\n", false),
                    ("TRACE:x=2\n", true),
                ]),
            )],
            Some("ct/run-tracepoints") => vec![
                event(
                    "ct/tracepoint-results",
                    serde_json::to_value(TracepointResultsAggregate {
                        session_id: 1,
                        results: vec![hit(10, hits[0]), hit(20, hits[1])],
                        errors: Default::default(),
                    })
                    .expect("serialize tracepoint results"),
                ),
                response(request, json!(0)),
            ],
            _ => vec![failure(request, "not scripted")],
        }
    })
}

fn x_tracepoint() -> Vec<TracepointSpec> {
    vec![TracepointSpec {
        id: 1,
        file: "/src/loop.c".to_string(),
        line: 5,
        expression: "x".to_string(),
    }]
}

fn x_traces(values: &[&str]) -> Vec<ExpectedTrace> {
    values
        .iter()
        .map(|value| ExpectedTrace {
            label: "x".to_string(),
            value: value.to_string(),
        })
        .collect()
}

fn tracepoint_runner(engine: &ScriptedEngine) -> TracepointTestRunner {
    TracepointTestRunner::new(&engine.program(), &mcr_trace()).expect("TracepointTestRunner::new")
}

/// The three-way comparison: the program's own stdout, the terminal output
/// the recording captured, and the tracepoint's values, all agree.
#[test]
fn the_tracepoint_runner_accepts_agreeing_output_and_values_and_asks_for_every_hit() {
    let mut env = EnvGuard::lock();
    env.set(
        "CT_NATIVE_REPLAY_PATH",
        Some(fake_worker().to_str().expect("a UTF-8 path")),
    );
    let engine = tracepoint_engine([1, 2]);
    let mut runner = tracepoint_runner(&engine);
    runner
        .run_and_verify(
            x_tracepoint(),
            &x_traces(&["1", "2"]),
            "hello\nTRACE:x=1\nTRACE:x=2\n",
        )
        .expect("stdout, the recording and the tracepoint agree");

    let arguments = engine.the_request("ct/run-tracepoints")["arguments"].clone();
    let tracepoint = &arguments["session"]["tracepoints"][0];
    assert_eq!(tracepoint["tracepointId"], 1, "{arguments}");
    assert_eq!(tracepoint["name"], "/src/loop.c", "{arguments}");
    assert_eq!(tracepoint["line"], 5, "{arguments}");
    assert_eq!(tracepoint["expression"], "x", "{arguments}");
    assert_eq!(tracepoint["isDisabled"], false, "{arguments}");
    // A loop tracepoint hits many times: the runner must ask for every hit
    // (`stopAfter` 0 or negative) and for each hit's locals.
    assert!(
        arguments["stopAfter"].as_i64().is_some_and(|n| n <= 0),
        "the run must not stop after a number of hits: {arguments}"
    );
    assert_eq!(arguments["withLocals"], true, "{arguments}");
}

#[test]
fn the_tracepoint_runner_refuses_a_recording_whose_terminal_output_differs() {
    let mut env = EnvGuard::lock();
    env.set(
        "CT_NATIVE_REPLAY_PATH",
        Some(fake_worker().to_str().expect("a UTF-8 path")),
    );
    let engine = tracepoint_engine([1, 2]);
    let error = tracepoint_runner(&engine)
        .run_and_verify(
            x_tracepoint(),
            &x_traces(&["1", "3"]),
            "TRACE:x=1\nTRACE:x=3\n",
        )
        .expect_err("the recording printed x=2, the program x=3");
    assert!(
        error.to_string().contains("Terminal output mismatch"),
        "{error}"
    );
    assert!(!engine
        .commands()
        .contains(&"ct/run-tracepoints".to_string()));
}

#[test]
fn the_tracepoint_runner_refuses_values_that_differ_from_the_output() {
    let mut env = EnvGuard::lock();
    env.set(
        "CT_NATIVE_REPLAY_PATH",
        Some(fake_worker().to_str().expect("a UTF-8 path")),
    );
    let engine = tracepoint_engine([1, 7]);
    let error = tracepoint_runner(&engine)
        .run_and_verify(
            x_tracepoint(),
            &x_traces(&["1", "2"]),
            "TRACE:x=1\nTRACE:x=2\n",
        )
        .expect_err("the tracepoint saw x=7 where the program printed x=2");
    assert!(error.to_string().contains("Mismatch at index 1"), "{error}");
}

/// `finish` asks the engine to disconnect, then reaps it (see
/// `common/mod.rs` on reading the request after the kill).
#[cfg(target_os = "linux")]
#[test]
fn the_tracepoint_runner_disconnects_when_it_finishes() {
    let mut env = EnvGuard::lock();
    env.set(
        "CT_NATIVE_REPLAY_PATH",
        Some(fake_worker().to_str().expect("a UTF-8 path")),
    );
    let engine = launching_engine(
        EngineOptions {
            through_proc: true,
            ..EngineOptions::default()
        },
        |request| vec![response(request, json!({}))],
    );
    let mut runner = tracepoint_runner(&engine);
    let _ = runner.client().recent_stderr(1);
    runner.finish().expect("finish");
    engine.wait_until_closed();
    assert_eq!(
        engine.commands().last().map(String::as_str),
        Some("disconnect")
    );
}
