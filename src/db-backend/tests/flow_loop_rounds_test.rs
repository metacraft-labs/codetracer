//! Stopped in a later round of a loop, every value the flow window shows
//! beside a line must belong to that round, or the line must show nothing. A
//! value of another round beside the code is wrong.
//!
//! Ruby loops written as a block or a `for` (`test-programs/ruby/block_loops.rb`):
//! `n.times do`, `loop do`, `for .. in` (also with its header over two
//! lines), `each`, `each_with_index`, `map`, `select`, `upto`, `step`,
//! `each_slice`, a block given to a method of the program that yields, a
//! block that runs once, nested blocks, a block that never runs, a block on
//! one line (also one that runs in rounds), a block over several lines with
//! one statement, loops with an empty body or only a comment, lines after a
//! block, and an empty list that must stay one.
//!
//! Loops inside loops, in Ruby and Python (`test-programs/ruby/nested_loops.rb`,
//! `test-programs/python/nested_loops.py`): an inner loop (a block, `while`,
//! `times`, `for`) under an `if`, stopped in a round where it did not run;
//! and, where every inner loop ran, one inner loop, two after each other,
//! three levels, an inner loop reached again after `next` / `continue` and
//! left by `break`, and an inner loop with a single pass.
//!
//! The test applies the window's choice of step for each line to the flow the
//! replay server sends (`ui/flow.nim` `getCurrentStepCount` at a stop): the
//! line's step whose tick interval holds the stop's tick
//! (`flow_layout.stepIndexForTicks`); for a step in a registered loop, the
//! step on that line of the loop's selected pass instead, the pass that began
//! last at or before the stop (`flow_layout.passStepForLine`), or nothing
//! when that pass did not run the line; and nothing when that step lies
//! outside the selected pass of a loop enclosing its loop (the rule
//! `flow_layout.shownPass` applies). It compares with the RECORDING:
//!
//! * a line inside loops (the `body:` .. `end:` ranges holding it) must show
//!   a step of the stop's round of every one of them, where each run of a
//!   loop's `body:` line begins a round;
//! * every value a chosen step shows must be the recorded one, by kind and,
//!   for an integer, a string or a boolean, by text, a list element by
//!   element: before the line (`beforeValues`) at that step, after it
//!   (`afterValues`) at the next step of the same call on another line.
//!   A nil is printed as a `NIL` line, to show it is one; a list as a `SEQ`
//!   line. A value the window shows for `return` is printed as a `RETURN`
//!   line beside what the recording has. Two faults planted in a shown list
//!   (a wrong element, the list emptied) must be reported (`CONTROL`).
//!
//! The same lines are also judged under the window before it learnt passes
//! (`Tip`) and before the enclosing-pass rule (`PassOnly`), and reported
//! beside it. A line the enclosing-pass rule empties must have shown a wrong
//! value under `PassOnly` (`DROPPED`); one that showed a right value fails.
//!
//! Each case prints one `SEEN` line per checked line and a verdict: (a) every
//! line shows the stop's round; (b) some show nothing, the rest the stop's
//! round; (c) a line shows another round's value or a value the recording
//! does not have there.
//!
//! Real recordings through the real Ruby and Python recorders, read by the real reader
//! and replayed by the real DAP server, no mocks.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

mod test_harness;

use std::path::{Path, PathBuf};
use std::time::Duration;

use codetracer_trace_types::{StepId, TypeKind, ValueRecord};
use db_backend::ctfs_trace_reader::CTFSTraceReader;
use db_backend::dap::DapMessage;
use db_backend::task::{CtLoadFlowArguments, FlowMode, Location};
use db_backend::trace_reader::TraceReader;
use test_harness::{DapStdioTestClient, Language, TestRecording};

/// A recorded program and its cases.
struct Program {
    source: &'static str,
    language: Language,
    cases: &'static [Case],
    /// Whether the program holds the lists the value controls need (a real
    /// empty list, a non-empty one to plant faults in).
    value_controls: bool,
}

const RUBY_BLOCKS: Program = Program {
    source: "test-programs/ruby/block_loops.rb",
    language: Language::Ruby,
    cases: BLOCK_CASES,
    value_controls: true,
};

/// A case: its marker name, the loops whose lines it checks, and the visit of
/// its `stop:` line it stops at.
struct Case {
    name: &'static str,
    loops: &'static [&'static str],
    hit: usize,
}

const RUBY_NESTED: Program = Program {
    source: "test-programs/ruby/nested_loops.rb",
    language: Language::Ruby,
    cases: RUBY_NESTED_CASES,
    value_controls: false,
};

const PYTHON_NESTED: Program = Program {
    source: "test-programs/python/nested_loops.py",
    language: Language::Python,
    cases: PYTHON_NESTED_CASES,
    value_controls: false,
};

/// One loop, stopped after it ended (on the next line, on `return`), after
/// zero rounds, and after a `break`; then loops inside loops: stopped in the
/// fourth round (`x` = 4, even) for the `cond_` cases, where the inner loop
/// did not run, and for the others where every inner loop ran (after `next`
/// / `continue` skipped the inner loop in the round before).
const RUBY_NESTED_CASES: &[Case] = &[
    Case {
        name: "last_round_for",
        loops: &["last_round_for_loop"],
        hit: 3,
    },
    Case {
        name: "last_round_while",
        loops: &["last_round_while_loop"],
        hit: 3,
    },
    Case {
        name: "after_for",
        loops: &["after_for_loop"],
        hit: 1,
    },
    Case {
        name: "on_return",
        loops: &["on_return_loop"],
        hit: 1,
    },
    Case {
        name: "after_while",
        loops: &["after_while_loop"],
        hit: 1,
    },
    Case {
        name: "after_each",
        loops: &["after_each_loop"],
        hit: 1,
    },
    Case {
        name: "after_times",
        loops: &["after_times_loop"],
        hit: 1,
    },
    Case {
        name: "zero_rounds",
        loops: &["zero_rounds_for", "zero_rounds_while"],
        hit: 1,
    },
    Case {
        name: "left_by_break",
        loops: &["left_by_break_loop"],
        hit: 1,
    },
    Case {
        name: "cond_block",
        loops: &["cond_block_outer", "cond_block_inner"],
        hit: 4,
    },
    Case {
        name: "cond_while",
        loops: &["cond_while_outer", "cond_while_inner"],
        hit: 4,
    },
    Case {
        name: "cond_times",
        loops: &["cond_times_outer", "cond_times_inner"],
        hit: 4,
    },
    Case {
        name: "runs_in_round",
        loops: &["runs_in_round_outer", "runs_in_round_inner"],
        hit: 3,
    },
    Case {
        name: "two_inners",
        loops: &["two_inners_outer", "two_inners_first", "two_inners_second"],
        hit: 2,
    },
    Case {
        name: "three_levels",
        loops: &["three_levels_outer", "three_levels_middle", "three_levels_inner"],
        hit: 2,
    },
    Case {
        name: "after_next",
        loops: &["after_next_outer", "after_next_inner"],
        hit: 2,
    },
    Case {
        name: "single_pass",
        loops: &["single_pass_outer", "single_pass_inner"],
        hit: 2,
    },
];

