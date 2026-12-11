//! The MCP server's stdio transport and its `ct-observe` tools, driven
//! through the real `session-manager trace mcp` process.
//!
//! The server reads one JSON-RPC 2.0 message per line on stdin and writes
//! one message per line on stdout: the stdio transport of MCP 2024-11-05
//! (<https://spec.modelcontextprotocol.io/specification/2024-11-05/basic/transports/>),
//! carrying JSON-RPC 2.0 (<https://www.jsonrpc.org/specification>).  Each
//! request is answered before the next line is read, so these tests check
//! the ORDER of what the server writes: a line it should not have answered
//! shows up as the wrong next message, without any waiting.  The receive
//! timeout is only a guard against a server that hangs.
//!
//! The observability tools (`find_recordings_by_window`,
//! `find_recording_by_id`) run `ct-observe`, which `CT_OBSERVE_BIN` names.
//! Here it names [`StandIn`], a script that records the arguments it is run
//! with and prints JSON Lines rows the way `ct-observe --format jsonl`
//! does, so the tests check what the server asks `ct-observe` for and what
//! it makes of the answer.
//!
//! No daemon is involved: `CODETRACER_DAEMON_SOCK` names a path that cannot
//! exist, so a handler that reached for the daemon would fail rather than
//! start one.

#![cfg(unix)]
#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc;
use std::time::Duration;

use serde_json::{Value, json};

const SESSION_MANAGER: &str = env!("CARGO_BIN_EXE_session-manager");

/// How long one message may take before the test gives up on the server.
/// A hang guard only: no check depends on how fast the server answers.
const HANG_GUARD: Duration = Duration::from_secs(60);

/// `session-manager trace mcp` on stdio.
struct Server {
    child: Child,
    stdin: Option<ChildStdin>,
    /// The lines the server writes, read by a thread so that a missing
    /// answer ends in a failure rather than a blocked read.
    lines: mpsc::Receiver<String>,
    _home: tempfile::TempDir,
}

impl Server {
    /// Starts the server with a scratch `CODETRACER_HOME`, a daemon socket
    /// path that cannot exist, and `env` added to its environment.
    fn start(env: &[(&str, &Path)]) -> Server {
        let home = tempfile::tempdir().expect("a scratch CODETRACER_HOME");
        let mut command = Command::new(SESSION_MANAGER);
        command
            .args(["trace", "mcp"])
            .env("CODETRACER_HOME", home.path())
            // It outranks CODETRACER_HOME; an inherited one would move the tmp dir.
            .env_remove("CODETRACER_TMP_PATH")
            // `/dev/null` is not a directory, so no daemon can be started here.
            .env("CODETRACER_DAEMON_SOCK", "/dev/null/no-daemon.sock")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        for (name, value) in env {
            command.env(name, value);
        }
        let mut child = command.spawn().expect("start `session-manager trace mcp`");
        let stdin = child.stdin.take();
        let stdout = child.stdout.take().expect("the server's stdout");
        let (sender, lines) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                if sender.send(line).is_err() {
                    break;
                }
            }
        });
        Server {
            child,
            stdin,
            lines,
            _home: home,
        }
    }

    /// Writes `line` and a newline to the server's stdin.
    fn send_line(&mut self, line: &str) {
        let stdin = self.stdin.as_mut().expect("the server's stdin is open");
        writeln!(stdin, "{line}").expect("write to the server");
        stdin.flush().expect("flush the server's stdin");
    }

    fn send(&mut self, message: &Value) {
        self.send_line(&message.to_string());
    }

    /// The next line the server writes, which must be one JSON value.
    fn next_message(&self) -> Value {
        let line = self
            .lines
            .recv_timeout(HANG_GUARD)
            .unwrap_or_else(|e| panic!("the server wrote nothing more ({e})"));
        serde_json::from_str(&line)
            .unwrap_or_else(|e| panic!("the server wrote a line that is not JSON ({e}): {line:?}"))
    }

    /// Sends request `id` and returns the next message, which must answer it.
    fn request(&mut self, id: i64, method: &str, params: Value) -> Value {
        self.send(&json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}));
        let response = self.next_message();
        assert_eq!(
            response["id"], id,
            "the next message must answer request {id} ({method}): {response}"
        );
        assert_eq!(response["jsonrpc"], "2.0", "{response}");
        response
    }

    /// Calls `tool` as request `id`: the text of its result and whether the
    /// result is an error.
    fn call_tool(&mut self, id: i64, tool: &str, arguments: Value) -> (String, bool) {
        let response = self.request(
            id,
            "tools/call",
            json!({"name": tool, "arguments": arguments}),
        );
        let result = &response["result"];
        let text = result["content"][0]["text"]
            .as_str()
            .unwrap_or_else(|| panic!("a tool result with text: {response}"));
        (text.to_string(), result["isError"] == true)
    }

    /// Closes stdin and returns what the server wrote after the last
    /// message read, until it closed stdout; the server must then exit
    /// successfully.
    fn finish(mut self) -> Vec<String> {
        drop(self.stdin.take());
        let mut rest = Vec::new();
        loop {
            match self.lines.recv_timeout(HANG_GUARD) {
                Ok(line) => rest.push(line),
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    panic!("the server did not stop at the end of its input")
                }
            }
        }
        let status = self.child.wait().expect("wait for the server");
        assert!(
            status.success(),
            "the server exits successfully at the end of its input: {status}"
        );
        rest
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// The two rows [`StandIn`] prints.
fn rows() -> Value {
    json!([
        {"recording_id": "0193b1c2-7d4e-7a00-8000-00000000a001", "service": "checkout"},
        {"recording_id": "0193b1c2-7d4e-7a00-8000-00000000a002", "service": "payments"},
    ])
}

