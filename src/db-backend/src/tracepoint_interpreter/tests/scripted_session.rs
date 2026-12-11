//! A scripted [`ReplaySession`] for evaluating tracepoints without a recording,
//! and the helpers the language and operator tests share.
//!
//! The interpreter reads program state through exactly two `ReplaySession`
//! methods: `load_value` for a variable and `evaluate_call_expression` for a
//! call. A session that answers those two from a table is therefore enough to
//! drive every instruction of the tracepoint VM. Every other method panics: the
//! interpreter has no business moving the replay or touching breakpoints while
//! it evaluates a tracepoint, and a test should say so loudly if it starts to.

use std::collections::HashMap;
use std::error::Error;

use codetracer_trace_types::{FieldTypeRecord, StepId, TypeId, TypeKind, TypeRecord, TypeSpecificInfo};
use num_bigint::BigInt;

use crate::db::DbRecordEvent;
use crate::expr_loader::ExprLoader;
use crate::lang::Lang;
use crate::replay::ReplaySession;
use crate::task::{
    Action, Breakpoint, CallLine, CtLoadLocalsArguments, Events, HistoryResultWithRecord, LoadHistoryArg, Location,
    ProgramEvent, StringAndValueTuple, VariableWithRecord,
};
use crate::tracepoint_interpreter::TracepointInterpreter;
use crate::value::{Value, ValueRecordWithType};

/// The language passed to `evaluate`; the interpreter only forwards it.
pub(super) const LANG: Lang = Lang::Rust;

/// Answers `load_value` and `evaluate_call_expression` from tables and records
/// what the interpreter asked for.
#[derive(Debug, Default)]
pub(super) struct ScriptedReplaySession {
    variables: HashMap<String, ValueRecordWithType>,
    calls: HashMap<String, ValueRecordWithType>,
    /// Every variable name passed to `load_value`, in order.
    pub(super) loaded: Vec<String>,
    /// Every call expression passed to `evaluate_call_expression`, in order.
    pub(super) called: Vec<String>,
}

impl ScriptedReplaySession {
    /// The variables and calls the tests use unless they need others:
    ///
    /// | name | value |
    /// | --- | --- |
    /// | `a`, `b`, `zero`, `minus_two` | Int 7, 3, 0, -2 |
    /// | `x`, `half` | Float 2.5, 0.5 |
    /// | `big`, `big7`, `neg_big` | BigInt 10^20, 7, -10^20 |
    /// | `s` | String "hi" |
    /// | `yes`, `no` | Bool true, false |
    /// | `arr`, `empty` | Seq [10, 20, 30], [] |
    /// | `sl` | slice [1, 2] |
    /// | `point` | Struct `Point { x: 1, y: 2 }` |
    /// | `untyped` | a Struct whose type carries no field list |
    /// | `answer()`, `add(1, 2)` | Int 42, Int 3 |
    pub(super) fn standard() -> Self {
        let mut session = Self::default()
            .with_variable("a", int(7))
            .with_variable("b", int(3))
            .with_variable("zero", int(0))
            .with_variable("minus_two", int(-2))
            .with_variable("x", float(2.5))
            .with_variable("half", float(0.5))
            .with_variable("big", big_int("100000000000000000000"))
            .with_variable("big7", big_int("7"))
            .with_variable("neg_big", big_int("-100000000000000000000"))
            .with_variable("s", string("hi"))
            .with_variable("yes", boolean(true))
            .with_variable("no", boolean(false))
            .with_variable("arr", sequence(vec![int(10), int(20), int(30)]))
            .with_variable("empty", sequence(vec![]))
            .with_variable("sl", slice(vec![int(1), int(2)]))
            .with_variable("point", structure("Point", &[("x", int(1)), ("y", int(2))]))
            .with_variable(
                "untyped",
                ValueRecordWithType::Struct {
                    field_values: vec![int(1)],
                    typ: type_record(TypeKind::Struct, "Untyped"),
                },
            );
        session.calls.insert("answer()".to_string(), int(42));
        session.calls.insert("add(1, 2)".to_string(), int(3));
        session
    }

    pub(super) fn with_variable(mut self, name: &str, value: ValueRecordWithType) -> Self {
        self.variables.insert(name.to_string(), value);
        self
    }
}

fn not_called(method: &str) -> ! {
    panic!("the tracepoint interpreter must not call ReplaySession::{method} while it evaluates")
}