/// The cases whose `# hidden:` line the window before passes showed right and
/// this one must show nothing: a check that ended a loop, after the stop,
/// held back on purpose (stopped before the loop, and before an inner loop in
/// a later round of the loop around it). Every other line keeps the rule that
/// a right value of the window before passes stays; a listed line that does
/// not differ fails, so the list cannot go stale.
const HIDDEN_ON_PURPOSE: &[&str] = &["before_loop", "inner_before"];

/// A known limit, as on the base: stopped before a loop, its header already
/// shows the value of its first check. For a loop that runs no round that
/// check is also the one that ends it: the parallel values and loop mode show
/// it at its `# early:` line, though the debugger has not reached it, as the
/// header of a loop that runs shows its round 0 check. It must be the
/// recorded value, of that loop. A listed line that no longer shows it fails,
/// so the list cannot go stale.
const SHOWN_EARLY: &[&str] = &["never_before"];

const PYTHON_NESTED_CASES: &[Case] = &[
    Case {
        name: "last_round_for",
        loops: &["last_round_for_loop"],
        hit: 3,
    },
    Case {
        name: "last_round_while",
        loops: &["last_round_while_loop"],
        hit: 3,
    },
    Case {
        name: "nested_last_round",
        loops: &["nested_last_round_outer", "nested_last_round_inner"],
        hit: 4,
    },
    Case {
        name: "header_stop_for",
        loops: &["header_stop_for_loop"],
        hit: 3,
    },
    Case {
        name: "header_stop_while",
        loops: &["header_stop_while_loop"],
        hit: 3,
    },
    Case {
        name: "header_lines_while",
        loops: &["header_lines_while_loop"],
        hit: 3,
    },
    Case {
        name: "header_short_while",
        loops: &["header_short_while_loop"],
        hit: 3,
    },
    Case {
        name: "after_for",
        loops: &["after_for_loop"],
        hit: 1,
    },
    Case {
        name: "on_return",
        loops: &["on_return_loop"],
        hit: 1,
    },
    Case {
        name: "after_while",
        loops: &["after_while_loop"],
        hit: 1,
    },
    Case {
        name: "zero_rounds",
        loops: &["zero_rounds_for", "zero_rounds_while"],
        hit: 1,
    },
    Case {
        name: "left_by_break",
        loops: &["left_by_break_loop"],
        hit: 1,
    },
    Case {
        name: "cond_while",
        loops: &["cond_while_outer", "cond_while_inner"],
        hit: 4,
    },
    Case {
        name: "cond_for",
        loops: &["cond_for_outer", "cond_for_inner"],
        hit: 4,
    },
    Case {
        name: "runs_in_round",
        loops: &["runs_in_round_outer", "runs_in_round_inner"],
        hit: 3,
    },
    Case {
        name: "two_inners",
        loops: &["two_inners_outer", "two_inners_first", "two_inners_second"],
        hit: 2,
    },
    Case {
        name: "three_levels",
        loops: &["three_levels_outer", "three_levels_middle", "three_levels_inner"],
        hit: 2,
    },
    Case {
        name: "after_next",
        loops: &["after_next_outer", "after_next_inner"],
        hit: 2,
    },
    Case {
        name: "single_pass",
        loops: &["single_pass_outer", "single_pass_inner"],
        hit: 2,
    },
    Case {
        name: "left_by_raise",
        loops: &["left_by_raise_loop"],
        hit: 1,
    },
    // Stopped before a loop, around one that never runs, and in the second
    // round of a loop around another.
    Case {
        name: "before_loop",
        loops: &["before_loop_loop"],
        hit: 1,
    },
    Case {
        name: "never_before",
        loops: &["never_loop"],
        hit: 1,
    },
    Case {
        name: "never_header",
        loops: &["never_loop"],
        hit: 1,
    },
    Case {
        name: "never_after",
        loops: &["never_loop"],
        hit: 1,
    },
    Case {
        name: "inner_before",
        loops: &["inner_again_outer", "inner_again_inner"],
        hit: 2,
    },
    Case {
        name: "inner_inside",
        loops: &["inner_again_outer", "inner_again_inner"],
        hit: 4,
    },
    Case {
        name: "inner_after",
        loops: &["inner_again_outer", "inner_again_inner"],
        hit: 2,
    },
];

const BLOCK_CASES: &[Case] = &[
    Case {
        name: "rb_times",
        loops: &["rb_times"],
        hit: 3,
    },
    Case {
        name: "rb_loop",
        loops: &["rb_loop"],
        hit: 3,
    },
    Case {
        name: "rb_for",
        loops: &["rb_for"],
        hit: 3,
    },
    Case {
        name: "rb_for_lines",
        loops: &["rb_for_lines"],
        hit: 3,
    },
    Case {
        name: "rb_each_value",
        loops: &["rb_each_value"],
        hit: 3,
    },
    Case {
        name: "rb_each_with_index",
        loops: &["rb_each_with_index"],
        hit: 3,
    },
    Case {
        name: "rb_map",
        loops: &["rb_map"],
        hit: 3,
    },
    Case {
        name: "rb_select",
        loops: &["rb_select"],
        hit: 3,
    },
    Case {
        name: "rb_upto",
        loops: &["rb_upto"],
        hit: 3,
    },
    Case {
        name: "rb_step",
        loops: &["rb_step"],
        hit: 3,
    },
    Case {
        name: "rb_each_slice",
        loops: &["rb_each_slice"],
        hit: 3,
    },
    Case {
        name: "rb_own_iterator",
        loops: &["rb_own_iterator"],
        hit: 3,
    },
    Case {
        name: "rb_once",
        loops: &["rb_once"],
        hit: 1,
    },
    Case {
        name: "rb_nested",
        loops: &["rb_nested_outer", "rb_nested_inner"],
        hit: 4,
    },
    Case {
        name: "rb_never",
        loops: &["rb_never"],
        hit: 1,
    },
    Case {
        name: "rb_one_line",
        loops: &[],
        hit: 1,
    },
    Case {
        name: "rb_one_line_rounds",
        loops: &["rb_one_line_rounds"],
        hit: 3,
    },
    Case {
        name: "rb_empty",
        loops: &[],
        hit: 1,
    },
    Case {
        name: "rb_empty_list",
        loops: &[],
        hit: 1,
    },
    Case {
        name: "rb_one_stmt",
        loops: &["rb_one_stmt"],
        hit: 3,
    },
];

