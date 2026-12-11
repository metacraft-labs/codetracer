//! The tracepoint language as the usage guide describes it
//! (`docs/book/src/usage_guide/tracepoints.md`), evaluated end to end: source
//! text in, the entries a tracepoint logs out.
//!
//! Each entry is rendered as `(name, value)` by
//! [`super::scripted_session::render`]; the name is the source text of the
//! logged expression, the value e.g. `Int(7)` or `Error(<message>)`.

use codetracer_trace_types::{StepId, TypeKind};

use super::scripted_session::{
    LANG, ScriptedReplaySession, check_table, entry, evaluate, evaluate_in, int, rendered, value_of,
};
use crate::tracepoint_interpreter::TracepointInterpreter;

const EMPTY_STACK: &str = "Error(Empty stack during evaluation! Please report this!)";

#[test]
fn literals_evaluate_to_their_values() {
    check_table(&[
        ("42", "Int(42)"),
        ("0", "Int(0)"),
        ("1.25", "Float(1.25)"),
        (".25", "Float(0.25)"),
        ("12.", "Float(12)"),
        ("true", "Bool(true)"),
        ("false", "Bool(false)"),
        ("\"some text\"", "String(some text)"),
        ("\"\"", "String()"),
    ]);
}

#[test]
fn log_names_each_value_after_its_expression() {
    // The usage guide's `log("I'm in the loop", i)` example: one entry per
    // argument, each named after the argument's own source text.
    assert_eq!(
        evaluate("log(\"I'm in the loop\", a)"),
        vec![
            entry("\"I'm in the loop\"", "String(I'm in the loop)"),
            entry("a", "Int(7)"),
        ]
    );
    assert_eq!(
        evaluate("log(a + b, arr, b)"),
        vec![
            entry("a + b", "Int(10)"),
            entry("arr", "Seq[Int(10), Int(20), Int(30)]"),
            entry("b", "Int(3)"),
        ]
    );
}

#[test]
fn log_has_print_and_bulgarian_spellings() {
    for source in ["print(a)", "покажи(a)"] {
        assert_eq!(evaluate(source), vec![entry("a", "Int(7)")], "{source}");
    }
}

#[test]
fn statements_run_in_order_however_they_are_separated() {
    let a_then_b = vec![entry("a", "Int(7)"), entry("b", "Int(3)")];
    for source in [
        "log(a)\nlog(b)",
        "log(a) log(b)",
        "log(a)\n\n\nlog(b)",
        "// a comment\nlog(a) // and another\nlog(b)\n",
    ] {
        assert_eq!(evaluate(source), a_then_b, "{source:?}");
    }
}

#[test]
fn a_variable_is_read_from_the_replay_by_name() {
    let mut session = ScriptedReplaySession::standard();
    assert_eq!(
        evaluate_in(&mut session, "log(a, s)"),
        vec![entry("a", "Int(7)"), entry("s", "String(hi)")]
    );
    assert_eq!(session.loaded, vec!["a", "s"]);
    assert!(
        session.called.is_empty(),
        "a variable is not a call: {:?}",
        session.called
    );
}

#[test]
fn a_call_is_evaluated_by_the_replay_with_its_full_text() {
    let mut session = ScriptedReplaySession::standard();
    assert_eq!(
        evaluate_in(&mut session, "log(answer(), add(1, 2))"),
        vec![entry("answer()", "Int(42)"), entry("add(1, 2)", "Int(3)")]
    );
    assert_eq!(session.called, vec!["answer()", "add(1, 2)"]);
    assert!(
        session.loaded.is_empty(),
        "a call is not a variable: {:?}",
        session.loaded
    );
}

