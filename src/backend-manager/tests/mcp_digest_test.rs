//! End-to-end tests of the agent digest tools, `get_recording_digest` and
//! `get_failure_path`, through the real MCP server.
//!
//! Each test records the same small program, in one language, at test time
//! with that language's real recorder, starts the real daemon (which starts
//! the real `replay-server`), and calls the tools over the MCP JSON-RPC
//! protocol, exactly as an agent does.  Nothing stands in for a component.
//!
//! The program (`tests/fixtures/digest/<language>/`) groups rows by key and
//! asks for key "d" where the data has "c", so `mean` gets an empty group and
//! fails (division by zero, or an assertion where the language traps
//! differently).  The cause is two calls away from the symptom.  Its clock is
//! fixed through `DIGEST_FAKE_NOW`, so the recording and every digest built
//! from it are byte-stable.
//!
//! What is asserted, per language: named facts (the failing function and
//! line, the parse function's call count, the printed report line), the
//! absence of facts the program never produced, the size budget at 200, 500,
//! 1500 and 8000 tokens in both formats, determinism, question-driven
//! section order, argument refusals, and the Failure Path's symptom, data,
//! call and root hops.
//!
//! Python, C, Rust and Nim run green. Ruby is `#[ignore]`d with the reason
//! on it: its recorder extension has not been built where these tests were
//! last run. `cargo test -- --ignored` runs it.
//!
//! The Python recording also holds the Python API's end-of-trace boundary
//! for steps (`python_a_step_onto_the_last_step_returns_and_the_next_raises`):
//! its last step is the failing line of a frame, which a step reaches from the
//! line before it.
//!
//! Prerequisites (a recorder, `rr` and `ct-native-replay` for the native
//! languages) are hard failures, as in `real_recording_integration.rs`;
//! `DIGEST_TESTS_ALLOW_MISSING=1` turns a missing one into a printed skip,
//! for local iteration only.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

#[path = "support/mcp_harness.rs"]
mod mcp_harness;
#[path = "../../db-backend/tests/test_harness/rr_cpu_binding.rs"]
mod rr_cpu_binding;
#[path = "../../db-backend/tests/test_harness/sibling_provisioning.rs"]
mod sibling_provisioning;

use std::path::{Path, PathBuf};
use std::process::Command;

use mcp_harness::{
    Mcp, replay_server, server_binary, short_root, shutdown_daemon, start_daemon,
    start_daemon_with_env, start_mcp, with_script_opt_in,
};
use serde_json::{Value, json};

/// The fixed clock every recording runs with: 2023-11-14 22:13 UTC.
const FAKE_NOW: &str = "1700000000";

const BUDGETS: [u64; 4] = [200, 500, 1500, 8000];

#[derive(Clone, Copy, Debug)]
enum Lang {
    Python,
    Ruby,
    C,
    Rust,
    Nim,
}

impl Lang {
    fn dir(self) -> &'static str {
        match self {
            Lang::Python => "python",
            Lang::Ruby => "ruby",
            Lang::C => "c",
            Lang::Rust => "rust",
            Lang::Nim => "nim",
        }
    }
    fn file(self) -> &'static str {
        match self {
            Lang::Python => "main.py",
            Lang::Ruby => "main.rb",
            Lang::C => "main.c",
            Lang::Rust => "main.rs",
            Lang::Nim => "main.nim",
        }
    }
    /// The failing statement, as it appears in the source.
    fn failing_statement(self) -> &'static str {
        match self {
            Lang::Python => "return total / n",
            Lang::Ruby => "total / n",
            Lang::C => "assert(n > 0);",
            Lang::Rust => "total / n",
            Lang::Nim => "doAssert n > 0",
        }
    }
    /// The statement that computes the group size the failure depends on.
    fn size_statement(self) -> &'static str {
        match self {
            Lang::Python => "n = len(values)",
            Lang::Ruby => "n = values.length",
            Lang::C => "*n += 1;",
            Lang::Rust => "let n = values.len() as i64;",
            Lang::Nim => "let n = values.len",
        }
    }
    /// The function that called `mean`, and the statement it called it from.
    fn caller(self) -> (&'static str, &'static str) {
        match self {
            Lang::Python | Lang::Ruby => ("summarize", "out[key] = mean(values)"),
            Lang::C => ("summarize", "mean(total, n)"),
            Lang::Rust => ("main", "mean(values)"),
            Lang::Nim => ("summarize", "mean(values)"),
        }
    }
    /// The per-row parse function and how often it runs.
    fn parse_function(self) -> (&'static str, u32) {
        match self {
            Lang::Python | Lang::Ruby | Lang::Rust => ("parse_row", 5),
            Lang::C => ("parse_value", 5),
            Lang::Nim => ("parseRow", 5),
        }
    }
    /// Whether the program prints its report line before failing.
    /// Whether the recording replays natively (rr): it stores no calls, so
    /// its call tree comes from a call search over the program's functions.
    fn is_native(self) -> bool {
        matches!(self, Lang::C | Lang::Rust | Lang::Nim)
    }
    fn prints_report(self) -> bool {
        !matches!(self, Lang::Rust)
    }
}

