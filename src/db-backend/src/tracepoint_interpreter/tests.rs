#![allow(clippy::unwrap_used)]
#![allow(clippy::expect_used)]
#![allow(clippy::panic)]

use std::{
    env,
    error::Error,
    fs::{create_dir_all, remove_dir_all},
    iter::zip,
    path::{Path, PathBuf},
    process::Command,
    sync::Arc,
};

use codetracer_trace_types::{StepId, TypeKind};

use crate::{
    ctfs_trace_reader::CTFSTraceReader,
    db::{Db, MaterializedReplaySession},
    in_memory_trace_reader::InMemoryTraceReader,
    lang::Lang,
    replay::ReplaySession,
    task::StringAndValueTuple,
    trace_reader::TraceReader,
    value::Value,
};

use super::TracepointInterpreter;

/// Evaluate tracepoint `index` of `interpreter` against the replay of an
/// empty trace. That is enough for expressions over literals, which never
/// ask the replay for a value, and needs no recorder.
fn evaluate_over_literals(interpreter: &TracepointInterpreter, index: usize) -> Vec<StringAndValueTuple> {
    let reader: Arc<dyn TraceReader> = Arc::new(InMemoryTraceReader::new(Db::new_for_test()));
    let mut replay = MaterializedReplaySession::new(reader);
    interpreter.evaluate(index, StepId(0), &mut replay, Lang::Unknown)
}

/// Compile `src` as the only tracepoint and evaluate it over literals.
fn evaluate_literal_tracepoint(src: &str) -> Vec<StringAndValueTuple> {
    let mut interpreter = TracepointInterpreter::new(1);
    interpreter
        .register_tracepoint(0, src)
        .unwrap_or_else(|e| panic!("{src:?} must compile: {e}"));
    evaluate_over_literals(&interpreter, 0)
}

/// `i64::MIN` and `-1` as integer expressions. A literal cannot carry the sign:
/// the grammar's `float` token is `[+-]?[0-9]+...`, so `-1` written after an
/// operator is read as a float, and `9223372036854775808` does not parse as an
/// `i64`. A subtraction keeps both operands integers.
const MIN: &str = "(0 - 9223372036854775807 - 1)";
const MINUS_ONE: &str = "(0 - 1)";

/// Integer arithmetic that has no `i64` result (a zero divisor, an overflow)
/// is logged as an evaluation error naming the operation: the evaluation
/// never panics, in any build profile, and never logs a wrapped number.
#[test]
fn integer_arithmetic_without_a_result_is_logged_as_an_evaluation_error() {
    let cases = [
        ("log(7 / 0)".to_string(), "7 / 0".to_string(), "division by zero: 7 / 0"),
        ("log(7 % 0)".to_string(), "7 % 0".to_string(), "division by zero: 7 % 0"),
        (
            format!("log({MIN} / {MINUS_ONE})"),
            format!("{MIN} / {MINUS_ONE}"),
            "integer overflow: -9223372036854775808 / -1 does not fit in a 64-bit signed integer",
        ),
        (
            format!("log({MIN} % {MINUS_ONE})"),
            format!("{MIN} % {MINUS_ONE}"),
            "integer overflow: -9223372036854775808 % -1 does not fit in a 64-bit signed integer",
        ),
        (
            "log(9223372036854775807 + 1)".to_string(),
            "9223372036854775807 + 1".to_string(),
            "integer overflow: 9223372036854775807 + 1 does not fit in a 64-bit signed integer",
        ),
        (
            "log(9223372036854775807 * 2)".to_string(),
            "9223372036854775807 * 2".to_string(),
            "integer overflow: 9223372036854775807 * 2 does not fit in a 64-bit signed integer",
        ),
        (
            format!("log({MIN} - 1)"),
            format!("{MIN} - 1"),
            "integer overflow: -9223372036854775808 - 1 does not fit in a 64-bit signed integer",
        ),
        (
            format!("log(-{MIN})"),
            format!("-{MIN}"),
            "integer overflow: -(-9223372036854775808) does not fit in a 64-bit signed integer",
        ),
    ];
    for (src, expression, message) in cases {
        let results = evaluate_literal_tracepoint(&src);
        assert_eq!(results.len(), 1, "{src:?} logs one result, got {results:?}");
        assert_eq!(results[0].field0, expression, "{src:?} names the failing operation");
        let value = &results[0].field1;
        assert_eq!(
            value.kind,
            TypeKind::Error,
            "{src:?} must be an evaluation error, got {value:?}"
        );
        assert_eq!(value.typ.lang_type, "TracepointEvaluationError", "{src:?}");
        assert_eq!(value.msg, message, "{src:?}");
    }
}

