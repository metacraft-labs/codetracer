//! A flow line's AFTER values are read from the trace at the next step, for
//! every variable that line mentions — not only for the ones the next line's
//! source also happens to mention.
//!
//! `x = compute(2)` followed by a line that does not mention `x` is the common
//! case: the value `x` was assigned exists only after the line ran, and the
//! next line is the first step at which the recording holds it. The flow used
//! to fill a line's after values from the values it loaded for the NEXT line's
//! names, so `x` was dropped there and the assignment never showed its result.
//!
//! No mocks: the recording is a real in-memory materialized trace served
//! through the production `MaterializedReplaySession`, and the flow is the
//! production `FlowPreloader::load`.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use codetracer_trace_types::{
    CallKey, FullValueRecord, FunctionId, FunctionRecord, Line, PathId, StepId, TypeId, TypeKind, TypeRecord,
    TypeSpecificInfo, ValueRecord, VariableId,
};
use db_backend::db::{Db, DbCall, DbStep, EndOfProgram, MaterializedReplaySession};
use db_backend::flow_preloader::FlowPreloader;
use db_backend::in_memory_trace_reader::InMemoryTraceReader;
use db_backend::task::{FlowMode, FlowUpdate, Location, RRTicks, TraceKind};
use db_backend::trace_reader::TraceReader;

/// Line 2 assigns `total` from a call; line 3 does not mention it; line 4 uses
/// `label` only. Line numbers are asserted against the text below.
const SOURCE: &str = "def main():
    total = compute(2)
    label = \"done\"
    print(label)
";
const ASSIGN_LINE: i64 = 2;
const NEXT_LINE: i64 = 3;
const LAST_LINE: i64 = 4;

