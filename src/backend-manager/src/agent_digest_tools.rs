//! The agent digest tools: `get_recording_digest` and `get_failure_path`.
//!
//! Both are fixed Python programs over the trace query API
//! (`codetracer.digest`, `codetracer.failure_path`), run through the same
//! confined script executor and daemon session as `exec_script`.  The caller
//! supplies arguments, never code: this module validates them, then embeds
//! them in the program as one JSON string literal, so no argument can change
//! what the program does.
//!
//! The formats, the size budget and the ranking rules are specified in
//! codetracer-pm `spec/Agent-Tooling/Recording-Digests-and-Failure-Path.md`.

use serde_json::{Value, json};

/// Smallest, default and largest `budget_tokens` (spec §2.3).
pub const MIN_BUDGET: u64 = 200;
pub const DEFAULT_BUDGET: u64 = 1500;
pub const MAX_BUDGET: u64 = 8000;

/// `max_hops` bounds for `get_failure_path` (spec §3.4).
pub const DEFAULT_MAX_HOPS: u64 = 12;
pub const MAX_MAX_HOPS: u64 = 40;

/// Longest `question` accepted (spec §2.5).
pub const MAX_QUESTION_CHARS: usize = 2000;

/// How long either program may run.  Building a digest issues a handful of
/// queries; a large DB trace's first calltrace load dominates.
pub const SCRIPT_TIMEOUT_SECONDS: u64 = 300;

const TRACE_PATH_DESCRIPTION: &str =
    "Path to a `.ct` trace folder, or an observability dive-in URL (as for `exec_script`).";

const BUDGET_DESCRIPTION: &str = "Most tokens the answer may use (estimated as characters / 4), 200 to 8000, default 1500. The answer never exceeds it; a value outside the range is refused.";

/// Returns the JSON schema for the `get_recording_digest` tool.
pub fn get_recording_digest_tool() -> Value {
    json!({
        "name": "get_recording_digest",
        "description": "Summarise a recording in a token budget you choose: how it ended (exit, error, last stderr), where it failed (file, line, function, stack, locals), what ran (call tree with repeated calls collapsed, most-called functions with sample arguments), what it printed, and a focus on a function, line or variable. Sections are ranked by your question, so the parts that answer it come first; what did not fit is listed under `next:` with the call that shows it. Every fact names its file:line and, where known, its moment (ticks) for `exec_script`'s trace.goto_ticks(). Use it as your first call on a recording.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "trace_path": {"type": "string", "description": TRACE_PATH_DESCRIPTION},
                "question": {
                    "type": "string",
                    "description": "Your question in your own words (at most 2000 characters), e.g. \"why does the total come out negative?\". It decides which sections lead, and a function name or file:line in it becomes the focus.",
                },
                "focus": {
                    "type": "string",
                    "description": "Optional explicit focus: `function:<name>` (its calls, arguments and returns), `line:<file>:<line>` (the values seen each time the line ran) or `variable:<name>` (its values as a call argument and at the failure).",
                },
                "budget_tokens": {
                    "type": "integer", "minimum": MIN_BUDGET, "maximum": MAX_BUDGET,
                    "default": DEFAULT_BUDGET, "description": BUDGET_DESCRIPTION,
                },
                "format": {
                    "type": "string", "enum": ["text", "json"], "default": "text",
                    "description": "`text` to read, `json` to parse (sections, omitted, next).",
                },
            },
            "required": ["trace_path"],
        }
    })
}