/// The control: the same operators, on operands that have a result, log it.
#[test]
fn integer_arithmetic_with_a_result_is_logged_as_its_value() {
    let src = format!(
        "log(7 / 2)
log((0 - 7) % 2)
log(9223372036854775806 + 1)
log({MIN} / 1)
log(9223372036854775807 % {MINUS_ONE})
log(6 * 7 - 1)"
    );
    let expected = vec![
        var("7 / 2", int_val(3)),
        var("(0 - 7) % 2", int_val(-1)),
        var("9223372036854775806 + 1", int_val(i64::MAX)),
        var(&format!("{MIN} / 1"), int_val(i64::MIN)),
        var(&format!("9223372036854775807 % {MINUS_ONE}"), int_val(0)),
        var("6 * 7 - 1", int_val(41)),
    ];
    check_equal(&evaluate_literal_tracepoint(&src), &expected);
}

/// An evaluation error ends only the tracepoint it occurs in: the same
/// interpreter goes on evaluating the others, and the failing one again.
#[test]
fn an_evaluation_error_leaves_the_interpreter_serving() {
    let mut interpreter = TracepointInterpreter::new(2);
    interpreter
        .register_tracepoint(0, "log(1 / 0)")
        .expect("compile tracepoint 0");
    interpreter
        .register_tracepoint(1, "log(6 * 7)")
        .expect("compile tracepoint 1");
    for round in 0..2 {
        let failed = evaluate_over_literals(&interpreter, 0);
        assert_eq!(failed.len(), 1, "round {round}: {failed:?}");
        assert_eq!(failed[0].field1.kind, TypeKind::Error, "round {round}: {failed:?}");
        assert_eq!(failed[0].field1.msg, "division by zero: 1 / 0", "round {round}");
        check_equal(&evaluate_over_literals(&interpreter, 1), &[var("6 * 7", int_val(42))]);
    }
}

#[test]
fn log_array() -> Result<(), Box<dyn Error>> {
    const TEST_NAME: &str = "tracepoint_interpreter::tests::log_array";
    let src = "log(arr)";

    let expected = vec![var("arr", seq_val(vec![int_val(42), int_val(-13), int_val(5)]))];
    let noir_expected = vec![var(
        "arr",
        seq_val(vec![
            noir_field(FIELD_42),
            noir_field(FIELD_MINUS_13),
            noir_field(FIELD_5),
        ]),
    )];

    gate_missing_prerequisite(
        TEST_NAME,
        check_tracepoint_evaluate(src, 3, "array", Lang::RubyDb, &expected),
    )?;
    gate_missing_prerequisite(TEST_NAME, run_noir_variant(src, 3, "array", &noir_expected))?;

    Ok(())
}