fn crate_path(relative: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(relative)
}

/// The 1-based line carrying the marker `# <kind>: <name>` (a line may carry
/// several markers).
fn marker_line(source: &str, kind: &str, name: &str) -> i64 {
    let marker = format!("# {kind}: {name}");
    let hits: Vec<i64> = source
        .lines()
        .enumerate()
        .filter(|(_, l)| {
            l.match_indices(&marker)
                .any(|(at, _)| l[at + marker.len()..].chars().next().is_none_or(|c| c == ' '))
        })
        .map(|(i, _)| i as i64 + 1)
        .collect();
    assert_eq!(hits.len(), 1, "one `{marker}` in the program, found {hits:?}");
    hits[0]
}

/// The 1-based lines carrying the marker `# <kind>: <name>`, any number.
fn marker_lines(source: &str, kind: &str, name: &str) -> Vec<i64> {
    let marker = format!("# {kind}: {name}");
    source
        .lines()
        .enumerate()
        .filter(|(_, l)| {
            l.match_indices(&marker)
                .any(|(at, _)| l[at + marker.len()..].chars().next().is_none_or(|c| c == ' '))
        })
        .map(|(i, _)| i as i64 + 1)
        .collect()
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

/// The step whose recorded values are a line's values after it ran: the
/// first step of the same call, after `step`, on another line. The steps
/// between, on the same line, are the line still running (a block on it, a
/// call from it).
fn after_step(reader: &CTFSTraceReader, step: i64) -> Option<i64> {
    let here = reader.step(StepId(step))?;
    (step + 1..reader.step_count() as i64)
        .filter_map(|i| reader.step(StepId(i)))
        .find(|s| s.call_key == here.call_key && s.line != here.line)
        .map(|s| s.step_id.0)
}

/// The recorded value of `name` at `step`, if the recording has one.
fn recorded_value(reader: &CTFSTraceReader, step: i64, name: &str) -> Option<ValueRecord> {
    let id = reader.variable_id_for(name)?;
    reader
        .variables_at_owned(StepId(step))?
        .into_iter()
        .find(|v| v.variable_id == id)
        .map(|v| v.value)
}

/// What is wrong with a value the flow shows, compared with the recorded
/// one: its kind, and its text for an integer, a string or a boolean; a
/// sequence or a tuple element by element. `None` when it agrees. A
/// float's text is not compared. Every flow value carries all the text
/// fields and fills only the one of its kind, so an empty `i` is an
/// integer only when the kind says so: a nil is shown as nil, never as an
/// empty integer.
fn compare_value(shown: &serde_json::Value, recorded: &ValueRecord) -> Option<String> {
    let shown_kind: TypeKind = match serde_json::from_value(shown["kind"].clone()) {
        Ok(kind) => kind,
        Err(e) => return Some(format!("unreadable kind {}: {e}", shown["kind"])),
    };
    let text = |field: &str| shown[field].as_str().unwrap_or("").to_string();
    let (want_kind, want_text): (TypeKind, Option<(&str, String)>) = match recorded {
        ValueRecord::Int { i, .. } => (TypeKind::Int, Some(("i", i.to_string()))),
        ValueRecord::None { .. } => (TypeKind::None, None),
        ValueRecord::String { text, .. } => (TypeKind::String, Some(("text", text.clone()))),
        ValueRecord::Bool { .. } => (TypeKind::Bool, None),
        ValueRecord::Float { .. } => (TypeKind::Float, None),
        ValueRecord::Sequence { .. } => (TypeKind::Seq, None),
        ValueRecord::Tuple { .. } => (TypeKind::Tuple, None),
        other => {
            println!("UNCOMPARED recorded {other:?}");
            return None;
        }
    };
    let same_kind = |a: &TypeKind, b: &TypeKind| std::mem::discriminant(a) == std::mem::discriminant(b);
    if !same_kind(&shown_kind, &want_kind) {
        return Some(format!("shown as {shown_kind:?}, recorded {recorded:?}"));
    }
    if let Some((field, want)) = want_text
        && text(field) != want
    {
        return Some(format!("shown {field} {:?}, recorded {want:?}", text(field)));
    }
    if let ValueRecord::Bool { b, .. } = recorded
        && shown["b"].as_bool() != Some(*b)
    {
        return Some(format!("shown b {}, recorded {b}", shown["b"]));
    }
    if let ValueRecord::Sequence { elements, .. } | ValueRecord::Tuple { elements, .. } = recorded {
        let shown_elements = shown["elements"].as_array().cloned().unwrap_or_default();
        if shown_elements.len() != elements.len() {
            return Some(format!(
                "shown {} elements, recorded {}",
                shown_elements.len(),
                elements.len()
            ));
        }
        for (k, (shown_element, element)) in shown_elements.iter().zip(elements).enumerate() {
            if let Some(problem) = compare_value(shown_element, element) {
                return Some(format!("element {k}: {problem}"));
            }
        }
    }
    None
}

/// `flow_layout.stepIndexForTicks`, kept exactly: before the line's first
/// step clamps to it, after its last clamps to the last, otherwise the first
/// step whose interval holds the tick. On the line the debugger stands on, a
/// step that has the tick is the one it stands on.
fn step_index_for_ticks(ticks: &[i64], rr_ticks: i64, stop_line: bool) -> Option<usize> {
    if ticks.is_empty() {
        return None;
    }
    if stop_line && let Some(own) = ticks.iter().position(|&t| t == rr_ticks) {
        return Some(own);
    }
    if rr_ticks < ticks[0] {
        return Some(0);
    }
    if rr_ticks > ticks[ticks.len() - 1] {
        return Some(ticks.len() - 1);
    }
    for i in 0..ticks.len() {
        let next = ticks[(i + 1).min(ticks.len() - 1)];
        if rr_ticks >= ticks[i] && rr_ticks <= next {
            return Some(i);
        }
    }
    Some(ticks.len() - 1)
}

/// The windows the test applies to the server's flow.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Window {
    /// Before the window learnt passes: the selected pass's step when that
    /// pass ran the line, else the tick search's step.
    Tip,
    /// The selected pass's step, or nothing when that pass did not run the
    /// line (`flow_layout.passStepForLine`).
    PassOnly,
    /// `PassOnly`, and nothing when the step lies outside the selected pass
    /// of a loop that encloses its loop (the rule `flow_layout.shownPass`
    /// applies).
    Enclosing,
    /// `Enclosing`, and nothing when the step is the check that ended a
    /// loop and the debugger has not passed it
    /// (`flow_layout.beforeItsLoopEnded`).
    Final,
}