fn allow_missing() -> bool {
    std::env::var("DIGEST_TESTS_ALLOW_MISSING").as_deref() == Ok("1")
}

/// A missing prerequisite fails the test unless the operator opted out.
fn missing(what: &str) -> Option<PathBuf> {
    if allow_missing() {
        eprintln!("SKIPPED (DIGEST_TESTS_ALLOW_MISSING=1): {what}");
        None
    } else {
        panic!("missing prerequisite: {what} (set DIGEST_TESTS_ALLOW_MISSING=1 to skip locally)");
    }
}

fn fixture(lang: Lang) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/digest")
        .join(lang.dir())
        .join(lang.file())
}

/// 1-based line of the first source line containing `needle`.
fn line_of(source: &str, needle: &str) -> u64 {
    source
        .lines()
        .position(|l| l.contains(needle))
        .map(|i| i as u64 + 1)
        .unwrap_or_else(|| panic!("{needle:?} is not in the fixture"))
}

fn has_ct(dir: &Path) -> bool {
    std::fs::read_dir(dir)
        .map(|rd| {
            rd.filter_map(Result::ok).any(|e| {
                let p = e.path();
                p.extension().is_some_and(|x| x == "ct")
                    || p.join("trace_db_metadata.json").exists()
            })
        })
        .unwrap_or(false)
        || dir.join("trace_db_metadata.json").exists()
        || dir.join("trace_metadata.json").exists()
}

