//! A loop pass must stay ONE pass when a statement in it spans several lines,
//! and must still be told from the next pass when the recorder does not step
//! on the loop's header again.
//!
//! # The defect
//!
//! CPython reports a call written over several lines as the line sequence
//! `5, 6, 7, 5`: the arguments' lines, then the call's own line again. The
//! flow walker opened a new loop pass whenever a body line came round a second
//! time within one pass (a rule meant for PHP's `foreach`, which jumps from
//! the end of its body straight back to the first body line without visiting
//! the header). So the second `5` split the pass in two. The lines after it
//! landed in a pass of their own, the pass the stop selects no longer held
//! them, and the editor fell back to their value from ANOTHER pass: a wrong
//! value beside the code, where the rule is "not available, never wrong".
//!
//! The rule cannot simply be dropped: where the recorder does not step on a
//! loop's header at every pass, the backward jump is the only mark of a new
//! pass. None of the recordings made here has such a loop: Python and Noir
//! step on the header at every pass, and the parser registers a Ruby loop at
//! its first body line, which runs at every pass. That path is covered by the
//! scripted walks in `flow_preloader.rs`'s unit tests.
//!
//! # What is compared with what
//!
//! Everything here is measured against the RECORDING, never against a stored
//! picture of a flow: the test opens the trace with the production reader and
//! takes the steps of the stopped call. Every loop of the programs counts with
//! a variable that holds one value per pass, so the recording itself says
//! which pass a body step belongs to: the body steps are cut into passes where
//! that variable's recorded value changes. Header steps are left out of the
//! comparison, because a header step runs before or after the variable takes
//! its new value depending on the language. For each loop of each case the
//! flow the replay server sends must then have:
//!
//! * as many passes holding a body line as the recording has passes;
//! * per pass, exactly the body lines the recording ran in that pass, each
//!   pointing at a step the recording places on that line IN THAT PASS, and
//!   showing the loop variable's value of that pass;
//! * each pass beginning after the previous pass's last body step and no later
//!   than its own first one;
//! * the step the debugger is stopped on in the pass the recording puts it in.
//!
//! Each case also prints what the recording shows of the header (`MEASURE`
//! lines): how often the walk comes back to it from the body, and which body
//! lines a pass runs twice.
//!
//! # No mocks
//!
//! Real recordings through the real recorders, read by the real reader and
//! replayed by the real DAP server. A missing recorder goes through
//! `test_harness::skip_or_fail_missing_prerequisite`.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

mod test_harness;

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::time::Duration;

use codetracer_trace_types::{StepId, ValueRecord};
use db_backend::ctfs_trace_reader::CTFSTraceReader;
use db_backend::dap::DapMessage;
use db_backend::task::{CtLoadFlowArguments, FlowMode, Location};
use db_backend::trace_reader::TraceReader;
use test_harness::{DapStdioTestClient, Language, TestRecording};

/// One recorded program and how to find its markers.
struct Program {
    /// The source file holding the markers, relative to the crate.
    source: &'static str,
    /// What the recorder is given: the source file, or the Noir project.
    record: &'static str,
    language: Language,
    /// The language's line comment, which starts every marker.
    comment: &'static str,
}

/// One case: its breakpoint, the loops whose passes are checked with the
/// variable each counts with, and which breakpoint hit to stop at (a stop in
/// pass 1 or later is where the defect showed: the stop selects a pass by its
/// tick).
struct Case {
    name: &'static str,
    loops: &'static [(&'static str, &'static str)],
    hit: u32,
    /// The recording must hold a line met twice within one pass of this
    /// case's first loop: the shape the defect needs. Without it the case
    /// would pass on the old code too.
    repeats: bool,
}

const PYTHON: Program = Program {
    source: "test-programs/python/loop_pass_split.py",
    record: "test-programs/python/loop_pass_split.py",
    language: Language::Python,
    comment: "#",
};

const PYTHON_CASES: &[Case] = &[
    // The reported shape: the multi-line call is the second statement.
    Case {
        name: "call_later",
        loops: &[("call_later", "i")],
        hit: 2,
        repeats: true,
    },
    // The multi-line call is the body's FIRST statement, the line a pass
    // begins on.
    Case {
        name: "call_first",
        loops: &[("call_first", "i")],
        hit: 2,
        repeats: true,
    },
    // A condition over two lines.
    Case {
        name: "condition",
        loops: &[("condition", "i")],
        hit: 2,
        repeats: false,
    },
    // A multi-line call in an inner loop; stop in outer pass 1.
    Case {
        name: "nested",
        loops: &[("nested", "i"), ("nested_inner", "j")],
        hit: 3,
        repeats: false,
    },
    // `continue` ends pass 1 early.
    Case {
        name: "skipping",
        loops: &[("skipping", "i")],
        hit: 3,
        repeats: true,
    },
    Case {
        name: "while_loop",
        loops: &[("while_loop", "i")],
        hit: 2,
        repeats: true,
    },
    // The control: a body of one line was never split.
    Case {
        name: "one_line",
        loops: &[("one_line", "i")],
        hit: 2,
        repeats: false,
    },
    // A loop header over two lines: met twice before the first pass's body.
    Case {
        name: "header_over_lines",
        loops: &[("header_over_lines", "i")],
        hit: 2,
        repeats: false,
    },
];

