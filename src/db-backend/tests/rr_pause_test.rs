//! DAP `pause` stops an rr replay's move in flight.
//!
//! The materialized engine checks the pause flag at every step of its walks
//! (`db.rs` / `trace_reader.rs` tests). An rr move runs in the native replay
//! worker, inside LLDB, so the engine's half is to signal the worker while it
//! waits for the move's answer, and the worker's half is to interrupt the
//! replay where it has got to. This drives both end to end: a recording whose
//! only breakpoint is after a loop the replay takes seconds to run, a
//! `continue` to it, and a `pause` a second in. The move must land INSIDE the
//! loop, short of the breakpoint, and far sooner than the run to it takes.
//!
//! The control is the same `continue` without the `pause`: it reaches the
//! breakpoint, and its duration is what "far sooner" is measured against.
//!
//! No mocks: the recording is a real rr recording of a real program, replayed
//! by the real `ct-native-replay` through the real `replay-server`.
//!
//! In software-counter mode (`CODETRACER_RR_SOFT_MODE=1`) rr cannot stop the
//! replay inside the loop, and the test asserts only that the paused move
//! lands where the control does, not how soon.

#![cfg(target_os = "linux")]

mod test_harness;

use std::path::PathBuf;
use std::process::Command;
use std::time::{Duration, Instant};

use db_backend::dap::DapMessage;
use serde_json::json;

fn fixture_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/pause/c/long_loop")
}