/// Returns the JSON schema for the `get_failure_path` tool.
pub fn get_failure_path_tool() -> Value {
    json!({
        "name": "get_failure_path",
        "description": "Trace a failure back to its cause. From a symptom — the recording's error (exception, panic, failed assertion; the default), a wrong value of a variable at a line, or a wrong line of output — returns the backward chain: the symptom, where each value it depends on came from (data hops, from value origin), the branch or loop conditions that led execution there with their values (control hops), the callers (call hops), and where each chain ends (root hops: a literal, a computation, a parameter at the recording boundary, or an outside read). Ends with `root candidates`: the hops to check first, most likely first. It is evidence to check, not a verdict.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "trace_path": {"type": "string", "description": TRACE_PATH_DESCRIPTION},
                "symptom": {
                    "type": "object",
                    "description": "Where to start. {\"kind\": \"error\", \"index\": 0} — the recording's first (or index-th) failure signal; {\"kind\": \"value\", \"path\": \"stats.py\", \"line\": 14, \"variable\": \"n\", \"hit\": 1} — the variable's value the hit-th time the line runs; {\"kind\": \"output\", \"text\": \"total: -3\"} — the first output write containing the text. Default {\"kind\": \"error\"}.",
                    "properties": {
                        "kind": {"type": "string", "enum": ["error", "value", "output"]},
                        "index": {"type": "integer", "minimum": 0},
                        "path": {"type": "string"},
                        "line": {"type": "integer", "minimum": 1},
                        "variable": {"type": "string"},
                        "hit": {"type": "integer", "minimum": 1},
                        "text": {"type": "string"},
                    },
                    "required": ["kind"],
                },
                "max_hops": {
                    "type": "integer", "minimum": 1, "maximum": MAX_MAX_HOPS,
                    "default": DEFAULT_MAX_HOPS,
                    "description": "Most hops in the answer, 1 to 40, default 12.",
                },
                "budget_tokens": {
                    "type": "integer", "minimum": MIN_BUDGET, "maximum": MAX_BUDGET,
                    "default": DEFAULT_BUDGET, "description": BUDGET_DESCRIPTION,
                },
                "format": {
                    "type": "string", "enum": ["text", "json"], "default": "text",
                    "description": "`text` to read, `json` to parse.",
                },
            },
            "required": ["trace_path"],
        }
    })
}

fn integer_in(args: &Value, field: &str, default: u64, min: u64, max: u64) -> Result<u64, String> {
    match args.get(field) {
        None | Some(Value::Null) => Ok(default),
        Some(v) => match v.as_u64() {
            Some(n) if (min..=max).contains(&n) => Ok(n),
            _ => Err(format!(
                "{field} must be an integer between {min} and {max}, got {v}"
            )),
        },
    }
}

fn optional_string<'a>(args: &'a Value, field: &str) -> Result<Option<&'a str>, String> {
    match args.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.as_str())),
        Some(v) => Err(format!("{field} must be a string, got {v}")),
    }
}

fn format_arg(args: &Value) -> Result<&'static str, String> {
    match optional_string(args, "format")? {
        None | Some("text") => Ok("text"),
        Some("json") => Ok("json"),
        Some(other) => Err(format!(
            "format must be \"text\" or \"json\", got {other:?}"
        )),
    }
}

/// Is `focus` one of `function:<name>`, `line:<file>:<line>`, `variable:<name>`?
fn check_focus(focus: &str) -> Result<(), String> {
    let bad = || {
        format!(
            "focus must be function:<name>, line:<file>:<line> or variable:<name>, got {focus:?}"
        )
    };
    let (kind, target) = focus.split_once(':').ok_or_else(bad)?;
    if target.is_empty() {
        return Err(bad());
    }
    match kind {
        "function" | "variable" => Ok(()),
        "line" => match target.rsplit_once(':') {
            Some((file, line)) if !file.is_empty() && line.parse::<u32>().is_ok() => Ok(()),
            _ => Err(bad()),
        },
        _ => Err(bad()),
    }
}