const RUBY: Program = Program {
    source: "test-programs/ruby/loop_pass_split.rb",
    record: "test-programs/ruby/loop_pass_split.rb",
    language: Language::Ruby,
    comment: "#",
};

const RUBY_CASES: &[Case] = &[
    Case {
        name: "rb_while",
        loops: &[("rb_while", "i")],
        hit: 2,
        repeats: false,
    },
    // `while true`: the loop's first statement is its exit.
    Case {
        name: "rb_forever",
        loops: &[("rb_forever", "i")],
        hit: 2,
        repeats: false,
    },
    Case {
        name: "rb_until",
        loops: &[("rb_until", "i")],
        hit: 2,
        repeats: false,
    },
    Case {
        name: "rb_each",
        loops: &[("rb_each", "i")],
        hit: 2,
        repeats: false,
    },
];

const NOIR: Program = Program {
    source: "test-programs/noir_loop_pass_split/src/main.nr",
    record: "test-programs/noir_loop_pass_split",
    language: Language::Noir,
    comment: "//",
};

const NOIR_CASES: &[Case] = &[Case {
    name: "nr_for",
    loops: &[("nr_for", "i")],
    hit: 2,
    repeats: false,
}];

fn crate_path(relative: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(relative)
}

/// The 1-based line carrying the marker `<comment> <kind>: <name>`.
fn marker_line(program: &Program, source: &str, kind: &str, name: &str) -> i64 {
    let found = optional_marker_line(program, source, kind, name);
    found.unwrap_or_else(|| panic!("no `{} {kind}: {name}` in {}", program.comment, program.source))
}

/// The line of the marker `<comment> <kind>: <name>`, if the program has one.
fn optional_marker_line(program: &Program, source: &str, kind: &str, name: &str) -> Option<i64> {
    let marker = format!("{} {kind}: {name}", program.comment);
    let hits: Vec<i64> = source
        .lines()
        .enumerate()
        .filter(|(_, l)| l.trim_end().ends_with(&marker))
        .map(|(i, _)| i as i64 + 1)
        .collect();
    assert!(
        hits.len() <= 1,
        "at most one `{marker}` in {}, found {hits:?}",
        program.source
    );
    hits.first().copied()
}

fn find_ct(trace_dir: &Path) -> PathBuf {
    let found: Vec<PathBuf> = std::fs::read_dir(trace_dir)
        .expect("trace dir readable")
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("ct"))
        .collect();
    assert_eq!(
        found.len(),
        1,
        "one .ct container in {}: {found:?}",
        trace_dir.display()
    );
    found[0].clone()
}

fn request_raw_flow(client: &mut DapStdioTestClient, location: Location) -> serde_json::Value {
    let args = CtLoadFlowArguments {
        flow_mode: FlowMode::Call,
        location,
    };
    let request = client
        .dap_client_mut()
        .request("ct/load-flow", serde_json::to_value(args).expect("flow args serialize"));
    client.send_message(&request).expect("failed to send ct/load-flow");
    let event = client
        .read_until_event_msg("ct/updated-flow", Duration::from_secs(60))
        .expect("no ct/updated-flow event");
    let mut body = match event {
        DapMessage::Event(e) => e.body,
        _ => panic!("expected an event"),
    };
    ct_flow_wire::restore_flow_update(&mut body).expect("a readable flow update");
    body["viewUpdates"][0].clone()
}

/// The recorded integer value of `name` at `step`, if the recording has one.
fn recorded_int(reader: &CTFSTraceReader, step: i64, name: &str) -> Option<String> {
    let id = reader.variable_id_for(name)?;
    reader
        .variables_at_owned(StepId(step))?
        .into_iter()
        .find(|v| v.variable_id == id)
        .and_then(|v| match v.value {
            ValueRecord::Int { i, .. } => Some(i.to_string()),
            _ => None,
        })
}