/// A stand-in `ct-observe`.  It records its arguments, one per line, in a
/// file, then prints [`rows`] as JSON Lines with a blank line between them;
/// for `--backend unreachable` it fails with a message on stderr instead.
struct StandIn {
    dir: tempfile::TempDir,
}

impl StandIn {
    fn new() -> StandIn {
        let dir = tempfile::tempdir().expect("a directory for the stand-in");
        let rows = rows();
        let script = format!(
            "#!/bin/sh\n\
             printf '%s\\n' \"$@\" > \"$CT_OBSERVE_STAND_IN_ARGUMENTS\"\n\
             case \" $* \" in\n\
             *' --backend unreachable '*) echo 'cannot reach the backend' >&2; exit 3 ;;\n\
             esac\n\
             printf '%s\\n' '{}' '' '{}'\n",
            rows[0], rows[1]
        );
        let path = dir.path().join("ct-observe");
        std::fs::write(&path, script).expect("write the stand-in");
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755))
            .expect("make the stand-in executable");
        StandIn { dir }
    }

    fn script(&self) -> PathBuf {
        self.dir.path().join("ct-observe")
    }

    fn record(&self) -> PathBuf {
        self.dir.path().join("arguments")
    }

    /// A server whose `ct-observe` is this stand-in.
    fn server(&self) -> Server {
        Server::start(&[
            ("CT_OBSERVE_BIN", &self.script()),
            ("CT_OBSERVE_STAND_IN_ARGUMENTS", &self.record()),
        ])
    }

    /// The subcommand and the `--flag value` pairs of the stand-in's last
    /// run, then forgets that run; `None` when it has not run since.
    fn last_run(&self) -> Option<(String, BTreeMap<String, String>)> {
        let text = match std::fs::read_to_string(self.record()) {
            Ok(text) => text,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return None,
            Err(e) => panic!("read the stand-in's arguments: {e}"),
        };
        std::fs::remove_file(self.record()).expect("forget the stand-in's run");
        let mut words = text.lines();
        let subcommand = words.next().expect("a subcommand").to_string();
        let mut flags = BTreeMap::new();
        while let Some(flag) = words.next() {
            assert!(flag.starts_with("--"), "a flag, not {flag:?}, in {text:?}");
            let value = words
                .next()
                .unwrap_or_else(|| panic!("{flag} has no value in {text:?}"));
            let earlier = flags.insert(flag.to_string(), value.to_string());
            assert!(earlier.is_none(), "{flag} is given twice in {text:?}");
        }
        Some((subcommand, flags))
    }
}

/// `subcommand` with `flags`, as [`StandIn::last_run`] reports a run.
fn run(subcommand: &str, flags: &[(&str, &str)]) -> Option<(String, BTreeMap<String, String>)> {
    let flags = flags
        .iter()
        .map(|(flag, value)| (flag.to_string(), value.to_string()))
        .collect();
    Some((subcommand.to_string(), flags))
}

/// One message per line: a line that is not JSON is answered with a parse
/// error that has a null id, empty and blank lines are no messages,
/// notifications are not answered whether or not the server knows them, an
/// unknown method is -32601, and the server stops at the end of its input
/// with nothing more to say.
#[test]
fn the_server_answers_each_request_line_and_nothing_else() {
    let mut server = Server::start(&[]);

    server.send_line("this is not JSON");
    let parse_error = server.next_message();
    assert_eq!(parse_error["jsonrpc"], "2.0", "{parse_error}");
    assert!(
        parse_error.get("id") == Some(&Value::Null),
        "a parse error answers with id null: {parse_error}"
    );
    assert_eq!(parse_error["error"]["code"], -32700, "{parse_error}");

    // If either of these were taken for a message, its parse error would be
    // the next line instead of the answer to `initialize`.
    server.send_line("");
    server.send_line(" \t ");
    let initialized = server.request(
        1,
        "initialize",
        json!({
            "protocolVersion": "2024-11-05",
            "capabilities": {},
            "clientInfo": {"name": "stdio-protocol-test", "version": "1"},
        }),
    );
    assert_eq!(
        initialized["result"]["protocolVersion"], "2024-11-05",
        "{initialized}"
    );

    server.send(&json!({"jsonrpc": "2.0", "method": "notifications/initialized"}));
    server.send(&json!({"jsonrpc": "2.0", "method": "notifications/not-a-notification"}));
    let unknown = server.request(2, "no/such/method", json!({}));
    assert_eq!(unknown["error"]["code"], -32601, "{unknown}");

    assert_eq!(server.finish(), Vec::<String>::new());
}

