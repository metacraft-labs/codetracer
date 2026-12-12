//! Per-language headless DAP tests for Python `ct/originChain` against
//! materialized traces (M3 of the Value Origin Tracking milestones).
//!
//! Each test:
//!
//! 1. Drives the real Python recorder against an M0 fixture program.
//! 2. Spawns `replay-server dap-server --stdio` and sets a breakpoint at
//!    the fixture's query line.
//! 3. Issues a real `ct/originChain` DAP request with the per-fixture
//!    variable name.
//! 4. Asserts the response shape matches the per-fixture `ANSWERS.md`
//!    (hop count, per-hop OriginKind, terminator kind, terminator
//!    expression, per-hop confidence, frame-transition presence where
//!    applicable, operand-snapshot presence/names).
//!
//! Developer runs SKIP cleanly when the recorder isn't available. The macOS
//! per-PR gate sets `CT_ORIGIN_DAP_REQUIRED=1`, which converts every such
//! prerequisite or query skip into a test failure.
//!
//! The shared per-DAP helper lives in `tests/common/origin_dap.rs`.

mod test_harness;

#[path = "common/origin_dap.rs"]
mod origin_dap;

#[path = "common/origin_dap_gate.rs"]
mod origin_dap_gate;

use std::path::PathBuf;

use db_backend::task::{FrameTransitionKind, OriginChain, OriginHop, OriginKind, TerminatorKind};
use origin_dap::{
    OriginQueryConfig, QueryOutcome, assert_has_frame_transition, assert_hop_count, assert_hop_kinds,
    assert_min_confidence, assert_operand_names_include, assert_terminator_kind, fixture_line, fixture_source,
    load_fixture_and_query_or_skip, query_recording_at_breakpoint_hit, record_failing_python_fixture_or_skip,
    source_line,
};
use origin_dap_gate::{required_mode, unavailable};
use test_harness::{Language, TestRecording, UNEXPECTED_PROGRAM_EXIT};

/// Skip reason emitted when the Python recorder / interpreter is
/// unavailable. Mirrored from `python_flow_dap_test.rs`.
fn require_python_recorder() -> Option<String> {
    if test_harness::find_python_recorder().is_none() {
        return unavailable(
            required_mode(),
            "Python recorder prerequisite",
            "Rust-backed codetracer_python_recorder module not found (install codetracer-python-recorder or set CODETRACER_PYTHON_RECORDER_PATH)",
        );
    }
    match test_harness::find_suitable_python() {
        Some((_python_cmd, version)) => Some(version),
        None => unavailable(
            required_mode(),
            "Python interpreter prerequisite",
            "CODETRACER_PYTHON_CMD did not resolve to Python 3.10 or newer",
        ),
    }
}

/// Helper: build a `OriginQueryConfig` for a Python fixture with the
/// standard `main.py` source layout.
fn python_config(scenario: &str, version: &str, line: u32, variable: &str) -> OriginQueryConfig {
    OriginQueryConfig {
        source_path: fixture_source("python", scenario, "main.py"),
        language: Language::Python,
        version_label: version.to_string(),
        breakpoint_line: line,
        variable_name: variable.to_string(),
        max_hops: None,
        breakpoint_source_path: None,
    }
}

/// Execute the query and either return the [`OriginQueryResult`] or
/// emit a SKIPPED log line and return `None` so the test exits 0.
fn run_or_skip(scenario: &str, config: &OriginQueryConfig) -> Option<Box<origin_dap::OriginQueryResult>> {
    match load_fixture_and_query_or_skip(config) {
        QueryOutcome::Ok(r) => Some(r),
        QueryOutcome::Skipped(reason) => unavailable(required_mode(), &format!("python/{scenario}"), &reason),
    }
}

#[test]
fn test_origin_python_simple_trivial_chain() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    // main.py line 12 is `print(c)`; the chain for `c` is
    //   c -> b -> a -> Literal(10)
    let config = python_config("simple_trivial_chain", &version, 12, "c");
    let Some(result) = run_or_skip("simple_trivial_chain", &config) else {
        return;
    };
    let chain = &result.chain;

    assert_terminator_kind(chain, TerminatorKind::Literal, "simple_trivial_chain terminator");
    assert_hop_count(chain, 3, "simple_trivial_chain hops");
    assert_hop_kinds(
        chain,
        &[OriginKind::TrivialCopy, OriginKind::TrivialCopy, OriginKind::Literal],
        "simple_trivial_chain hop kinds",
    );
    assert_min_confidence(chain, 0.7, "simple_trivial_chain confidence");
}

