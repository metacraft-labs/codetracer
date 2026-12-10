//! The boundary-session tools of `trace mcp`, end to end against a fake
//! codetracer-ci.
//!
//! The tools (`src/boundary_tools.rs`) read a site's recorded browser
//! sessions through codetracer-ci's boundary API: the origin
//! `CODETRACER_CI_BASE_URL` names, with the bearer token of
//! `CODETRACER_GATEWAY_TOKEN`. Their own unit tests cover what is refused
//! before any request; what reaches the API -- each argument under the
//! name the API reads, the polling of a pending replay, the follow-up
//! divergence read, the API's answers turned into the tools' -- needs an
//! API to talk to, and both variables are read by the server process.
//!
//! So each test starts a fake codetracer-ci in this process (one HTTP/1.1
//! request per connection, as the client sends `Connection: close`), runs
//! the real `session-manager trace mcp` against it, and checks both what
//! the fake received and what the tool answered. No daemon is involved: the
//! boundary tools never reach it.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

#[path = "support/mcp_harness.rs"]
mod mcp_harness;

use std::collections::HashMap;
use std::path::Path;
use std::process::Stdio;
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::process::Command;

use mcp_harness::Mcp;

/// The gateway token the server is given: an RFC 6750 b64token.
const TOKEN: &str = "boundary-test-token.1";

/// A recording id as `list_boundary_sessions` answers it.
const RECORDING: &str = "0192f3e4-7c4a-7b2e-9d1f-3a5b7c9e1f20";

/// The API the tools call.
const SESSIONS: &str = "/api/v1/boundary/sessions";

/// A request the fake codetracer-ci received.
#[derive(Debug, Clone)]
struct Received {
    method: String,
    /// The request path without its query.
    path: String,
    /// The query's `(name, value)` pairs in order, percent-decoded.
    query: Vec<(String, String)>,
    /// The `Authorization` header, if one was sent.
    authorization: Option<String>,
}

/// The answers of the fake, per `(method, path)`: given in order, the last
/// one repeated.  A request with no answer scripted gets a 404 problem.
type Script = HashMap<(String, String), Vec<(u16, Value)>>;

/// One route of the fake as a test scripts it: its method, its path and its
/// answers, `(status, body)` in the order they are given.
type Route<'a> = (&'a str, String, Vec<(u16, Value)>);

/// A fake codetracer-ci on a loopback port.
struct FakeCi {
    /// `http://127.0.0.1:<port>`, the value of `CODETRACER_CI_BASE_URL`.
    origin: String,
    received: Arc<Mutex<Vec<Received>>>,
}

impl FakeCi {
    /// Serve `answers`: `(method, path, [(status, body), ...])`.
    async fn start(answers: Vec<Route<'_>>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let script: Script = answers
            .into_iter()
            .map(|(method, path, replies)| ((method.to_string(), path), replies))
            .collect();
        let script = Arc::new(Mutex::new(script));
        let received = Arc::new(Mutex::new(Vec::new()));
        let log = Arc::clone(&received);
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let script = Arc::clone(&script);
                let log = Arc::clone(&log);
                tokio::spawn(async move { serve_one(stream, &script, &log).await });
            }
        });
        Self { origin, received }
    }

    /// The requests received so far, in order.
    fn received(&self) -> Vec<Received> {
        self.received.lock().unwrap().clone()
    }
}

/// Read one request (no body: the client's `POST`s carry none), record it
/// and answer it from the script.
async fn serve_one(mut stream: TcpStream, script: &Mutex<Script>, log: &Mutex<Vec<Received>>) {
    let mut head = Vec::new();
    let mut byte = [0u8; 1];
    while !head.ends_with(b"\r\n\r\n") {
        match stream.read(&mut byte).await {
            Ok(1) => head.push(byte[0]),
            _ => return,
        }
    }
    let head = String::from_utf8_lossy(&head).into_owned();
    let mut lines = head.split("\r\n");
    let mut request_line = lines.next().unwrap_or("").split(' ');
    let method = request_line.next().unwrap_or("").to_string();
    let target = request_line.next().unwrap_or("").to_string();
    let authorization = lines
        .filter_map(|line| line.split_once(':'))
        .find(|(name, _)| name.eq_ignore_ascii_case("authorization"))
        .map(|(_, value)| value.trim().to_string());
    let (path, query) = target.split_once('?').unwrap_or((&target, ""));
    let query = query
        .split('&')
        .filter(|pair| !pair.is_empty())
        .map(|pair| {
            let (name, value) = pair.split_once('=').unwrap_or((pair, ""));
            (percent_decode(name), percent_decode(value))
        })
        .collect();
    log.lock().unwrap().push(Received {
        method: method.clone(),
        path: path.to_string(),
        query,
        authorization,
    });
    let (status, body) = {
        let mut script = script.lock().unwrap();
        match script.get_mut(&(method, path.to_string())) {
            Some(replies) if replies.len() > 1 => replies.remove(0),
            Some(replies) if replies.len() == 1 => replies[0].clone(),
            _ => (404, json!({"code": "not_found", "detail": "no such route"})),
        }
    };
    let body = body.to_string();
    let answer = format!(
        "HTTP/1.1 {status} Answer\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\
         Connection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.write_all(answer.as_bytes()).await;
    let _ = stream.shutdown().await;
}

/// `%XX` escapes decoded (the client encodes every byte but `A-Z a-z 0-9 - _ . ~`).
fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && let Some(hex) = s.get(i + 1..i + 3)
            && let Ok(b) = u8::from_str_radix(hex, 16)
        {
            out.push(b);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).expect("UTF-8 query")
}