#[test]
fn array_indexing() -> Result<(), Box<dyn Error>> {
    const TEST_NAME: &str = "tracepoint_interpreter::tests::array_indexing";
    let src = "log(arr[0])
log(arr[1])
log(arr[2])";

    let expected = vec![
        var("arr[0]", int_val(42)),
        var("arr[1]", int_val(-13)),
        var("arr[2]", int_val(5)),
    ];
    let noir_expected = vec![
        var("arr[0]", noir_field(FIELD_42)),
        var("arr[1]", noir_field(FIELD_MINUS_13)),
        var("arr[2]", noir_field(FIELD_5)),
    ];

    gate_missing_prerequisite(
        TEST_NAME,
        check_tracepoint_evaluate(src, 3, "array", Lang::RubyDb, &expected),
    )?;
    gate_missing_prerequisite(TEST_NAME, run_noir_variant(src, 3, "array", &noir_expected))?;

    Ok(())
}

fn run_noir_variant(
    src: &str,
    line: usize,
    trace_name: &str,
    expected: &[StringAndValueTuple],
) -> Result<(), Box<dyn Error>> {
    check_tracepoint_evaluate(src, line, trace_name, Lang::Noir, expected)
}

// ----------------------------------------------------------------------------------------------------------------
// HELPERS
// ----------------------------------------------------------------------------------------------------------------

/// A recorder these tests need is not available on this machine: the Ruby
/// recorder is not checked out, its native extension is not built, or `nargo`
/// is not on PATH. This is an environment gap, not a result of the code under
/// test, so it goes through the crate's missing-prerequisite gate instead of
/// failing as if the interpreter were wrong. Every other recording failure
/// (the recorder crashed, or wrote a container the reader refuses) stays an
/// ordinary error and fails the test.
#[derive(Debug)]
struct MissingPrerequisite {
    what: String,
    remedy: &'static str,
}

impl std::fmt::Display for MissingPrerequisite {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "missing prerequisite: {} ({})", self.what, self.remedy)
    }
}

impl Error for MissingPrerequisite {}

fn missing(what: impl Into<String>, remedy: &'static str) -> Box<dyn Error> {
    Box::new(MissingPrerequisite {
        what: what.into(),
        remedy,
    })
}

/// Route a [`MissingPrerequisite`] through
/// [`crate::test_prerequisite::skip_or_fail_missing_prerequisite`]: a strict
/// lane (`CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING=false`) fails, any other run
/// reports the check as SKIPPED (NOT VERIFIED). Any other outcome is returned
/// unchanged.
fn gate_missing_prerequisite(test_name: &str, result: Result<(), Box<dyn Error>>) -> Result<(), Box<dyn Error>> {
    match result {
        Err(e) => match e.downcast_ref::<MissingPrerequisite>() {
            Some(m) => {
                crate::test_prerequisite::skip_or_fail_missing_prerequisite(test_name, &m.what, m.remedy);
                Ok(())
            }
            None => Err(e),
        },
        ok => ok,
    }
}

const RUBY_RECORDER_REMEDY: &str = "check out the codetracer-ruby-recorder sibling and run `just build-extension` in it, \
     or set CODETRACER_RUBY_RECORDER_PATH";
const NARGO_REMEDY: &str = "run inside the codetracer dev shell, which provides `nargo`";
fn var(name: &str, value: Value) -> StringAndValueTuple {
    StringAndValueTuple {
        field0: name.to_string(),
        field1: value,
    }
}

fn int_val(value: i64) -> Value {
    Value {
        kind: TypeKind::Int,
        i: value.to_string(),
        ..Default::default()
    }
}

// `test-programs/array/noir` declares `let arr = [42, -13, 5];` with no type
// annotation, so each element is a `Field`. The Noir recorder spells a `Field`
// as `ValueRecord::String` holding `0x` + 64 lowercase big-endian hex digits
// (under the `(TypeKind::Int, "Field")` type record), so that one field element
// has one spelling across every recorder that writes it. A negative literal is
// its residue modulo the BN254 scalar-field prime
// p = 0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001,
// i.e. -13 is p - 13.
const FIELD_42: &str = "0x000000000000000000000000000000000000000000000000000000000000002a";
const FIELD_MINUS_13: &str = "0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593effffff4";
const FIELD_5: &str = "0x0000000000000000000000000000000000000000000000000000000000000005";