/// The window of this tree, whose choice the test holds to the recording.
const WINDOW: Window = Window::Final;
const WINDOWS: [Window; 4] = [Window::Tip, Window::PassOnly, Window::Enclosing, Window::Final];

/// The pass of a loop whose ticks are `pass_ticks` selected at `stop_ticks`:
/// the last begun at or before it (`flow_loop_math.activeIterationForTicks`).
fn selected_pass(pass_ticks: &[i64], stop_ticks: i64) -> usize {
    pass_ticks.iter().rposition(|&t| t <= stop_ticks).unwrap_or(0)
}

fn pass_ticks_of(flow: &serde_json::Value, loop_index: usize) -> Vec<i64> {
    flow["loops"][loop_index]["rrTicksForIterations"]
        .as_array()
        .map(|t| t.iter().filter_map(|t| t.as_i64()).collect())
        .unwrap_or_default()
}

/// The window's choice for `line` at the stop (`ui/flow.nim`
/// `getCurrentStepCount`): a step, or nothing.
fn window_choice(flow: &serde_json::Value, line: i64, stop_ticks: i64, window: Window) -> Option<&serde_json::Value> {
    let steps = flow["steps"].as_array().expect("steps");
    let mut on_line: Vec<&serde_json::Value> = steps.iter().filter(|s| s["position"].as_i64() == Some(line)).collect();
    on_line.sort_by_key(|s| s["stepCount"].as_i64());
    let ticks: Vec<i64> = on_line.iter().map(|s| s["rrTicks"].as_i64().unwrap()).collect();
    // These recordings give every step a tick of its own.
    let stop_line = steps
        .iter()
        .any(|s| s["rrTicks"].as_i64() == Some(stop_ticks) && s["position"].as_i64() == Some(line));
    let chosen = on_line[step_index_for_ticks(&ticks, stop_ticks, stop_line)?];
    let shown = window_choice_ungated(flow, steps, &on_line, chosen, line, stop_ticks, window)?;
    if window == Window::Final && before_its_loop_ended(flow, shown, stop_ticks) {
        return None;
    }
    Some(shown)
}

fn window_choice_ungated<'a>(
    flow: &'a serde_json::Value,
    steps: &'a [serde_json::Value],
    on_line: &[&'a serde_json::Value],
    chosen: &'a serde_json::Value,
    line: i64,
    stop_ticks: i64,
    window: Window,
) -> Option<&'a serde_json::Value> {
    let in_loop = chosen["loop"].as_i64().unwrap_or(0);
    if in_loop <= 0 {
        return Some(chosen);
    }
    let pass = selected_pass(&pass_ticks_of(flow, in_loop as usize), stop_ticks) as i64;
    let in_pass = |pass: i64| {
        on_line
            .iter()
            .rev()
            .find(|s| s["loop"].as_i64() == Some(in_loop) && s["iteration"].as_i64() == Some(pass))
            .copied()
    };
    // The final window reads the pass's table as the server sent it
    // (`flow_layout.iterationStepAt`); the earlier ones are emulated by the
    // pass's last step on the line, which is what their tables held.
    let table_step = |pass: i64| {
        let step_count =
            flow["loopIterationSteps"][in_loop as usize][pass as usize]["table"][line.to_string()].as_i64()?;
        steps.iter().find(|s| s["stepCount"].as_i64() == Some(step_count))
    };
    let own = if window != Window::Final {
        in_pass(pass)
    } else {
        // A step of this pass on a line no table names (the check that
        // ended an inner loop, moved to the round it ran in) is the pass's.
        table_step(pass).or_else(|| (chosen["iteration"].as_i64() == Some(pass)).then_some(chosen))
    };
    let step = match (window, own) {
        (Window::Tip, None) => return Some(chosen),
        (_, None) => return None,
        (_, Some(step)) => step,
    };
    if window == Window::Tip || window == Window::PassOnly {
        return Some(step);
    }
    let loops = flow["loops"].as_array().expect("loops");
    let bounds = |l: &serde_json::Value| (l["first"].as_i64().unwrap_or(0), l["last"].as_i64().unwrap_or(0));
    let (inner_first, inner_last) = bounds(&loops[in_loop as usize]);
    let at = step["rrTicks"].as_i64().unwrap();
    for (k, outer) in loops.iter().enumerate().skip(1) {
        let (first, last) = bounds(outer);
        if k == in_loop as usize
            || first > inner_first
            || inner_last > last
            || (first == inner_first && last == inner_last)
        {
            continue;
        }
        let pass_ticks = pass_ticks_of(flow, k);
        if pass_ticks.is_empty() {
            continue;
        }
        let sel = selected_pass(&pass_ticks, stop_ticks);
        if at < pass_ticks[sel] || pass_ticks.get(sel + 1).is_some_and(|&next| at >= next) {
            return None;
        }
    }
    Some(step)
}

/// `flow_layout.beforeItsLoopEnded`: the step lies on a line of a loop it
/// does not belong to, after that loop first began, and after the stop. The
/// replay server takes the check that ended a loop out of the loop, so that
/// check is the one such step.
fn before_its_loop_ended(flow: &serde_json::Value, step: &serde_json::Value, stop_ticks: i64) -> bool {
    // The red controls plant the rule as always one answer.
    match std::env::var("FLOW_GATE_PLANT").as_deref() {
        Ok("false") => return false,
        Ok("true") => return true,
        _ => {}
    }
    let at = step["rrTicks"].as_i64().unwrap_or(0);
    if at <= stop_ticks {
        return false;
    }
    let line = step["position"].as_i64().unwrap_or(0);
    let loops = flow["loops"].as_array().expect("loops");
    let innermost = loops
        .iter()
        .enumerate()
        .skip(1)
        .filter(|(_, l)| {
            let first = l["first"].as_i64().unwrap_or(0);
            first > 0 && first <= line && line <= l["last"].as_i64().unwrap_or(0)
        })
        .min_by_key(|(_, l)| l["last"].as_i64().unwrap_or(0) - l["first"].as_i64().unwrap_or(0))
        .map(|(k, _)| k);
    innermost.is_some_and(|k| {
        Some(k as i64) != step["loop"].as_i64() && pass_ticks_of(flow, k).first().is_some_and(|&t| at >= t)
    })
}