/// `trace mcp` configured for `ci`, with its state under `scratch` and no
/// daemon to reach.
async fn start_mcp(ci: &FakeCi, scratch: &Path) -> Mcp {
    std::fs::create_dir_all(scratch.join("home")).expect("a scratch CODETRACER_HOME");
    let mut child = Command::new(mcp_harness::server_binary())
        .args(["trace", "mcp"])
        .env("CODETRACER_HOME", scratch.join("home"))
        // It outranks CODETRACER_HOME; an inherited one would move the tmp dir.
        .env_remove("CODETRACER_TMP_PATH")
        .env("TMPDIR", scratch)
        .env("CODETRACER_DAEMON_SOCK", scratch.join("no-daemon.sock"))
        .env("CODETRACER_CI_BASE_URL", &ci.origin)
        .env("CODETRACER_GATEWAY_TOKEN", TOKEN)
        .env_remove("CODETRACER_GATEWAY_SHARE_TOKEN")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .expect("start trace mcp");
    let stdin = child.stdin.take().unwrap();
    let stdout = BufReader::new(child.stdout.take().unwrap());
    let mut mcp = Mcp {
        child,
        stdin,
        stdout,
        next_id: 0,
    };
    let init = mcp
        .request(
            "initialize",
            json!({"protocolVersion": "2024-11-05", "clientInfo": {"name": "boundary-tools-test", "version": "1"}}),
        )
        .await;
    assert!(init.get("result").is_some(), "initialize: {init}");
    mcp
}

/// The API content of a tool's answer, after checking it is marked as
/// recorded, untrusted content.
fn content(answer: &str) -> Value {
    let v: Value = serde_json::from_str(answer).expect("a tool answer is JSON");
    assert_eq!(v["content_is_untrusted"], json!(true), "{answer}");
    v["content"].clone()
}

fn pairs(query: &[(&str, &str)]) -> Vec<(String, String)> {
    query
        .iter()
        .map(|(n, v)| (n.to_string(), v.to_string()))
        .collect()
}

/// Every filter is sent under the name the API reads, with its value as
/// given, and the configured token authenticates the request.
#[tokio::test]
async fn list_boundary_sessions_sends_each_filter_under_the_apis_name() {
    let scratch = tempfile::tempdir().unwrap();
    let listed = json!({"sessions": [{"recording_id": RECORDING}], "next_cursor": null});
    let ci = FakeCi::start(vec![(
        "GET",
        SESSIONS.to_string(),
        vec![(200, listed.clone())],
    )])
    .await;
    let mut mcp = start_mcp(&ci, scratch.path()).await;

    let answer = mcp
        .call_tool(
            "list_boundary_sessions",
            json!({
                "site": "shop.example",
                "from_time": "2026-12-01T00:00:00Z",
                "to_time": "2026-12-02T00:00:00Z",
                "experiment_arm": "checkout=B",
                "url_prefix": "https://shop.example/cart?x=1",
                "has_error": true,
                "replayable": false,
                "limit": 200,
                "cursor": "c1",
            }),
        )
        .await
        .expect("the listing");
    assert_eq!(content(&answer), listed);

    let answer = mcp
        .call_tool(
            "list_boundary_sessions",
            json!({"site": "shop.example", "has_error": false, "limit": 1}),
        )
        .await
        .expect("the second listing");
    assert_eq!(content(&answer), listed);
    mcp.stop().await;

    let received = ci.received();
    assert_eq!(received.len(), 2, "{received:?}");
    assert_eq!(received[0].method, "GET");
    assert_eq!(received[0].path, SESSIONS);
    assert_eq!(
        received[0].query,
        pairs(&[
            ("site", "shop.example"),
            ("from", "2026-12-01T00:00:00Z"),
            ("to", "2026-12-02T00:00:00Z"),
            ("arm", "checkout=B"),
            ("url", "https://shop.example/cart?x=1"),
            ("error", "true"),
            ("replayable", "false"),
            ("limit", "200"),
            ("cursor", "c1"),
        ])
    );
    assert_eq!(
        received[0].authorization.as_deref(),
        Some(format!("Bearer {TOKEN}").as_str())
    );
    assert_eq!(
        received[1].query,
        pairs(&[("site", "shop.example"), ("error", "false"), ("limit", "1")])
    );
}

