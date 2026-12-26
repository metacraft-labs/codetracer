//! A stop that no recorded call encloses still has a stack frame.
//!
//! A materialized recording can hold steps outside every call: the trace of
//! a Nim `static:` block (the compiler runs the block's statements at top
//! level, with no routine around them) is made of nothing else. `stackTrace`
//! built its frames from the call stack alone, so it answered an EMPTY
//! stack there, and a DAP client that draws the stop from the stack (VS
//! Code) showed none: the session looked stopped nowhere. The answer is now
//! one frame at the current step.
//!
//! The recording is made here, by codetracer-nim's nimsuggest
//! (`CODETRACER_NIMSUGGEST`, `tracestatic` over `--v3 --stdin`, the route
//! every front-end traces a static block by) from a program written by the
//! test; the oracles are that program's own lines. A missing nimsuggest is
//! reported through `skip_or_fail_missing_prerequisite`.
//!
//! No mocks: the tracer, `replay-server` and a DAP client over stdio.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use ct_dap_client::client::DapStdioClient;
use ct_dap_client::protocol::DapMessage;
use ct_dap_client::types::launch::LaunchRequestArguments;
use serde_json::{Value, json};

mod test_harness;

const PROGRAM: &str = "static:\n  var greeting = \"compiling\"\n  greeting.add \" the demo\"\n  echo greeting\n";
/// The static block's statements (1-based lines of `PROGRAM`).
const STATIC_LINES: std::ops::RangeInclusive<i64> = 2..=4;

fn nimsuggest() -> Option<PathBuf> {
    let p = PathBuf::from(std::env::var("CODETRACER_NIMSUGGEST").ok()?.trim());
    p.is_file().then_some(p)
}

/// `tracestatic` at the block's first statement: the recording nimsuggest wrote.
fn trace_static_block(tool: &Path, dir: &Path) -> PathBuf {
    let source = dir.join("main.nim");
    std::fs::write(&source, PROGRAM).unwrap();
    let mut child = Command::new(tool)
        .args(["--v3", "--stdin"])
        .arg(format!("--nimcache:{}", dir.join("cache").display()))
        .arg(&source)
        .current_dir(dir)
        // ct-home-sweep: not codetracer state -- nimsuggest's own cache, kept
        // out of the developer's home.
        .env("XDG_CACHE_HOME", dir.join("xdg-cache"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("start nimsuggest");
    writeln!(
        child.stdin.take().unwrap(),
        "tracestatic {}:2:2\nquit",
        source.display()
    )
    .unwrap();
    let output = child.wait_with_output().expect("nimsuggest output");
    let text = String::from_utf8_lossy(&output.stdout);
    let answer = text
        .lines()
        .map(|l| l.trim_start_matches("> "))
        .find(|l| l.starts_with("traceStatic\t"))
        .unwrap_or_else(|| panic!("nimsuggest gave no traceStatic answer:\n{text}"));
    let doc = answer.split('\t').nth(7).unwrap_or("").trim_matches('"');
    let trace = PathBuf::from(doc);
    assert!(trace.is_file(), "nimsuggest named no recording: {answer}");
    trace
}

/// The launch's first `ct/complete-move` location, and the stack there.
fn open(trace: &Path) -> (Value, Vec<Value>) {
    let server = PathBuf::from(env!("CARGO_BIN_EXE_replay-server"));
    let mut client = DapStdioClient::spawn_with_envs(&server, &[]).expect("spawn replay-server");
    client.initialize().expect("initialize");
    client
        .launch(LaunchRequestArguments {
            host_source_reads: Some(true),
            trace_folder: Some(trace.to_path_buf()),
            ..Default::default()
        })
        .expect("launch");
    client.configuration_done().expect("configurationDone");
    let deadline = Instant::now() + Duration::from_secs(120);
    let mut location = None;
    while location.is_none() && Instant::now() < deadline {
        match client.recv_message(deadline - Instant::now()) {
            Ok(DapMessage::Event(event)) if event.event == "ct/complete-move" => {
                location = Some(event.body["location"].clone());
            }
            Ok(_) => {}
            Err(_) => break,
        }
    }
    let location = location.expect("the launch never stopped");
    client
        .send_request("stackTrace", json!({"threadId": 1}))
        .expect("stackTrace");
    let end = Instant::now() + Duration::from_secs(60);
    let mut frames = None;
    while frames.is_none() && Instant::now() < end {
        match client.recv_message(end - Instant::now()) {
            Ok(DapMessage::Response(r)) if r.command == "stackTrace" => {
                assert!(r.success, "stackTrace was refused: {:?}", r.message);
                frames = Some(r.body["stackFrames"].as_array().cloned().unwrap_or_default());
            }
            Ok(_) => {}
            Err(_) => break,
        }
    }
    let _ = client.disconnect();
    (location, frames.expect("stackTrace got no response"))
}

#[test]
fn a_static_block_trace_stops_on_a_frame_at_its_step() {
    let Some(tool) = nimsuggest() else {
        test_harness::skip_or_fail_missing_prerequisite(
            "a_static_block_trace_stops_on_a_frame_at_its_step",
            "codetracer-nim's nimsuggest (CODETRACER_NIMSUGGEST)",
            "run inside codetracer's dev shell, which sets CODETRACER_NIMSUGGEST",
        );
        return;
    };
    let dir = tempfile::tempdir().unwrap();
    let trace = trace_static_block(&tool, dir.path());
    let (location, frames) = open(&trace);
    let line = location["line"].as_i64().unwrap_or(-1);
    assert!(
        STATIC_LINES.contains(&line),
        "the trace opens inside the static block, at {location}"
    );
    assert_eq!(frames.len(), 1, "one frame where no call encloses the stop: {frames:?}");
    let frame = &frames[0];
    assert_eq!(frame["line"].as_i64(), Some(line), "the frame is at the stop: {frame}");
    let frame_path = frame["source"]["path"].as_str().unwrap_or("");
    assert!(
        frame_path.ends_with("main.nim") && frame_path == location["path"].as_str().unwrap_or(""),
        "the frame names the stop's file: {frame} vs {location}"
    );
}