fn run(cmd: &mut Command, what: &str) -> std::process::Output {
    let out = cmd
        .output()
        .unwrap_or_else(|e| panic!("{what}: cannot start: {e}"));
    eprintln!(
        "{what}: {}\nstdout: {}\nstderr: {}",
        out.status,
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    out
}

fn python_command() -> String {
    std::env::var("CODETRACER_PYTHON_CMD").unwrap_or_else(|_| "python3".to_string())
}

fn ruby_dlext() -> String {
    Command::new("ruby")
        .args(["-e", "print RbConfig::CONFIG['DLEXT']"])
        .output()
        .ok()
        .filter(|out| out.status.success())
        .map(|out| String::from_utf8_lossy(&out.stdout).trim().to_string())
        .filter(|ext| !ext.is_empty())
        .unwrap_or_else(|| {
            if cfg!(target_os = "macos") {
                "bundle".into()
            } else {
                "so".into()
            }
        })
}

/// The native Ruby recorder: `CODETRACER_RUBY_RECORDER_PATH`, else the
/// `codetracer-ruby-recorder` sibling with its extension built (by
/// `scripts/build-siblings.sh`, as `real_recording_integration.rs` does).
fn ruby_recorder() -> Option<PathBuf> {
    if let Ok(p) = std::env::var("CODETRACER_RUBY_RECORDER_PATH") {
        return Some(PathBuf::from(p));
    }
    const SIBLING: &str = "codetracer-ruby-recorder";
    const GEM: &str = "gems/codetracer-ruby-recorder";
    let sibling = sibling_provisioning::workspace_root().join(SIBLING);
    if !sibling.is_dir() {
        return missing(
            "the Ruby recorder (CODETRACER_RUBY_RECORDER_PATH, or the codetracer-ruby-recorder sibling)",
        );
    }
    sibling_provisioning::provision_sibling(
        SIBLING,
        SIBLING,
        &format!(
            "{GEM}/ext/native_tracer/target/release/codetracer_ruby_recorder.{}",
            ruby_dlext()
        ),
    );
    Some(sibling_provisioning::safe_canonicalize(
        &sibling.join(GEM).join("bin/codetracer-ruby-recorder"),
    ))
}

/// `ct-native-replay`: `CT_NATIVE_REPLAY_PATH` / `CT_RR_SUPPORT_PATH`, else
/// on `PATH`, else built from the `codetracer-native-backend` sibling.
fn ct_native_replay() -> Option<PathBuf> {
    for var in ["CT_NATIVE_REPLAY_PATH", "CT_RR_SUPPORT_PATH"] {
        if let Ok(p) = std::env::var(var)
            && Path::new(&p).is_file()
        {
            return Some(PathBuf::from(p));
        }
    }
    const SIBLING: &str = "codetracer-native-backend";
    if let Some(p) = sibling_provisioning::find_on_path("ct-native-replay")
        && !sibling_provisioning::is_in_workspace_sibling(&p, SIBLING)
    {
        return Some(p);
    }
    if !sibling_provisioning::workspace_root()
        .join(SIBLING)
        .is_dir()
    {
        return missing(
            "ct-native-replay (CT_NATIVE_REPLAY_PATH, PATH, or the codetracer-native-backend sibling)",
        );
    }
    Some(sibling_provisioning::provision_sibling(
        SIBLING,
        SIBLING,
        &format!(
            "target/debug/ct-native-replay{}",
            std::env::consts::EXE_SUFFIX
        ),
    ))
}

/// Record the fixture for `lang` under `root`; `None` only when a
/// prerequisite is missing and the operator allowed skipping.
fn record(lang: Lang, root: &Path) -> Option<PathBuf> {
    let work = root.join("work");
    let trace = root.join("trace");
    std::fs::create_dir_all(&work).unwrap();
    std::fs::create_dir_all(&trace).unwrap();
    let source = work.join(lang.file());
    std::fs::copy(fixture(lang), &source).expect("copy the fixture");
    match lang {
        Lang::Python => {
            let out = run(
                Command::new(python_command())
                    .args(["-m", "codetracer_python_recorder", "--out-dir"])
                    .arg(&trace)
                    .arg(&source)
                    .current_dir(&work)
                    .env("DIGEST_FAKE_NOW", FAKE_NOW)
                    .env("CODETRACER_TRACE_FORMAT", "ctfs"),
                "python recorder",
            );
            let stderr = String::from_utf8_lossy(&out.stderr);
            if stderr.contains("No module named codetracer_python_recorder") {
                return missing(
                    "the Python recorder (codetracer_python_recorder importable by CODETRACER_PYTHON_CMD)",
                );
            }
        }
        Lang::Ruby => {
            let recorder = ruby_recorder()?;
            run(
                Command::new(&recorder)
                    .arg("--out-dir")
                    .arg(&trace)
                    .arg(&source)
                    .current_dir(&work)
                    .env("DIGEST_FAKE_NOW", FAKE_NOW),
                "ruby recorder",
            );
        }
        Lang::C | Lang::Rust | Lang::Nim => {
            let replay = ct_native_replay()?;
            let binary = work.join("main");
            let out = run(
                Command::new(&replay)
                    .arg("build")
                    .arg(&source)
                    .arg(&binary)
                    .current_dir(&work),
                "ct-native-replay build",
            );
            assert!(out.status.success(), "building the {lang:?} fixture failed");
            let mut record = Command::new(&replay);
            record
                .args(["record", "-o"])
                .arg(&trace)
                .arg(&binary)
                .current_dir(&work)
                .env("DIGEST_FAKE_NOW", FAKE_NOW);
            // rr counts on cores it can program (see rr_cpu_binding).
            #[cfg(target_os = "linux")]
            rr_cpu_binding::bind_rr_recording_to_countable_cores(&mut record)
                .unwrap_or_else(|e| panic!("binding rr to countable cores: {e}"));
            run(&mut record, "ct-native-replay record");
        }
    }
    assert!(
        has_ct(&trace),
        "the {lang:?} recorder produced no recording in {}",
        trace.display()
    );
    Some(trace)
}

fn tokens(text: &str) -> u64 {
    (text.chars().count() as u64).div_ceil(4)
}

async fn digest(mcp: &mut Mcp, trace: &Path, args: Value) -> Result<String, String> {
    let mut a = args;
    a["trace_path"] = json!(trace);
    mcp.call_tool("get_recording_digest", a).await
}

async fn failure_path(mcp: &mut Mcp, trace: &Path, args: Value) -> Result<String, String> {
    let mut a = args;
    a["trace_path"] = json!(trace);
    // Timed: on a native (rr) recording each origin hop is a reverse execution.
    let started = std::time::Instant::now();
    let out = mcp.call_tool("get_failure_path", a.clone()).await;
    eprintln!("get_failure_path {a} took {:.1?}", started.elapsed());
    out
}

fn section_order(json_text: &str) -> Vec<String> {
    let doc: Value = serde_json::from_str(json_text).expect("digest JSON");
    doc["sections"]
        .as_array()
        .unwrap()
        .iter()
        .map(|s| s["name"].as_str().unwrap().to_string())
        .collect()
}

async fn check_language(lang: Lang) {
    let (_keep, root) = short_root("ct-dg-");
    let Some(trace) = record(lang, &root) else {
        return;
    };
    let source = std::fs::read_to_string(fixture(lang)).unwrap();
    let fail_line = line_of(&source, lang.failing_statement());
    let size_line = line_of(&source, lang.size_statement());
    let (parse_fn, parse_count) = lang.parse_function();

    let server = server_binary();
    // A native (rr) recording is replayed through ct-native-replay, which
    // the replay server finds through this variable.
    let native = match lang {
        Lang::C | Lang::Rust | Lang::Nim => ct_native_replay(),
        Lang::Python | Lang::Ruby => None,
    };
    // `CODETRACER_IN_UI_TEST=1` is the bypass ct-native-replay provides for
    // headless tests of its free-tier quota (5 replays a day), which this
    // test's many calls would otherwise exhaust; real_recording_integration
    // sets it the same way (`replay_test_env`).
    let env: Vec<(&str, &std::ffi::OsStr)> = native
        .as_deref()
        .map(|p| {
            vec![
                ("CODETRACER_CT_NATIVE_REPLAY_CMD", p.as_os_str()),
                ("CODETRACER_IN_UI_TEST", std::ffi::OsStr::new("1")),
            ]
        })
        .unwrap_or_default();
    let (mut daemon, socket) = start_daemon_with_env(&server, &root, &replay_server(), &env).await;
    let mut mcp = start_mcp(
        &server,
        &root,
        &socket,
        &with_script_opt_in(&server, &["--allow-host-source-reads"]),
    )
    .await;

    // --- The digest names what happened. ---------------------------------
    let text = digest(
        &mut mcp,
        &trace,
        json!({"question": "Why does the program fail?"}),
    )
    .await
    .unwrap_or_else(|e| panic!("{lang:?} digest failed: {e}"));
    eprintln!("--- {lang:?} digest ---\n{text}");
    assert!(
        text.contains("outcome: FAILED"),
        "{lang:?}: no failure outcome:\n{text}"
    );
    let failure = text
        .lines()
        .find(|l| l.starts_with("failure @ "))
        .unwrap_or_else(|| panic!("{lang:?}: no failure section:\n{text}"));
    assert!(
        failure.contains(&format!("{}:{fail_line}", lang.file())) && failure.contains("mean"),
        "{lang:?}: failure should be at {}:{fail_line} in mean, got {failure:?}",
        lang.file()
    );
    // A native (rr) recording keeps no call tree; the digest enumerates its
    // program's calls instead of showing only a stack.
    assert!(
        text.contains(&format!("{parse_fn} ×{parse_count}")),
        "{lang:?}: {parse_fn} ×{parse_count} missing:\n{text}"
    );
    assert!(
        !text.contains("keeps no call tree"),
        "{lang:?}: the digest fell back to the stack:\n{text}"
    );
    // The caller's frame names its call site, not its function's first line.
    let (caller_fn, call_statement) = lang.caller();
    let call_line = line_of(&source, call_statement);
    let stack = text
        .lines()
        .find(|l| l.trim_start().starts_with("stack: "))
        .unwrap_or_else(|| panic!("{lang:?}: no stack in the failure section:\n{text}"));
    assert!(
        stack.contains(&format!("{caller_fn} ("))
            && stack.contains(&format!("{}:{call_line})", lang.file())),
        "{lang:?}: {caller_fn}'s frame should be at {}:{call_line}: {stack}",
        lang.file()
    );
    if lang.prints_report() {
        let big = digest(&mut mcp, &trace, json!({"question": "what does it print?"}))
            .await
            .unwrap();
        assert!(
            big.contains("report at 2023-11-14 22:13"),
            "{lang:?}: fixed-clock report line missing:\n{big}"
        );
        // The failure message went to stderr: it is not program output.
        assert!(
            !big.lines()
                .skip_while(|l| !l.starts_with("output (stdout"))
                .skip(1)
                .take_while(|l| l.starts_with("  "))
                .any(|l| l.contains("Assertion") || l.contains("unhandled exception")),
            "{lang:?}: the failure message is shown as stdout:\n{big}"
        );
    }
    // Facts the program never produced.
    assert!(
        !text.contains("no failure signal"),
        "{lang:?}: claims no failure:\n{text}"
    );
    assert!(
        !text.contains("KeyError") && !text.contains("NameError"),
        "{lang:?}: invented an error:\n{text}"
    );

    // --- Budget, both formats, and the header's count. -------------------
    for budget in BUDGETS {
        for format in ["text", "json"] {
            let out = digest(
                &mut mcp,
                &trace,
                json!({"budget_tokens": budget, "format": format}),
            )
            .await
            .unwrap_or_else(|e| panic!("{lang:?} budget {budget} {format}: {e}"));
            assert!(
                tokens(&out) <= budget,
                "{lang:?}: {format} digest of {} tokens exceeds {budget}",
                tokens(&out)
            );
            if format == "text" {
                let header = out.lines().next().unwrap();
                assert_eq!(
                    header,
                    format!(
                        "# Recording digest — budget {budget} tokens, used {}",
                        tokens(&out)
                    )
                );
            } else {
                let doc: Value = serde_json::from_str(&out).unwrap();
                assert_eq!(doc["used"], json!(tokens(&out)));
            }
        }
    }
    for bad in [199, 8001] {
        let err = digest(&mut mcp, &trace, json!({"budget_tokens": bad}))
            .await
            .unwrap_err();
        assert!(err.contains("between 200 and 8000"), "{lang:?}: {err}");
    }

    // --- Determinism. ----------------------------------------------------
    let a = digest(
        &mut mcp,
        &trace,
        json!({"question": "why?", "budget_tokens": 900}),
    )
    .await
    .unwrap();
    let b = digest(
        &mut mcp,
        &trace,
        json!({"question": "why?", "budget_tokens": 900}),
    )
    .await
    .unwrap();
    assert_eq!(a, b, "{lang:?}: the same call gave different digests");

    // --- The question decides the order. ---------------------------------
    let fail = section_order(
        &digest(
            &mut mcp,
            &trace,
            json!({"question": "why does it crash?", "format": "json"}),
        )
        .await
        .unwrap(),
    );
    let flow = section_order(
        &digest(
            &mut mcp,
            &trace,
            json!({"question": "which functions are called?", "format": "json"}),
        )
        .await
        .unwrap(),
    );
    let out = section_order(
        &digest(
            &mut mcp,
            &trace,
            json!({"question": "what does it print to stdout?", "format": "json"}),
        )
        .await
        .unwrap(),
    );
    let pos = |v: &[String], s: &str| v.iter().position(|x| x == s).unwrap_or(usize::MAX);
    assert!(
        pos(&fail, "failure") < pos(&fail, "calls"),
        "{lang:?} failure question: {fail:?}"
    );
    assert!(
        pos(&flow, "calls") < pos(&flow, "failure"),
        "{lang:?} flow question: {flow:?}"
    );
    assert!(
        pos(&out, "output") < pos(&out, "failure"),
        "{lang:?} output question: {out:?}"
    );

    // --- Focus from the question (a function focus needs a call tree). --
    let focus = digest(
        &mut mcp,
        &trace,
        json!({"question": format!("what did {parse_fn} return?")}),
    )
    .await
    .unwrap();
    assert!(
        focus.contains("focus function") && focus.contains(parse_fn),
        "{lang:?}: no focus on {parse_fn}:\n{focus}"
    );

    // --- Failure Path from the error. ------------------------------------
    let path = failure_path(&mut mcp, &trace, json!({}))
        .await
        .unwrap_or_else(|e| panic!("{lang:?} failure path failed: {e}"));
    eprintln!("--- {lang:?} failure path ---\n{path}");
    let fp_json: Value = serde_json::from_str(
        &failure_path(
            &mut mcp,
            &trace,
            json!({"format": "json", "budget_tokens": 8000}),
        )
        .await
        .unwrap(),
    )
    .unwrap();
    let hops = fp_json["hops"].as_array().unwrap();
    assert_eq!(hops[0]["kind"], "symptom");
    assert_eq!(
        hops[0]["line"],
        json!(fail_line),
        "{lang:?}: symptom line: {}",
        hops[0]
    );
    assert!(
        hops.iter().any(|h| h["kind"] == "call"),
        "{lang:?}: no caller hop: {fp_json}"
    );
    // On a DB recording value origin reaches the group size's computation;
    // on rr it walks a different tier, so only a data or root hop is asked.
    if matches!(lang, Lang::Rust) {
        // rr's value-origin tier finds no storage address for this Rust
        // build's locals (they live in registers); Failure Path must say so
        // rather than invent hops.
        let notes = fp_json["notes"].as_array().unwrap();
        assert!(
            hops.iter()
                .any(|h| h["kind"] == "data" || h["kind"] == "root")
                || notes
                    .iter()
                    .any(|n| n.as_str().unwrap_or("").contains("value origin of")),
            "{lang:?}: neither origin hops nor a note on why there are none: {fp_json}"
        );
    } else if lang.is_native() {
        assert!(
            hops.iter()
                .any(|h| h["kind"] == "data" || h["kind"] == "root"),
            "{lang:?}: no data or root hop: {fp_json}"
        );
        // A Nim program's hops are shown at its Nim lines, not at the
        // generated C its debug info names.
        assert!(
            hops.iter()
                .all(|h| !h["path"].as_str().unwrap_or("").ends_with(".nim.c")),
            "{lang:?}: a hop is shown in generated C: {fp_json}"
        );
        // The symptom quotes the failure's last line, not the traceback
        // with its newlines escaped.
        assert!(
            !hops[0]["because"].as_str().unwrap_or("").contains("\\n"),
            "{lang:?}: the symptom quotes escaped newlines: {}",
            hops[0]
        );
    } else {
        assert!(
            hops.iter()
                .any(|h| h["line"] == json!(size_line)
                    && (h["kind"] == "data" || h["kind"] == "root")),
            "{lang:?}: the size computation at line {size_line} is not on the path: {fp_json}"
        );
    }
    // Root candidates come from origin hops, which rr cannot give for this
    // Rust build (see above).
    if !matches!(lang, Lang::Rust) {
        assert!(
            !fp_json["rootCandidates"].as_array().unwrap().is_empty(),
            "{lang:?}: no root candidates"
        );
    }
    for budget in [200, 500] {
        let small = failure_path(&mut mcp, &trace, json!({"budget_tokens": budget}))
            .await
            .unwrap();
        assert!(
            tokens(&small) <= budget,
            "{lang:?}: failure path over budget {budget}"
        );
    }
    let capped: Value = serde_json::from_str(
        &failure_path(
            &mut mcp,
            &trace,
            json!({"format": "json", "max_hops": 2, "budget_tokens": 8000}),
        )
        .await
        .unwrap(),
    )
    .unwrap();
    assert!(capped["hops"].as_array().unwrap().len() <= 2);
    let err = failure_path(
        &mut mcp,
        &trace,
        json!({"symptom": {"kind": "output", "text": "no such output 7f3a"}}),
    )
    .await
    .unwrap_err();
    assert!(
        err.contains("no output write containing"),
        "{lang:?}: {err}"
    );

    mcp.stop().await;
    shutdown_daemon(&socket, &mut daemon).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn digest_and_failure_path_on_a_python_recording() {
    check_language(Lang::Python).await;
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "not yet run green: the Ruby recorder extension has not been built where these tests were last run (PLAT-91)"]
async fn digest_and_failure_path_on_a_ruby_recording() {
    check_language(Lang::Ruby).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn digest_and_failure_path_on_a_c_recording() {
    check_language(Lang::C).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn digest_and_failure_path_on_a_rust_recording() {
    check_language(Lang::Rust).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn digest_and_failure_path_on_a_nim_recording() {
    check_language(Lang::Nim).await;
}

/// The `exec_script` script of
/// [`python_a_step_onto_the_last_step_returns_and_the_next_raises`].
///
/// It finds the recording's last step by walking to it with `step_in` (which
/// stops at every step, so the walk ends there under either boundary
/// behaviour), then, for `step_over` and for `step_in`, goes to the step
/// before it and steps twice, printing one line per call: whether the call
/// returned or raised `StopIteration`, and the position after it.
const LAST_STEP_SCRIPT: &str = r#"
import os

def position():
    loc = trace.location
    return f'{trace.ticks} {os.path.basename(loc.path)}:{loc.line}'

def call(name):
    try:
        getattr(trace, name)()
        return f'returned at {position()}'
    except StopIteration:
        return f'raised at {position()}'

last = None
try:
    for _ in range(10000):
        trace.step_in()
except StopIteration:
    last = trace.ticks
print(f'last step: {last}')
for name in ('step_over', 'step_in'):
    trace.goto_ticks(last - 1)
    print(f'{name} from {position()}')
    print(f'{name} onto the last step: {call(name)}')
    print(f'{name} from the last step: {call(name)}')
"#;

/// A step onto a recording's last step moves there and returns normally; the
/// next step raises `StopIteration` and leaves the position where it is.
///
/// On the Python recording the last step is `mean`'s failing line, and the
/// step before it is the line above it in the same frame, so both `step_over`
/// and `step_in` go from one to the other.  Each used to move onto the last
/// step and raise `StopIteration` in the same call, so a script that reads
/// `StopIteration` as "did not move" never looked at the failing line.
#[tokio::test(flavor = "multi_thread")]
async fn python_a_step_onto_the_last_step_returns_and_the_next_raises() {
    let lang = Lang::Python;
    let (_keep, root) = short_root("ct-dg-end-");
    let Some(trace) = record(lang, &root) else {
        return;
    };
    let source = std::fs::read_to_string(fixture(lang)).unwrap();
    let before_line = line_of(&source, lang.size_statement());
    let last_line = line_of(&source, lang.failing_statement());

    let server = server_binary();
    let (mut daemon, socket) = start_daemon(&server, &root, &replay_server()).await;
    let mut mcp = start_mcp(&server, &root, &socket, &with_script_opt_in(&server, &[])).await;
    let out = mcp
        .call_tool(
            "exec_script",
            json!({"trace_path": trace, "script": LAST_STEP_SCRIPT}),
        )
        .await;
    mcp.stop().await;
    shutdown_daemon(&socket, &mut daemon).await;
    let out = out.unwrap_or_else(|e| panic!("exec_script failed: {e}"));
    eprintln!("exec_script output:\n{out}");

    let last: u64 = out
        .lines()
        .find_map(|l| l.strip_prefix("last step: "))
        .and_then(|n| n.trim().parse().ok())
        .unwrap_or_else(|| panic!("no last step in the script's output:\n{out}"));
    let file = lang.file();
    let before = format!("{} {file}:{before_line}", last - 1);
    let at_last = format!("{last} {file}:{last_line}");
    let mut expected = vec![format!("last step: {last}")];
    for name in ["step_over", "step_in"] {
        expected.push(format!("{name} from {before}"));
        expected.push(format!("{name} onto the last step: returned at {at_last}"));
        expected.push(format!("{name} from the last step: raised at {at_last}"));
    }
    let got: Vec<&str> = out
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect();
    assert_eq!(
        got, expected,
        "a step onto the last step returns there; only the next one raises, without moving"
    );
}

/// `--tools` hides the digest tools from an arm that must not have them.
#[tokio::test(flavor = "multi_thread")]
async fn tool_allow_list_hides_the_digest_tools() {
    let (_keep, root) = short_root("ct-dg-tools-");
    let server = server_binary();
    let (mut daemon, socket) = start_daemon(&server, &root, &replay_server()).await;
    let mut mcp = start_mcp(
        &server,
        &root,
        &socket,
        &["--tools", "exec_script,trace_info"],
    )
    .await;
    let listed = mcp.request("tools/list", json!({})).await;
    let names: Vec<&str> = listed["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, ["exec_script", "trace_info"]);
    let refused = mcp
        .request(
            "tools/call",
            json!({"name": "get_recording_digest", "arguments": {"trace_path": root}}),
        )
        .await;
    assert_eq!(refused["error"]["code"], -32602);
    mcp.stop().await;
    shutdown_daemon(&socket, &mut daemon).await;
    let status = Command::new(&server)
        .args(["trace", "mcp", "--tools", "exec_script,no_such_tool"])
        .stdin(std::process::Stdio::null())
        .output()
        .unwrap();
    assert_eq!(status.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&status.stderr).contains("no_such_tool"));
}
