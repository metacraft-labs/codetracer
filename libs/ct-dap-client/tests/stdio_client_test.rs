//! `DapStdioClient` against a scripted engine (`common/mod.rs`): what it sends
//! for each call, and what it makes of the engine's answers.
//!
//! The engine is a real child process speaking Content-Length-framed DAP over
//! the client's own pipes; only its decisions are scripted, so each test can
//! pin one side of the contract the client's documentation states: request
//! numbering, which request a call sends with which arguments, which events
//! it waits for and skips, how a refusal reaches the caller, and how much of
//! an engine's answer is consumed (nothing may be left for the next call).
//!
//! Named `stdio_client_test.rs`, not `client_test.rs`: the repository's root
//! `.gitignore` ignores every path whose name starts with `client`, so a file
//! of that name would never be committed.

#![cfg(unix)]

mod common;

use std::collections::HashMap;
use std::time::Duration;

use common::*;
use ct_dap_client::types::{
    Action, EventLogKind, LaunchRequestArguments, ProgramEvent, RunTracepointsArg, StepArg, Stop,
    TraceSession, TraceUpdate, TracepointResultsAggregate,
};
use ct_dap_client::DapMessage;
use serde_json::{json, Value};

/// An engine that answers every request the way `answer` says, by command.
fn engine(answer: fn(&str, &Value) -> Vec<Value>) -> ScriptedEngine {
    ScriptedEngine::new(move |request| {
        answer(request["command"].as_str().unwrap_or_default(), request)
    })
}

// === Request numbering ===

/// The DAP base protocol: "The `seq` for the first message sent by a client
/// or debug adapter is 1, and for each subsequent message is 1 greater than
/// the previous message sent by that actor." `send_request` returns the
/// number its request went out with, which is how a caller pairs a response
/// with its request.
#[test]
fn requests_are_numbered_from_one_and_send_request_returns_each_number() {
    let engine = ScriptedEngine::new(|_| vec![]);
    let mut client = engine.spawn_client();
    let returned: Vec<i64> = ["first", "second", "third"]
        .iter()
        .map(|command| {
            client
                .send_request(command, json!({ "name": command }))
                .expect("send a request")
        })
        .collect();
    assert_eq!(
        returned,
        [1, 2, 3],
        "send_request must return each request's seq"
    );

    engine.wait_for_request("third");
    let sent: Vec<(Value, Value, Value, Value)> = engine
        .requests()
        .iter()
        .map(|r| {
            (
                r["seq"].clone(),
                r["type"].clone(),
                r["command"].clone(),
                r["arguments"]["name"].clone(),
            )
        })
        .collect();
    assert_eq!(
        sent,
        [
            (json!(1), json!("request"), json!("first"), json!("first")),
            (json!(2), json!("request"), json!("second"), json!("second")),
            (json!(3), json!("request"), json!("third"), json!("third")),
        ]
    );
}

// === The initialization sequence ===

#[test]
fn initialize_announces_one_based_paths_and_returns_the_engines_capabilities() {
    let engine = engine(|command, request| match command {
        "initialize" => vec![response(
            request,
            json!({
                "supportsStepBack": true,
                "supportsConfigurationDoneRequest": true,
                "supportsLogPoints": false,
            }),
        )],
        _ => vec![failure(request, "unscripted")],
    });
    let mut client = engine.spawn_client();
    let capabilities = client.initialize().expect("initialize");
    assert_eq!(capabilities.supports_step_back, Some(true));
    assert_eq!(capabilities.supports_configuration_done_request, Some(true));
    assert_eq!(capabilities.supports_log_points, Some(false));
    assert_eq!(capabilities.supports_restart_request, None);

    // Every line and column this client sends or reads counts from 1.
    let arguments = engine.the_request("initialize")["arguments"].clone();
    assert_eq!(arguments["linesStartAt1"], true, "{arguments}");
    assert_eq!(arguments["columnsStartAt1"], true, "{arguments}");
    assert_eq!(arguments["pathFormat"], "path", "{arguments}");
}