/// One pass as the recording has it: the loop variable's value, and per body
/// line the step ids recorded on that line in that pass.
struct RecordedPass {
    value: String,
    lines: BTreeMap<i64, BTreeSet<i64>>,
}

/// The passes of one loop as the recording has them. Only body lines whose
/// innermost loop is this one are kept, as the flow keeps them; a new pass
/// begins at a body step whose recorded loop variable differs from the
/// previous body step's.
fn recorded_passes(
    reader: &CTFSTraceReader,
    call_steps: &[(i64, i64)],
    owned: &dyn Fn(i64) -> bool,
    var: &str,
) -> Vec<RecordedPass> {
    let mut passes: Vec<RecordedPass> = vec![];
    for &(step, line) in call_steps {
        if !owned(line) {
            continue;
        }
        let value = recorded_int(reader, step, var);
        let continues = match (&value, passes.last()) {
            (Some(v), Some(pass)) => *v == pass.value,
            (None, Some(_)) => true,
            (_, None) => false,
        };
        if !continues {
            let Some(value) = value else { continue };
            passes.push(RecordedPass {
                value,
                lines: BTreeMap::new(),
            });
        }
        passes.last_mut().unwrap().lines.entry(line).or_default().insert(step);
    }
    passes
}

fn check_case(
    program: &Program,
    case: &Case,
    recording: &TestRecording,
    reader: &CTFSTraceReader,
    source: &str,
    bp_source: &Path,
) -> Vec<String> {
    let mut failures = vec![];
    let stop_line = marker_line(program, source, "stop", case.name) as u32;

    let mut client = DapStdioTestClient::start().expect("failed to start DAP client");
    client.initialize_and_launch(recording).expect("failed to launch");
    client
        .set_breakpoint(bp_source, stop_line)
        .expect("failed to set breakpoint");
    let mut stop = None;
    for _ in 0..case.hit {
        stop = Some(client.continue_to_breakpoint().expect("failed to reach the breakpoint"));
    }
    let stop = stop.unwrap();
    let stop_step = stop.rr_ticks.0;
    let flow = request_raw_flow(&mut client, stop);

    // The stopped call's steps, in order, from the recording.
    let call_key = reader
        .step(StepId(stop_step))
        .expect("the stop step is recorded")
        .call_key;
    let call_steps: Vec<(i64, i64)> = (0..reader.step_count() as i64)
        .filter_map(|i| reader.step(StepId(i)))
        .filter(|s| s.call_key == call_key)
        .map(|s| (s.step_id.0, s.line.0))
        .collect();

    let flow_loops = flow["loops"].as_array().expect("loops");
    let flow_steps = flow["steps"].as_array().expect("steps");
    let flow_step_by_count = |count: i64| flow_steps.iter().find(|s| s["stepCount"].as_i64() == Some(count));

    let headers: Vec<i64> = case
        .loops
        .iter()
        .map(|(l, _)| marker_line(program, source, "loop", l))
        .collect();
    // The parser registers a Ruby loop at its first body line, the line
    // after the header (`ExprLoader::register_loop`).
    let registered_at = |header: i64| {
        if program.language == Language::Ruby {
            header + 1
        } else {
            header
        }
    };
    let extent = |header: i64| -> Option<(usize, i64)> {
        flow_loops
            .iter()
            .enumerate()
            .skip(1)
            .find(|(_, l)| l["first"].as_i64() == Some(registered_at(header)))
            .map(|(i, l)| (i, l["last"].as_i64().unwrap()))
    };

    for (n, (&header, &(loop_name, var))) in headers.iter().zip(case.loops).enumerate() {
        let tag = format!("{} loop@{header}", case.name);
        let body_first = optional_marker_line(program, source, "body", loop_name).unwrap_or(header + 1);
        let Some((idx, last)) = extent(header) else {
            failures.push(format!(
                "{tag}: the flow registered no loop at line {}: {}",
                registered_at(header),
                flow["loops"]
            ));
            continue;
        };
        let inner: Vec<(i64, i64)> = headers[n + 1..]
            .iter()
            .filter_map(|&h| extent(h).map(|(_, l)| (h, l)))
            .collect();
        let owned =
            |line: i64| body_first <= line && line <= last && !inner.iter().any(|&(f, l)| f <= line && line <= l);

        // What the recording shows of this loop's header.
        let back_from_body = call_steps
            .windows(2)
            .filter(|w| w[1].1 == header && body_first <= w[0].1 && w[0].1 <= last)
            .count();
        let truth = recorded_passes(reader, &call_steps, &owned, var);
        let repeated: BTreeSet<i64> = truth
            .iter()
            .flat_map(|p| p.lines.iter().filter(|(_, s)| s.len() > 1).map(|(l, _)| *l))
            .collect();
        println!(
            "MEASURE {} {tag}: {} passes by `{var}`; back on the header from the body {back_from_body} times; lines run twice within a pass: {repeated:?}; the flow's loop begins at line {}",
            program.source,
            truth.len(),
            registered_at(header)
        );
        if n == 0 && case.repeats && repeated.is_empty() {
            failures.push(format!(
                "{tag}: the recording meets no line twice within a pass, so this case tests nothing"
            ));
        }
        if truth.is_empty() {
            failures.push(format!(
                "{tag}: the recording holds no body step with `{var}`, so nothing is compared"
            ));
            continue;
        }

        let tables = flow["loopIterationSteps"][idx]
            .as_array()
            .expect("loopIterationSteps")
            .clone();
        let ticks: Vec<i64> = flow_loops[idx]["rrTicksForIterations"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t.as_i64().unwrap())
            .collect();
        // The flow's passes that hold a body line, in order: (pass, line -> step count).
        let flow_passes: Vec<(usize, BTreeMap<i64, i64>)> = tables
            .iter()
            .enumerate()
            .filter_map(|(k, t)| {
                let body: BTreeMap<i64, i64> = t["table"]
                    .as_object()?
                    .iter()
                    .map(|(l, c)| (l.parse::<i64>().unwrap(), c.as_i64().unwrap()))
                    .filter(|(l, _)| owned(*l))
                    .collect();
                (!body.is_empty()).then_some((k, body))
            })
            .collect();
        if flow_passes.len() != truth.len() {
            failures.push(format!(
                "{tag}: the recording has {} passes, the flow {} passes with body lines (of {} tables, pass ticks {ticks:?})",
                truth.len(),
                flow_passes.len(),
                tables.len()
            ));
        }

        // A pass without a body line is the header's exit visit, one per
        // entry of the loop: never an empty pass, never two in a row.
        let with_body: BTreeSet<usize> = flow_passes.iter().map(|(k, _)| *k).collect();
        for (k, table) in tables.iter().enumerate() {
            let held = table["table"].as_object().map_or(0, |t| t.len());
            if held == 0 {
                failures.push(format!("{tag}: pass {k} of the flow holds no line"));
            }
            if k > 0 && !with_body.contains(&k) && !with_body.contains(&(k - 1)) {
                failures.push(format!(
                    "{tag}: passes {} and {k} of the flow both hold no body line",
                    k - 1
                ));
            }
        }

        let mut compared = 0;
        for (j, (pass, (k, table))) in truth.iter().zip(&flow_passes).enumerate() {
            let k = *k;
            let rec_lines: BTreeSet<i64> = pass.lines.keys().copied().collect();
            let flow_lines: BTreeSet<i64> = table.keys().copied().collect();
            if flow_lines != rec_lines {
                failures.push(format!(
                    "{tag} pass {j}: the recording ran body lines {rec_lines:?}, the flow's pass {k} holds {flow_lines:?}"
                ));
            }
            // Where the flow says the pass begins: after the previous pass's
            // last body step, and no later than this pass's first.
            let first_step = *pass.lines.values().flat_map(|s| s.iter()).min().unwrap();
            let previous_last = j
                .checked_sub(1)
                .and_then(|p| truth[p].lines.values().flat_map(|s| s.iter()).max().copied());
            match ticks.get(k) {
                Some(&tick) if tick <= first_step && previous_last.is_none_or(|p| tick > p) => {}
                other => failures.push(format!(
                    "{tag} pass {j}: the recording runs it from step {first_step} (previous pass ends at {previous_last:?}), the flow's pass {k} begins at {other:?}"
                )),
            }
            for (&line, &count) in table {
                let Some(fs) = flow_step_by_count(count) else {
                    failures.push(format!("{tag} pass {j} line {line}: no flow step {count}"));
                    continue;
                };
                let step = fs["rrTicks"].as_i64().unwrap();
                if !pass.lines.get(&line).is_some_and(|s| s.contains(&step)) {
                    failures.push(format!(
                        "{tag} pass {j} line {line}: the flow shows step {step}, the recording ran this line in this pass at {:?}",
                        pass.lines.get(&line)
                    ));
                }
                if let Some(shown) = fs["beforeValues"][var]["i"].as_str() {
                    compared += 1;
                    if shown != pass.value {
                        failures.push(format!(
                            "{tag} pass {j} line {line}: {var} shown as {shown}, recorded {}",
                            pass.value
                        ));
                    }
                }
            }
        }
        if compared == 0 {
            failures.push(format!(
                "{tag}: no line showed the loop variable {var} to compare with the recording"
            ));
        }

        // The pass of the step the debugger is stopped on.
        if let Some(j) = truth
            .iter()
            .position(|p| p.lines.values().any(|s| s.contains(&stop_step)))
        {
            let at_stop = flow_steps.iter().find(|s| s["rrTicks"].as_i64() == Some(stop_step));
            let shown = at_stop.and_then(|s| s["iteration"].as_i64());
            let want = flow_passes.get(j).map(|(k, _)| *k as i64);
            if shown.is_none() || shown != want {
                failures.push(format!(
                    "{tag}: stopped at step {stop_step} in the recording's pass {j} (the flow's pass {want:?}), the flow says {shown:?}"
                ));
            }
        }
    }
    failures
}