fn noir_field(hex: &str) -> Value {
    assert!(
        hex.len() == 66 && hex.starts_with("0x"),
        "a Noir Field is `0x` + 64 hex digits, got {hex:?}"
    );
    str_val(hex)
}

fn str_val(value: &str) -> Value {
    Value {
        kind: TypeKind::String,
        text: value.to_string(),
        ..Default::default()
    }
}

fn seq_val(value: Vec<Value>) -> Value {
    Value {
        kind: TypeKind::Seq,
        elements: value,
        ..Default::default()
    }
}

fn check_tracepoint_evaluate(
    src: &str,
    line: usize,
    trace_name: &str,
    lang: Lang,
    expected: &[StringAndValueTuple],
) -> Result<(), Box<dyn Error>> {
    let reader: Arc<dyn TraceReader> = Arc::new(load_test_trace(trace_name, lang)?);
    check_tracepoint_evaluate_with_reader(reader, src, line, lang, expected)
}

fn check_tracepoint_evaluate_with_reader(
    reader: Arc<dyn TraceReader>,
    src: &str,
    line: usize,
    lang: Lang,
    expected: &[StringAndValueTuple],
) -> Result<(), Box<dyn Error>> {
    let mut interpreter = TracepointInterpreter::new(1);
    interpreter.register_tracepoint(0, src)?;

    let mut db_replay = MaterializedReplaySession::new(reader.clone());
    let mut saw_line = false;
    let mut last_actual: Vec<StringAndValueTuple> = Vec::new();
    for step_index in 0..reader.step_count() {
        let step_id = StepId(step_index as i64);
        let Some(step) = reader.step(step_id) else {
            continue;
        };
        let curr_line = step.line.0 as usize;
        db_replay.jump_to(step_id)?;

        if line == curr_line {
            saw_line = true;
            let actual = interpreter.evaluate(0, step_id, &mut db_replay, lang);
            if results_equal(&actual, expected) {
                return Ok(());
            }
            last_actual = actual;
        }
    }

    if saw_line {
        check_equal(&last_actual, expected);
    }

    Err(format!("No step for line {line} in DB").into())
}

fn check_equal(actuals: &[StringAndValueTuple], expecteds: &[StringAndValueTuple]) {
    assert_eq!(
        actuals.len(),
        expecteds.len(),
        "tracepoint result count mismatch\nactual: {actuals:#?}\nexpected: {expecteds:#?}"
    );

    for (actual, expected) in zip(actuals.iter(), expecteds.iter()) {
        assert_eq!(actual.field0, expected.field0);
        check_equal_values(&actual.field1, &expected.field1);
    }
}

fn results_equal(actuals: &[StringAndValueTuple], expecteds: &[StringAndValueTuple]) -> bool {
    actuals.len() == expecteds.len()
        && zip(actuals.iter(), expecteds.iter()).all(|(actual, expected)| {
            actual.field0 == expected.field0 && values_equal(&actual.field1, &expected.field1)
        })
}

fn values_equal(actual: &Value, expected: &Value) -> bool {
    if actual.kind != expected.kind {
        return false;
    }

    match actual.kind {
        TypeKind::Int => expected.i == actual.i,
        TypeKind::String => expected.text == actual.text,
        TypeKind::Seq => {
            actual.elements.len() == expected.elements.len()
                && zip(actual.elements.iter(), expected.elements.iter()).all(|(v1, v2)| values_equal(v1, v2))
        }
        _ => true,
    }
}

fn check_equal_values(actual: &Value, expected: &Value) {
    assert_eq!(actual.kind, expected.kind);

    match actual.kind {
        TypeKind::Int => assert_eq!(expected.i, actual.i),
        TypeKind::String => assert_eq!(expected.text, actual.text),
        TypeKind::Seq => {
            assert_eq!(actual.elements.len(), expected.elements.len());
            for (v1, v2) in zip(actual.elements.iter(), expected.elements.iter()) {
                check_equal_values(v1, v2);
            }
        }

        _ => {}
    }
}