impl ReplaySession for ScriptedReplaySession {
    fn load_location(&mut self, _expr_loader: &mut ExprLoader) -> Result<Location, Box<dyn Error>> {
        not_called("load_location")
    }
    fn run_to_entry(&mut self) -> Result<(), Box<dyn Error>> {
        not_called("run_to_entry")
    }
    fn load_events(&mut self) -> Result<Events, Box<dyn Error>> {
        not_called("load_events")
    }
    fn step(&mut self, _action: Action, _forward: bool) -> Result<bool, Box<dyn Error>> {
        not_called("step")
    }
    fn load_locals(&mut self, _arg: CtLoadLocalsArguments) -> Result<Vec<VariableWithRecord>, Box<dyn Error>> {
        not_called("load_locals")
    }
    fn load_value(
        &mut self,
        expression: &str,
        _depth_limit: Option<usize>,
        _lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        self.loaded.push(expression.to_string());
        self.variables
            .get(expression)
            .cloned()
            .ok_or_else(|| format!("no variable {expression}").into())
    }
    fn load_return_value(
        &mut self,
        _depth_limit: Option<usize>,
        _lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        not_called("load_return_value")
    }
    fn load_step_events(&mut self, _step_id: StepId, _exact: bool) -> Vec<DbRecordEvent> {
        not_called("load_step_events")
    }
    fn load_callstack(&mut self) -> Result<Vec<CallLine>, Box<dyn Error>> {
        not_called("load_callstack")
    }
    fn load_history(&mut self, _arg: &LoadHistoryArg) -> Result<(Vec<HistoryResultWithRecord>, i64), Box<dyn Error>> {
        not_called("load_history")
    }
    fn add_breakpoint(
        &mut self,
        _path: &str,
        _line: i64,
        _column: Option<i64>,
        _condition: Option<String>,
    ) -> Result<Breakpoint, Box<dyn Error>> {
        not_called("add_breakpoint")
    }
    fn delete_breakpoint(&mut self, _breakpoint: &Breakpoint) -> Result<bool, Box<dyn Error>> {
        not_called("delete_breakpoint")
    }
    fn delete_breakpoints(&mut self) -> Result<bool, Box<dyn Error>> {
        not_called("delete_breakpoints")
    }
    fn toggle_breakpoint(&mut self, _breakpoint: &Breakpoint) -> Result<Breakpoint, Box<dyn Error>> {
        not_called("toggle_breakpoint")
    }
    fn enable_breakpoints(&mut self) -> Result<(), Box<dyn Error>> {
        not_called("enable_breakpoints")
    }
    fn disable_breakpoints(&mut self) -> Result<(), Box<dyn Error>> {
        not_called("disable_breakpoints")
    }
    fn jump_to(&mut self, _step_id: StepId) -> Result<bool, Box<dyn Error>> {
        not_called("jump_to")
    }
    fn jump_to_call(&mut self, _location: &Location) -> Result<Location, Box<dyn Error>> {
        not_called("jump_to_call")
    }
    fn event_jump(&mut self, _event: &ProgramEvent) -> Result<bool, Box<dyn Error>> {
        not_called("event_jump")
    }
    fn callstack_jump(&mut self, _depth: usize) -> Result<(), Box<dyn Error>> {
        not_called("callstack_jump")
    }
    fn location_jump(&mut self, _location: &Location) -> Result<(), Box<dyn Error>> {
        not_called("location_jump")
    }
    fn tracepoint_jump(&mut self, _event: &ProgramEvent) -> Result<(), Box<dyn Error>> {
        not_called("tracepoint_jump")
    }
    fn evaluate_call_expression(
        &mut self,
        call_expression: &str,
        _lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        self.called.push(call_expression.to_string());
        self.calls
            .get(call_expression)
            .cloned()
            .ok_or_else(|| format!("cannot call {call_expression}").into())
    }
    fn current_step_id(&mut self) -> StepId {
        StepId(0)
    }
    fn as_any_mut(&mut self) -> &mut dyn std::any::Any {
        self
    }
}

// ----------------------------------------------------------------------------
// Values
// ----------------------------------------------------------------------------

pub(super) fn type_record(kind: TypeKind, lang_type: &str) -> TypeRecord {
    TypeRecord {
        kind,
        lang_type: lang_type.to_string(),
        specific_info: TypeSpecificInfo::None,
    }
}

pub(super) fn int(i: i64) -> ValueRecordWithType {
    ValueRecordWithType::Int {
        i,
        typ: type_record(TypeKind::Int, "i64"),
    }
}

pub(super) fn float(f: f64) -> ValueRecordWithType {
    ValueRecordWithType::Float {
        f,
        typ: type_record(TypeKind::Float, "f64"),
    }
}

pub(super) fn boolean(b: bool) -> ValueRecordWithType {
    ValueRecordWithType::Bool {
        b,
        typ: type_record(TypeKind::Bool, "bool"),
    }
}

pub(super) fn string(text: &str) -> ValueRecordWithType {
    ValueRecordWithType::String {
        text: text.to_string(),
        typ: type_record(TypeKind::String, "String"),
    }
}

/// An integer too wide for `i64` as a recorder writes it: big-endian magnitude
/// bytes and a sign. `decimal` may start with `-`.
pub(super) fn big_int(decimal: &str) -> ValueRecordWithType {
    let value: BigInt = decimal.parse().expect("a decimal integer");
    let (sign, b) = value.to_bytes_be();
    ValueRecordWithType::BigInt {
        b,
        negative: sign == num_bigint::Sign::Minus,
        typ: type_record(TypeKind::Int, "u128"),
    }
}