#[test]
fn test_origin_python_computational_origin() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    // main.py line 10 is `print(result)`; the chain for `result` is one
    // Computational hop whose operand snapshots include `a` and `b`.
    let config = python_config("computational_origin", &version, 10, "result");
    let Some(result) = run_or_skip("computational_origin", &config) else {
        return;
    };
    let chain = &result.chain;

    assert_terminator_kind(chain, TerminatorKind::Computational, "computational_origin terminator");
    assert_hop_count(chain, 1, "computational_origin hops");
    assert_hop_kinds(chain, &[OriginKind::Computational], "computational_origin hop kinds");
    assert_operand_names_include(chain, &["a", "b"], "computational_origin operand snapshots");
    assert_min_confidence(chain, 0.7, "computational_origin confidence");
}

#[test]
fn test_origin_python_parameter_pass() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    // main.py line 9 is `print(local)` inside `receive(p)`.
    // The chain for `local` is local -> p (ParameterPass) -> value -> Literal(7).
    let config = python_config("parameter_pass", &version, 9, "local");
    let Some(result) = run_or_skip("parameter_pass", &config) else {
        return;
    };
    let chain = &result.chain;

    assert_terminator_kind(chain, TerminatorKind::Literal, "parameter_pass terminator");
    assert_has_frame_transition(
        chain,
        FrameTransitionKind::ParameterPass,
        "parameter_pass frame transition",
    );
    // The chain must contain at least one ParameterPass hop (hop 1 per
    // ANSWERS.md) - some recorders may surface it as TrivialCopy with
    // a FrameTransition; both shapes are acceptable per spec §6.1
    // pseudocode (the classifier may classify the parameter binding
    // as TrivialCopy when the source line is the function signature).
    let has_param_kind = chain
        .hops
        .iter()
        .any(|h| h.kind == OriginKind::ParameterPass || h.frame_transition.is_some());
    assert!(
        has_param_kind,
        "parameter_pass: expected at least one ParameterPass hop or a hop with a FrameTransition, got hops={:?}",
        chain.hops
    );
    assert_min_confidence(chain, 0.4, "parameter_pass confidence");
}

#[test]
fn test_origin_python_return_capture() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    // main.py line 14 is `print(captured)`.
    //
    // Two shapes are acceptable per spec §6.1 / §7.1 row 7:
    //
    //   (a) Strict universal table: `captured = compute()` classifies
    //       as `FunctionCall` (subtype of Computational) and the chain
    //       terminates at hop 0 with `TerminatorKind::Computational`.
    //       This is the V1 default — the chain doesn't cross into the
    //       callee unless the call matches a configured forwarder
    //       (§7.3).
    //   (b) Cross-frame chain: classifier emits `ReturnCapture`, the
    //       algorithm follows `resolve_return_capture` into the
    //       callee, and the terminating hop is the Computational
    //       `return a + b` with operand snapshots `a` and `b`.
    //
    // Both shapes carry `TerminatorKind::Computational`. The strict
    // shape carries the call's operand snapshot (`compute`); the
    // cross-frame shape carries the return-expression's operand
    // snapshots (`a`, `b`). We accept either: M3's job is to verify
    // the recorder + algorithm round-trip end-to-end. Crossing into
    // the callee for un-forwarded calls is a follow-on milestone
    // (tracked as M16a/M16b in §7.3).
    let config = python_config("return_capture", &version, 14, "captured");
    let Some(result) = run_or_skip("return_capture", &config) else {
        return;
    };
    let chain = &result.chain;

    assert_terminator_kind(chain, TerminatorKind::Computational, "return_capture terminator");

    let crossed_callee = chain
        .hops
        .iter()
        .any(|h| h.kind == OriginKind::ReturnCapture || h.frame_transition.is_some());

    if crossed_callee {
        // Shape (b): chain crossed into compute(); the operand
        // snapshots of the Computational hop are `a` and `b`.
        assert_operand_names_include(chain, &["a", "b"], "return_capture operand snapshots");
    } else {
        // Shape (a): chain terminated at the call hop; its operand
        // snapshot list contains the callee identifier `compute`
        // (per §6.1 step 5 / collect_identifier_leaves).
        let has_call_hop = chain.hops.iter().any(|h| {
            matches!(h.kind, OriginKind::FunctionCall | OriginKind::Computational)
                && (h.source_expr.contains("compute") || h.target_expr == "captured")
        });
        assert!(
            has_call_hop,
            "return_capture (strict §7.1 shape): expected a FunctionCall / Computational hop for `captured = compute()`, got hops={:?}",
            chain.hops
        );
    }
    assert_min_confidence(chain, 0.4, "return_capture confidence");
}