fn run_program(test_name: &str, program: &Program, cases: &[Case], version_label: &str) {
    let source_path = crate_path(program.source);
    let source = std::fs::read_to_string(&source_path).expect("test program");
    let recording = TestRecording::create_db_trace_with_format(
        &crate_path(program.record),
        program.language,
        version_label,
        "ctfs",
    )
    .unwrap_or_else(|e| panic!("{test_name}: recording failed: {e}"));
    let reader = CTFSTraceReader::open(&find_ct(&recording.trace_dir)).expect("the recording opens");
    // The Python recorder's source is named by its copy beside the trace;
    // the others by the source itself.
    let bp_source = if program.language == Language::Python {
        recording.trace_dir.join(source_path.file_name().unwrap())
    } else {
        source_path.clone()
    };

    let mut failures = vec![];
    for case in cases {
        let found = check_case(program, case, &recording, &reader, &source, &bp_source);
        println!("case {}: {} findings", case.name, found.len());
        failures.extend(found);
    }
    assert!(
        failures.is_empty(),
        "{} disagreements between the flow and the recording:\n{}",
        failures.len(),
        failures.join("\n")
    );
}

/// The `index`th word of `command arg`'s output, for a recording's label.
fn version_word(command: &str, arg: &str, index: usize) -> String {
    std::process::Command::new(command)
        .arg(arg)
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .and_then(|s| s.split_whitespace().nth(index).map(|v| v.to_string()))
        .unwrap_or_else(|| "unknown".to_string())
}