/// Open the CTFS materialized trace recorded under `path` and return its
/// reader. Materialized traces are CTFS-only.
///
/// Panics with a clear regeneration instruction when the recorder did not
/// produce a `.ct` container, so the failure is loud (per the
/// CTFS-only migration directive — silent fallbacks are forbidden).
fn load_reader_for_trace(path: &Path) -> Result<CTFSTraceReader, Box<dyn Error>> {
    let ct_path = std::fs::read_dir(path)?
        .filter_map(|e| e.ok())
        .map(|e| e.path())
        .find(|p| p.is_file() && p.extension().is_some_and(|ext| ext == "ct"));

    if let Some(ct_path) = ct_path {
        return CTFSTraceReader::open(&ct_path)
            .map_err(|e| format!("CTFS open failed for {}: {e}", ct_path.display()).into());
    }

    Err(format!("no *.ct CTFS container found in {}", path.display()).into())
}

fn lang_to_string(lang: Lang) -> Result<String, Box<dyn Error>> {
    match lang {
        Lang::RubyDb => Ok("ruby".to_string()),
        Lang::Noir => Ok("noir".to_string()),
        // The fixture DIRECTORY is still called `rust(wasm)` -- it holds a
        // Rust program recorded as a wasm module.  The `Lang` that names it is
        // `Rust` since LRS-5's second deletion round deleted `RustWasm`; the
        // wasm-ness is the recording's, not the language's, and this map is
        // only choosing a directory.
        Lang::Rust => Ok("rust(wasm)".to_string()),
        _ => Err("Unsupported language".into()),
    }
}

fn find_ruby_recorder() -> Option<PathBuf> {
    if let Ok(path) = env::var("CODETRACER_RUBY_RECORDER_PATH") {
        let p = PathBuf::from(&path);
        if p.exists() {
            return Some(p);
        }
    }
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    // Native Ruby recorder (CTFS-only). The legacy pure-Ruby recorder is
    // no longer auto-detected because it cannot produce `.ct` containers.
    let locations = [
        "../../../codetracer-ruby-recorder/gems/codetracer-ruby-recorder/bin/codetracer-ruby-recorder",
        "../../libs/codetracer-ruby-recorder/gems/codetracer-ruby-recorder/bin/codetracer-ruby-recorder",
    ];
    for loc in locations {
        let path = manifest_dir.join(loc);
        if path.exists() {
            return Some(path.canonicalize().unwrap_or(path));
        }
    }
    None
}

fn record_ruby_trace(program_dir: &Path, target_dir: &Path) -> Result<(), Box<dyn Error>> {
    let recorder = match find_ruby_recorder() {
        Some(r) => r,
        None => return Err(missing("the Ruby recorder is not found", RUBY_RECORDER_REMEDY)),
    };
    let main_path = program_dir.join("main.rb");
    // The native Ruby recorder always writes a `.ct` CTFS container.
    let result = Command::new("ruby")
        .args([
            recorder.to_str().unwrap(),
            "--out-dir",
            target_dir.to_str().unwrap(),
            main_path.to_str().unwrap(),
        ])
        .env("CODETRACER_TRACE_FORMAT", "ctfs")
        .output()
        .unwrap();

    // The recorder prints this, and exits non-zero, exactly when its native
    // extension cannot be loaded (typically: it was never built).
    let stderr = String::from_utf8_lossy(&result.stderr);
    if !result.status.success() && stderr.contains("native tracer unavailable") {
        return Err(missing(
            format!(
                "the Ruby recorder's native extension cannot be loaded ({})",
                stderr.trim()
            ),
            RUBY_RECORDER_REMEDY,
        ));
    }

    if !result.status.success() {
        return Err(format!(
            "Recording trace failed!\n    stderr: {:?},\n    stdout: {:?}",
            stderr,
            String::from_utf8_lossy(&result.stdout)
        )
        .into());
    }
    Ok(())
}