pub(super) fn sequence(elements: Vec<ValueRecordWithType>) -> ValueRecordWithType {
    ValueRecordWithType::Sequence {
        len: None,
        elements,
        is_slice: false,
        typ: type_record(TypeKind::Seq, "Vec<i64>"),
    }
}

pub(super) fn slice(elements: Vec<ValueRecordWithType>) -> ValueRecordWithType {
    ValueRecordWithType::Sequence {
        len: None,
        elements,
        is_slice: true,
        typ: type_record(TypeKind::Slice, "&[i64]"),
    }
}

pub(super) fn structure(lang_type: &str, fields: &[(&str, ValueRecordWithType)]) -> ValueRecordWithType {
    ValueRecordWithType::Struct {
        field_values: fields.iter().map(|(_, value)| value.clone()).collect(),
        typ: TypeRecord {
            kind: TypeKind::Struct,
            lang_type: lang_type.to_string(),
            specific_info: TypeSpecificInfo::Struct {
                fields: fields
                    .iter()
                    .map(|(name, _)| FieldTypeRecord {
                        name: (*name).to_string(),
                        type_id: TypeId(0),
                    })
                    .collect(),
            },
        },
    }
}

// ----------------------------------------------------------------------------
// Evaluation
// ----------------------------------------------------------------------------

/// One tracepoint output entry, rendered for comparison: the entry's name (the
/// source text of the logged expression) and its value (see [`render`]).
pub(super) type Entry = (String, String);

/// Compile `source` as tracepoint 0, panicking with the compile error if it
/// does not compile.
pub(super) fn compile(source: &str) -> TracepointInterpreter {
    let mut interpreter = TracepointInterpreter::new(1);
    if let Err(error) = interpreter.register_tracepoint(0, source) {
        panic!("tracepoint {source:?} must compile, got: {error}");
    }
    interpreter
}

/// Evaluate `source` against [`ScriptedReplaySession::standard`].
pub(super) fn evaluate(source: &str) -> Vec<Entry> {
    evaluate_in(&mut ScriptedReplaySession::standard(), source)
}

/// Evaluate `source` against `session`.
pub(super) fn evaluate_in(session: &mut ScriptedReplaySession, source: &str) -> Vec<Entry> {
    rendered(&compile(source).evaluate(0, StepId(0), session, LANG))
}

pub(super) fn rendered(results: &[StringAndValueTuple]) -> Vec<Entry> {
    results
        .iter()
        .map(|result| (result.field0.clone(), render(&result.field1)))
        .collect()
}

/// `name` paired with `value`, for building expected entries.
pub(super) fn entry(name: &str, value: &str) -> Entry {
    (name.to_string(), value.to_string())
}

/// The rendering of the value `log(expression)` produces, asserting that it is
/// the only entry and that it is named after `expression`.
pub(super) fn value_of(expression: &str) -> String {
    let entries = evaluate(&format!("log({expression})"));
    match entries.as_slice() {
        [(name, value)] if name == expression => value.clone(),
        _ => panic!("log({expression}) should log one entry named {expression:?}, got {entries:?}"),
    }
}

/// A short, exact rendering of a tracepoint value: `Int(7)`, `Float(2.5)`,
/// `Bool(true)`, `String(hi)`, `Seq[Int(1), Int(2)]`, `Struct{Int(1)}` or
/// `Error(<message>)`. Numbers are rendered as the value carries them, so a
/// Float is `Float(5)` when its text is `5`.
pub(super) fn render(value: &Value) -> String {
    let elements = || value.elements.iter().map(render).collect::<Vec<_>>().join(", ");
    match value.kind {
        TypeKind::Int => format!("Int({})", value.i),
        TypeKind::Float => format!("Float({})", value.f),
        TypeKind::Bool => format!("Bool({})", value.b),
        TypeKind::String => format!("String({})", value.text),
        TypeKind::Seq => format!("Seq[{}]", elements()),
        TypeKind::Struct => format!("Struct{{{}}}", elements()),
        TypeKind::Error => format!("Error({})", value.msg),
        other => format!("{other:?}"),
    }
}

/// Evaluate every `(expression, expected rendering)` row with [`value_of`] and
/// fail once, listing every row that differs.
pub(super) fn check_table(rows: &[(&str, &str)]) {
    let mismatches: Vec<String> = rows
        .iter()
        .filter_map(|(expression, expected)| {
            let actual = value_of(expression);
            (actual != *expected).then(|| format!("  log({expression}) = {actual}, expected {expected}"))
        })
        .collect();
    assert!(mismatches.is_empty(), "wrong values:\n{}", mismatches.join("\n"));
}