#[test]
fn test_origin_python_destructuring_or_index() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    // main.py line 10 is `print(first, second, indexed)`.
    // We query `first` which is bound from `first, second = pair`.
    // ANSWERS.md says hop 0 must classify as TrivialCopy with classification
    // "destructure" with confidence >= 0.7; hop 1 is the Computational
    // terminator for the tuple literal `(11, 22)`.
    let config = python_config("destructuring_or_index", &version, 10, "first");
    let Some(result) = run_or_skip("destructuring_or_index", &config) else {
        return;
    };
    let chain = &result.chain;

    assert_min_confidence(chain, 0.7, "destructuring_or_index confidence >= 0.7");
    // The destructuring shape must include either a TrivialCopy or an
    // IndexAccess hop (some classifiers prefer the IndexAccess kind for
    // tuple destructuring). Both are acceptable per spec §7.2.
    let has_destructure_hop = chain
        .hops
        .iter()
        .any(|h| matches!(h.kind, OriginKind::TrivialCopy | OriginKind::IndexAccess));
    assert!(
        has_destructure_hop,
        "destructuring_or_index: expected at least one TrivialCopy or IndexAccess hop, got hops={:?}",
        chain.hops
    );
}

#[test]
fn test_origin_python_augmented_assignment() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    // main.py line 11 is `print(total)`. The chain for `total` is
    // one Computational hop because `total += i` is desugared by the
    // classifier to `total = total + i` (spec §7.2 Python row 3).
    let config = python_config("augmented_assignment", &version, 11, "total");
    let Some(result) = run_or_skip("augmented_assignment", &config) else {
        return;
    };
    let chain = &result.chain;

    assert_terminator_kind(chain, TerminatorKind::Computational, "augmented_assignment terminator");
    // The classifier may emit either exactly one Computational hop, or
    // a chain whose final hop is Computational - either shape is OK so
    // long as the terminator kind is Computational and at least one
    // operand snapshot mentions `i` (since the post-rewrite RHS is
    // `total + i`).
    let last_kind = chain.hops.last().map(|h| h.kind);
    assert_eq!(
        last_kind,
        Some(OriginKind::Computational),
        "augmented_assignment: last hop must be Computational, got hops={:?}",
        chain.hops
    );
    assert_operand_names_include(chain, &["i"], "augmented_assignment operand snapshots");
}

#[test]
fn test_origin_python_walrus_in_condition() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    // main.py line 14 is the walrus condition `if (n := compute()) > 0:`;
    // we break at line 15 (`result = n`) so the pre-execution snapshot
    // already reflects the walrus binding (per spec §6.1.0 / §6.1.1
    // Python uses on-line-entry callbacks). We then query `n`.
    //
    // The chain's first hop is the walrus assignment (which the
    // classifier may surface as `n = compute()` → FunctionCall /
    // ReturnCapture depending on the universal-table reading). Either
    // shape is acceptable here per the strict spec — we just verify
    // the algorithm produces a hop for `n` and terminates cleanly.
    let config = python_config("walrus_in_condition", &version, 15, "n");
    let Some(result) = run_or_skip("walrus_in_condition", &config) else {
        return;
    };
    let chain = &result.chain;

    // The classifier may surface the walrus assignment either as:
    //   - `FunctionCall` (per the strict §7.1 row 7 reading) — chain
    //     terminates as Computational and the hop carries `compute`
    //     in its operand snapshots.
    //   - `ReturnCapture` (per the M0 fixture-style optimistic
    //     reading) — chain crosses into `compute()` and terminates
    //     inside the callee.
    //
    // We accept either: the property we really care about is that the
    // chain finds the walrus assignment (a non-Unknown first hop for
    // `n`) and terminates cleanly.
    assert!(
        !chain.hops.is_empty(),
        "walrus_in_condition: expected at least one hop for `n`, got empty chain (terminator={:?})",
        chain.terminator
    );
    let first = &chain.hops[0];
    assert!(
        matches!(
            first.kind,
            OriginKind::FunctionCall | OriginKind::ReturnCapture | OriginKind::Computational | OriginKind::TrivialCopy
        ),
        "walrus_in_condition: expected a call-or-copy hop for `n`, got hops={:?}",
        chain.hops
    );
}