fn record_noir_trace(program_dir: &Path, target_dir: &Path) -> Result<(), Box<dyn Error>> {
    let result = match Command::new("nargo")
        .args(["trace", "--out-dir", target_dir.to_str().unwrap()])
        .current_dir(program_dir)
        .output()
    {
        Ok(result) => result,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Err(missing("`nargo` is not on PATH", NARGO_REMEDY));
        }
        Err(e) => return Err(format!("cannot run `nargo`: {e}").into()),
    };

    if !result.status.success() {
        return Err(format!("Recording trace failed!\n{:#?}.", result).into());
    }
    Ok(())
}

fn record_rust_wasm_trace(_program_dir: &Path, _target_dir: &Path) {
    todo!()
}

fn record_trace(program_dir: &Path, target_dir: &Path, lang: Lang) -> Result<(), Box<dyn Error>> {
    match lang {
        Lang::RubyDb => record_ruby_trace(program_dir, target_dir)?,
        Lang::Noir => record_noir_trace(program_dir, target_dir)?,
        Lang::Rust => record_rust_wasm_trace(program_dir, target_dir),
        _ => return Err("Unsupported language".into()),
    }

    Ok(())
}

/// Load (or record) a test trace for the given program and language.
///
/// Each invocation records into a per-process **and per-thread** temporary
/// directory under `test-traces/`.  Two layers of isolation are needed:
///
/// * **PID** — `cargo nextest` runs each test in its own process and the
///   in-process `Mutex`/`Once` guards cannot synchronize across processes,
///   so two tests sharing a trace name would stomp on each other's output.
/// * **Thread name** — under plain `cargo test --lib`, multiple tests run
///   concurrently as threads of a single process.  The PID is therefore the
///   same for both `log_array` and `array_indexing`, and they race on the
///   shared `array/noir` trace directory (one test's `remove_dir_all` would
///   delete another test's `noir.ct`, producing the misleading
///   "meta.json not found" CTFS error).  Including the thread name
///   (cargo names each test thread after the test fn, e.g.
///   `tracepoint_interpreter::tests::log_array`) gives every test a unique
///   path even when they share a process.
fn load_test_trace(name: &str, lang: Lang) -> Result<CTFSTraceReader, Box<dyn Error>> {
    let trace_dir = record_test_trace(name, lang)?;
    load_reader_for_trace(&trace_dir)
}

/// Shared trace-recording step used by `load_test_trace`.
fn record_test_trace(name: &str, lang: Lang) -> Result<PathBuf, Box<dyn Error>> {
    let cwd = env::current_dir()?;

    let lang_string = lang_to_string(lang)?;
    let program_dir = cwd.join("test-programs").join(name).join(&lang_string);
    if !program_dir.exists() {
        return Err("Can't find test programs. Please run 'cargo test' in src/db-backend.".into());
    }

    let pid = std::process::id();
    // Thread names contain `::` separators which would create accidental
    // subdirectories on disk — flatten them to a single identifier so the
    // trace_dir stays a single leaf path component.
    let thread_id = std::thread::current()
        .name()
        .map(|n| n.replace("::", "__"))
        .unwrap_or_else(|| format!("thread-{:?}", std::thread::current().id()));
    let trace_dir = cwd
        .join("test-traces")
        .join(format!("pid-{pid}-{thread_id}"))
        .join(name)
        .join(&lang_string);

    if trace_dir.exists() {
        remove_dir_all(&trace_dir)?;
    }
    create_dir_all(&trace_dir)?;
    record_trace(&program_dir, &trace_dir, lang)?;
    Ok(trace_dir)
}