/// The view modes, each as the window's code picks what it shows beside a
/// line.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Mode {
    /// The parallel values: one step per line (`ui/flow.nim`
    /// `getCurrentStepCount`), as `Window::Final`.
    Parallel,
    /// The values of the selected rounds: every step of a line in the
    /// selected round of its loop, and every step outside loops
    /// (`flow_layout.computeFlowLayout` for the inline and timeline modes;
    /// `ui/flow.nim` `renderActiveLoopIterationValues`,
    /// `activeLoopIterationStepCounts`, which also takes each loop's
    /// selected round from its table, and `updateFlowOnMove`'s inline and
    /// multiline values, which keep the first).
    RoundValues,
    /// The terminal's and GPUI's values (`editor_surface.flowValuesByLine`):
    /// the first step of a line outside loops, or in the selected round when
    /// that is not the first; none on a loop's header from the loop.
    Terminal,
}

const MODES: [Mode; 3] = [Mode::Parallel, Mode::RoundValues, Mode::Terminal];

fn mode_shows(flow: &serde_json::Value, line: i64, stop_ticks: i64, mode: Mode) -> Vec<&serde_json::Value> {
    if mode == Mode::Parallel {
        return window_choice(flow, line, stop_ticks, Window::Final)
            .into_iter()
            .collect();
    }
    let loops = flow["loops"].as_array().expect("loops");
    let mut on_line: Vec<&serde_json::Value> = flow["steps"]
        .as_array()
        .expect("steps")
        .iter()
        .filter(|s| s["position"].as_i64() == Some(line))
        .collect();
    on_line.sort_by_key(|s| s["stepCount"].as_i64());
    let shown = on_line.into_iter().filter(|s| {
        let in_loop = s["loop"].as_i64().unwrap_or(0);
        let iteration = s["iteration"].as_i64().unwrap_or(0);
        if before_its_loop_ended(flow, s, stop_ticks) {
            return false;
        }
        if in_loop <= 0 {
            return true;
        }
        let selected = selected_pass(&pass_ticks_of(flow, in_loop as usize), stop_ticks) as i64;
        match mode {
            Mode::Terminal => {
                selected > 0 && iteration == selected && loops[in_loop as usize]["first"].as_i64() != Some(line)
            }
            _ => iteration == selected,
        }
    });
    let mut shown: Vec<&serde_json::Value> = match mode {
        Mode::Terminal => shown.take(1).collect(),
        _ => shown.collect(),
    };
    if mode == Mode::RoundValues {
        // Loop mode's first paint also takes each loop's selected round
        // from its table (`activeLoopIterationStepCounts`), with no rule.
        let steps = flow["steps"].as_array().expect("steps");
        for k in 1..loops.len() {
            let selected = selected_pass(&pass_ticks_of(flow, k), stop_ticks);
            let named = flow["loopIterationSteps"][k][selected]["table"][line.to_string()].as_i64();
            if let Some(step) = named.and_then(|named| steps.iter().find(|s| s["stepCount"].as_i64() == Some(named)))
                && !shown.iter().any(|s| s["stepCount"] == step["stepCount"])
            {
                shown.push(step);
            }
        }
    }
    shown
}

/// A program file's steps in order, `(step, line)`.
type Walk = Vec<(i64, i64)>;

/// A check that ended a loop: its step, and the loop's first and last line.
type EndingCheck = (i64, i64, i64);

/// The first body line of the Python loop whose header begins at `first`: the
/// line after the one whose code ends with `:`.
fn python_body_first(source: &str, first: i64) -> i64 {
    source
        .lines()
        .enumerate()
        .skip(first as usize - 1)
        .find(|(_, l)| l.split('#').next().unwrap_or("").trim_end().ends_with(':'))
        .map_or(first + 1, |(i, _)| i as i64 + 2)
}

/// The checks that ended a loop in the recording: a visit of a loop's header
/// lines after which the walk leaves the loop's lines before it runs a line
/// of the body (for a loop that ran no round, its one visit). `walk` is the
/// program file's steps in order, `(step, line)`. It is filtered by file, not
/// by call: a loop whose body calls a function of the same file reads that
/// function's lines as leaving the loop, so the programs' loops call none.
fn ending_checks(walk: &[(i64, i64)], first: i64, body: i64, last: i64) -> Vec<i64> {
    let mut ends = vec![];
    for (i, &(step, line)) in walk.iter().enumerate() {
        if !(first <= line && line < body) {
            continue;
        }
        let leaves = walk[i + 1..]
            .iter()
            .find(|&&(_, l)| !(first <= l && l < body))
            .is_none_or(|&(_, l)| l < first || last < l);
        if leaves {
            ends.push(step);
        }
    }
    ends
}

/// What a window shows beside one line: nothing, a step of the stop's
/// round whose values agree with the recording, or a step of another round
/// or with a value the recording does not have.
#[derive(Clone, PartialEq, Debug)]
enum Seen {
    Nothing,
    Right(i64),
    Wrong(i64, String),
}

