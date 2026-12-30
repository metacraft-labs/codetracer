//! PHP Omniscience/Flow lines must show ONLY the variables belonging to each
//! line, matching Python and Ruby — never the entire recorded stack frame on
//! every unrelated line.
//!
//! Like the Python and Ruby recorders, `codetracer-php-recorder` emits every
//! defined frame local on each recorded step (representing the frame state
//! before that statement runs). `ExprLoader` must therefore parse `.php` files
//! with `tree-sitter-php` and treat PHP's per-line variable list as
//! authoritative (`LINE_NAMES_ARE_AUTHORITATIVE`). Before PHP support was added
//! to `ExprLoader`, `.php` files resolved to `Lang::Unknown`, `get_expr_list`
//! returned `None` on every line, and `FlowPreloader::log_expressions` fell
//! back to `replay.load_locals()`, listing the same frame variables on every
//! subsequent line (including variable-free lines like `return;`) and omitting
//! newly assigned variables from their own assignment lines.
//!
//! No mocks: this test runs the production `MaterializedReplaySession` and
//! `FlowPreloader::load` over a realistic multi-variable PHP function trace.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::collections::{BTreeSet, HashMap};
use std::path::Path;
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

const SOURCE: &str = "\
<?php
function price_order(int $base, int $discountPct): int {
    ct_annotate('http.route', '/api/checkout');
    $subtotal = $base;
    $discount = intdiv($subtotal * $discountPct, 100);
    $tax = intdiv(($subtotal - $discount) * 8, 100);
    $total = $subtotal - $discount + $tax;
    if ($total > 0) {
        echo \"ok\\n\";
    }
    return $total;
}
";