/// Validates `get_recording_digest`'s arguments and returns the program's
/// own argument object (everything but `trace_path`).
pub fn digest_arguments(args: &Value) -> Result<Value, String> {
    let question = optional_string(args, "question")?;
    if let Some(q) = question
        && q.chars().count() > MAX_QUESTION_CHARS
    {
        return Err(format!(
            "question must be at most {MAX_QUESTION_CHARS} characters, got {}",
            q.chars().count()
        ));
    }
    let focus = optional_string(args, "focus")?;
    if let Some(f) = focus {
        check_focus(f)?;
    }
    let budget = integer_in(
        args,
        "budget_tokens",
        DEFAULT_BUDGET,
        MIN_BUDGET,
        MAX_BUDGET,
    )?;
    Ok(json!({
        "question": question,
        "focus": focus,
        "budget_tokens": budget,
        "format": format_arg(args)?,
    }))
}

/// Validates `get_failure_path`'s arguments and returns the program's own
/// argument object.
pub fn failure_path_arguments(args: &Value) -> Result<Value, String> {
    let symptom = match args.get("symptom") {
        None | Some(Value::Null) => json!({"kind": "error"}),
        Some(s @ Value::Object(map)) => {
            match map.get("kind").and_then(Value::as_str) {
                Some("error") => {}
                Some("value") => {
                    let ok = map
                        .get("path")
                        .and_then(Value::as_str)
                        .is_some_and(|p| !p.is_empty())
                        && map
                            .get("line")
                            .and_then(Value::as_u64)
                            .is_some_and(|l| l >= 1)
                        && map
                            .get("variable")
                            .and_then(Value::as_str)
                            .is_some_and(|v| !v.is_empty());
                    if !ok {
                        return Err(
                            "a value symptom needs path (string), line (integer >= 1) and variable (string)"
                                .to_string(),
                        );
                    }
                }
                Some("output") => {
                    if map
                        .get("text")
                        .and_then(Value::as_str)
                        .is_none_or(|t| t.is_empty())
                    {
                        return Err("an output symptom needs text (a non-empty string)".to_string());
                    }
                }
                _ => {
                    return Err(
                        "symptom.kind must be \"error\", \"value\" or \"output\"".to_string()
                    );
                }
            }
            s.clone()
        }
        Some(other) => return Err(format!("symptom must be an object, got {other}")),
    };
    let max_hops = integer_in(args, "max_hops", DEFAULT_MAX_HOPS, 1, MAX_MAX_HOPS)?;
    let budget = integer_in(
        args,
        "budget_tokens",
        DEFAULT_BUDGET,
        MIN_BUDGET,
        MAX_BUDGET,
    )?;
    Ok(json!({
        "symptom": symptom,
        "max_hops": max_hops,
        "budget_tokens": budget,
        "format": format_arg(args)?,
    }))
}

/// The Python program for `get_recording_digest`.  `program_args` is
/// embedded as a JSON string literal (valid Python string syntax) and
/// decoded with `json.loads`, so it is data whatever it contains.
pub fn digest_script(program_args: &Value) -> String {
    let literal = serde_json::to_string(&program_args.to_string()).expect("a JSON string");
    format!(
        r#"import json, sys
from codetracer.digest import digest
from codetracer.exceptions import TraceError
_a = json.loads({literal})
try:
    _d = digest(trace, question=_a["question"], focus=_a["focus"],
                budget_tokens=_a["budget_tokens"], fmt=_a["format"])
except (ValueError, TraceError) as _e:
    sys.exit(f"get_recording_digest: {{_e}}")
# The answer is exactly the digest: its size is what the budget measured.
sys.stdout.write(_d.text if _a["format"] == "text" else _d.to_json())
"#
    )
}