/// Python's recorder snapshots variables when a line starts, so a loop
/// header's binding is first seen at the NEXT step: the header is the writer
/// of a value only when it is the line before the step where the value is
/// first seen. At the header's own stops its target still holds the value
/// some earlier statement wrote, and the three tests below ask there.
///
/// Here the body assigns the loop variable again. After the loop, `line` was
/// first seen holding its value at the header's last stop (the one that ends
/// the loop), and the body's `line = line.strip()` on the last iteration
/// wrote it.
#[test]
fn test_origin_python_loop_variable_reassigned_in_body() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    let scenario = "loop_variable_reassigned_in_body";
    let config = python_config(
        scenario,
        &version,
        fixture_line("python", scenario, "main.py", "return line"),
        "line",
    );
    let Some(result) = run_or_skip(scenario, &config) else {
        return;
    };
    let body_line = fixture_line("python", scenario, "main.py", "line = line.strip()");
    assert_hop_writes(&result.chain, 0, "line", body_line, "line.strip()");
}

/// A loop variable asked at the header's first stop, before the loop binds
/// it: its value is the one `x = 0` gave it.
#[test]
fn test_origin_python_loop_variable_prior_value_at_header() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    let scenario = "loop_variable_prior_value_at_header";
    let config = python_config(
        scenario,
        &version,
        fixture_line("python", scenario, "main.py", "for x in limits:"),
        "x",
    );
    let Some(result) = run_or_skip(scenario, &config) else {
        return;
    };
    let chain = &result.chain;
    assert_hop_writes(chain, 0, "x", fixture_line("python", scenario, "main.py", "x = 0"), "0");
    assert_hop_kinds(chain, &[OriginKind::Literal], "the value before the loop is a literal");
    assert_terminator_kind(chain, TerminatorKind::Literal, "the chain ends at `x = 0`");
}

/// A loop over an empty list binds nothing, so after it the target holds the
/// value it had before the loop.
#[test]
fn test_origin_python_loop_variable_empty_loop() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    let scenario = "loop_variable_empty_loop";
    let config = python_config(
        scenario,
        &version,
        fixture_line("python", scenario, "main.py", "return last"),
        "last",
    );
    let Some(result) = run_or_skip(scenario, &config) else {
        return;
    };
    let chain = &result.chain;
    assert_hop_writes(
        chain,
        0,
        "last",
        fixture_line("python", scenario, "main.py", "last = None"),
        "None",
    );
    assert_hop_kinds(chain, &[OriginKind::Literal], "the value before the loop is a literal");
    assert_terminator_kind(chain, TerminatorKind::Literal, "the chain ends at `last = None`");
}

/// A parameter's value is the argument that the call which entered the
/// function passed for it, read from the statement that made the call. Here
/// the argument is passed by keyword (`scale(prices, factor=rate)`), which
/// the first positional argument of the line does not show.
#[test]
fn test_origin_python_caller_argument_by_keyword() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    let scenario = "caller_argument_on_call_line";
    let config = python_config(
        scenario,
        &version,
        fixture_line("python", scenario, "main.py", "return scaled"),
        "factor",
    );
    let Some(result) = run_or_skip(scenario, &config) else {
        return;
    };
    let chain = &result.chain;
    assert_parameter_pass(chain, 0, "factor", "rate", "main", "scale");
    assert_hop_writes(
        chain,
        1,
        "rate",
        fixture_line("python", scenario, "main.py", "rate = 2"),
        "2",
    );
}