#[test]
fn launch_sends_its_arguments_and_configuration_done_follows() {
    let engine = engine(|_, request| vec![response(request, Value::Null)]);
    let mut client = engine.spawn_client();
    client
        .launch(LaunchRequestArguments {
            trace_folder: Some("/traces/calc".into()),
            ct_rr_worker_exe: Some("/opt/ct/ct-native-replay".into()),
            pid: Some(42),
            ..LaunchRequestArguments::default()
        })
        .expect("a launch the engine accepts succeeds");
    client
        .configuration_done()
        .expect("a configurationDone the engine accepts succeeds");

    assert_eq!(engine.commands(), ["launch", "configurationDone"]);
    assert_eq!(
        engine.the_request("launch")["arguments"],
        json!({
            "traceFolder": "/traces/calc",
            "ctRRWorkerExe": "/opt/ct/ct-native-replay",
            "pid": 42,
        })
    );
}

/// Every request/response call reports a refusal as an error that carries
/// the engine's own message, instead of succeeding or losing the reason.
#[test]
fn a_refused_request_is_an_error_that_carries_the_engines_message() {
    const WHY: &str = "refused by the scripted engine";
    let engine = ScriptedEngine::new(|request| vec![failure(request, WHY)]);
    let mut client = engine.spawn_client();
    let outcomes: Vec<(&str, Result<(), String>)> = vec![
        (
            "initialize",
            client.initialize().map(drop).map_err(|e| e.to_string()),
        ),
        (
            "launch",
            client
                .launch(LaunchRequestArguments::default())
                .map_err(|e| e.to_string()),
        ),
        (
            "configurationDone",
            client.configuration_done().map_err(|e| e.to_string()),
        ),
        (
            "setBreakpoints",
            client
                .set_breakpoints("main.c", &[3])
                .map(drop)
                .map_err(|e| e.to_string()),
        ),
        (
            "ct/load-locals",
            client.load_locals().map(drop).map_err(|e| e.to_string()),
        ),
        (
            "stackTrace",
            client.stack_trace().map(drop).map_err(|e| e.to_string()),
        ),
        (
            "scopes",
            client.scopes(1).map(drop).map_err(|e| e.to_string()),
        ),
        (
            "variables",
            client.variables(7).map(drop).map_err(|e| e.to_string()),
        ),
    ];
    for (command, outcome) in &outcomes {
        let error = outcome
            .as_ref()
            .expect_err(&format!("a refused `{command}` must be an error"));
        assert!(
            error.contains(WHY),
            "the `{command}` error lost the engine's message: {error}"
        );
    }
    let expected: Vec<&str> = outcomes.iter().map(|(command, _)| *command).collect();
    assert_eq!(engine.commands(), expected);
}

// === Breakpoints ===

fn verify_every_breakpoint(request: &Value) -> Vec<Value> {
    let breakpoints: Vec<Value> = request["arguments"]["breakpoints"]
        .as_array()
        .into_iter()
        .flatten()
        .enumerate()
        .map(|(index, bp)| json!({ "id": index + 1, "verified": true, "line": bp["line"] }))
        .collect();
    vec![response(request, json!({ "breakpoints": breakpoints }))]
}

#[test]
fn set_breakpoints_sends_the_file_and_lines_and_returns_the_engines_answer() {
    let engine = ScriptedEngine::new(verify_every_breakpoint);
    let mut client = engine.spawn_client();
    let body = client
        .set_breakpoints("/src/main.c", &[3, 14])
        .expect("verified breakpoints");
    assert_eq!(
        body,
        json!({ "breakpoints": [
            { "id": 1, "verified": true, "line": 3 },
            { "id": 2, "verified": true, "line": 14 },
        ]})
    );
    let arguments = engine.the_request("setBreakpoints")["arguments"].clone();
    assert_eq!(arguments["source"]["path"], "/src/main.c");
    assert_eq!(
        arguments["breakpoints"],
        json!([{ "line": 3 }, { "line": 14 }])
    );
}