/// One recorded step: its id, its line, and the `(variable, value)` pairs.
type RecordedStep = (i64, i64, Vec<(&'static str, i64)>);

/// What the recorder recorded at each step. `total` first exists at the step
/// AFTER its assignment line, which is how a line-level recorder records an
/// assignment.
fn recorded_steps() -> Vec<RecordedStep> {
    vec![
        (0, ASSIGN_LINE, vec![]),
        (1, NEXT_LINE, vec![("total", 4)]),
        (2, LAST_LINE, vec![("total", 4), ("label", 7)]),
    ]
}

fn build_reader(trace_dir: &Path, recorded: &Path, steps: Vec<RecordedStep>) -> Arc<dyn TraceReader> {
    let recorded_str = recorded.display().to_string();
    let mut db = Db::new(&trace_dir.to_path_buf());

    db.paths.push(String::new());
    db.paths.push(recorded_str.clone());
    db.register_path_version(recorded_str, PathId(1));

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

    let mut names: Vec<&str> = Vec::new();
    let mut path1_map: HashMap<usize, Vec<DbStep>> = HashMap::new();
    for (id, line, vars) in steps {
        let step = DbStep {
            step_id: StepId(id),
            path_id: PathId(1),
            line: Line(line),
            column: None,
            call_key,
            global_call_key: call_key,
        };
        db.steps.push(step);
        let mut values = Vec::new();
        for (name, value) in vars {
            let id = names.iter().position(|n| *n == name).unwrap_or_else(|| {
                names.push(name);
                names.len() - 1
            });
            values.push(FullValueRecord {
                variable_id: VariableId(id),
                value: ValueRecord::Int {
                    i: value,
                    type_id: TypeId(0),
                },
            });
        }
        db.variables.push(values);
        db.instructions.push(Vec::new());
        db.compound.push(HashMap::new());
        db.cells.push(HashMap::new());
        db.variable_cells.push(HashMap::new());
        path1_map.entry(line as usize).or_default().push(step);
    }
    for name in names {
        db.variable_names.push(name.to_string());
    }
    db.step_map.push(HashMap::new());
    db.step_map.push(path1_map);
    db.end_of_program = EndOfProgram::Normal;

    Arc::new(InMemoryTraceReader::new(db))
}

fn load_flow(recorded: &Path, reader: Arc<dyn TraceReader>) -> FlowUpdate {
    let path = recorded.display().to_string();
    let location = Location {
        path: path.clone(),
        high_level_path: path,
        line: ASSIGN_LINE,
        high_level_line: ASSIGN_LINE,
        rr_ticks: RRTicks(0),
        ..Location::default()
    };
    let mut flow_preloader = FlowPreloader::reading_host();
    let mut replay = MaterializedReplaySession::new(Arc::clone(&reader));
    flow_preloader.load(location, FlowMode::Call, TraceKind::Materialized, &mut replay)
}

fn scratch_dir(name: &str) -> PathBuf {
    let dir = PathBuf::from(format!(
        "{}/test-traces/flow_after_values_{name}_{}",
        env!("CARGO_MANIFEST_DIR"),
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("mkdir");
    dir
}

#[test]
fn an_assignment_shows_its_value_when_the_next_line_does_not_mention_it() {
    let lines: Vec<&str> = SOURCE.lines().collect();
    assert!(lines[(ASSIGN_LINE - 1) as usize].contains("total = compute(2)"));
    assert!(!lines[(NEXT_LINE - 1) as usize].contains("total"));

    let dir = scratch_dir("assignment");
    let recorded = dir.join("after_values.py");
    std::fs::write(&recorded, SOURCE).expect("write source");
    let update = load_flow(&recorded, build_reader(&dir, &recorded, recorded_steps()));
    let _ = std::fs::remove_dir_all(&dir);
    assert!(!update.error, "flow update errored: {}", update.error_message);

    let view = &update.view_updates[0];
    let lines_walked: Vec<i64> = view.steps.iter().map(|s| s.position.0).collect();
    assert_eq!(
        lines_walked,
        vec![ASSIGN_LINE, NEXT_LINE, LAST_LINE],
        "the flow walks the three recorded lines"
    );

    let assign = &view.steps[0];
    assert!(
        assign.expr_order.iter().any(|e| e == "total"),
        "the assignment line names `total`: {:?}",
        assign.expr_order
    );
    let after = assign.after_values.get("total").unwrap_or_else(|| {
        panic!(
            "the assignment line has no after value for `total`; after_values = {:?}",
            assign.after_values
        )
    });
    assert_eq!(
        after.i, "4",
        "`total` after line {ASSIGN_LINE} is what the next step recorded"
    );

    // `label` is assigned on line 3 and used on line 4, so it was already
    // covered; it still is, with the same value.
    let next = &view.steps[1];
    assert_eq!(next.after_values.get("label").map(|v| v.i.as_str()), Some("7"));
}

/// The Circom, Sway and Move recorders write at a step what its line assigned,
/// as it is after the line. A counter read on one line and raised on the next
/// must not stand beside the first with its raised value: the next step's value
/// is the next line's result.
#[test]
fn a_line_does_not_show_what_the_next_line_assigned() {
    let sources = [
        (
            "sum.circom",
            "template Sum() {\n    acc = acc + i;\n    i = i + 1;\n    done = acc;\n}\n",
        ),
        (
            "sum.sw",
            "fn sum() {\n    acc = acc + i;\n    i = i + 1;\n    done = acc;\n}\n",
        ),
        (
            "sum.move",
            "module a::sum { fun sum() {\n    acc = acc + i;\n    i = i + 1;\n    done = acc;\n} }\n",
        ),
    ];
    for (file, source) in sources {
        let dir = scratch_dir(file);
        let recorded = dir.join(file);
        std::fs::write(&recorded, source).expect("write source");
        let steps = vec![
            (0, 2, vec![("acc", 5)]),
            (1, 3, vec![("i", 1)]),
            (2, 4, vec![("done", 5)]),
        ];
        let update = load_flow(&recorded, build_reader(&dir, &recorded, steps));
        let _ = std::fs::remove_dir_all(&dir);
        assert!(!update.error, "{file}: flow update errored: {}", update.error_message);
        let steps = &update.view_updates[0].steps;
        assert_eq!(steps.len(), 3, "{file}");
        assert!(steps[0].expr_order.iter().any(|e| e == "i"), "{file}: line 2 names `i`");
        assert_eq!(steps[0].before_values["acc"].i, "5", "{file}: the line's own result");
        assert!(
            !steps[0].after_values.contains_key("i"),
            "{file}: line 2 shows `i` as line 3 left it"
        );
        assert_eq!(
            steps[1].before_values["i"].i, "1",
            "{file}: line 3 shows what it assigned"
        );
    }
}

/// The Tolk recorder writes most results at the line's own step, but a call's
/// result with the next step. That value is the assignment's as long as the
/// next statement cannot change the same name; if it can, it cannot be told
/// whose the value is, and none is shown.
#[test]
fn a_calls_result_held_by_the_next_step_is_shown_only_when_it_can_be_no_other_lines() {
    for (next, expected) in [
        ("var b: int = 2;", Some("7")),
        ("total = total + 1;", None),
        ("(b, total) = both();", None),
    ] {
        let dir = scratch_dir("call_result");
        let recorded = dir.join("call.tolk");
        let source = format!("fun main() {{\n    var total: int = compute();\n    {next}\n    return total;\n}}\n");
        std::fs::write(&recorded, source).expect("write source");
        let steps = vec![(0, 2, vec![]), (1, 3, vec![("total", 7), ("b", 2)]), (2, 4, vec![])];
        let update = load_flow(&recorded, build_reader(&dir, &recorded, steps));
        let _ = std::fs::remove_dir_all(&dir);
        assert!(!update.error, "flow update errored: {}", update.error_message);
        let call = &update.view_updates[0].steps[0];
        assert_eq!(call.after_values.get("total").map(|v| v.i.as_str()), expected, "{next}");
    }
}

/// The Move recorder writes `v` as `v.push_back(..)` left it at that line's
/// step, and a call's result not at the first step of the calling line. The
/// changed `v` must not stand beside the line before, whichever way the
/// statement is written and on whichever of its lines the step stands.
#[test]
fn a_method_that_changes_a_name_is_no_result_of_the_line_before() {
    let cases = [
        ("m.move", "v.push_back(3);", 3),
        ("m.move", "v.items.push_back(3);", 3),
        ("m.move", "v\n    .push_back(3);", 3),
        ("m.move", "v\n    .push_back(3);", 4),
        ("m.move", "v /* the list */ .push_back (3);", 3),
        ("m.cairo", "v.append(3);", 3),
        ("m.tolk", "v.storeUint(3, 8);", 3),
        ("m.sw", "v.push(3);", 3),
        ("m.cairo", "g(\")\",\n      ref v);", 3),
        ("m.cairo", "let p = P {\n      a: g(ref v),\n    };", 3),
    ];
    for (file, change, at) in cases {
        let (name, source) = match file {
            "m.move" => (
                "v",
                format!("module a::m {{ fun f() {{\n    let mut v = make();\n    {change}\n    done = 1;\n}} }}\n"),
            ),
            "m.tolk" => (
                "v",
                format!("fun f() {{\n    var v: builder = make();\n    {change}\n    done = 1;\n}}\n"),
            ),
            _ => (
                "v",
                format!("fn f() {{\n    let mut v = make();\n    {change}\n    done = 1;\n}}\n"),
            ),
        };
        let dir = scratch_dir("method");
        let recorded = dir.join(file);
        std::fs::write(&recorded, source).expect("write source");
        let steps = vec![(0, 2, vec![]), (1, at, vec![(name, 3)])];
        let update = load_flow(&recorded, build_reader(&dir, &recorded, steps));
        let _ = std::fs::remove_dir_all(&dir);
        assert!(!update.error, "{file}: flow update errored: {}", update.error_message);
        let steps = &update.view_updates[0].steps;
        assert_eq!(steps.len(), 2, "{file}: {change}");
        assert!(
            steps[0].expr_order.iter().any(|e| e == name),
            "{file}: line 2 does not name `{name}` before `{change}`"
        );
        assert!(
            !steps[0].after_values.contains_key(name),
            "{file}: `{change}` at line {at}"
        );
    }
}

/// A pattern in braces over several lines binds its names anew, also when the
/// step stands on its last line, which does not name them.
#[test]
fn a_pattern_in_braces_over_several_lines() {
    for at in [3, 4, 5] {
        let dir = scratch_dir("braces");
        let recorded = dir.join("m.cairo");
        let source = "fn f() {\n    let v = make();\n    let P {\n        v,\n    } = fetch();\n    done = v;\n}\n";
        std::fs::write(&recorded, source).expect("write source");
        let steps = vec![(0, 2, vec![]), (1, at, vec![("v", 3)])];
        let update = load_flow(&recorded, build_reader(&dir, &recorded, steps));
        let _ = std::fs::remove_dir_all(&dir);
        assert!(!update.error, "flow update errored: {}", update.error_message);
        let first = &update.view_updates[0].steps[0];
        assert!(
            first.expr_order.iter().any(|e| e == "v"),
            "line 2 does not name `v`: {:?}",
            first.expr_order
        );
        assert!(
            !first.after_values.contains_key("v"),
            "line 2 shows `v` as the pattern bound it; the step stands on line {at}"
        );
    }
}

/// There is no grammar for Elixir and Erlang: a line's names are those its own
/// step holds, with the line's own result. The next step's value of the same
/// name is never the line's, and a name only the next step holds is not shown.
#[test]
fn a_line_without_a_grammar_shows_only_what_its_own_step_holds() {
    for (file, name, source) in [
        (
            "m.ex",
            "v",
            "defmodule M do def f() do\n    v = make()\n    %{\n      a: v\n    } = fetch()\n    v\nend end\n",
        ),
        ("m.erl", "V", "f() ->\n    V = make(),\n    g(),\n    h(),\n    done.\n"),
    ] {
        for held in [true, false] {
            let dir = scratch_dir("no_grammar");
            let recorded = dir.join(file);
            std::fs::write(&recorded, source).expect("write source");
            let own = if held { vec![(name, 2)] } else { vec![] };
            let steps = vec![(0, 2, own), (1, 5, vec![(name, 3)])];
            let update = load_flow(&recorded, build_reader(&dir, &recorded, steps));
            let _ = std::fs::remove_dir_all(&dir);
            assert!(!update.error, "{file}: flow update errored: {}", update.error_message);
            let first = &update.view_updates[0].steps[0];
            assert_eq!(
                first.before_values.get(name).map(|v| v.i.as_str()),
                held.then_some("2"),
                "{file}: the line's own result"
            );
            assert_eq!(first.expr_order.iter().any(|e| e == name), held, "{file}: the names");
            assert!(!first.after_values.contains_key(name), "{file}: the next step's value");
        }
    }
}

/// A block's own statements do not take the value away from the line before the
/// block's header: they have steps of their own.
#[test]
fn a_calls_result_is_shown_before_a_block_that_changes_the_name() {
    for (file, start, header) in [
        ("b.tolk", "fun f() {", "if (a < 3) {"),
        ("b.tolk", "fun f() {", "while (total < 3) {"),
        ("b.cairo", "fn f() {", "loop {"),
        ("b.sw", "fn f() {", "while total < 3 {"),
        ("b.leo", "program b.aleo { transition f() {", "if total < 3u8 {"),
        ("b.circom", "function f() {", "while (total < 3) {"),
        ("b.move", "module a::b { fun f() {", "loop {"),
    ] {
        let dir = scratch_dir("block");
        let recorded = dir.join(file);
        // In Leo's grammar only a declaration names its variable.
        let assignment = if file == "b.leo" {
            "let total: u8 = make();"
        } else {
            "total = make();"
        };
        let end = "}".repeat(start.matches('{').count());
        let source = format!("{start}\n    {assignment}\n    {header}\n        total = total + a;\n    }}\n{end}\n");
        std::fs::write(&recorded, source).expect("write source");
        let steps = vec![(0, 2, vec![]), (1, 3, vec![("total", 2)]), (2, 4, vec![("total", 3)])];
        let update = load_flow(&recorded, build_reader(&dir, &recorded, steps));
        let _ = std::fs::remove_dir_all(&dir);
        assert!(!update.error, "{file}: flow update errored: {}", update.error_message);
        let first = &update.view_updates[0].steps[0];
        assert!(
            first.expr_order.iter().any(|e| e == "total"),
            "{file}: line 2 does not name `total`"
        );
        assert_eq!(
            first.after_values.get("total").map(|v| v.i.as_str()),
            Some("2"),
            "{file}: {header}"
        );
    }
}

/// A recorder that writes the state a line starts with, as the Solidity one
/// does: the line shows the change it makes, `i 0 => 1`, and a line that only
/// reads `i` shows the one value.
#[test]
fn a_line_shows_the_change_it_makes_where_a_step_holds_the_state_before_it() {
    let dir = scratch_dir("change");
    let recorded = dir.join("sum.sol");
    let source = "contract Sum { function sum() public {\n    acc = acc + i;\n    i = i + 1;\n    done = acc;\n} }\n";
    std::fs::write(&recorded, source).expect("write source");
    let steps = vec![
        (0, 2, vec![("acc", 5), ("i", 0)]),
        (1, 3, vec![("acc", 5), ("i", 0)]),
        (2, 4, vec![("acc", 5), ("i", 1)]),
    ];
    let update = load_flow(&recorded, build_reader(&dir, &recorded, steps));
    let _ = std::fs::remove_dir_all(&dir);
    assert!(!update.error, "flow update errored: {}", update.error_message);
    let steps = &update.view_updates[0].steps;
    let label = |step: usize| {
        let step = &steps[step];
        (step.before_values["i"].i.as_str(), step.after_values["i"].i.as_str())
    };
    assert_eq!(label(0), ("0", "0"), "line 2 only reads `i`");
    assert_eq!(label(1), ("0", "1"), "line 3 raises `i`");
}

/// The steps the Solidity recorder writes on a `for` line that ends its loop:
/// first `i` as the last round left it, then, once `i++` has run, the raised
/// one. The next line is outside the loop, where `i` no longer exists, so what
/// the check left it as is read at the check's own last step. When that step
/// holds the value the line began with, nothing shows that the line changed
/// it, and there is no after value.
#[test]
fn the_check_that_ends_a_loop_shows_what_it_left_its_counter_as() {
    for (left, expected) in [(1, Some("1")), (0, None)] {
        let dir = scratch_dir("exit_check");
        let recorded = dir.join("loop.sol");
        let source = "contract Sum { function sum() public {\n    uint acc = 0;\n    for (uint i = 0; i < 1; i++) {\n        acc = acc + i;\n    }\n    done = acc;\n} }\n";
        std::fs::write(&recorded, source).expect("write source");
        let steps = vec![
            (0, 2, vec![]),
            (1, 3, vec![("acc", 0)]),
            (2, 3, vec![("acc", 0), ("i", 0)]),
            (3, 4, vec![("acc", 0), ("i", 0)]),
            (4, 3, vec![("acc", 0), ("i", 0)]),
            (5, 3, vec![("acc", 0), ("i", left)]),
            (6, 6, vec![("acc", 0)]),
        ];
        let update = load_flow(&recorded, build_reader(&dir, &recorded, steps));
        let _ = std::fs::remove_dir_all(&dir);
        assert!(!update.error, "flow update errored: {}", update.error_message);
        let view = &update.view_updates[0];
        let lines: Vec<i64> = view.steps.iter().map(|s| s.position.0).collect();
        assert_eq!(lines, vec![2, 3, 4, 3, 6]);
        assert_eq!(view.loop_iteration_steps[1].len(), 1, "one round; the check is none");
        let check = &view.steps[3];
        assert_eq!(check.r#loop.0, 0, "the check that ended the loop belongs to no round");
        assert_eq!(check.before_values["i"].i, "0");
        assert_eq!(check.after_values.get("i").map(|v| v.i.as_str()), expected);
        assert_eq!(
            view.steps[2].after_values["i"].i, "0",
            "the line of the round shows its own value"
        );
    }
}