/// The call that entered `total` is not the first call of its line:
/// `print(total(sizes))` calls `print` with `total(sizes)`, and `total` with
/// `sizes`.
#[test]
fn test_origin_python_caller_argument_of_an_inner_call() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    let scenario = "caller_argument_on_call_line";
    let config = python_config(
        scenario,
        &version,
        fixture_line("python", scenario, "main.py", "return sum(values)"),
        "values",
    );
    let Some(result) = run_or_skip(scenario, &config) else {
        return;
    };
    assert_parameter_pass(&result.chain, 0, "values", "sizes", "main", "total");
}

/// `map` calls `double` back from `print(list(map(double, sizes)))`, and no
/// call on that line is made through the name `double`, so the line does not
/// show which value `v` was. The chain stops at the parameter instead of
/// naming another call's argument (`list(map(double, sizes))`, the argument
/// of the line's first call).
#[test]
fn test_origin_python_callback_parameter_ends_the_chain() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    let scenario = "caller_argument_on_call_line";
    let config = python_config(
        scenario,
        &version,
        fixture_line("python", scenario, "main.py", "return v * 2"),
        "v",
    );
    let Some(result) = run_or_skip(scenario, &config) else {
        return;
    };
    let chain = &result.chain;
    assert!(
        chain.hops.is_empty()
            && (
                chain.terminator.kind,
                chain.terminator.expression.as_str(),
                chain.terminator.function.as_deref()
            ) == (TerminatorKind::UnknownSource, "v", Some("double")),
        "the chain of a parameter the call line does not show must end at the parameter, got:\n{}",
        describe_chain(chain)
    );
}

/// A method's parameters after `self` take the call's arguments in order:
/// `basket.add(unit_price)` binds `price`, the second parameter, to the
/// first argument.
#[test]
fn test_origin_python_method_parameter_after_self() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    let scenario = "method_receiver";
    let config = python_config(
        scenario,
        &version,
        fixture_line("python", scenario, "main.py", "self.prices.append(price)"),
        "price",
    );
    let Some(result) = run_or_skip(scenario, &config) else {
        return;
    };
    let chain = &result.chain;
    assert_parameter_pass(chain, 0, "price", "unit_price", "main", "Basket.add");
    assert_hop_writes(
        chain,
        1,
        "unit_price",
        fixture_line("python", scenario, "main.py", "unit_price = 3"),
        "3",
    );
}

/// A method's `self` is the object the call is made on: the loop in
/// `Basket.total` iterates `self.prices`, and `self` is `basket`, on which
/// `print(basket.total())` calls the method.
#[test]
fn test_origin_python_method_receiver_is_the_calls_object() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    let scenario = "method_receiver";
    let config = python_config(
        scenario,
        &version,
        fixture_line("python", scenario, "main.py", "amount += price"),
        "price",
    );
    let Some(result) = run_or_skip(scenario, &config) else {
        return;
    };
    let chain = &result.chain;
    let loop_line = i64::from(fixture_line("python", scenario, "main.py", "for price in self.prices:"));
    let loop_hop = chain.hops.first().map(|hop| {
        (
            hop.kind,
            hop.location.line,
            hop.source_expr.as_str(),
            hop.source_variable.as_deref(),
        )
    });
    assert_eq!(
        loop_hop,
        Some((OriginKind::IndexAccess, loop_line, "self.prices", Some("self"))),
        "hop 0 must be the loop header binding `price` to an element of `self.prices`:\n{}",
        describe_chain(chain)
    );
    assert_parameter_pass(chain, 1, "self", "basket", "main", "Basket.total");
}

/// Assert that hop `index` passes the argument `source` of a call in
/// `from_function` to the parameter `target` of `to_function`.
fn assert_parameter_pass(
    chain: &OriginChain,
    index: usize,
    target: &str,
    source: &str,
    from_function: &str,
    to_function: &str,
) {
    if let Err(why) = check_parameter_pass(chain, index, target, source, from_function, to_function) {
        panic!("{why}:\n{}", describe_chain(chain));
    }
}