type RecordedStep = (i64, i64, Vec<(&'static str, i64)>);

/// Matches `codetracer-php-recorder` (`ZEND_EXT_STMT` before each statement,
/// capturing all currently defined compiled locals in the frame).
fn recorded_steps() -> Vec<RecordedStep> {
    vec![
        // Line 2: function entry — parameters are already bound
        (0, 2, vec![("base", 1000), ("discountPct", 15)]),
        // Line 3: ct_annotate('http.route', '/api/checkout'); (mentions NO variables)
        (1, 3, vec![("base", 1000), ("discountPct", 15)]),
        // Line 4: $subtotal = $base;
        (2, 4, vec![("base", 1000), ("discountPct", 15)]),
        // Line 5: $discount = intdiv($subtotal * $discountPct, 100);
        (3, 5, vec![("base", 1000), ("discountPct", 15), ("subtotal", 1000)]),
        // Line 6: $tax = intdiv(($subtotal - $discount) * 8, 100);
        (
            4,
            6,
            vec![
                ("base", 1000),
                ("discountPct", 15),
                ("subtotal", 1000),
                ("discount", 150),
            ],
        ),
        // Line 7: $total = $subtotal - $discount + $tax;
        (
            5,
            7,
            vec![
                ("base", 1000),
                ("discountPct", 15),
                ("subtotal", 1000),
                ("discount", 150),
                ("tax", 68),
            ],
        ),
        // Line 8: if ($total > 0) {
        (
            6,
            8,
            vec![
                ("base", 1000),
                ("discountPct", 15),
                ("subtotal", 1000),
                ("discount", 150),
                ("tax", 68),
                ("total", 918),
            ],
        ),
        // Line 9: echo "ok\n"; (mentions NO variables)
        (
            7,
            9,
            vec![
                ("base", 1000),
                ("discountPct", 15),
                ("subtotal", 1000),
                ("discount", 150),
                ("tax", 68),
                ("total", 918),
            ],
        ),
        // Line 11: return $total;
        (
            8,
            11,
            vec![
                ("base", 1000),
                ("discountPct", 15),
                ("subtotal", 1000),
                ("discount", 150),
                ("tax", 68),
                ("total", 918),
            ],
        ),
    ]
}

fn build_reader(trace_dir: &Path, recorded: &Path) -> Arc<dyn TraceReader> {
    let recorded_str = recorded.display().to_string();
    let mut db = Db::new(&trace_dir.to_path_buf());

    db.paths.push(String::new());
    db.paths.push(recorded_str.clone());
    db.register_path_version(recorded_str, PathId(1));

    db.types.push(TypeRecord {
        kind: TypeKind::Int,
        lang_type: "integer".to_string(),
        specific_info: TypeSpecificInfo::None,
    });
    db.functions.push(FunctionRecord {
        path_id: PathId(1),
        line: Line(2),
        name: "price_order".to_string(),
    });

    let call_key = CallKey(0);
    db.calls.push(DbCall {
        key: call_key,
        function_id: FunctionId(0),
        args: Vec::new(),
        return_value: ValueRecord::Int {
            i: 918,
            type_id: TypeId(0),
        },
        step_id: StepId(0),
        depth: 0,
        parent_key: CallKey(-1),
        children_keys: Vec::new(),
    });

    let mut names: Vec<&str> = Vec::new();
    let mut path1_map: HashMap<usize, Vec<DbStep>> = HashMap::new();
    for (id, line, vars) in recorded_steps() {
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
            let var_id = names.iter().position(|n| *n == name).unwrap_or_else(|| {
                names.push(name);
                names.len() - 1
            });
            values.push(FullValueRecord {
                variable_id: VariableId(var_id),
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
        line: 4,
        high_level_line: 4,
        rr_ticks: RRTicks(2),
        ..Location::default()
    };
    let mut flow_preloader = FlowPreloader::reading_host();
    let mut replay = MaterializedReplaySession::new(Arc::clone(&reader));
    flow_preloader.load(location, FlowMode::Call, TraceKind::Materialized, &mut replay)
}

fn names_set(iter: impl IntoIterator<Item = String>) -> BTreeSet<String> {
    iter.into_iter().collect()
}

#[test]
fn php_flow_lines_show_only_variables_on_each_line_and_no_frame_leakage() {
    let dir = tempfile::tempdir().expect("tempdir");
    let recorded = dir.path().join("pricing.php");
    std::fs::write(&recorded, SOURCE).expect("write source");

    let update = load_flow(&recorded, build_reader(dir.path(), &recorded));
    assert!(!update.error, "flow update errored: {}", update.error_message);
    assert_eq!(update.view_updates.len(), 1);

    let steps = &update.view_updates[0].steps;
    let by_line: HashMap<i64, &_> = steps.iter().map(|s| (s.position.0, s)).collect();

    // Expected exact expr_order per line (only variables appearing on that line;
    // FlowPreloader also attaches the synthetic `"return"` entry to the function
    // header line so the UI can show the call's return value there).
    let expected: &[(i64, &[&str])] = &[
        (2, &["base", "discountPct", "return"]),
        (3, &[]),
        (4, &["subtotal", "base"]),
        (5, &["discount", "subtotal", "discountPct"]),
        (6, &["tax", "subtotal", "discount"]),
        (7, &["total", "subtotal", "discount", "tax"]),
        (8, &["total"]),
        (9, &[]),
        // FlowPreloader also attaches the synthetic `"return"` entry to the last
        // step of the call so the UI can show the returned value on `return`.
        (11, &["total", "return"]),
    ];

    for &(line, want) in expected {
        let step = by_line
            .get(&line)
            .unwrap_or_else(|| panic!("missing FlowStep for line {line}"));
        let want_vec: Vec<String> = want.iter().map(|s| (*s).to_string()).collect();
        let want_set = names_set(want_vec.clone());

        assert_eq!(step.expr_order, want_vec, "line {line} expr_order mismatch");
        assert!(
            names_set(step.before_values.keys().cloned()).is_subset(&want_set),
            "line {line} before_values leaked unrelated frame vars: {:?}",
            step.before_values.keys().collect::<Vec<_>>()
        );
        assert!(
            names_set(step.after_values.keys().cloned()).is_subset(&want_set),
            "line {line} after_values leaked unrelated frame vars: {:?}",
            step.after_values.keys().collect::<Vec<_>>()
        );
    }

    // Variable-free lines must have zero inline values
    for line in [3_i64, 9] {
        let step = by_line[&line];
        assert!(
            step.before_values.is_empty() && step.after_values.is_empty(),
            "line {line} mentions no variables yet rendered before={:?} after={:?}",
            step.before_values,
            step.after_values
        );
    }

    // Each assignment line must surface the newly assigned value in after_values
    assert_eq!(
        by_line[&4].after_values.get("subtotal").map(|v| v.i.as_str()),
        Some("1000"),
        "line 4 should show subtotal=1000"
    );
    assert_eq!(
        by_line[&5].after_values.get("discount").map(|v| v.i.as_str()),
        Some("150"),
        "line 5 should show discount=150"
    );
    assert_eq!(
        by_line[&6].after_values.get("tax").map(|v| v.i.as_str()),
        Some("68"),
        "line 6 should show tax=68"
    );
    assert_eq!(
        by_line[&7].after_values.get("total").map(|v| v.i.as_str()),
        Some("918"),
        "line 7 should show total=918"
    );
    // Line 8 (`if ($total > 0)`) shows ONLY `total`, NOT base/discountPct/subtotal/discount/tax
    assert_eq!(
        by_line[&8].before_values.get("total").map(|v| v.i.as_str()),
        Some("918")
    );
    assert_eq!(by_line[&8].before_values.len(), 1);
    // Line 11 (`return $total;`) shows ONLY `total` (plus synthetic `return`),
    // never `base`, `discountPct`, `subtotal`, `discount`, or `tax`.
    assert_eq!(
        by_line[&11].before_values.get("total").map(|v| v.i.as_str()),
        Some("918")
    );
    assert_eq!(
        by_line[&11].before_values.get("return").map(|v| v.i.as_str()),
        Some("918")
    );
    assert_eq!(by_line[&11].before_values.len(), 2);
}
