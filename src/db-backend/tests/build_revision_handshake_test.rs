//! The replay server names its build in the `initialize` response.
//!
//! A client built from codetracer too (the VS Code extension's host bundle)
//! compares it with its own build and says so when they differ, rather than
//! showing panels the two cannot fill (codetracer-pm issue 2026-11-30, "the
//! VS Code extension shows empty panels when its replay-server and bundles
//! are from different builds").
//!
//! - `ctBuildRevision` is the revision `replay-server --build-revision`
//!   prints: one build, one name, whichever way it is asked.
//! - The test seam `CODETRACER_TEST_FAKE_REPLAY_BUILD_REVISION` plants a
//!   server that reports another build (or, planted as `none`, no build:
//!   a server from before the handshake). It is the one stand-in, and why it
//!   is not a mock: it changes only the name the real server reports, so a
//!   client's mismatch path can be driven with a real server. It never
//!   applies silently: the server says on stderr that it is set.
//!
//! No mocks: the shipping `replay-server` over DAP stdio.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::path::PathBuf;
use std::process::Command;
use std::time::{Duration, Instant};

use ct_dap_client::client::DapStdioClient;
use ct_dap_client::protocol::DapMessage;
use serde_json::{Value, json};

fn replay_server() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_replay-server"))
}

/// The revision `--build-revision` prints (`codetracer-replay-build-v1 <revision> <fingerprint>`).
fn printed_revision() -> String {
    let out = Command::new(replay_server()).arg("--build-revision").output().unwrap();
    let text = String::from_utf8_lossy(&out.stdout);
    let words: Vec<&str> = text.split_whitespace().collect();
    assert_eq!(words.first(), Some(&"codetracer-replay-build-v1"), "{text}");
    words[1].to_string()
}

/// The `initialize` response's body, and the server's stderr so far.
fn initialize(envs: &[(&str, &str)]) -> (Value, Vec<String>) {
    let mut client = DapStdioClient::spawn_with_envs(&replay_server(), envs).expect("spawn replay-server");
    client
        .send_request("initialize", json!({ "clientID": "test", "adapterID": "codetracer" }))
        .expect("initialize");
    let deadline = Instant::now() + Duration::from_secs(60);
    let mut body = None;
    while body.is_none() && Instant::now() < deadline {
        match client.recv_message(deadline - Instant::now()) {
            Ok(DapMessage::Response(r)) if r.command == "initialize" => {
                assert!(r.success, "initialize was refused: {:?}", r.message);
                body = Some(r.body);
            }
            Ok(_) => {}
            Err(_) => break,
        }
    }
    // the stderr reader runs beside the protocol: give it a moment
    std::thread::sleep(Duration::from_millis(300));
    let stderr = client.recent_stderr(200);
    let _ = client.disconnect();
    (body.expect("initialize got no response"), stderr)
}

#[test]
fn initialize_names_the_build_the_server_was_built_from() {
    let printed = printed_revision();
    let (caps, _) = initialize(&[]);
    assert_eq!(
        caps["ctBuildRevision"].as_str(),
        Some(printed.as_str()),
        "the initialize response names the build --build-revision prints: {caps}"
    );
}

#[test]
fn a_planted_build_revision_is_reported_and_said_aloud() {
    let printed = printed_revision();
    let (caps, stderr) = initialize(&[("CODETRACER_TEST_FAKE_REPLAY_BUILD_REVISION", "planted0000")]);
    assert_eq!(caps["ctBuildRevision"].as_str(), Some("planted0000"), "{caps}");
    assert!(
        stderr
            .iter()
            .any(|l| l.contains("CODETRACER_TEST_FAKE_REPLAY_BUILD_REVISION") && l.contains(&printed)),
        "the server says on stderr that the seam is set, naming its own build: {stderr:?}"
    );
}

#[test]
fn a_planted_none_reports_no_build_as_a_server_from_before_the_handshake() {
    let (caps, stderr) = initialize(&[("CODETRACER_TEST_FAKE_REPLAY_BUILD_REVISION", "none")]);
    assert!(
        caps.get("ctBuildRevision").is_none(),
        "no build revision is reported: {caps}"
    );
    assert!(
        stderr
            .iter()
            .any(|l| l.contains("CODETRACER_TEST_FAKE_REPLAY_BUILD_REVISION")),
        "the server says on stderr that the seam is set: {stderr:?}"
    );
}