/// Record the fixture into a directory of the test's own (`tag`), which the
/// test deletes when it is done ([`Cleanup`]).
fn record(ct_native_replay: &std::path::Path, tag: &str) -> test_harness::TestRecording {
    let temp_dir = std::env::temp_dir().join(format!("rr_pause_{tag}_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&temp_dir);
    std::fs::create_dir_all(&temp_dir).expect("temp dir");
    let trace_dir = temp_dir.join("trace");
    let build_dir = temp_dir.join("build");
    let output = Command::new("bash")
        .arg(fixture_dir().join("regenerate.sh"))
        .env("CT_NATIVE_REPLAY", ct_native_replay)
        .env("OUT_DIR", &trace_dir)
        .env("BUILD_DIR", &build_dir)
        .output()
        .expect("run regenerate.sh");
    assert!(
        output.status.success(),
        "recording the fixture failed\nstdout:\n{}\nstderr:\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    test_harness::TestRecording {
        trace_dir,
        source_path: fixture_dir().join("main.c"),
        binary_path: build_dir.join("main"),
        temp_dir,
        language: test_harness::Language::C,
        version_label: "rr-pause".to_string(),
    }
}

/// Deletes a recording's directory when the test ends, passed or failed.
struct Cleanup(PathBuf);

impl Drop for Cleanup {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn after_the_loop() -> u32 {
    let src = std::fs::read_to_string(fixture_dir().join("main.c")).expect("fixture source");
    src.lines()
        .position(|l| l.contains("after the loop"))
        .expect("marker line") as u32
        + 1
}

/// `continue` from the entry, optionally `pause` after `pause_after`; the
/// line it landed on and how long the move took.
fn continue_from_entry(
    recording: &test_harness::TestRecording,
    ct_native_replay: &std::path::Path,
    pause_after: Option<Duration>,
) -> (i64, Duration) {
    let mut client = test_harness::DapStdioTestClient::start().expect("replay-server starts");
    client
        .initialize_and_launch_rr(recording, ct_native_replay)
        .expect("launch");
    client
        .set_breakpoint(&recording.source_path, after_the_loop())
        .expect("breakpoint");
    let started = Instant::now();
    client
        .send_request("continue", json!({ "threadId": 1 }))
        .expect("continue");
    if let Some(delay) = pause_after {
        std::thread::sleep(delay);
        client.send_request("pause", json!({ "threadId": 1 })).expect("pause");
    }
    let moved = client
        .read_until_event_msg("ct/complete-move", Duration::from_secs(300))
        .expect("the continue lands");
    let took = started.elapsed();
    let line = match moved {
        DapMessage::Event(e) => e.body["location"]["line"].as_i64().unwrap_or(-1),
        _ => -1,
    };
    (line, took)
}

#[test]
fn pause_stops_an_rr_continue_inside_the_loop_it_was_running() {
    assert!(
        test_harness::is_rr_available(),
        "MISSING PREREQUISITE: `rr` is not on PATH"
    );
    let ct_native_replay = test_harness::find_ct_native_replay()
        .expect("MISSING PREREQUISITE: ct-native-replay (CT_NATIVE_REPLAY_PATH or PATH)");
    let recording = record(&ct_native_replay, "stops");
    let _cleanup = Cleanup(recording.temp_dir.clone());
    let breakpoint = after_the_loop() as i64;

    let (control_line, control_took) = continue_from_entry(&recording, &ct_native_replay, None);
    eprintln!("control: landed on line {control_line} after {control_took:?}");
    assert_eq!(
        control_line, breakpoint,
        "without a pause the continue reaches the breakpoint"
    );
    assert!(
        control_took > Duration::from_secs(3),
        "the loop must take the replay seconds for the pause to have something to stop: {control_took:?}"
    );

    let (paused_line, paused_took) = continue_from_entry(&recording, &ct_native_replay, Some(Duration::from_secs(1)));
    eprintln!("paused: landed on line {paused_line} after {paused_took:?}");
    if std::env::var("CODETRACER_RR_SOFT_MODE").is_ok_and(|v| v == "1") {
        // Software counters: rr counts no ticks inside code it has not
        // instrumented, as this loop is, so it cannot stop the replay inside
        // it, and the continue runs on to the breakpoint (codetracer-pm issue
        // `2026-11-30-rr-soft-mode-cannot-interrupt-a-move-inside-uninstrumented-code.md`).
        // Asserted: the paused move still lands where an unpaused one does.
        // NOT asserted: how soon it stops.
        assert_eq!(
            paused_line, breakpoint,
            "in soft-counter mode the paused continue lands on the breakpoint, as the control does"
        );
        return;
    }
    assert_ne!(
        paused_line, breakpoint,
        "the paused continue stops short of the breakpoint"
    );
    assert!(paused_line > 0, "it lands somewhere with a line");
    assert!(
        paused_took < control_took / 2,
        "it lands soon after the pause, not when the walk would have ended: {paused_took:?} vs {control_took:?}"
    );
}

/// The line a `next` from the entry lands on, in a fresh session.
fn next_from_entry(recording: &test_harness::TestRecording, ct_native_replay: &std::path::Path) -> i64 {
    let mut client = test_harness::DapStdioTestClient::start().expect("replay-server starts");
    client
        .initialize_and_launch_rr(recording, ct_native_replay)
        .expect("launch");
    client.send_request("next", json!({ "threadId": 1 })).expect("next");
    match client
        .read_until_event_msg("ct/complete-move", Duration::from_secs(300))
        .expect("the next lands")
    {
        DapMessage::Event(e) => e.body["location"]["line"].as_i64().unwrap_or(-1),
        _ => -1,
    }
}

/// When rr does not answer the interrupt a `pause` sends within the
/// worker's bound (forced here: `CT_MOTION_INTERRUPT_TIMEOUT_MS=1`, which no
/// answer can meet), the worker ends the rr replay rather than wait, restarts
/// it at the position the move started from, and answers the move with an
/// error that says so. The session goes on from there: a `next` lands where a
/// `next` from the entry lands in a session that never moved.
#[test]
fn an_unanswered_pause_restarts_the_replay_where_the_move_started() {
    assert!(
        test_harness::is_rr_available(),
        "MISSING PREREQUISITE: `rr` is not on PATH"
    );
    let ct_native_replay = test_harness::find_ct_native_replay()
        .expect("MISSING PREREQUISITE: ct-native-replay (CT_NATIVE_REPLAY_PATH or PATH)");
    let recording = record(&ct_native_replay, "timeout");
    let _cleanup = Cleanup(recording.temp_dir.clone());
    let control = next_from_entry(&recording, &ct_native_replay);
    assert!(control > 0, "a next from the entry lands on a line: {control}");

    let mut client = test_harness::DapStdioTestClient::start_with_env(&[("CT_MOTION_INTERRUPT_TIMEOUT_MS", "1")])
        .expect("replay-server starts");
    client
        .initialize_and_launch_rr(&recording, &ct_native_replay)
        .expect("launch");
    client
        .set_breakpoint(&recording.source_path, after_the_loop())
        .expect("breakpoint");
    client
        .send_request("continue", json!({ "threadId": 1 }))
        .expect("continue");
    std::thread::sleep(Duration::from_secs(1));
    client.send_request("pause", json!({ "threadId": 1 })).expect("pause");
    let answer = client
        .read_until_response_msg("continue", Duration::from_secs(300))
        .expect("the continue is answered");
    let DapMessage::Response(response) = answer else {
        panic!("expected the continue's response, got {answer:?}");
    };
    let text = format!("{} {}", response.message.clone().unwrap_or_default(), response.body);
    assert!(
        !response.success && text.contains("restarted at the position the move started from"),
        "the continue fails and says the replay was restarted where it started: {response:?}"
    );

    client.send_request("next", json!({ "threadId": 1 })).expect("next");
    let after = match client
        .read_until_event_msg("ct/complete-move", Duration::from_secs(300))
        .expect("the next after the restart lands")
    {
        DapMessage::Event(e) => e.body["location"]["line"].as_i64().unwrap_or(-1),
        _ => -1,
    };
    assert_eq!(after, control, "after the restart the session moves on from the entry");
}