#[test]
fn set_breakpoints_refuses_an_answer_that_does_not_resolve_every_line() {
    let engine = engine(|_, request| {
        let lines = request["arguments"]["breakpoints"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        let answer = match lines.len() {
            // One breakpoint short.
            2 => json!({ "breakpoints": [{ "verified": true, "line": 3 }] }),
            // One breakpoint the engine could not place.
            _ => json!({ "breakpoints": [
                { "verified": true, "line": 3 },
                { "verified": false, "line": 99, "message": "no code on line 99" },
                { "verified": true, "line": 5 },
            ]}),
        };
        vec![response(request, answer)]
    });
    let mut client = engine.spawn_client();
    let short = client
        .set_breakpoints("main.c", &[3, 4])
        .expect_err("an answer with fewer breakpoints than lines must be an error");
    assert!(short.to_string().contains("expected 2"), "{short}");
    let unresolved = client
        .set_breakpoints("main.c", &[3, 99, 5])
        .expect_err("an unverified breakpoint must be an error");
    assert!(unresolved.to_string().contains("#1"), "{unresolved}");
    assert!(
        unresolved.to_string().contains("no code on line 99"),
        "{unresolved}"
    );
}

// === Locals, stack, scopes, variables ===

#[test]
fn load_locals_asks_by_language_name_and_returns_the_engines_answer() {
    let engine = engine(|_, request| {
        vec![response(
            request,
            json!({ "locals": [{ "expression": "x", "value": { "kind": 7, "i": "42" } }] }),
        )]
    });
    let mut client = engine.spawn_client();
    let body = client.load_locals().expect("ct/load-locals");
    assert_eq!(
        body,
        json!({ "locals": [{ "expression": "x", "value": { "kind": 7, "i": "42" } }] })
    );
    // LRS-1: the language travels by its wire name, never as an ordinal.
    let arguments = engine.the_request("ct/load-locals")["arguments"].clone();
    assert_eq!(arguments["lang"], "c", "{arguments}");
}

#[test]
fn stack_trace_returns_the_frames_the_engine_reports() {
    let engine = engine(|_, request| {
        vec![response(
            request,
            json!({
                "stackFrames": [
                    { "id": 2, "name": "helper", "line": 7, "column": 1,
                      "source": { "name": "main.c", "path": "/src/main.c" } },
                    { "id": 1, "name": "main", "line": 20 },
                ],
                "totalFrames": 2,
            }),
        )]
    });
    let mut client = engine.spawn_client();
    let stack = client.stack_trace().expect("stackTrace");
    let frames: Vec<(i64, &str, i64)> = stack
        .stack_frames
        .iter()
        .map(|f| (f.id, f.name.as_str(), f.line))
        .collect();
    assert_eq!(frames, [(2, "helper", 7), (1, "main", 20)]);
    assert_eq!(
        stack.stack_frames[0]
            .source
            .as_ref()
            .and_then(|s| s.path.as_deref()),
        Some("/src/main.c")
    );
    assert_eq!(stack.total_frames, Some(2));
    assert_eq!(engine.the_request("stackTrace")["arguments"]["threadId"], 1);
}

#[test]
fn scopes_and_variables_send_their_reference_and_return_the_answer() {
    let engine = engine(|command, request| match command {
        "scopes" => vec![response(
            request,
            json!({ "scopes": [{ "name": "Locals", "variablesReference": 11 }],
                    "frameId": request["arguments"]["frameId"] }),
        )],
        "variables" => vec![response(
            request,
            json!({ "variables": [{ "name": "x", "value": "42" }],
                    "of": request["arguments"]["variablesReference"] }),
        )],
        _ => vec![failure(request, "unscripted")],
    });
    let mut client = engine.spawn_client();
    let scopes = client.scopes(3).expect("scopes");
    assert_eq!(scopes["frameId"], 3, "{scopes}");
    assert_eq!(scopes["scopes"][0]["variablesReference"], 11);
    let variables = client.variables(11).expect("variables");
    assert_eq!(variables["of"], 11, "{variables}");
    assert_eq!(variables["variables"][0]["value"], "42");
}

// === Events: terminal output and flow ===

fn terminal_event(content: &str, stdout: bool) -> ProgramEvent {
    ProgramEvent {
        kind: if stdout {
            EventLogKind::Write
        } else {
            EventLogKind::WriteStderr
        },
        content: content.to_string(),
        stdout,
        ..ProgramEvent::default()
    }
}

/// `load_terminal` waits for `ct/loaded-terminal`, skipping whatever comes
/// before it, and returns its events.
#[test]
fn load_terminal_returns_the_loaded_terminal_events_and_skips_others() {
    let engine = engine(|_, request| {
        vec![
            event(
                "output",
                json!({ "category": "console", "output": "noise" }),
            ),
            response(request, json!(0)),
            event(
                "ct/loaded-terminal",
                serde_json::to_value(vec![
                    terminal_event("TRACE:a=1\n", true),
                    terminal_event("oops\n", false),
                ])
                .expect("serialize terminal events"),
            ),
        ]
    });
    let mut client = engine.spawn_client();
    let events = client.load_terminal().expect("ct/load-terminal");
    let seen: Vec<(&str, bool)> = events
        .iter()
        .map(|e| (e.content.as_str(), e.stdout))
        .collect();
    assert_eq!(seen, [("TRACE:a=1\n", true), ("oops\n", false)]);
    assert_eq!(engine.commands(), ["ct/load-terminal"]);
}

/// `load_flow` returns the `ct/updated-flow` body with every value whole,
/// whether or not the engine elided their default fields on the wire.
#[test]
fn load_flow_sends_the_location_and_returns_the_update_with_values_whole() {
    let whole = json!({
        "viewUpdates": [{ "steps": [{
            "position": 4,
            "exprOrder": ["x"],
            "beforeValues": { "x": { "kind": 7, "i": "5", "r": "5", "typ": { "kind": 7, "langType": "int" } } },
        }]}]
    });
    let mut on_the_wire = whole.clone();
    ct_flow_wire::elide_flow_update(&mut on_the_wire);
    let mut expected = on_the_wire.clone();
    ct_flow_wire::restore_flow_update(&mut expected).expect("restore the elided update");
    assert_ne!(
        on_the_wire, expected,
        "the update must travel elided for this test"
    );

    let engine = ScriptedEngine::new(move |request| {
        vec![event("ct/updated-flow", on_the_wire.clone())]
            .into_iter()
            .filter(|_| request["command"] == "ct/load-flow")
            .collect()
    });
    let mut client = engine.spawn_client();
    let body = client
        .load_flow(ct_dap_client::types::LoadFlowArguments {
            flow_mode: ct_dap_client::types::FlowMode::Call,
            location: move_state("/src/main.c", 4).location,
        })
        .expect("ct/load-flow");
    assert_eq!(body, expected);
    let arguments = engine.the_request("ct/load-flow")["arguments"].clone();
    assert_eq!(arguments["location"]["path"], "/src/main.c");
    assert_eq!(arguments["location"]["line"], 4);
}

// === Moving: standard DAP steps over stdio ===

/// `dap_continue`, `dap_step` and the reverse moves send the standard DAP
/// command, wait for `stopped` and `ct/complete-move`, return the move state
/// the engine reported, and consume the trailing response: the call after
/// each move gets its own answer.
#[test]
fn stdio_moves_send_the_dap_command_and_return_the_reported_stop() {
    let engine = ScriptedEngine::new(|request| {
        let seq = request["seq"].as_i64().unwrap_or_default();
        match request["command"].as_str().unwrap_or_default() {
            // Each move stops on a line named after its request, so a stop
            // returned for the wrong request shows.
            "continue" | "next" | "stepIn" | "stepOut" | "reverseContinue" | "stepBack" => {
                step_answer(request, "/src/main.c", 100 + seq)
            }
            "scopes" => vec![response(request, json!({ "answers": seq }))],
            _ => vec![failure(request, "unscripted")],
        }
    });
    let mut client = engine.spawn_client();
    let timeout = Duration::from_secs(30);
    let moves: Vec<(&str, i64)> = vec![
        (
            "continue",
            client.dap_continue().expect("continue").location.line,
        ),
        ("next", client.dap_step("next").expect("next").location.line),
        (
            "stepIn",
            client.dap_step("stepIn").expect("stepIn").location.line,
        ),
        (
            "stepOut",
            client
                .dap_step_with_timeout("stepOut", timeout)
                .expect("stepOut")
                .location
                .line,
        ),
        (
            "reverseContinue",
            client
                .dap_reverse_continue()
                .expect("reverseContinue")
                .location
                .line,
        ),
        (
            "reverseContinue",
            client
                .dap_reverse_continue_with_timeout(timeout)
                .expect("reverseContinue with a timeout")
                .location
                .line,
        ),
        (
            "stepBack",
            client.dap_step_back().expect("stepBack").location.line,
        ),
        (
            "continue",
            client
                .dap_continue_with_timeout(timeout)
                .expect("continue with a timeout")
                .location
                .line,
        ),
    ];
    let scopes = client.scopes(1).expect("scopes after the moves");

    let sent: Vec<(String, i64)> = engine
        .requests()
        .iter()
        .map(|r| {
            (
                r["command"].as_str().unwrap_or_default().to_string(),
                r["seq"].as_i64().unwrap_or_default(),
            )
        })
        .collect();
    for (index, (command, line)) in moves.iter().enumerate() {
        let (sent_command, seq) = &sent[index];
        assert_eq!(
            sent_command, command,
            "move #{index} sent the wrong command"
        );
        assert_eq!(
            *line,
            100 + seq,
            "move #{index} ({command}) returned another stop"
        );
    }
    let scopes_seq = sent.last().map(|(_, seq)| *seq).expect("a scopes request");
    assert_eq!(
        scopes["answers"], scopes_seq,
        "a move's trailing response was left for the next call: {scopes}"
    );
    assert!(engine
        .requests()
        .iter()
        .filter(|r| r["command"] != "scopes")
        .all(|r| r["arguments"]["threadId"] == 1));
}

// === Moving: CodeTracer's ct/step ===

#[test]
fn ct_step_moves_send_their_action_and_direction_and_return_the_reported_stop() {
    let engine = ScriptedEngine::new(|request| {
        let seq = request["seq"].as_i64().unwrap_or_default();
        vec![complete_move("/src/main.c", 200 + seq)]
    });
    let mut client = engine.spawn_client();
    let lines = vec![
        client
            .step_in(StepArg::new(Action::StepIn, false))
            .expect("step_in")
            .location
            .line,
        // Whatever action the caller passes, these two override it.
        client
            .step_over(StepArg::new(Action::StepOut, false))
            .expect("step_over")
            .location
            .line,
        client
            .continue_forward(StepArg::new(Action::StepIn, false))
            .expect("continue_forward")
            .location
            .line,
        client.step_back().expect("step_back").location.line,
        client.continue_back().expect("continue_back").location.line,
    ];
    assert_eq!(lines, [201, 202, 203, 204, 205]);

    let action = |a: Action| serde_json::to_value(a).expect("serialize an action");
    let sent: Vec<(Value, Value, Value)> = engine
        .requests()
        .iter()
        .map(|r| {
            (
                r["command"].clone(),
                r["arguments"]["action"].clone(),
                r["arguments"]["reverse"].clone(),
            )
        })
        .collect();
    assert_eq!(
        sent,
        [
            (json!("ct/step"), action(Action::StepIn), json!(false)),
            (json!("ct/step"), action(Action::Next), json!(false)),
            (json!("ct/step"), action(Action::Continue), json!(false)),
            (json!("ct/step"), action(Action::StepIn), json!(true)),
            (json!("ct/step"), action(Action::Continue), json!(true)),
        ]
    );
}

// === Tracepoints ===

fn a_stop(tracepoint_id: usize, rr_ticks: usize) -> Stop {
    Stop {
        tracepoint_id,
        rr_ticks,
        path: "/src/main.c".to_string(),
        line: 5,
        ..Stop::default()
    }
}

fn tracepoint_results(session_id: usize) -> Value {
    serde_json::to_value(TracepointResultsAggregate {
        session_id,
        results: vec![a_stop(1, 10), a_stop(1, 20)],
        errors: HashMap::from([(2, "no such variable".to_string())]),
    })
    .expect("serialize tracepoint results")
}

fn trace_update() -> Value {
    serde_json::to_value(TraceUpdate {
        update_id: 1,
        first_update: true,
        session_id: 3,
        count: 2,
        total_count: 2,
        ..TraceUpdate::default()
    })
    .expect("serialize a trace update")
}

fn run_tracepoints_arguments() -> RunTracepointsArg {
    RunTracepointsArg {
        session: TraceSession {
            id: 3,
            ..TraceSession::default()
        },
        stop_after: -1,
        with_locals: true,
    }
}

/// The run's results arrive as events and the request's own response follows
/// them; `run_tracepoints` reads both, so the next call gets its own answer.
#[test]
fn run_tracepoints_returns_the_results_and_consumes_its_response() {
    let engine = ScriptedEngine::new(|request| {
        let seq = request["seq"].as_i64().unwrap_or_default();
        match request["command"].as_str().unwrap_or_default() {
            "ct/run-tracepoints" => vec![
                event("ct/updated-trace", trace_update()),
                event("ct/tracepoint-results", tracepoint_results(3)),
                response(request, json!({ "answers": seq })),
            ],
            _ => vec![response(request, json!({ "answers": seq }))],
        }
    });
    let mut client = engine.spawn_client();
    let results = client
        .run_tracepoints(run_tracepoints_arguments())
        .expect("ct/run-tracepoints");
    assert_eq!(results.session_id, 3);
    let ticks: Vec<usize> = results.results.iter().map(|s| s.rr_ticks).collect();
    assert_eq!(ticks, [10, 20]);
    assert_eq!(
        results.errors.get(&2).map(String::as_str),
        Some("no such variable")
    );
    assert_eq!(
        engine.the_request("ct/run-tracepoints")["arguments"]["withLocals"],
        true
    );

    let next = client.scopes(1).expect("the call after the run");
    assert_eq!(
        next["answers"], 2,
        "the run's response was left for the next call"
    );
}

/// The response may also come before the results event; the run still waits
/// for the results.
#[test]
fn run_tracepoints_waits_for_the_results_when_the_response_comes_first() {
    let engine = ScriptedEngine::new(|request| {
        vec![
            response(request, json!(0)),
            event("ct/updated-trace", trace_update()),
            event("ct/tracepoint-results", tracepoint_results(3)),
        ]
    });
    let mut client = engine.spawn_client();
    let results = client
        .run_tracepoints(run_tracepoints_arguments())
        .expect("ct/run-tracepoints");
    assert_eq!(results.results.len(), 2);
}

/// Only the response to this very request ends the run: a failed response
/// left over from another request is not this run's refusal.
#[test]
fn run_tracepoints_answers_only_to_its_own_response() {
    let engine = ScriptedEngine::new(|request| {
        let seq = request["seq"].as_i64().unwrap_or_default();
        let mut stale = failure(request, "a stale answer to another request");
        stale["request_seq"] = json!(seq + 100);
        vec![
            stale,
            event("ct/tracepoint-results", tracepoint_results(3)),
            response(request, json!(0)),
        ]
    });
    let mut client = engine.spawn_client();
    let results = client
        .run_tracepoints(run_tracepoints_arguments())
        .expect("a stale response for another request must not end the run");
    assert_eq!(results.session_id, 3);
}

#[test]
fn a_refused_tracepoint_run_is_an_error_that_carries_the_engines_message() {
    let engine = ScriptedEngine::new(|request| {
        vec![failure(
            request,
            "tracepoints are not supported for this trace",
        )]
    });
    let mut client = engine.spawn_client();
    let error = client
        .run_tracepoints(run_tracepoints_arguments())
        .expect_err("a refused run must be an error");
    assert!(
        error
            .to_string()
            .contains("tracepoints are not supported for this trace"),
        "{error}"
    );
}

// === Receiving ===

/// `recv_response` skips events, `recv_event` skips responses and other
/// events, `recv_message` takes whatever comes next.
#[test]
fn the_receivers_take_what_they_are_for_and_skip_the_rest() {
    let engine = ScriptedEngine::new(|_| vec![]);
    let mut client = engine.spawn_client();
    let probe = json!({ "seq": 0, "command": "probe" });
    engine.send(&event("first", json!(1)));
    engine.send(&response(&probe, json!("the response")));
    engine.send(&event("wanted", json!("the event")));
    engine.send(&event("last", json!(3)));

    let timeout = Duration::from_secs(30);
    let response = client.recv_response(timeout).expect("a response");
    assert_eq!(response.body, json!("the response"));
    assert_eq!(response.command, "probe");
    let event = client
        .recv_event("wanted", timeout)
        .expect("the wanted event");
    assert_eq!(event.body, json!("the event"));
    match client.recv_message(timeout).expect("the next message") {
        DapMessage::Event(e) => assert_eq!(e.event, "last"),
        other => panic!("expected the `last` event, got {other:?}"),
    }
}

// === Engine stderr ===

#[test]
fn recent_stderr_returns_the_last_lines_the_engine_wrote() {
    let engine = ScriptedEngine::with_options(
        EngineOptions {
            stderr_lines: vec!["one".into(), "two".into(), "three".into()],
            ..EngineOptions::default()
        },
        |_| vec![],
    );
    let client = engine.spawn_client();
    assert_eq!(wait_for_stderr(&client, 3), ["one", "two", "three"]);
    assert_eq!(client.recent_stderr(2), ["two", "three"]);
    assert_eq!(client.recent_stderr(10), ["one", "two", "three"]);
    assert!(client.recent_stderr(0).is_empty());
}

// === Waiting for `stopped`: what an unsuccessful wait reports ===
//
// `wait_for_stopped` exists for tests, and its error is what a failing test
// prints: it must say what the engine did instead of stopping.

const ENGINE_STDERR: &str = "replay-worker: scripted diagnostic line";

/// An engine that wrote [`ENGINE_STDERR`] before serving, with a client whose
/// stderr thread has already captured it.
fn engine_with_stderr(
    handler: impl FnMut(&Value) -> Vec<Value> + Send + 'static,
) -> (ScriptedEngine, ct_dap_client::DapStdioClient) {
    let engine = ScriptedEngine::with_options(
        EngineOptions {
            stderr_lines: vec![ENGINE_STDERR.to_string()],
            ..EngineOptions::default()
        },
        handler,
    );
    let client = engine.spawn_client();
    assert_eq!(wait_for_stderr(&client, 1), [ENGINE_STDERR]);
    (engine, client)
}

/// A wait that runs out names the events that did arrive, and the engine's
/// last stderr lines.
///
/// This is the one wait the tests let run out, and both events must reach
/// the client before it does. Its length is therefore scaled the way the
/// client's own waits are (`CODETRACER_DAP_CLIENT_TIMEOUT_SCALE`, six-fold by
/// default), so a slow machine stretches it instead of failing the test.
#[test]
fn a_timed_out_wait_names_the_events_received_and_the_engines_stderr() {
    let (engine, mut client) = engine_with_stderr(|_| vec![]);
    engine.send(&event("output", json!({ "output": "hello" })));
    engine.send(&event("ct/updated-history", json!({})));
    let error = client
        .wait_for_stopped(ct_dap_client::client::scaled(Duration::from_millis(500)))
        .expect_err("no `stopped` came")
        .to_string();
    assert!(error.contains("Timeout"), "{error}");
    assert!(
        error.contains("\"output\"") && error.contains("\"ct/updated-history\""),
        "the timeout must name the events that arrived instead:\n{error}"
    );
    assert!(
        error.contains(ENGINE_STDERR),
        "the timeout must carry the engine's stderr:\n{error}"
    );
}

/// The launch-failed error also names the events that came before it, and
/// the engine's last stderr lines.
#[test]
fn a_failed_launch_names_the_events_before_it_and_the_engines_stderr() {
    let (engine, mut client) = engine_with_stderr(|_| vec![]);
    engine.send(&event(
        "ct/notification",
        json!({ "kind": 2, "text": "cannot open" }),
    ));
    engine.send(&event(
        ct_dap_client::client::LAUNCH_FAILED_EVENT,
        json!({ "message": "the trace is unreadable" }),
    ));
    let error = client
        .wait_for_stopped(Duration::from_secs(30))
        .expect_err("a failed launch is not a stop")
        .to_string();
    assert!(error.contains("the trace is unreadable"), "{error}");
    assert!(
        error.contains("ct/notification"),
        "the error must name the events received before the failure:\n{error}"
    );
    assert!(
        error.contains(ENGINE_STDERR),
        "the error must carry the engine's stderr:\n{error}"
    );
}

/// A failed response that arrives while waiting ends the wait at once, with
/// the command, the engine's message and its stderr.
#[test]
fn a_failed_response_ends_the_wait_with_the_engines_message() {
    let (engine, mut client) = engine_with_stderr(|_| vec![]);
    let configuration_done = json!({ "seq": 4, "command": "configurationDone" });
    engine.send(&failure(
        &configuration_done,
        "could not run to the entry point",
    ));
    let error = client
        .wait_for_stopped(Duration::from_secs(30))
        .expect_err("a failed response is not a stop")
        .to_string();
    assert!(
        error.contains("could not run to the entry point"),
        "{error}"
    );
    assert!(error.contains("configurationDone"), "{error}");
    assert!(
        error.contains(ENGINE_STDERR),
        "the error must carry the engine's stderr:\n{error}"
    );
}

/// A successful response that arrives while waiting does not end the wait.
#[test]
fn a_successful_response_does_not_end_the_wait() {
    let engine = ScriptedEngine::new(|_| vec![]);
    let mut client = engine.spawn_client();
    let configuration_done = json!({ "seq": 4, "command": "configurationDone" });
    engine.send(&response(&configuration_done, Value::Null));
    engine.send(&stopped());
    client
        .wait_for_stopped(Duration::from_secs(30))
        .expect("a successful response, then `stopped`");
}

// === Teardown ===

/// The engine's arguments: db-backend's DAP server, over stdio.
#[test]
fn the_engine_is_started_as_a_stdio_dap_server() {
    let engine = ScriptedEngine::new(|_| vec![]);
    let _client = engine.spawn_client();
    assert_eq!(engine.args(), "dap-server --stdio");
}

/// Dropping the client (as a panicking test does) kills and reaps the engine
/// and every process in its group.
#[test]
fn dropping_the_client_kills_the_engine_and_its_process_group() {
    let engine = ScriptedEngine::with_options(
        EngineOptions {
            grandchild: true,
            ..EngineOptions::default()
        },
        |_| vec![],
    );
    let client = engine.spawn_client();
    let (engine_pid, grandchild_pid) = (engine.pid(), engine.grandchild_pid());
    assert!(!process_is_gone(engine_pid) && !process_is_gone(grandchild_pid));
    drop(client);
    // The engine is the client's own child: reaped before `drop` returns.
    assert!(
        process_is_gone(engine_pid),
        "the engine {engine_pid} outlived the client"
    );
    if cfg!(target_os = "linux") {
        assert!(
            wait_for_process_to_go(grandchild_pid),
            "the engine's grandchild {grandchild_pid} outlived the client"
        );
    }
}

#[test]
fn disconnect_kills_the_engine_and_its_process_group() {
    let engine = ScriptedEngine::with_options(
        EngineOptions {
            grandchild: true,
            ..EngineOptions::default()
        },
        |request| vec![response(request, Value::Null)],
    );
    let client = engine.spawn_client();
    let (engine_pid, grandchild_pid) = (engine.pid(), engine.grandchild_pid());
    client.disconnect().expect("disconnect");
    assert!(
        process_is_gone(engine_pid),
        "the engine {engine_pid} outlived disconnect"
    );
    if cfg!(target_os = "linux") {
        assert!(
            wait_for_process_to_go(grandchild_pid),
            "the engine's grandchild {grandchild_pid} outlived disconnect"
        );
    }
}

/// `disconnect` asks the engine to disconnect before it kills it. Through
/// `/proc` the test owns a reading end of the request pipe, so the request is
/// still there to read after the kill (see `common/mod.rs`).
#[cfg(target_os = "linux")]
#[test]
fn disconnect_sends_a_disconnect_request_before_the_kill() {
    let engine = ScriptedEngine::with_options(
        EngineOptions {
            through_proc: true,
            ..EngineOptions::default()
        },
        |_| vec![],
    );
    let mut client = engine.spawn_client();
    let engine_pid = engine.pid();
    client
        .send_request("ping", json!({}))
        .expect("send a request");
    engine.wait_for_request("ping");
    client.disconnect().expect("disconnect");
    engine.wait_until_closed();
    assert_eq!(engine.commands(), ["ping", "disconnect"]);
    assert!(
        process_is_gone(engine_pid),
        "the engine {engine_pid} outlived disconnect"
    );
}