#[test]
fn python_loop_passes_match_the_recording() {
    const NAME: &str = "python_loop_passes_match_the_recording";
    if test_harness::find_python_recorder().is_none() {
        test_harness::skip_or_fail_missing_prerequisite(
            NAME,
            "the Python recorder is not installed",
            "run inside the codetracer dev shell with the codetracer-python-recorder sibling checked \
             out, or set CODETRACER_PYTHON_RECORDER_PATH",
        );
        return;
    }
    let Some((_python, version_label)) = test_harness::find_suitable_python() else {
        test_harness::skip_or_fail_missing_prerequisite(
            NAME,
            "no Python 3.10+ interpreter for the recorder",
            "put a Python 3.10+ interpreter on PATH (the codetracer dev shell provides one)",
        );
        return;
    };
    run_program(NAME, &PYTHON, PYTHON_CASES, &version_label);
}

#[test]
fn ruby_loop_passes_match_the_recording() {
    const NAME: &str = "ruby_loop_passes_match_the_recording";
    if !test_harness::is_command_available("ruby") {
        test_harness::skip_or_fail_missing_prerequisite(
            NAME,
            "`ruby` is not on PATH",
            "run inside the codetracer dev shell, or put ruby on PATH",
        );
        return;
    }
    // Without an override the finder builds the recorder sibling itself.
    if test_harness::find_ruby_recorder().is_none() {
        test_harness::skip_or_fail_missing_prerequisite(
            NAME,
            "the Ruby recorder is not available",
            "check out codetracer-ruby-recorder beside this repository, or set \
             CODETRACER_RUBY_RECORDER_PATH",
        );
        return;
    }
    let version_label = version_word("ruby", "--version", 1);
    run_program(NAME, &RUBY, RUBY_CASES, &version_label);
}

#[test]
fn noir_loop_passes_match_the_recording() {
    const NAME: &str = "noir_loop_passes_match_the_recording";
    if !test_harness::is_command_available("nargo") {
        test_harness::skip_or_fail_missing_prerequisite(
            NAME,
            "`nargo` is not on PATH",
            "run inside the codetracer dev shell, which provides the pinned noir",
        );
        return;
    }
    let version_label = version_word("nargo", "--version", 3);
    run_program(NAME, &NOIR, NOIR_CASES, &version_label);
}