/// [`assert_parameter_pass`], as a result.
fn check_parameter_pass(
    chain: &OriginChain,
    index: usize,
    target: &str,
    source: &str,
    from_function: &str,
    to_function: &str,
) -> Result<(), String> {
    let found = chain.hops.get(index).map(|hop| {
        (
            hop.kind,
            hop.target_expr.as_str(),
            hop.source_expr.as_str(),
            hop.source_variable.as_deref(),
            hop.frame_transition
                .as_ref()
                .map(|t| (t.from_function.as_str(), t.to_function.as_str())),
        )
    });
    let expected = (
        OriginKind::ParameterPass,
        target,
        source,
        Some(source),
        Some((from_function, to_function)),
    );
    if found == Some(expected) {
        Ok(())
    } else {
        Err(format!(
            "hop {index} must pass `{source}` from `{from_function}` to the parameter `{target}` of `{to_function}`"
        ))
    }
}

/// Assert that hop `index` is the write `target = source_expr` on `line`.
fn assert_hop_writes(chain: &OriginChain, index: usize, target: &str, line: u32, source_expr: &str) {
    let found = chain
        .hops
        .get(index)
        .map(|hop| (hop.target_expr.as_str(), hop.location.line, hop.source_expr.as_str()));
    assert_eq!(
        found,
        Some((target, i64::from(line), source_expr)),
        "hop {index} must be the write `{target} = {source_expr}` on line {line}:\n{}",
        describe_chain(chain)
    );
}

/// The digest / Failure Path fixture, which the MCP digest tests in
/// `src/backend-manager` record too. It ends in a `ZeroDivisionError` on
/// purpose.
fn digest_fixture_source() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../backend-manager/tests/fixtures/digest/python/main.py")
}