#[test]
fn if_else_runs_exactly_one_branch() {
    // The usage guide's `if`-`else` example, for i = 0..4.
    let source = "log(i)
if i % 2 == 0 {
  log(\"even\")
} else if i % 3 == 0 {
  log(\"div 3\")
} else {
  log(\"odd\")
}";
    for (i, word) in [(0, "even"), (1, "odd"), (2, "even"), (3, "div 3")] {
        let mut session = ScriptedReplaySession::standard().with_variable("i", int(i));
        assert_eq!(
            evaluate_in(&mut session, source),
            vec![
                entry("i", &format!("Int({i})")),
                entry(&format!("\"{word}\""), &format!("String({word})")),
            ],
            "i = {i}"
        );
    }
}

#[test]
fn if_else_has_bulgarian_spellings() {
    assert_eq!(
        evaluate("ако yes { log(a) } иначе { log(b) }"),
        vec![entry("a", "Int(7)")]
    );
    assert_eq!(
        evaluate("ако no { log(a) } иначе { log(b) }"),
        vec![entry("b", "Int(3)")]
    );
}

#[test]
fn an_if_without_else_runs_its_body_only_when_true() {
    assert_eq!(
        evaluate("if a > 5 { log(\"big\") }\nlog(b)"),
        vec![entry("\"big\"", "String(big)"), entry("b", "Int(3)")]
    );
    assert_eq!(
        evaluate("if a < 5 { log(\"small\") }\nlog(b)"),
        vec![entry("b", "Int(3)")]
    );
}

#[test]
fn a_block_runs_all_of_its_statements() {
    let a_then_b = vec![entry("a", "Int(7)"), entry("b", "Int(3)")];
    assert_eq!(evaluate("if yes {\n  log(a)\n  log(b)\n}"), a_then_b);
    assert_eq!(evaluate("if no { log(s) } else {\n  log(a)\n  log(b)\n}"), a_then_b);
}

#[test]
fn a_non_boolean_condition_is_an_error_that_stops_evaluation() {
    // The usage guide's "Errors" example.
    let source = "log(arr[0])
if arr[1] { // This will cause error
  log(\"banana\")
}
log(arr[2]) // This won't be evaluated";
    let if_expression = &source[source.find("if ").unwrap()..=source.find('}').unwrap()];
    assert_eq!(
        evaluate(source),
        vec![
            entry("arr[0]", "Int(10)"),
            entry(
                if_expression,
                "Error(Non-boolean value on conditional jump (probably the condition doesn't evaluate to a boolean value)!)"
            ),
        ]
    );
}

#[test]
fn indexing_is_zero_based() {
    assert_eq!(
        evaluate("log(arr[0], arr[1], arr[2], arr[b - 1])"),
        vec![
            entry("arr[0]", "Int(10)"),
            entry("arr[1]", "Int(20)"),
            entry("arr[2]", "Int(30)"),
            entry("arr[b - 1]", "Int(30)"),
        ]
    );
}

#[test]
fn an_index_outside_the_sequence_is_an_error() {
    check_table(&[
        ("arr[3]", "Error(Index 3 out of range 0..3.)"),
        ("arr[0 - 1]", "Error(Index -1 out of range 0..3.)"),
        ("empty[0]", "Error(Index 0 out of range 0..0.)"),
    ]);
}

#[test]
fn only_sequences_are_indexed_and_only_by_integers() {
    check_table(&[
        ("arr[1.0]", "Error(Trying to index with non-integer value)"),
        ("arr[s]", "Error(Trying to index with non-integer value)"),
        ("a[0]", "Error(Trying to index non-sequence value)"),
        ("sl[0]", "Error(Slices not supported currently)"),
    ]);
}

#[test]
fn a_field_is_read_by_name() {
    assert_eq!(
        evaluate("log(point.x, point.y, point)"),
        vec![
            entry("point.x", "Int(1)"),
            entry("point.y", "Int(2)"),
            entry("point", "Struct{Int(1), Int(2)}"),
        ]
    );
}

#[test]
fn a_field_that_cannot_be_read_is_an_error() {
    check_table(&[
        ("point.z", "Error(No field \"z\" for type \"Point\"!)"),
        ("a.x", "Error(Accessing field of a non-struct value!)"),
        (
            "untyped.x",
            "Error(Encountered struct without type specific info! Untyped!)",
        ),
    ]);
}

#[test]
fn an_unknown_variable_is_an_error() {
    assert_eq!(
        value_of("missing"),
        "Error(No such symbol in the current context: \"no variable missing\")"
    );
}

#[test]
fn a_failing_call_is_an_error() {
    assert_eq!(
        value_of("nothing()"),
        "Error(Call expression failed: \"cannot call nothing()\")"
    );
}

#[test]
fn an_error_stops_evaluation_of_the_rest_of_the_tracepoint() {
    // "When an error occurs, the evaluation of the tracepoint stops": the
    // entries logged before the error stay, the error is the last entry.
    for failing in [
        "log(missing)",
        "log(nothing())",
        "log(-s)",
        "log(s + 1)",
        "log(arr[3])",
        "log(arr[s])",
        "log(a[0])",
        "log(point.z)",
        "log(a.x)",
        "if a { log(b) }",
    ] {
        let entries = evaluate(&format!("log(a)\n{failing}\nlog(b)"));
        let stopped = entries.len() == 2 && entries[0] == entry("a", "Int(7)") && entries[1].1.starts_with("Error(");
        assert!(stopped, "{failing}: expected `a` then one error, got {entries:?}");
    }
}

#[test]
fn a_log_used_as_a_value_is_reported_as_an_error() {
    // `log(...)` leaves no value behind, so an expression that uses one as an
    // operand has nothing to work on. That must end the tracepoint with an
    // error entry, never take down the replay server with a panic.
    for expression in [
        "log(log(a))",
        "log(log(a) + 1)",
        "log((log(a))[0])",
        "log(!(log(a)))",
        "log((log(a)).x)",
        "if log(a) { log(b) }",
    ] {
        let entries = evaluate(&format!("{expression}\nlog(b)"));
        assert_eq!(entries.len(), 2, "{expression}: {entries:?}");
        assert_eq!(entries[0], entry("a", "Int(7)"), "{expression}");
        assert_eq!(entries[1].1, EMPTY_STACK, "{expression}");
    }
}

#[test]
fn a_syntax_error_is_reported_at_its_line_and_column() {
    let source = "log(a)\n  log(+)";
    let mut interpreter = TracepointInterpreter::new(1);
    let error = interpreter
        .register_tracepoint(0, source)
        .expect_err("a syntax error must be refused")
        .to_string();
    // `+` is the 7th character of the 2nd line.
    assert_eq!(error, "invalid syntax at line 2 column 7");

    let results = interpreter.evaluate(0, StepId(0), &mut ScriptedReplaySession::standard(), LANG);
    assert_eq!(
        rendered(&results),
        vec![entry("ERROR", "Error(invalid syntax at line 2 column 7)")]
    );
    assert_eq!(results[0].field1.typ.kind, TypeKind::Error);
    assert_eq!(results[0].field1.typ.lang_type, "TracepointCompileError");
}

#[test]
fn constructs_the_interpreter_cannot_run_are_refused_at_registration() {
    for (source, message) in [
        ("log()", "expected arg to `log`"),
        ("for (i in arr) { log(i) }", "unsupported node kind: forExpression"),
    ] {
        let error = TracepointInterpreter::new(1)
            .register_tracepoint(0, source)
            .expect_err(source)
            .to_string();
        assert_eq!(error, message, "{source}");
    }
}

#[test]
fn each_tracepoint_evaluates_its_own_source() {
    let mut interpreter = TracepointInterpreter::new(3);
    interpreter.register_tracepoint(0, "log(a)").unwrap();
    assert!(interpreter.register_tracepoint(1, "log(a b)").is_err());
    interpreter.register_tracepoint(2, "log(b + 10)").unwrap();

    let mut session = ScriptedReplaySession::standard();
    let mut evaluate_tracepoint = |index| rendered(&interpreter.evaluate(index, StepId(0), &mut session, LANG));
    assert_eq!(evaluate_tracepoint(2), vec![entry("b + 10", "Int(13)")]);
    assert_eq!(
        evaluate_tracepoint(1),
        vec![entry("ERROR", "Error(invalid syntax at line 1 column 7)")]
    );
    assert_eq!(evaluate_tracepoint(0), vec![entry("a", "Int(7)")]);
}