/// The narrative is read at the `steps` granularity unless another is
/// asked for, by the tool and by the `boundary://` resource alike.
#[tokio::test]
async fn the_narrative_is_read_at_the_steps_granularity_by_default() {
    let scratch = tempfile::tempdir().unwrap();
    let route = format!("{SESSIONS}/{RECORDING}/narrative");
    let story = json!({"steps": [{"label": "Opened the cart"}]});
    let ci = FakeCi::start(vec![("GET", route.clone(), vec![(200, story.clone())])]).await;
    let mut mcp = start_mcp(&ci, scratch.path()).await;

    let answer = mcp
        .call_tool("get_session_narrative", json!({"recording_id": RECORDING}))
        .await
        .expect("the narrative");
    assert_eq!(content(&answer), story);
    mcp.call_tool(
        "get_session_narrative",
        json!({"recording_id": RECORDING, "granularity": "summary"}),
    )
    .await
    .expect("the summary");
    let resource = mcp
        .request(
            "resources/read",
            json!({"uri": format!("boundary://{RECORDING}/narrative")}),
        )
        .await;
    assert!(resource.get("result").is_some(), "{resource}");
    mcp.stop().await;

    let granularities: Vec<Vec<(String, String)>> =
        ci.received().into_iter().map(|r| r.query).collect();
    assert_eq!(
        granularities,
        [
            pairs(&[("granularity", "steps")]),
            pairs(&[("granularity", "summary")]),
            pairs(&[("granularity", "steps")]),
        ]
    );
}

/// The record kinds asked for travel as one comma-separated value, beside
/// the range and the limit (whose maximum is the API's own, 2000).
#[tokio::test]
async fn boundary_events_send_their_kinds_as_one_comma_separated_value() {
    let scratch = tempfile::tempdir().unwrap();
    let route = format!("{SESSIONS}/{RECORDING}/events");
    let events = json!({"records": [{"seq": 3, "kind": "Input"}]});
    let ci = FakeCi::start(vec![("GET", route.clone(), vec![(200, events.clone())])]).await;
    let mut mcp = start_mcp(&ci, scratch.path()).await;

    let answer = mcp
        .call_tool(
            "get_boundary_events",
            json!({
                "recording_id": RECORDING,
                "seq_from": 0,
                "seq_to": 10,
                "kinds": ["Input", "NetResponse"],
                "limit": 2000,
            }),
        )
        .await
        .expect("the events");
    assert_eq!(content(&answer), events);
    mcp.stop().await;

    let received = ci.received();
    assert_eq!(received.len(), 1, "{received:?}");
    assert_eq!(received[0].path, route);
    assert_eq!(
        received[0].query,
        pairs(&[
            ("seq_from", "0"),
            ("seq_to", "10"),
            ("kinds", "Input,NetResponse"),
            ("limit", "2000"),
        ])
    );
}

/// A replay the API reports pending (HTTP 202) is asked about again until
/// it is done, and the answer says both the API's state and the tool's.
#[tokio::test]
async fn materialize_session_waits_for_a_pending_replay() {
    let scratch = tempfile::tempdir().unwrap();
    let route = format!("{SESSIONS}/{RECORDING}/materialize");
    let ci = FakeCi::start(vec![(
        "POST",
        route.clone(),
        vec![
            (202, json!({"state": "queued"})),
            (200, json!({"state": "materialized", "trace_id": "t-1"})),
        ],
    )])
    .await;
    let mut mcp = start_mcp(&ci, scratch.path()).await;

    let answer = mcp
        .call_tool(
            "materialize_session",
            json!({"recording_id": RECORDING, "wait_seconds": 20}),
        )
        .await
        .expect("the materialisation");
    let answer = content(&answer);
    assert_eq!(answer["state"], json!("ready"), "{answer}");
    assert_eq!(answer["server_state"], json!("materialized"), "{answer}");
    assert_eq!(answer["trace_id"], json!("t-1"), "{answer}");
    assert_eq!(answer.get("divergence"), None, "{answer}");
    mcp.stop().await;

    let received = ci.received();
    assert_eq!(received.len(), 2, "asked again while pending: {received:?}");
    assert!(
        received
            .iter()
            .all(|r| r.method == "POST" && r.path == route),
        "{received:?}"
    );
}