/// Records `program`, stops at each case, and holds what `WINDOW` shows
/// beside every checked line to the recording. The other windows are
/// reported beside it, and every line `Enclosing` empties that `PassOnly`
/// filled is named: it must have been a wrong value.
fn check_program(test_name: &str, program: &Program, version_label: &str) {
    let source_path = crate_path(program.source);
    let source = std::fs::read_to_string(&source_path).expect("test program");
    let recording = TestRecording::create_db_trace_with_format(&source_path, program.language, version_label, "ctfs")
        .unwrap_or_else(|e| panic!("{test_name}: recording failed: {e}"));
    let reader = CTFSTraceReader::open(&find_ct(&recording.trace_dir)).expect("the recording opens");
    // The Python recorder's source is named by its copy beside the trace;
    // the others by the source itself.
    let bp_source = if program.language == Language::Python {
        recording.trace_dir.join(source_path.file_name().unwrap())
    } else {
        source_path.clone()
    };
    let all_steps: Vec<(i64, i64)> = (0..reader.step_count() as i64)
        .filter_map(|i| reader.step(StepId(i)))
        .map(|s| (s.step_id.0, s.line.0))
        .collect();
    // Each run of `first` begins a round: the round of `step`, from 0, or -1
    // before the first.
    let round_of = |first: i64, step: i64| -> i64 {
        all_steps.iter().filter(|&&(s, l)| s <= step && l == first).count() as i64 - 1
    };

    let mut failures = vec![];
    let mut verdicts: Vec<Vec<String>> = vec![vec![]; WINDOWS.len()];
    let mut shown_lines = [0usize; WINDOWS.len()];
    // A non-empty list the flow showed as recorded, to plant faults in, and
    // how many empty lists were compared and agreed.
    let mut planted: Option<(serde_json::Value, ValueRecord)> = None;
    let mut empty_lists_compared = 0;
    for case in program.cases {
        let stop_line = marker_line(&source, "stop", case.name);
        let from = marker_line(&source, "from", case.name);
        let to = marker_line(&source, "to", case.name);
        let loops: Vec<(&str, i64, i64)> = case
            .loops
            .iter()
            .map(|l| (*l, marker_line(&source, "body", l), marker_line(&source, "end", l)))
            .collect();
        // A loop's header line, checked at every round: it must show the
        // last check at or before the stop, the round's own while the stop
        // is inside it, the one that ended the loop after it.
        let headers = marker_lines(&source, "header", case.name);

        let mut client = DapStdioTestClient::start().expect("failed to start DAP client");
        client.initialize_and_launch(&recording).expect("failed to launch");
        client
            .set_breakpoint(&bp_source, stop_line as u32)
            .expect("failed to set breakpoint");
        let mut stop = None;
        for _ in 0..case.hit {
            stop = Some(client.continue_to_breakpoint().expect("failed to reach the breakpoint"));
        }
        let stop = stop.unwrap();
        let stop_ticks = stop.rr_ticks.0;
        let flow = request_raw_flow(&mut client, stop);
        let registered: Vec<(i64, i64)> = flow["loops"]
            .as_array()
            .expect("loops")
            .iter()
            .skip(1)
            .map(|l| (l["first"].as_i64().unwrap(), l["last"].as_i64().unwrap()))
            .collect();

        // The checks that ended a loop, read from the recorded walk of the
        // program file (Python; a Ruby loop has no header check).
        let (walk, ends): (Walk, Vec<EndingCheck>) = if program.language == Language::Python {
            let path = reader.step(StepId(stop_ticks)).map(|s| s.path_id);
            let walk: Vec<(i64, i64)> = (0..reader.step_count() as i64)
                .filter_map(|i| reader.step(StepId(i)))
                .filter(|s| Some(&s.path_id) == path.as_ref())
                .map(|s| (s.step_id.0, s.line.0))
                .collect();
            let mut ends: Vec<EndingCheck> = vec![];
            for l in flow["loops"].as_array().expect("loops").iter().skip(1) {
                let (first, last) = (l["first"].as_i64().unwrap_or(0), l["last"].as_i64().unwrap_or(0));
                for end in ending_checks(&walk, first, python_body_first(&source, first), last) {
                    ends.push((end, first, last));
                }
            }
            (walk, ends)
        } else {
            (vec![], vec![])
        };
        let line_of = |step: i64| walk.iter().find(|&&(s, _)| s == step).map_or(0, |&(_, l)| l);
        // A case whose lines hold a loop's body must declare that loop, so
        // that its rounds are judged.
        if case.loops.is_empty() {
            for (first, last) in &registered {
                if (first + 1..=*last).any(|l| from <= l && l <= to) {
                    failures.push(format!(
                        "{}: lines {from}..={to} hold the body of the loop at {first}..={last}, and the case declares no loop",
                        case.name
                    ));
                }
            }
        }
        let hidden_line = HIDDEN_ON_PURPOSE
            .contains(&case.name)
            .then(|| marker_line(&source, "hidden", case.name));
        let mut hidden_differs = false;

        // What `step` shows beside `line`, judged against the recording.
        // `report` prints the value notes (and gathers the controls' lists)
        // once, for the window under test.
        let mut judge = |line: i64, step: &serde_json::Value, report: bool| -> Seen {
            let at = step["rrTicks"].as_i64().unwrap();
            let mut bad: Vec<String> = vec![];
            for (key, recorded_at) in [("beforeValues", Some(at)), ("afterValues", after_step(&reader, at))] {
                let Some(values) = step[key].as_object() else { continue };
                for (name, value) in values {
                    let recorded = recorded_at.and_then(|r| recorded_value(&reader, r, name));
                    if name == "return" {
                        // Not a variable of the program: report what the
                        // window would show, apart.
                        if report {
                            println!(
                                "RETURN {} line {line}: {key} shown kind {}, recorded at step {recorded_at:?}: {recorded:?}",
                                case.name, value["kind"]
                            );
                        }
                        continue;
                    }
                    let Some(recorded) = recorded else {
                        bad.push(format!(
                            "{key} {name}: shown kind {}, the recording has no value at step {recorded_at:?}",
                            value["kind"]
                        ));
                        continue;
                    };
                    if let Some(problem) = compare_value(value, &recorded) {
                        bad.push(format!("{key} {name} (recorded at step {recorded_at:?}): {problem}"));
                        continue;
                    }
                    if !report {
                        continue;
                    }
                    if let ValueRecord::Sequence { elements, .. } = &recorded {
                        println!(
                            "SEQ {} line {line}: {key} {name} {} elements, as recorded",
                            case.name,
                            elements.len()
                        );
                        if elements.is_empty() {
                            empty_lists_compared += 1;
                        } else if planted.is_none() {
                            planted = Some((value.clone(), recorded.clone()));
                        }
                    } else if matches!(recorded, ValueRecord::None { .. }) {
                        println!("NIL {} line {line}: {key} {name}: shown None, recorded None", case.name);
                    }
                }
            }
            // The shown step must be in the stop's round of every loop that
            // holds the line, not only the innermost: a loop that did not
            // run in the stop's round of an enclosing loop still has passes
            // of its own from earlier rounds.
            // A round is counted from its body's first statement, but a stop
            // on a loop's header (the check a round begins with) is in the
            // round it begins, as the loop control selects it.
            let begins_round = |first: i64| headers.contains(&stop_line) && stop_line < first;
            let rounds: Vec<(&str, i64, i64)> = loops
                .iter()
                .filter(|(_, first, last)| *first <= line && line <= *last)
                .map(|(l, first, _)| {
                    (
                        *l,
                        round_of(*first, at),
                        // Before the loop's first round the loop control
                        // selects round 0.
                        (round_of(*first, stop_ticks) + i64::from(begins_round(*first))).max(0),
                    )
                })
                .collect();
            if rounds.iter().any(|(_, shown, at_stop)| shown != at_stop) {
                bad.push(format!("rounds (loop, shown, stop's) {rounds:?}"));
            }
            if headers.contains(&line) {
                let last_check = all_steps
                    .iter()
                    .filter(|&&(s, l)| l == line && s <= stop_ticks)
                    .map(|&(s, _)| s)
                    .max();
                if last_check != Some(at) {
                    bad.push(format!(
                        "a header: shows the check at step {at}, the last at or before the stop is {last_check:?}"
                    ));
                }
            }
            if bad.is_empty() {
                Seen::Right(at)
            } else {
                Seen::Wrong(at, bad.join("; "))
            }
        };

        let mut counts = [[0usize; 3]; WINDOWS.len()];
        for line in from..=to {
            let mut seen_by: Vec<Seen> = vec![];
            for (w, window) in WINDOWS.iter().enumerate() {
                let seen = match window_choice(&flow, line, stop_ticks, *window) {
                    None => Seen::Nothing,
                    Some(step) => judge(line, step, *window == WINDOW),
                };
                let slot = match seen {
                    Seen::Right(_) => 0,
                    Seen::Nothing => 1,
                    Seen::Wrong(..) => 2,
                };
                counts[w][slot] += 1;
                if seen != Seen::Nothing {
                    shown_lines[w] += 1;
                }
                seen_by.push(seen);
            }
            let w = WINDOWS.iter().position(|w| *w == WINDOW).unwrap();
            println!("SEEN {} line {line}: {:?}", case.name, seen_by[w]);
            let letter = |seen: &Seen| match seen {
                Seen::Right(_) => 'R',
                Seen::Nothing => 'N',
                Seen::Wrong(..) => 'W',
            };
            println!(
                "LINE {} {} {line}: {}",
                program.source,
                case.name,
                seen_by.iter().map(letter).collect::<String>()
            );
            if let Seen::Wrong(at, why) = &seen_by[w] {
                failures.push(format!("{} line {line}: shows step {at}: {why}", case.name));
            }
            // A line the enclosing-pass rule empties must have shown a wrong
            // value before.
            match (&seen_by[1], &seen_by[2]) {
                (Seen::Right(at), Seen::Nothing) => failures.push(format!(
                    "{} line {line}: the enclosing-pass rule hides step {at}, a right value",
                    case.name
                )),
                (Seen::Wrong(at, why), Seen::Nothing) => {
                    println!("DROPPED {} line {line}: step {at}, which was wrong: {why}", case.name)
                }
                _ => {}
            }
            // A right value of the window before passes must stay, except on
            // a listed line, where it must be a check that ended a loop after
            // the stop, and this window must show nothing.
            if hidden_line == Some(line) {
                match (&seen_by[0], &seen_by[w]) {
                    (Seen::Right(at), Seen::Nothing)
                        if *at > stop_ticks && ends.iter().any(|&(end, _, _)| end == *at) =>
                    {
                        hidden_differs = true
                    }
                    (tip, seen) => failures.push(format!(
                        "{} line {line}: listed as a check that ended a loop held back on purpose, but the window before passes showed {tip:?} and this one {seen:?}",
                        case.name
                    )),
                }
            } else if let (Seen::Right(at), seen) = (&seen_by[0], &seen_by[w])
                && !matches!(seen, Seen::Right(_))
            {
                failures.push(format!(
                    "{} line {line}: the window before passes showed step {at}, a right value; now {seen:?}",
                    case.name
                ));
            }
        }
        if hidden_line.is_some() && !hidden_differs {
            failures.push(format!(
                "{}: its listed line does not differ from the window before passes",
                case.name
            ));
        }
        let verdict = |[right, nothing, wrong]: [usize; 3]| {
            if wrong > 0 {
                "(c)"
            } else if nothing > 0 {
                "(b)"
            } else if right > 0 {
                "(a)"
            } else {
                "(none)"
            }
        };
        println!(
            "SEEN {}: stop step {stop_ticks}; loops registered {registered:?}; [right, nothing, wrong] by window: {}",
            case.name,
            WINDOWS
                .iter()
                .zip(counts)
                .map(|(w, c)| format!("{w:?} {c:?} {}", verdict(c)))
                .collect::<Vec<_>>()
                .join(", ")
        );
        for (w, c) in counts.iter().enumerate() {
            verdicts[w].push(format!("{} {}", case.name, verdict(*c)));
        }
        // The view-mode table, held to the recording: no mode shows a check
        // that ended a loop before the debugger passed it, and stopped after
        // a loop, the parallel values show that check on its header.
        if program.language == Language::Python {
            let mut lines: Vec<i64> = flow["steps"]
                .as_array()
                .expect("steps")
                .iter()
                .filter_map(|s| s["position"].as_i64())
                .collect();
            lines.sort();
            lines.dedup();
            let early_line = SHOWN_EARLY
                .contains(&case.name)
                .then(|| marker_line(&source, "early", case.name));
            let mut early_seen = false;
            let mut shown_by_mode = vec![];
            for mode in MODES {
                let mut shown = 0;
                for &line in &lines {
                    let steps = mode_shows(&flow, line, stop_ticks, mode);
                    shown += usize::from(!steps.is_empty());
                    for step in steps {
                        let at = step["rrTicks"].as_i64().unwrap_or(0);
                        if at > stop_ticks && ends.iter().any(|&(end, _, _)| end == at) {
                            if early_line == Some(line) && mode != Mode::Terminal {
                                // The recorded value, of the loop whose header
                                // the line is, not another loop's.
                                let own_loop = step["loop"]
                                    .as_i64()
                                    .and_then(|k| flow["loops"].get(k as usize))
                                    .and_then(|l| l["first"].as_i64())
                                    == Some(line);
                                match judge(line, step, false) {
                                    Seen::Right(_) if own_loop => early_seen = true,
                                    seen => failures.push(format!(
                                        "{} {mode:?} line {line}: listed in SHOWN_EARLY, shows {seen:?}, of its own loop: {own_loop}",
                                        case.name
                                    )),
                                }
                                continue;
                            }
                            failures.push(format!(
                                "{} {mode:?} line {line}: shows the check that ended a loop at step {at}, after the stop {stop_ticks}",
                                case.name
                            ));
                        }
                    }
                }
                shown_by_mode.push(format!("{mode:?} {shown}"));
            }
            if early_line.is_some() && !early_seen {
                failures.push(format!(
                    "{}: its `early:` line no longer shows the check before the stop; take it off SHOWN_EARLY",
                    case.name
                ));
            }
            println!(
                "MODES {}: ending checks {ends:?}; lines showing a value: {}",
                case.name,
                shown_by_mode.join(", ")
            );
            for &(end, first, last) in &ends {
                // After the loop, in the same round of any loop around it:
                // every step since the check is below the loop.
                let passed = end <= stop_ticks
                    && line_of(end) == first
                    && walk.iter().all(|&(s, l)| s <= end || stop_ticks < s || last < l);
                if passed {
                    let shown =
                        window_choice(&flow, first, stop_ticks, Window::Final).and_then(|s| s["rrTicks"].as_i64());
                    if shown != Some(end) {
                        failures.push(format!(
                            "{} line {first}: stopped after the loop, the header shows {shown:?}, not the check that ended it at step {end}",
                            case.name
                        ));
                    }
                }
            }
        }
        // One loop, run once: the flow has a pass per round that ran (one
        // when none ran), so the loop control counts what ran.
        if let [(name, body, last)] = loops[..] {
            let ran = all_steps.iter().filter(|&&(_, l)| l == body).count();
            let flow_loop = flow["loops"]
                .as_array()
                .expect("loops")
                .iter()
                .skip(1)
                .filter(|l| l["first"].as_i64().unwrap_or(0) <= body && last <= l["last"].as_i64().unwrap_or(0))
                .min_by_key(|l| l["last"].as_i64().unwrap_or(0) - l["first"].as_i64().unwrap_or(0));
            match flow_loop.map(|l| l["rrTicksForIterations"].as_array().map_or(0, |t| t.len())) {
                // Not drawn as a loop: no loop control, and its lines are the
                // tick search's (judged above like every line).
                None => println!("ROUNDS {} {name}: ran {ran}, not registered", case.name),
                Some(passes) => {
                    println!("ROUNDS {} {name}: ran {ran}, flow passes {passes}", case.name);
                    if passes != ran.max(1) {
                        failures.push(format!(
                            "{} {name}: {ran} rounds ran, the flow has {passes} passes",
                            case.name
                        ));
                    }
                }
            }
        }
        if counts[0].iter().sum::<usize>() == 0 {
            failures.push(format!("{}: no line was looked at", case.name));
        }
    }
    for (w, window) in WINDOWS.iter().enumerate() {
        println!(
            "VERDICTS {window:?} (lines showing a value: {}): {}",
            shown_lines[w],
            verdicts[w].join(", ")
        );
    }

    if program.value_controls {
        // The comparison must see what it is for: a real empty list compared,
        // and planted faults in a shown list reported.
        if empty_lists_compared == 0 {
            failures.push("no empty list was compared".to_string());
        }
        match &planted {
            None => failures.push("no non-empty list was shown, so no fault could be planted".to_string()),
            Some((shown, recorded)) => {
                let mut wrong_element = shown.clone();
                if let Some(first) = wrong_element["elements"].get_mut(0) {
                    first["i"] = serde_json::Value::String("999999".to_string());
                }
                let mut emptied = shown.clone();
                emptied["elements"] = serde_json::Value::Array(vec![]);
                for (label, planted_value) in [("a wrong element", wrong_element), ("an emptied list", emptied)] {
                    match compare_value(&planted_value, recorded) {
                        Some(problem) => println!("CONTROL {label}: reported: {problem}"),
                        None => failures.push(format!("CONTROL {label} was not reported")),
                    }
                }
            }
        }
    }
    assert!(
        failures.is_empty(),
        "{} lines show a value of another round, or one the recording does not have:\n{}",
        failures.len(),
        failures.join("\n")
    );
}