/// The Python program for `get_failure_path`.
pub fn failure_path_script(program_args: &Value) -> String {
    let literal = serde_json::to_string(&program_args.to_string()).expect("a JSON string");
    format!(
        r#"import json, sys
from codetracer.failure_path import failure_path
from codetracer.exceptions import TraceError
_a = json.loads({literal})
try:
    _p = failure_path(trace, symptom=_a["symptom"], max_hops=_a["max_hops"],
                      budget_tokens=_a["budget_tokens"])
except (ValueError, TraceError) as _e:
    sys.exit(f"get_failure_path: {{_e}}")
sys.stdout.write(_p.text if _a["format"] == "text" else _p.to_json())
"#
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn digest_defaults_and_ranges() {
        let a = digest_arguments(&json!({"trace_path": "/t"})).unwrap();
        assert_eq!(a["budget_tokens"], 1500);
        assert_eq!(a["format"], "text");
        assert!(a["question"].is_null() && a["focus"].is_null());
        for bad in [
            json!(199),
            json!(8001),
            json!(-1),
            json!("1500"),
            json!(1500.5),
        ] {
            let err = digest_arguments(&json!({"budget_tokens": bad})).unwrap_err();
            assert!(err.contains("between 200 and 8000"), "{err}");
        }
        assert!(digest_arguments(&json!({"budget_tokens": 200})).is_ok());
        assert!(digest_arguments(&json!({"budget_tokens": 8000})).is_ok());
    }

    #[test]
    fn digest_focus_and_question_are_checked() {
        for good in [
            "function:mean",
            "line:stats.py:14",
            "variable:n",
            "function:Mod::f",
        ] {
            assert!(digest_arguments(&json!({"focus": good})).is_ok(), "{good}");
        }
        for bad in [
            "mean",
            "fn:mean",
            "line:stats.py",
            "line:stats.py:x",
            "variable:",
            ":x",
        ] {
            assert!(digest_arguments(&json!({"focus": bad})).is_err(), "{bad}");
        }
        let long = "x".repeat(MAX_QUESTION_CHARS + 1);
        assert!(digest_arguments(&json!({"question": long})).is_err());
        assert!(digest_arguments(&json!({"format": "yaml"})).is_err());
    }

    #[test]
    fn failure_path_symptoms_are_checked() {
        let a = failure_path_arguments(&json!({})).unwrap();
        assert_eq!(a["symptom"], json!({"kind": "error"}));
        assert_eq!(a["max_hops"], 12);
        assert!(
            failure_path_arguments(
                &json!({"symptom": {"kind": "value", "path": "a.py", "line": 3, "variable": "n"}})
            )
            .is_ok()
        );
        assert!(
            failure_path_arguments(
                &json!({"symptom": {"kind": "value", "path": "a.py", "line": 0, "variable": "n"}})
            )
            .is_err()
        );
        assert!(
            failure_path_arguments(&json!({"symptom": {"kind": "value", "path": "a.py"}})).is_err()
        );
        assert!(
            failure_path_arguments(&json!({"symptom": {"kind": "output", "text": "x"}})).is_ok()
        );
        assert!(failure_path_arguments(&json!({"symptom": {"kind": "output"}})).is_err());
        assert!(failure_path_arguments(&json!({"symptom": {"kind": "guess"}})).is_err());
        assert!(failure_path_arguments(&json!({"symptom": "error"})).is_err());
        assert!(failure_path_arguments(&json!({"max_hops": 41})).is_err());
        assert!(failure_path_arguments(&json!({"max_hops": 0})).is_err());
    }

    /// An argument cannot escape the string literal it is embedded in.
    #[test]
    fn arguments_are_embedded_as_data() {
        let hostile = "\"); import os; os.system(\"true\") #\n'''\\";
        let a = digest_arguments(&json!({"question": hostile})).unwrap();
        let script = digest_script(&a);
        let literal_line = script
            .lines()
            .find(|l| l.starts_with("_a = json.loads("))
            .unwrap();
        let inner = literal_line
            .strip_prefix("_a = json.loads(")
            .and_then(|s| s.strip_suffix(')'))
            .unwrap();
        // The literal is one JSON string that decodes back to the arguments.
        let decoded: String = serde_json::from_str(inner).unwrap();
        let back: Value = serde_json::from_str(&decoded).unwrap();
        assert_eq!(back["question"], hostile);
        assert_eq!(
            script.lines().filter(|l| l.contains("os.system")).count(),
            1
        );
    }
}