/// A replay that diverged comes with its divergence report, read for the
/// same range; a divergence of the recording's own (a gap, a step no replay
/// passes) is `non_replayable` rather than `diverged`.
#[tokio::test]
async fn a_diverged_replay_comes_with_its_divergence_report() {
    let scratch = tempfile::tempdir().unwrap();
    let other = "0192f3e4-7c4a-7b2e-9d1f-3a5b7c9e1f21";
    let mismatch = json!({"kind": "CheckpointMismatch", "seq": 42});
    let gap = json!({"kind": "Gap", "seq": 7});
    let diverged = json!({"state": "diverged"});
    let ci = FakeCi::start(vec![
        (
            "POST",
            format!("{SESSIONS}/{RECORDING}/materialize"),
            vec![(200, diverged.clone())],
        ),
        (
            "GET",
            format!("{SESSIONS}/{RECORDING}/divergence"),
            vec![(200, mismatch.clone())],
        ),
        (
            "POST",
            format!("{SESSIONS}/{other}/materialize"),
            vec![(200, diverged.clone())],
        ),
        (
            "GET",
            format!("{SESSIONS}/{other}/divergence"),
            vec![(200, gap.clone())],
        ),
    ])
    .await;
    let mut mcp = start_mcp(&ci, scratch.path()).await;

    let answer = mcp
        .call_tool(
            "materialize_session",
            json!({"recording_id": RECORDING, "seq_from": 5, "seq_to": 50, "wait_seconds": 0}),
        )
        .await
        .expect("the diverged materialisation");
    let answer = content(&answer);
    assert_eq!(answer["state"], json!("diverged"), "{answer}");
    assert_eq!(answer["server_state"], json!("diverged"), "{answer}");
    assert_eq!(answer["divergence"], mismatch, "{answer}");

    let answer = mcp
        .call_tool(
            "materialize_session",
            json!({"recording_id": other, "wait_seconds": 0}),
        )
        .await
        .expect("the non-replayable materialisation");
    let answer = content(&answer);
    assert_eq!(answer["state"], json!("non_replayable"), "{answer}");
    assert_eq!(answer["divergence"], gap, "{answer}");
    mcp.stop().await;

    let received = ci.received();
    let divergence_read = received
        .iter()
        .find(|r| r.path == format!("{SESSIONS}/{RECORDING}/divergence"))
        .expect("the divergence report was read");
    assert_eq!(divergence_read.method, "GET");
    assert_eq!(
        divergence_read.query,
        pairs(&[("seq_from", "5"), ("seq_to", "50")]),
        "for the range materialised"
    );
}

/// `get_divergence_report` answers a replay still running as `running`,
/// and a session never materialised with what to do about it.
#[tokio::test]
async fn a_divergence_report_that_is_pending_or_missing_is_explained() {
    let scratch = tempfile::tempdir().unwrap();
    let missing = "0192f3e4-7c4a-7b2e-9d1f-3a5b7c9e1f22";
    let ci = FakeCi::start(vec![
        (
            "GET",
            format!("{SESSIONS}/{RECORDING}/divergence"),
            vec![(202, json!({"progress": 0.5}))],
        ),
        (
            "GET",
            format!("{SESSIONS}/{missing}/divergence"),
            vec![(
                404,
                json!({"code": "not_materialized", "detail": "no replay of this session"}),
            )],
        ),
    ])
    .await;
    let mut mcp = start_mcp(&ci, scratch.path()).await;

    let answer = mcp
        .call_tool("get_divergence_report", json!({"recording_id": RECORDING}))
        .await
        .expect("a pending report is an answer");
    let answer = content(&answer);
    assert_eq!(answer["state"], json!("running"), "{answer}");
    assert_eq!(answer["progress"], json!(0.5), "{answer}");

    let refusal = mcp
        .call_tool("get_divergence_report", json!({"recording_id": missing}))
        .await
        .expect_err("a missing report is an error");
    assert!(
        refusal.contains("call materialize_session first") && refusal.contains("not_materialized"),
        "{refusal}"
    );
    mcp.stop().await;
}

/// A refused token is answered with the variable that sets it.
#[tokio::test]
async fn a_refused_token_names_the_variable_that_sets_it() {
    let scratch = tempfile::tempdir().unwrap();
    let ci = FakeCi::start(vec![(
        "GET",
        SESSIONS.to_string(),
        vec![(
            401,
            json!({"code": "unauthorized", "detail": "token expired"}),
        )],
    )])
    .await;
    let mut mcp = start_mcp(&ci, scratch.path()).await;

    let refusal = mcp
        .call_tool("list_boundary_sessions", json!({"site": "shop.example"}))
        .await
        .expect_err("a 401 is an error");
    assert!(
        refusal.contains("HTTP 401")
            && refusal.contains("CODETRACER_GATEWAY_TOKEN")
            && refusal.contains("unauthorized: token expired"),
        "{refusal}"
    );
    mcp.stop().await;
}