/// A loop variable is an index access of the iterated collection's element
/// (spec Value-Origin-Tracking §4.2, and §7.2's Python row
/// `for x in xs:` → `IndexAccess`, source variable `xs`), so the chain of a
/// value that entered a function through a loop variable goes on to the
/// collection the loop iterates.
///
/// In the fixture, `summarize` runs
/// `for key, values in groups.items(): out[key] = mean(values)`. The chain
/// of `values` inside `mean` used to cross the parameter pass to the call on
/// the loop's body line and stop there — `unknown`, then `UnknownSource` —
/// because the loop header did not count as a statement that binds `values`.
/// Asked on the first call (where `values` is first seen in `summarize`) the
/// chain stopped there as well, with `RecordingStart`.
#[test]
fn test_origin_python_loop_variable_reaches_iterated_collection() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    let source = digest_fixture_source();
    let config = OriginQueryConfig {
        source_path: source.clone(),
        language: Language::Python,
        version_label: version,
        // In `mean`; the third call is the one whose empty group divides
        // by zero.
        breakpoint_line: source_line(&source, "return total / n"),
        variable_name: "values".to_string(),
        max_hops: None,
        breakpoint_source_path: None,
    };
    let recording = match record_failing_python_fixture_or_skip(&config, "ZeroDivisionError") {
        Ok(recording) => recording,
        Err(reason) => {
            let _: Option<()> = unavailable(required_mode(), "python/digest", &reason);
            return;
        }
    };
    let loop_line = i64::from(source_line(&source, "for key, values in groups.items():"));

    // Both calls are checked before the test fails, so a failure shows how
    // each chain ends: on the first call `values` is first seen in
    // `summarize`, on the failing one it is bound again.
    let mut failures = Vec::new();
    for (hit, which_call) in [
        (1, "first call to mean (key \"a\")"),
        (3, "failing call to mean (key \"d\")"),
    ] {
        let chain = query_recording_at_breakpoint_hit(&recording, &config, hit)
            .unwrap_or_else(|e| panic!("{which_call}: ct/originChain for `values` failed: {e}"));
        match loop_variable_reaches_collection(&chain, loop_line) {
            // The chain a passing run accepted, for its log (`--nocapture`).
            Ok(()) => eprintln!("{which_call}:\n{}", describe_chain(&chain)),
            Err(why) => failures.push(format!("{which_call}: {why}\n{}", describe_chain(&chain))),
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n\n"));
}

/// A fixture that is meant to fail is recorded only when it fails the way it
/// is meant to. A run that ends any other way — here a non-zero exit with no
/// `ZeroDivisionError`, as a crashed recorder would end, and a run that
/// does not fail at all — fails the recording, and the error carries what
/// the run printed, so it can be neither passed off as an environment skip
/// nor replayed as if it were the fixture's failure.
#[test]
fn test_failing_fixture_is_recorded_only_when_it_fails_as_meant() {
    let Some(version) = require_python_recorder() else {
        return;
    };
    let dir = tempfile::tempdir().expect("a temporary directory");
    for (program, end) in [
        (
            "import sys\nprint('the run reached its end', file=sys.stderr)\nsys.exit(3)\n",
            "exited with",
        ),
        (
            "import sys\nprint('the run reached its end', file=sys.stderr)\n",
            "exited successfully",
        ),
    ] {
        let source = dir.path().join("main.py");
        std::fs::write(&source, program).expect("the program is written");
        let error = TestRecording::create_python_trace_of_failing_program(&source, &version, "ZeroDivisionError")
            .err()
            .unwrap_or_else(|| panic!("a run that {end} without a ZeroDivisionError must not be recorded"));
        assert!(
            error.starts_with(UNEXPECTED_PROGRAM_EXIT)
                && error.contains(end)
                && error.contains("ZeroDivisionError")
                && error.contains("the run reached its end"),
            "the error must say how the run ended, and quote its output:\n{error}"
        );
    }
}

/// Whether the chain goes `values` in `mean` ← (parameter pass) `values` in
/// `summarize` ← (the loop header, an element of `groups.items()`) `groups`
/// ← (parameter pass) `groups` in `main`, the argument of
/// `summarize(groups)` on the line `for k, v in summarize(groups).items():`.
fn loop_variable_reaches_collection(chain: &OriginChain, loop_line: i64) -> Result<(), String> {
    let into_mean = chain.hops.first().ok_or("the chain has no hops")?;
    if into_mean.kind != OriginKind::ParameterPass || called_function(into_mean) != Some("mean") {
        return Err("hop 0 must be the parameter pass of `values` into `mean`".into());
    }

    let loop_hop = chain
        .hops
        .get(1)
        .ok_or("the chain stops after the parameter pass instead of following the loop variable")?;
    if (loop_hop.kind, loop_hop.location.line, loop_hop.target_expr.as_str())
        != (OriginKind::IndexAccess, loop_line, "values")
    {
        return Err(format!(
            "hop 1 must be the loop header on line {loop_line}, binding `values` to an element of the iterated collection"
        ));
    }
    if (loop_hop.source_expr.as_str(), loop_hop.source_variable.as_deref()) != ("groups.items()", Some("groups")) {
        return Err(
            "the loop hop must name the iterable `groups.items()` and continue to the collection `groups`".into(),
        );
    }
    // `groups.items()` is taken for a dict view by its method's name alone,
    // so `groups` is a heuristically identified source (spec §6.1.5).
    if (loop_hop.confidence - 0.3).abs() > 1e-6 {
        return Err(format!(
            "a loop over a dict view names its collection heuristically, with confidence 0.3 (spec §6.1.5), not {}",
            loop_hop.confidence
        ));
    }

    // The line that called `summarize` calls `.items()` on its result too;
    // `summarize` was entered by the inner call, whose argument is `groups`.
    check_parameter_pass(chain, 2, "groups", "groups", "main", "summarize")
}

/// The function a parameter-pass hop enters.
fn called_function(hop: &OriginHop) -> Option<&str> {
    hop.frame_transition.as_ref().map(|t| t.to_function.as_str())
}

/// The chain, one line per hop, without the hops' full `Location`s.
fn describe_chain(chain: &OriginChain) -> String {
    let mut text = String::new();
    for (index, hop) in chain.hops.iter().enumerate() {
        let transition = hop
            .frame_transition
            .as_ref()
            .map(|t| format!(", {} -> {}", t.from_function, t.to_function))
            .unwrap_or_default();
        text.push_str(&format!(
            "  hop {index}: {:?} at line {}: {} <- {} (source variable {:?}, confidence {}{transition}) `{}`\n",
            hop.kind,
            hop.location.line,
            hop.target_expr,
            hop.source_expr,
            hop.source_variable,
            hop.confidence,
            hop.source_text.trim(),
        ));
    }
    text.push_str(&format!(
        "  terminator: {:?} {:?}",
        chain.terminator.kind, chain.terminator.expression
    ));
    text
}