/// Both observability tools ask `ct-observe` for exactly what the call
/// names — the Grafana URL flag for `grafana-tempo` and the plain URL flag
/// for any other backend, the recording id as `--recording-id`, the
/// optional filters — and answer its JSON Lines rows as one JSON array.
#[test]
fn ct_observe_tools_ask_for_what_the_call_names_and_answer_its_rows() {
    let stand_in = StandIn::new();
    let mut server = stand_in.server();
    let from = "2026-12-01T10:00:00Z";
    let to = "2026-12-01T11:00:00Z";
    let traceql = "{ resource.service.name = \"checkout\" }";

    let (text, is_error) = server.call_tool(
        1,
        "find_recordings_by_window",
        json!({
            "backend": "grafana-tempo",
            "from_time": from,
            "to_time": to,
            "backend_url": "http://grafana.test:3000",
            "service": "checkout",
            "traceql": traceql,
            "datasource_uid": "tempo-main",
        }),
    );
    assert!(!is_error, "{text}");
    let answered: Value = serde_json::from_str(&text).expect("the rows as JSON");
    assert_eq!(answered, rows());
    assert_eq!(
        stand_in.last_run(),
        run(
            "extract",
            &[
                ("--backend", "grafana-tempo"),
                ("--from", from),
                ("--to", to),
                ("--format", "jsonl"),
                ("--grafana-url", "http://grafana.test:3000"),
                ("--service", "checkout"),
                ("--traceql", traceql),
                ("--datasource-uid", "tempo-main"),
            ],
        )
    );

    let (text, is_error) = server.call_tool(
        2,
        "find_recordings_by_window",
        json!({
            "backend": "jaeger",
            "from_time": from,
            "to_time": to,
            "backend_url": "http://jaeger.test:16686",
        }),
    );
    assert!(!is_error, "{text}");
    assert_eq!(
        stand_in.last_run(),
        run(
            "extract",
            &[
                ("--backend", "jaeger"),
                ("--from", from),
                ("--to", to),
                ("--format", "jsonl"),
                ("--url", "http://jaeger.test:16686"),
            ],
        )
    );

    let recording_id = "0193b1c2-7d4e-7a00-8000-00000000a001";
    let (text, is_error) = server.call_tool(
        3,
        "find_recording_by_id",
        json!({
            "backend": "grafana-tempo",
            "recording_id": recording_id,
            "backend_url": "http://grafana.test:3000",
            "datasource_uid": "tempo-main",
        }),
    );
    assert!(!is_error, "{text}");
    let answered: Value = serde_json::from_str(&text).expect("the rows as JSON");
    assert_eq!(answered, rows());
    assert_eq!(
        stand_in.last_run(),
        run(
            "trace",
            &[
                ("--backend", "grafana-tempo"),
                ("--recording-id", recording_id),
                ("--format", "jsonl"),
                ("--grafana-url", "http://grafana.test:3000"),
                ("--datasource-uid", "tempo-main"),
            ],
        )
    );

    assert_eq!(server.finish(), Vec::<String>::new());
}

/// A `ct-observe` that fails makes a tool error that carries what it said,
/// and a window without an end is refused before `ct-observe` runs.
#[test]
fn ct_observe_tools_report_a_failed_run_and_refuse_an_open_window() {
    let stand_in = StandIn::new();
    let mut server = stand_in.server();

    let (text, is_error) = server.call_tool(
        1,
        "find_recording_by_id",
        json!({"backend": "unreachable", "recording_id": "0193b1c2-7d4e-7a00-8000-00000000a001"}),
    );
    assert!(is_error, "{text}");
    assert!(text.contains("cannot reach the backend"), "{text}");
    assert!(stand_in.last_run().is_some(), "ct-observe was run");

    let (text, is_error) = server.call_tool(
        2,
        "find_recordings_by_window",
        json!({"backend": "jaeger", "from_time": "2026-12-01T10:00:00Z", "to_time": ""}),
    );
    assert_eq!(
        (text.as_str(), is_error),
        ("Missing required argument: to_time", true)
    );
    assert_eq!(stand_in.last_run(), None, "ct-observe is not run");

    assert_eq!(server.finish(), Vec::<String>::new());
}