fn ruby_available(test_name: &str) -> bool {
    if !test_harness::is_command_available("ruby") {
        test_harness::skip_or_fail_missing_prerequisite(
            test_name,
            "`ruby` is not on PATH",
            "run inside the codetracer dev shell, or put ruby on PATH",
        );
        return false;
    }
    if test_harness::find_ruby_recorder().is_none() {
        test_harness::skip_or_fail_missing_prerequisite(
            test_name,
            "the Ruby recorder is not available",
            "check out codetracer-ruby-recorder beside this repository, or set \
             CODETRACER_RUBY_RECORDER_PATH",
        );
        return false;
    }
    true
}

/// The version label of a Python 3.10+ interpreter, when the Python recorder
/// and one are available.
fn python_available(test_name: &str) -> Option<String> {
    if test_harness::find_python_recorder().is_none() {
        test_harness::skip_or_fail_missing_prerequisite(
            test_name,
            "the Python recorder is not installed",
            "run inside the codetracer dev shell with the codetracer-python-recorder sibling checked \
             out, or set CODETRACER_PYTHON_RECORDER_PATH",
        );
        return None;
    }
    let Some((_python, version_label)) = test_harness::find_suitable_python() else {
        test_harness::skip_or_fail_missing_prerequisite(
            test_name,
            "no Python 3.10+ interpreter for the recorder",
            "put a Python 3.10+ interpreter on PATH (the codetracer dev shell provides one)",
        );
        return None;
    };
    Some(version_label)
}

#[test]
fn ruby_block_loops_show_the_stops_round() {
    const NAME: &str = "ruby_block_loops_show_the_stops_round";
    if ruby_available(NAME) {
        check_program(NAME, &RUBY_BLOCKS, "ruby");
    }
}

#[test]
fn ruby_nested_loops_show_the_stops_round() {
    const NAME: &str = "ruby_nested_loops_show_the_stops_round";
    if ruby_available(NAME) {
        check_program(NAME, &RUBY_NESTED, "ruby");
    }
}

#[test]
fn python_nested_loops_show_the_stops_round() {
    const NAME: &str = "python_nested_loops_show_the_stops_round";
    if let Some(version_label) = python_available(NAME) {
        check_program(NAME, &PYTHON_NESTED, &version_label);
    }
}
