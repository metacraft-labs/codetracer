//! Behaviour tests of the MCP request handlers, against a stand-in daemon.
//!
//! The tool handlers are clients of the daemon: each opens a connection to
//! its Unix socket, sends DAP-framed requests and turns the answers into an
//! MCP result.  [`FakeDaemon`] listens on a socket of its own, records every
//! request it reads and answers each with what the test scripts, so a test
//! checks both sides of the exchange: what the agent gets back, and what the
//! daemon was asked (which trace, with which host-read setting, confined or
//! not, for which source location).  Its DAP framing is written here rather
//! than borrowed from the module under test, so a defect in the module's
//! framing cannot hide behind the same defect in the stand-in.
//!
//! No test here starts a real daemon.  A configuration that must not reach
//! one ([`no_daemon`]) names a socket under `/dev/null`, whose directory
//! cannot be created, so a handler that tried to connect would fail there
//! instead of auto-starting a daemon.
//!
//! The last section needs no daemon at all: it checks which file
//! `read_source_file` serves for a request, and how much of it, straight
//! from a recording on disk.

use std::sync::{Arc, Mutex};

use super::*;

// ---------------------------------------------------------------------------
// The stand-in daemon
// ---------------------------------------------------------------------------

/// What the stand-in daemon sends back for one request: any events first,
/// then the response.
type Answer = dyn Fn(&Value) -> Vec<Value> + Send + Sync;

/// A daemon stand-in listening on a Unix socket of its own.
///
/// Every request it reads is recorded, then answered with the messages its
/// [`Answer`] returns.  Each connection is served on its own, as the real
/// daemon serves each client; the handlers open one per tool call.
struct FakeDaemon {
    socket: PathBuf,
    requests: Arc<Mutex<Vec<Value>>>,
    accept: tokio::task::JoinHandle<()>,
    _dir: tempfile::TempDir,
}

impl FakeDaemon {
    /// Starts listening.  Must be called inside a Tokio runtime.
    fn start(answer: impl Fn(&Value) -> Vec<Value> + Send + Sync + 'static) -> FakeDaemon {
        assert!(
            std::env::var_os("CODETRACER_DAEMON_SOCK").is_none(),
            "CODETRACER_DAEMON_SOCK is set, so the handlers would connect there instead \
             of to the stand-in daemon; unset it to run these tests"
        );
        let dir = tempfile::tempdir().expect("a scratch directory");
        let socket = dir.path().join("daemon.sock");
        let listener =
            tokio::net::UnixListener::bind(&socket).expect("bind the stand-in daemon's socket");
        let requests = Arc::new(Mutex::new(Vec::new()));
        let answer: Arc<Answer> = Arc::new(answer);
        let recorded = Arc::clone(&requests);
        let accept = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(serve(stream, Arc::clone(&answer), Arc::clone(&recorded)));
            }
        });
        FakeDaemon {
            socket,
            requests,
            accept,
            _dir: dir,
        }
    }

    /// A confined server that reads no host sources, talking to this daemon.
    fn config(&self) -> McpServerConfig {
        McpServerConfig {
            daemon_socket_path: self.socket.clone(),
            daemon_pid_path: self.socket.with_extension("pid"),
            host_source_reads: HostSourceReads::Refused,
            unconfined_scripts: false,
            tool_allow_list: None,
        }
    }

    /// Every request read so far, in order.
    fn requests(&self) -> Vec<Value> {
        self.requests.lock().expect("the request log").clone()
    }

    /// The command of every request read so far, in order.
    fn commands(&self) -> Vec<String> {
        self.requests()
            .iter()
            .map(|r| r["command"].as_str().unwrap_or_default().to_string())
            .collect()
    }

    /// The `arguments` of every `command` request read so far, in order.
    fn sent(&self, command: &str) -> Vec<Value> {
        self.requests()
            .into_iter()
            .filter(|r| r["command"] == command)
            .map(|r| r["arguments"].clone())
            .collect()
    }
}

impl Drop for FakeDaemon {
    fn drop(&mut self) {
        self.accept.abort();
    }
}

/// Serves one connection: read a request, record it, write its answer.
async fn serve(
    mut stream: tokio::net::UnixStream,
    answer: Arc<Answer>,
    recorded: Arc<Mutex<Vec<Value>>>,
) {
    while let Some(request) = read_frame(&mut stream).await {
        recorded
            .lock()
            .expect("the request log")
            .push(request.clone());
        for message in answer(&request) {
            let body = message.to_string();
            let frame = format!("Content-Length: {}\r\n\r\n{body}", body.len());
            if stream.write_all(frame.as_bytes()).await.is_err() {
                return;
            }
        }
    }
}

/// Reads one DAP frame: a `Content-Length` header, a blank line and a JSON
/// body (the base protocol,
/// <https://microsoft.github.io/debug-adapter-protocol/overview#base-protocol>).
/// `None` at the end of the stream or on a malformed frame.
async fn read_frame(stream: &mut tokio::net::UnixStream) -> Option<Value> {
    let mut header = Vec::new();
    let mut byte = [0u8; 1];
    while !header.ends_with(b"\r\n\r\n") {
        if header.len() > 4096 || stream.read(&mut byte).await.ok()? == 0 {
            return None;
        }
        header.push(byte[0]);
    }
    let length: usize = std::str::from_utf8(&header)
        .ok()?
        .lines()
        .find_map(|line| line.strip_prefix("Content-Length:"))?
        .trim()
        .parse()
        .ok()?;
    let mut body = vec![0u8; length];
    stream.read_exact(&mut body).await.ok()?;
    serde_json::from_slice(&body).ok()
}

/// The daemon's successful response to `request`, carrying `body`.
fn ok(request: &Value, body: Value) -> Value {
    json!({
        "type": "response",
        "seq": 0,
        "request_seq": request["seq"],
        "command": request["command"],
        "success": true,
        "body": body,
    })
}

/// The daemon's failed response to `request`.
fn failed(request: &Value, message: &str) -> Value {
    json!({
        "type": "response",
        "seq": 0,
        "request_seq": request["seq"],
        "command": request["command"],
        "success": false,
        "message": message,
    })
}

/// A DAP event.
fn event(name: &str, body: Value) -> Value {
    json!({"type": "event", "seq": 0, "event": name, "body": body})
}

/// The metadata the stand-in daemon reports for a trace.
fn metadata() -> Value {
    json!({
        "language": "python",
        "totalEvents": 7,
        "sourceFiles": ["/w/main.py", "/w/lib/util.py"],
        "program": "main.py",
        "workdir": "/w",
    })
}

/// Answers a request with what `specific` returns for it; failing that,
/// answers `ct/open-trace` and `ct/trace-info` with [`metadata`] and refuses
/// any other command, as the daemon refuses one it does not serve.
fn answering(
    specific: impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static,
) -> impl Fn(&Value) -> Vec<Value> + Send + Sync + 'static {
    move |request| {
        specific(request).unwrap_or_else(|| match request["command"].as_str() {
            Some("ct/open-trace" | "ct/trace-info") => vec![ok(request, metadata())],
            other => vec![failed(request, &format!("unknown command {other:?}"))],
        })
    }
}

/// A daemon that answers `ct/exec-script` with `body`.
fn exec_daemon(body: Value) -> FakeDaemon {
    FakeDaemon::start(answering(move |request| {
        (request["command"] == "ct/exec-script").then(|| vec![ok(request, body.clone())])
    }))
}

/// A server configuration with no daemon behind it.  Its socket's directory
/// cannot be created (`/dev/null` is not a directory), so a handler that
/// tried to connect would fail there instead of auto-starting a daemon.
fn no_daemon() -> McpServerConfig {
    McpServerConfig {
        daemon_socket_path: PathBuf::from("/dev/null/daemon.sock"),
        daemon_pid_path: PathBuf::from("/dev/null/daemon.pid"),
        host_source_reads: HostSourceReads::Refused,
        unconfined_scripts: false,
        tool_allow_list: None,
    }
}

/// A trace path the stand-in daemon is asked about; nothing reads it.
const TRACE: &str = "/ct-mcp-handler-tests/trace";

/// `tools/call` of `name` with `arguments`, as a client sends it.
async fn call_tool(
    config: &McpServerConfig,
    traces: &mut HashMap<String, LoadedTrace>,
    name: &str,
    arguments: Value,
) -> Value {
    handle_tools_call(
        &json!(1),
        Some(&json!({"name": name, "arguments": arguments})),
        config,
        traces,
    )
    .await
}

/// A tool result's text, and whether the result is flagged `isError`.
fn tool_text(response: &Value) -> (&str, bool) {
    let result = &response["result"];
    let text = result["content"][0]["text"]
        .as_str()
        .unwrap_or_else(|| panic!("no text content in {response}"));
    (text, result["isError"] == json!(true))
}

/// The URIs `resources/list` offers for `traces`.
fn listed_uris(traces: &HashMap<String, LoadedTrace>) -> Vec<String> {
    let listed = handle_resources_list(&json!(1), traces);
    listed["result"]["resources"]
        .as_array()
        .expect("a resources array")
        .iter()
        .map(|r| r["uri"].as_str().expect("a uri").to_string())
        .collect()
}

/// A trace directory under `root` that carries an embedded copy of
/// `/w/src/app.py` with `content`, and lists nothing in its source list.
fn trace_with_embedded_copy(root: &std::path::Path, content: &str) -> PathBuf {
    let trace = root.join("trace");
    let copy = trace.join("files/w/src/app.py");
    std::fs::create_dir_all(copy.parent().expect("a parent")).expect("create files/");
    std::fs::write(&copy, content).expect("write the embedded copy");
    crate::trace_metadata::tests::write_trace_ct(&trace, "app.py", "/w", &[], &[], &[]);
    trace
}

/// The location the server must hand the daemon for the embedded copy of
/// `/w/src/app.py` in `trace`: the copy itself, never the requested path.
fn embedded_location(trace: &std::path::Path) -> String {
    trace
        .join("files")
        .canonicalize()
        .expect("canonical files/")
        .join("w/src/app.py")
        .to_string_lossy()
        .into_owned()
}

// ---------------------------------------------------------------------------
// exec_script and the fixed programs
// ---------------------------------------------------------------------------

/// The script, the trace, the documented default timeout, the session and
/// the host-read setting all reach the daemon; the answer is the script's
/// stdout, however many events and answers to other requests the daemon
/// broadcasts first; and the trace's resources become available.
#[tokio::test]
async fn exec_script_sends_the_script_and_answers_its_output() {
    let daemon = FakeDaemon::start(answering(|request| {
        (request["command"] == "ct/exec-script").then(|| {
            vec![
                event("output", json!({"category": "stdout", "output": "noise"})),
                // The daemon broadcasts backend answers to every client.
                json!({
                    "type": "response", "seq": 0, "request_seq": 99,
                    "command": "ct/load-flow", "success": true,
                    "body": {"stdout": "not this answer", "exitCode": 0},
                }),
                ok(
                    request,
                    json!({"stdout": "42\n", "stderr": "", "exitCode": 0}),
                ),
            ]
        })
    }));
    let mut traces = HashMap::new();
    let response = call_tool(
        &daemon.config(),
        &mut traces,
        "exec_script",
        json!({
            "trace_path": TRACE,
            "script": "print(6 * 7)",
            "timeout_seconds": null,
            "session_id": "debug-1",
        }),
    )
    .await;
    assert_eq!(tool_text(&response), ("42\n", false), "{response}");

    let sent = daemon.sent("ct/exec-script");
    assert_eq!(sent.len(), 1, "{:?}", daemon.commands());
    let request = &sent[0];
    assert_eq!(request["tracePath"], TRACE);
    assert_eq!(request["script"], "print(6 * 7)");
    assert_eq!(request["timeout"], 120, "the documented default timeout");
    assert_eq!(request["sessionId"], "debug-1");
    assert_eq!(request["hostSourceReads"], false, "{request}");
    assert!(
        request.get("unconfinedScripts").is_none(),
        "a confined server never asks for an unconfined script: {request}"
    );

    assert_eq!(
        listed_uris(&traces),
        [
            format!("trace://{TRACE}/info"),
            format!("trace://{TRACE}/source//w/main.py"),
            format!("trace://{TRACE}/source//w/lib/util.py"),
        ]
    );
}

/// `--allow-unconfined-scripts` and `--allow-host-source-reads` are what a
/// server started with them asks the daemon for; no timeout means the
/// default, and no session id is sent when none is given.
#[tokio::test]
async fn exec_script_on_an_unconfined_server_asks_for_unconfined_scripts() {
    let daemon = exec_daemon(json!({"stdout": "ok", "exitCode": 0}));
    let config = McpServerConfig {
        host_source_reads: HostSourceReads::Allowed,
        unconfined_scripts: true,
        ..daemon.config()
    };
    let mut traces = HashMap::new();
    let response = call_tool(
        &config,
        &mut traces,
        "exec_script",
        json!({"trace_path": TRACE, "script": "print('ok')"}),
    )
    .await;
    assert_eq!(tool_text(&response), ("ok", false), "{response}");
    let request = &daemon.sent("ct/exec-script")[0];
    assert_eq!(request["unconfinedScripts"], true, "{request}");
    assert_eq!(request["hostSourceReads"], true, "{request}");
    assert_eq!(request["timeout"], 120, "{request}");
    assert!(request.get("sessionId").is_none(), "{request}");
}

/// `timeout_seconds` is a number greater than 0 and at most 600 (the
/// schema's `exclusiveMinimum` and `maximum`), rounded up to whole seconds;
/// anything else is refused before the daemon is asked.
#[tokio::test]
async fn exec_script_timeout_is_positive_at_most_the_ceiling_and_rounded_up() {
    let daemon = exec_daemon(json!({"stdout": "", "exitCode": 0}));
    let config = daemon.config();
    let mut traces = HashMap::new();
    for (given, sent) in [
        (json!(0.5), 1),
        (json!(1.2), 2),
        (json!(30), 30),
        (json!(599.9), 600),
        (json!(600), 600),
    ] {
        let arguments = json!({"trace_path": TRACE, "script": "pass", "timeout_seconds": given});
        let response = call_tool(&config, &mut traces, "exec_script", arguments).await;
        assert!(!tool_text(&response).1, "{given} is accepted: {response}");
        let requests = daemon.sent("ct/exec-script");
        assert_eq!(
            requests.last().expect("a request")["timeout"],
            sent,
            "timeout_seconds {given}"
        );
    }
    for refused in [
        json!(0),
        json!(-1),
        json!(600.5),
        json!(601),
        json!("30"),
        json!(true),
    ] {
        let before = daemon.sent("ct/exec-script").len();
        let arguments = json!({"trace_path": TRACE, "script": "pass", "timeout_seconds": refused});
        let response = call_tool(&config, &mut traces, "exec_script", arguments).await;
        let (text, is_error) = tool_text(&response);
        assert!(is_error, "{refused} is refused: {response}");
        assert!(
            text.contains("greater than 0 and at most 600"),
            "{refused}: {text}"
        );
        assert_eq!(
            daemon.sent("ct/exec-script").len(),
            before,
            "a refused timeout reaches no daemon"
        );
    }
}

/// Every way a script run can go wrong is a tool error that says what
/// happened, with the output an agent needs to act on it.
#[tokio::test]
async fn exec_script_reports_what_went_wrong_as_a_tool_error() {
    let cases: Vec<(Value, Vec<String>)> = vec![
        (
            json!({"stdout": "partial", "stderr": "", "exitCode": -9, "outputLimitExceeded": true}),
            vec![
                format!(
                    "wrote more than {} bytes to one output stream",
                    crate::script_executor::MAX_SCRIPT_OUTPUT_BYTES
                ),
                "Output kept: partial".into(),
            ],
        ),
        (
            json!({"stdout": "", "stderr": "", "exitCode": -9, "timedOut": true}),
            vec!["Script execution timed out after 5 seconds".into()],
        ),
        (
            json!({"stdout": "", "stderr": "Killed", "exitCode": -9}),
            vec!["Error: Killed".into()],
        ),
        (
            json!({
                "stdout": "partial result",
                "stderr": "Traceback (most recent call last):\nValueError: bad",
                "exitCode": 1,
            }),
            vec![
                "Error: Traceback (most recent call last):\nValueError: bad".into(),
                "Output: partial result".into(),
            ],
        ),
        (
            json!({"stdout": "", "stderr": "", "exitCode": 3}),
            vec!["Script exited with code 3".into()],
        ),
    ];
    for (body, expected) in cases {
        let daemon = exec_daemon(body.clone());
        let mut traces = HashMap::new();
        let arguments = json!({"trace_path": TRACE, "script": "run()", "timeout_seconds": 5});
        let response = call_tool(&daemon.config(), &mut traces, "exec_script", arguments).await;
        let (text, is_error) = tool_text(&response);
        assert!(is_error, "{body}: {response}");
        for fragment in &expected {
            assert!(text.contains(fragment.as_str()), "{body}: {text:?}");
        }
        assert!(traces.is_empty(), "a failed run loads no trace: {body}");
    }

    // The daemon's own refusals: a missing trace is named as such, anything
    // else is passed on with the daemon's reason.
    for (message, expected) in [
        (
            "trace not found: /ct-mcp-handler-tests/trace",
            format!("Trace not found at '{TRACE}'"),
        ),
        (
            "python3 was not found in any absolute PATH directory",
            "Script execution failed: python3 was not found in any absolute PATH directory"
                .to_string(),
        ),
    ] {
        let daemon = FakeDaemon::start(answering(move |request| {
            (request["command"] == "ct/exec-script").then(|| vec![failed(request, message)])
        }));
        let mut traces = HashMap::new();
        let arguments = json!({"trace_path": TRACE, "script": "run()"});
        let response = call_tool(&daemon.config(), &mut traces, "exec_script", arguments).await;
        let (text, is_error) = tool_text(&response);
        assert!(is_error, "{message}: {response}");
        assert!(text.contains(&expected), "{message}: {text:?}");
    }
}

/// `get_recording_digest` and `get_failure_path` each run their own
/// program, with the digest tools' timeout rather than `exec_script`'s
/// default; arguments they refuse never reach the daemon.
#[tokio::test]
async fn digest_tools_run_their_own_program_with_their_own_timeout() {
    let daemon = exec_daemon(json!({"stdout": "summary", "exitCode": 0}));
    let config = daemon.config();
    let mut traces = HashMap::new();
    for (tool, program) in [
        (
            "get_recording_digest",
            "from codetracer.digest import digest",
        ),
        (
            "get_failure_path",
            "from codetracer.failure_path import failure_path",
        ),
    ] {
        let response = call_tool(&config, &mut traces, tool, json!({"trace_path": TRACE})).await;
        assert_eq!(
            tool_text(&response),
            ("summary", false),
            "{tool}: {response}"
        );
        let sent = daemon.sent("ct/exec-script");
        let request = sent.last().expect("a request");
        let script = request["script"].as_str().expect("a script");
        assert!(script.contains(program), "{tool} ran: {script}");
        assert_eq!(
            request["timeout"],
            crate::agent_digest_tools::SCRIPT_TIMEOUT_SECONDS,
            "{tool}"
        );
    }

    let before = daemon.sent("ct/exec-script").len();
    let response = call_tool(
        &config,
        &mut traces,
        "get_recording_digest",
        json!({"trace_path": TRACE, "budget_tokens": 5}),
    )
    .await;
    let (text, is_error) = tool_text(&response);
    assert!(is_error, "{response}");
    assert!(text.contains("budget_tokens must be"), "{text}");
    assert_eq!(daemon.sent("ct/exec-script").len(), before);
}

// ---------------------------------------------------------------------------
// trace_info and list_source_files
// ---------------------------------------------------------------------------

/// `trace_info` opens the trace, describes it from the daemon's metadata,
/// and makes its resources available, the info resource carrying the same
/// metadata.
#[tokio::test]
async fn trace_info_describes_the_trace_and_makes_its_resources_available() {
    let daemon = FakeDaemon::start(answering(|_| None));
    let config = daemon.config();
    let mut traces = HashMap::new();
    let response = call_tool(
        &config,
        &mut traces,
        "trace_info",
        json!({"trace_path": TRACE}),
    )
    .await;
    let (text, is_error) = tool_text(&response);
    assert!(!is_error, "{response}");
    for line in [
        "Trace Information",
        "Language: python",
        "Total events: 7",
        "Program: main.py",
        "Working dir: /w",
        "Source files: (2 files)",
        "- /w/main.py",
        "- /w/lib/util.py",
    ] {
        assert!(text.contains(line), "{line:?} missing from {text:?}");
    }
    assert_eq!(daemon.commands(), ["ct/open-trace", "ct/trace-info"]);
    for request in daemon.requests() {
        assert_eq!(request["arguments"]["tracePath"], TRACE, "{request}");
        assert_eq!(request["arguments"]["hostSourceReads"], false, "{request}");
    }

    let uri = format!("trace://{TRACE}/info");
    let read = handle_resources_read(&json!(2), Some(&json!({"uri": uri})), &config, &traces).await;
    let contents = &read["result"]["contents"][0];
    assert_eq!(contents["uri"], uri, "{read}");
    assert_eq!(contents["mimeType"], "application/json");
    let info: Value =
        serde_json::from_str(contents["text"].as_str().expect("text")).expect("JSON metadata");
    assert_eq!(
        info,
        json!({
            "tracePath": TRACE,
            "language": "python",
            "totalEvents": 7,
            "sourceFiles": ["/w/main.py", "/w/lib/util.py"],
            "program": "main.py",
            "workdir": "/w",
        })
    );
}

/// A trace the daemon cannot open is reported with the daemon's reason,
/// and nothing more is asked about it.
#[tokio::test]
async fn trace_info_stops_at_a_trace_that_does_not_open() {
    let daemon = FakeDaemon::start(answering(|request| {
        (request["command"] == "ct/open-trace")
            .then(|| vec![failed(request, "no recording at that path")])
    }));
    let mut traces = HashMap::new();
    let response = call_tool(
        &daemon.config(),
        &mut traces,
        "trace_info",
        json!({"trace_path": TRACE}),
    )
    .await;
    assert_eq!(
        tool_text(&response),
        ("Failed to open trace: no recording at that path", true),
        "{response}"
    );
    assert_eq!(daemon.commands(), ["ct/open-trace"]);
    assert!(traces.is_empty());
}

/// `list_source_files` answers the trace's source list, one file per line.
#[tokio::test]
async fn list_source_files_answers_one_file_per_line() {
    let daemon = FakeDaemon::start(answering(|_| None));
    let mut traces = HashMap::new();
    let response = call_tool(
        &daemon.config(),
        &mut traces,
        "list_source_files",
        json!({"trace_path": TRACE}),
    )
    .await;
    assert_eq!(
        tool_text(&response),
        ("/w/main.py\n/w/lib/util.py\n", false),
        "{response}"
    );
}

/// A failed metadata query is an error, not an empty source list.
#[tokio::test]
async fn list_source_files_reports_a_failed_info_query() {
    let daemon = FakeDaemon::start(answering(|request| {
        (request["command"] == "ct/trace-info").then(|| vec![failed(request, "index unreadable")])
    }));
    let mut traces = HashMap::new();
    let response = call_tool(
        &daemon.config(),
        &mut traces,
        "list_source_files",
        json!({"trace_path": TRACE}),
    )
    .await;
    assert_eq!(
        tool_text(&response),
        ("Failed to get trace info: index unreadable", true),
        "{response}"
    );
}

// ---------------------------------------------------------------------------
// read_source_file and the source resource
// ---------------------------------------------------------------------------

/// The daemon is asked for the location the server resolved (the embedded
/// copy), never the path the agent named, and its answer is served.
#[tokio::test]
async fn read_source_file_asks_the_daemon_for_the_resolved_copy() {
    let tmp = tempfile::tempdir().expect("scratch");
    let trace = trace_with_embedded_copy(tmp.path(), "# embedded copy\n");
    let daemon = FakeDaemon::start(answering(|request| {
        (request["command"] == "ct/py-read-source").then(|| {
            vec![ok(
                request,
                json!({"content": "# as the backend read it\n"}),
            )]
        })
    }));
    let mut traces = HashMap::new();
    let response = call_tool(
        &daemon.config(),
        &mut traces,
        "read_source_file",
        json!({"trace_path": trace, "file_path": "/w/src/app.py"}),
    )
    .await;
    assert_eq!(
        tool_text(&response),
        ("# as the backend read it\n", false),
        "{response}"
    );
    let sent = daemon.sent("ct/py-read-source");
    assert_eq!(sent.len(), 1, "{:?}", daemon.commands());
    assert_eq!(sent[0]["path"], embedded_location(&trace), "{}", sent[0]);
    assert_eq!(sent[0]["hostSourceReads"], false, "{}", sent[0]);
}

/// When the daemon cannot read the file, the server reads the location it
/// resolved itself.
#[tokio::test]
async fn read_source_file_falls_back_to_the_copy_when_the_daemon_cannot_read_it() {
    let tmp = tempfile::tempdir().expect("scratch");
    let trace = trace_with_embedded_copy(tmp.path(), "# embedded copy\n");
    let daemon = FakeDaemon::start(answering(|request| {
        (request["command"] == "ct/py-read-source").then(|| vec![failed(request, "no backend")])
    }));
    let mut traces = HashMap::new();
    let response = call_tool(
        &daemon.config(),
        &mut traces,
        "read_source_file",
        json!({"trace_path": trace, "file_path": "/w/src/app.py"}),
    )
    .await;
    assert_eq!(
        tool_text(&response),
        ("# embedded copy\n", false),
        "{response}"
    );
}

/// A file the recording does not carry is a tool error, and the daemon is
/// never asked to read it.
#[tokio::test]
async fn read_source_file_refuses_a_file_the_recording_does_not_carry() {
    let tmp = tempfile::tempdir().expect("scratch");
    let trace = trace_with_embedded_copy(tmp.path(), "# embedded copy\n");
    let outside = tmp.path().join("secret.txt");
    std::fs::write(&outside, "host secret").expect("write");
    let daemon = FakeDaemon::start(answering(|request| {
        (request["command"] == "ct/py-read-source")
            .then(|| vec![ok(request, json!({"content": "host secret"}))])
    }));
    let mut traces = HashMap::new();
    let response = call_tool(
        &daemon.config(),
        &mut traces,
        "read_source_file",
        json!({"trace_path": trace, "file_path": outside}),
    )
    .await;
    let (text, is_error) = tool_text(&response);
    assert!(is_error, "{response}");
    assert!(text.starts_with(NOT_IN_RECORDING), "{text}");
    assert!(daemon.sent("ct/py-read-source").is_empty());
}

/// Requests `resources/read` cannot serve are refused as invalid params
/// (-32602), before any daemon is asked.
#[tokio::test]
async fn resources_read_refuses_malformed_requests_as_invalid_params() {
    let config = no_daemon();
    let mut traces = HashMap::new();
    traces.insert(
        "/loaded".to_string(),
        LoadedTrace {
            language: "python".into(),
            total_events: 1,
            source_files: vec!["main.py".into()],
            program: "main.py".into(),
            workdir: "/w".into(),
        },
    );
    for (params, reason) in [
        (None, "Missing required parameter: uri"),
        (Some(json!({})), "Missing required parameter: uri"),
        (
            Some(json!({"uri": "file:///etc/passwd"})),
            "Expected URI starting with 'trace://'",
        ),
        (
            Some(json!({"uri": "boundary://not-a-uuid/narrative"})),
            "Expected boundary://<recording_id>/narrative",
        ),
        (
            Some(json!({"uri": "trace:///loaded/other"})),
            "Expected URI ending with '/info'",
        ),
        (
            Some(json!({"uri": "trace:///not/loaded/info"})),
            "Load the trace first",
        ),
        (
            Some(json!({"uri": "trace:///not/loaded/source/main.py"})),
            "Load the trace first",
        ),
    ] {
        let response = handle_resources_read(&json!(5), params.as_ref(), &config, &traces).await;
        assert_eq!(response["error"]["code"], -32602, "{params:?}: {response}");
        let message = response["error"]["message"].as_str().expect("a message");
        assert!(message.contains(reason), "{params:?}: {message}");
    }
}

/// The source resource of a loaded trace is read through the daemon at the
/// location the server resolved, as the agent named it in the URI.
#[tokio::test]
async fn resources_read_source_serves_the_copy_of_a_loaded_trace() {
    let tmp = tempfile::tempdir().expect("scratch");
    let trace = trace_with_embedded_copy(tmp.path(), "# embedded copy\n");
    let trace_path = trace.to_string_lossy().into_owned();
    let daemon = FakeDaemon::start(answering(|request| {
        (request["command"] == "ct/py-read-source").then(|| {
            vec![ok(
                request,
                json!({"content": "# as the backend read it\n"}),
            )]
        })
    }));
    let mut traces = HashMap::new();
    traces.insert(
        trace_path.clone(),
        LoadedTrace {
            language: "python".into(),
            total_events: 1,
            source_files: vec!["/w/src/app.py".into()],
            program: "app.py".into(),
            workdir: "/w".into(),
        },
    );
    let uri = format!("trace://{trace_path}/source//w/src/app.py");
    let response = handle_resources_read(
        &json!(6),
        Some(&json!({"uri": uri})),
        &daemon.config(),
        &traces,
    )
    .await;
    assert_eq!(
        response["result"]["contents"],
        json!([{"uri": uri, "mimeType": "text/plain", "text": "# as the backend read it\n"}]),
        "{response}"
    );
    assert_eq!(daemon.commands(), ["ct/open-trace", "ct/py-read-source"]);
    for request in daemon.requests() {
        assert_eq!(request["arguments"]["tracePath"], trace_path.as_str());
        assert_eq!(request["arguments"]["hostSourceReads"], false, "{request}");
    }
    assert_eq!(
        daemon.sent("ct/py-read-source")[0]["path"],
        embedded_location(&trace)
    );
}

/// A source resource naming a file the recording does not carry is refused
/// as invalid params, and the daemon is never asked to read it.
#[tokio::test]
async fn resources_read_source_refuses_a_file_the_recording_does_not_carry() {
    let tmp = tempfile::tempdir().expect("scratch");
    let trace = trace_with_embedded_copy(tmp.path(), "# embedded copy\n");
    let trace_path = trace.to_string_lossy().into_owned();
    let outside = tmp.path().join("secret.txt");
    std::fs::write(&outside, "host secret").expect("write");
    let daemon = FakeDaemon::start(answering(|request| {
        (request["command"] == "ct/py-read-source")
            .then(|| vec![ok(request, json!({"content": "host secret"}))])
    }));
    let mut traces = HashMap::new();
    traces.insert(
        trace_path.clone(),
        LoadedTrace {
            language: "python".into(),
            total_events: 1,
            source_files: vec![],
            program: "app.py".into(),
            workdir: "/w".into(),
        },
    );
    let uri = format!("trace://{trace_path}/source/{}", outside.display());
    let response = handle_resources_read(
        &json!(7),
        Some(&json!({"uri": uri})),
        &daemon.config(),
        &traces,
    )
    .await;
    assert_eq!(response["error"]["code"], -32602, "{response}");
    let message = response["error"]["message"].as_str().expect("a message");
    assert!(message.starts_with(NOT_IN_RECORDING), "{message}");
    assert!(daemon.sent("ct/py-read-source").is_empty());
}

/// A loaded trace the daemon can no longer open is an internal error with
/// the daemon's reason; the file is not read.
#[tokio::test]
async fn resources_read_source_stops_at_a_trace_that_does_not_open() {
    let tmp = tempfile::tempdir().expect("scratch");
    let trace = trace_with_embedded_copy(tmp.path(), "# embedded copy\n");
    let trace_path = trace.to_string_lossy().into_owned();
    let daemon = FakeDaemon::start(answering(|request| {
        (request["command"] == "ct/open-trace").then(|| vec![failed(request, "recording removed")])
    }));
    let mut traces = HashMap::new();
    traces.insert(
        trace_path.clone(),
        LoadedTrace {
            language: "python".into(),
            total_events: 1,
            source_files: vec![],
            program: "app.py".into(),
            workdir: "/w".into(),
        },
    );
    let uri = format!("trace://{trace_path}/source//w/src/app.py");
    let response = handle_resources_read(
        &json!(8),
        Some(&json!({"uri": uri})),
        &daemon.config(),
        &traces,
    )
    .await;
    assert_eq!(response["error"]["code"], -32603, "{response}");
    assert_eq!(
        response["error"]["message"],
        "Failed to open trace: recording removed"
    );
    assert_eq!(daemon.commands(), ["ct/open-trace"]);
}

// ---------------------------------------------------------------------------
// resources/list, prompts, tool routing
// ---------------------------------------------------------------------------

/// Loaded traces are listed in path order, whatever order they were loaded
/// in, and each source resource is named by its file's path.
#[test]
fn resources_list_orders_traces_by_path_and_names_sources_by_their_path() {
    let paths = [
        "/traces/run-5",
        "/traces/run-2",
        "/traces/run-8",
        "/traces/run-1",
        "/traces/run-7",
        "/traces/run-3",
        "/traces/run-6",
        "/traces/run-4",
    ];
    let mut traces = HashMap::new();
    for path in paths {
        traces.insert(
            path.to_string(),
            LoadedTrace {
                language: "python".into(),
                total_events: 1,
                source_files: vec![format!("{path}/main.py")],
                program: "main.py".into(),
                workdir: path.into(),
            },
        );
    }
    let listed = handle_resources_list(&json!(1), &traces);
    let resources = listed["result"]["resources"].as_array().expect("resources");
    let info: Vec<&str> = resources
        .iter()
        .filter(|r| r["name"] == "Trace Info")
        .map(|r| r["uri"].as_str().expect("a uri"))
        .collect();
    let mut sorted = paths.to_vec();
    sorted.sort_unstable();
    let expected: Vec<String> = sorted.iter().map(|p| format!("trace://{p}/info")).collect();
    assert_eq!(info, expected);
    for resource in resources.iter().filter(|r| r["mimeType"] == "text/plain") {
        let uri = resource["uri"].as_str().expect("a uri");
        let (_, file) = uri.split_once("/source/").expect("a source URI");
        assert_eq!(resource["name"], file, "{resource}");
    }
}

/// `prompts/get` answers the API reference as a user message, and refuses
/// a prompt it does not have as invalid params.
#[test]
fn prompts_get_answers_the_reference_as_a_user_message_and_refuses_unknown_names() {
    let known = handle_prompts_get(&json!(1), Some(&json!({"name": "trace_query_api"})));
    let message = &known["result"]["messages"][0];
    assert_eq!(message["role"], "user", "{known}");
    assert_eq!(message["content"]["type"], "text");
    assert_eq!(message["content"]["text"], trace_query_api_reference());

    for params in [
        Some(json!({"name": "no_such_prompt"})),
        Some(json!({})),
        None,
    ] {
        let response = handle_prompts_get(&json!(2), params.as_ref());
        assert_eq!(response["error"]["code"], -32602, "{params:?}: {response}");
    }
}

/// `find_recording_by_id` asks for the recording it looks up.
#[tokio::test]
async fn find_recording_by_id_asks_for_a_recording_id() {
    let mut traces = HashMap::new();
    let response = call_tool(
        &no_daemon(),
        &mut traces,
        "find_recording_by_id",
        json!({"backend": "jaeger"}),
    )
    .await;
    assert_eq!(
        tool_text(&response),
        ("Missing required argument: recording_id", true),
        "{response}"
    );
}

/// A boundary-session tool's refusal is a tool error, not a result.
#[tokio::test]
async fn boundary_tool_refusals_are_tool_errors() {
    let mut traces = HashMap::new();
    for (tool, arguments, reason) in [
        (
            "get_session_narrative",
            json!({}),
            "Missing required argument: recording_id",
        ),
        (
            "get_boundary_events",
            json!({"recording_id": "not-a-uuid"}),
            "must be a UUID",
        ),
    ] {
        let response = call_tool(&no_daemon(), &mut traces, tool, arguments).await;
        let (text, is_error) = tool_text(&response);
        assert!(is_error, "{tool}: {response}");
        assert!(text.contains(reason), "{tool}: {text}");
    }
}

// ---------------------------------------------------------------------------
// get_value_origin and resolve_variable_step
// ---------------------------------------------------------------------------

/// The chain the stand-in backend answers: `c = b` on line 11 observed on
/// line 12, from `b = 2` on line 7.
fn two_hop_chain(source_text: &str) -> Value {
    json!({
        "queryVariable": "c",
        "queryStepId": 40,
        "hops": [
            {
                "stepId": 31,
                "location": {"path": "/w/src/app.py", "line": 12},
                "sourceText": source_text,
                "kind": "assignment",
                "sourceVariable": "b",
            },
            {
                "stepId": 20,
                "location": {"path": "/w/src/app.py", "line": 8},
                "sourceText": source_text,
                "kind": "literal",
                "sourceVariable": null,
            },
        ],
        "terminator": {"kind": "literal"},
        "confidence": "exact",
    })
}

/// A daemon whose trace (backend 7) lists `sources`, whose replay stops at
/// `landed` when continued, and whose backend answers `chain`.
fn origin_daemon(sources: Vec<&'static str>, landed: Value, chain: Value) -> FakeDaemon {
    FakeDaemon::start(move |request| match request["command"].as_str() {
        Some("ct/open-trace") => vec![ok(
            request,
            json!({
                "backendId": 7,
                "language": "python",
                "totalEvents": 40,
                "sourceFiles": sources,
                "program": "app.py",
                "workdir": "/w",
            }),
        )],
        Some("setBreakpoints") => vec![ok(request, json!({"breakpoints": [{"verified": true}]}))],
        Some("continue") => vec![
            event("stopped", json!({"reason": "breakpoint", "threadId": 1})),
            event("ct/complete-move", json!({"location": landed})),
            ok(request, json!({})),
        ],
        Some("ct/originChain") => vec![ok(request, chain.clone())],
        other => vec![failed(request, &format!("unknown command {other:?}"))],
    })
}

/// The query line the origin tests ask about, where the replay stops.
fn line_12() -> Value {
    json!({"path": "/w/src/app.py", "line": 12})
}

/// `get_value_origin` resolves the path against the recorded sources, runs
/// to the line on the trace's own backend, asks for the chain with the
/// caller's hop budget (16 by default) and answers it, rendered and as JSON.
#[tokio::test]
async fn get_value_origin_runs_to_the_line_and_answers_the_chain() {
    let chain = two_hop_chain("    c = b");
    let daemon = origin_daemon(
        vec!["/w/src/app.py", "/w/lib/util.py"],
        line_12(),
        chain.clone(),
    );
    let config = daemon.config();
    let mut traces = HashMap::new();
    let arguments = json!({"trace_path": TRACE, "path": "app.py", "line": 12, "variable": "c"});
    let response = call_tool(&config, &mut traces, "get_value_origin", arguments).await;
    let (text, is_error) = tool_text(&response);
    assert!(!is_error, "{response}");
    let pretty = serde_json::to_string_pretty(&chain).expect("JSON");
    assert!(
        text.ends_with(&format!("Canonical OriginChain JSON:\n{pretty}")),
        "{text}"
    );
    assert!(!text.contains("Note:"), "{text}");

    let breakpoints = daemon.sent("setBreakpoints");
    assert_eq!(breakpoints[0]["source"]["path"], "/w/src/app.py");
    assert_eq!(breakpoints[0]["breakpoints"], json!([{"line": 12}]));
    assert_eq!(breakpoints[0]["replay-id"], 7);
    assert_eq!(daemon.sent("continue")[0]["replay-id"], 7);
    let query = &daemon.sent("ct/originChain")[0];
    assert_eq!(query["variableName"], "c");
    assert_eq!(query["maxHops"], 16, "the documented default hop budget");
    assert_eq!(query["replay-id"], 7);
    assert!(
        listed_uris(&traces).contains(&format!("trace://{TRACE}/info")),
        "the trace's resources become available"
    );

    let arguments = json!({
        "trace_path": TRACE, "path": "app.py", "line": 12, "variable": "c", "max_hops": 5,
    });
    let response = call_tool(&config, &mut traces, "get_value_origin", arguments).await;
    assert!(!tool_text(&response).1, "{response}");
    assert_eq!(daemon.sent("ct/originChain")[1]["maxHops"], 5);
}

/// When the replay stops somewhere other than the query line, neither tool
/// answers about the step it stopped on.
#[tokio::test]
async fn origin_tools_refuse_to_answer_about_a_line_the_replay_did_not_stop_on() {
    for tool in ["get_value_origin", "resolve_variable_step"] {
        let daemon = origin_daemon(
            vec!["/w/src/app.py"],
            json!({"path": "/w/src/app.py", "line": 30}),
            two_hop_chain("    c = b"),
        );
        let mut traces = HashMap::new();
        let arguments =
            json!({"trace_path": TRACE, "path": "/w/src/app.py", "line": 12, "variable": "c"});
        let response = call_tool(&daemon.config(), &mut traces, tool, arguments).await;
        let (text, is_error) = tool_text(&response);
        assert!(is_error, "{tool}: {response}");
        assert!(
            text.contains("/w/src/app.py:12 was never hit")
                && text.contains("stopped at /w/src/app.py:30"),
            "{tool}: {text}"
        );
        assert!(daemon.sent("ct/originChain").is_empty(), "{tool}");
    }
}

/// Both origin tools check their arguments before anything is asked of a
/// daemon: a 1-based line, a non-empty path, variable and trace path.
#[tokio::test]
async fn origin_tools_check_their_arguments_before_asking_the_daemon() {
    let config = no_daemon();
    let mut traces = HashMap::new();
    let line = "Missing required argument: line (1-based line number)";
    for tool in ["get_value_origin", "resolve_variable_step"] {
        for (arguments, expected) in [
            (
                json!({"trace_path": TRACE, "path": "app.py", "line": 0, "variable": "c"}),
                line,
            ),
            (
                json!({"trace_path": TRACE, "path": "app.py", "line": -3, "variable": "c"}),
                line,
            ),
            (
                json!({"trace_path": TRACE, "path": "app.py", "line": "12", "variable": "c"}),
                line,
            ),
            (
                json!({"trace_path": TRACE, "path": "app.py", "line": 12, "variable": ""}),
                "Missing required argument: variable",
            ),
            (
                json!({"trace_path": TRACE, "line": 12, "variable": "c"}),
                "Missing required argument: path (source file of the query line)",
            ),
            (
                json!({"trace_path": "", "path": "app.py", "line": 12, "variable": "c"}),
                "Missing required argument: trace_path",
            ),
        ] {
            let response = call_tool(&config, &mut traces, tool, arguments.clone()).await;
            assert_eq!(
                tool_text(&response),
                (expected, true),
                "{tool} {arguments}: {response}"
            );
        }
    }
}

/// `resolve_variable_step` asks for one hop, whatever hop budget the caller
/// passes, and answers the chain's first hop: where the value is observed
/// and the statement that assigned it.
#[tokio::test]
async fn resolve_variable_step_answers_the_first_hop_with_a_one_hop_query() {
    let daemon = origin_daemon(vec!["/w/src/app.py"], line_12(), two_hop_chain("    c = b"));
    let mut traces = HashMap::new();
    let arguments = json!({
        "trace_path": TRACE, "path": "app.py", "line": 12, "variable": "c", "max_hops": 5,
    });
    let response = call_tool(
        &daemon.config(),
        &mut traces,
        "resolve_variable_step",
        arguments,
    )
    .await;
    let (text, is_error) = tool_text(&response);
    assert!(!is_error, "{response}");
    let answer: Value = serde_json::from_str(text).expect("a JSON answer");
    assert_eq!(
        answer,
        json!({
            "variable": "c",
            "stepId": 31,
            "location": {"path": "/w/src/app.py", "line": 12},
            "assignment": "    c = b",
            "originKind": "assignment",
            "sourceVariable": "b",
        })
    );
    assert_eq!(daemon.sent("ct/originChain")[0]["maxHops"], 1);
}

/// A chain with no hop is an error naming the variable, not an empty answer.
#[tokio::test]
async fn resolve_variable_step_without_an_assignment_is_an_error() {
    let daemon = origin_daemon(
        vec!["/w/src/app.py"],
        line_12(),
        json!({"queryVariable": "c", "hops": [], "terminator": {"kind": "parameter"}}),
    );
    let mut traces = HashMap::new();
    let arguments = json!({"trace_path": TRACE, "path": "app.py", "line": 12, "variable": "c"});
    let response = call_tool(
        &daemon.config(),
        &mut traces,
        "resolve_variable_step",
        arguments,
    )
    .await;
    let (text, is_error) = tool_text(&response);
    assert!(is_error, "{response}");
    assert!(
        text.starts_with("No assignment to \"c\" is recorded on the path reaching app.py:12"),
        "{text}"
    );
}

/// The query path is resolved against the recorded sources: an exact entry
/// wins, a suffix must name whole trailing components of exactly one entry,
/// and a path that names no entry, or several, is refused before a
/// breakpoint is set.
#[tokio::test]
async fn origin_tools_resolve_the_path_against_the_recorded_sources() {
    for (sources, requested, resolved) in [
        (vec!["/w/src/main.py"], "src/main.py", Ok("/w/src/main.py")),
        (
            vec!["src/main.py", "lib/src/main.py"],
            "src/main.py",
            Ok("src/main.py"),
        ),
        (
            vec!["/w/src/main.py", "/w/tests/main.py"],
            "main.py",
            Err("is ambiguous within this trace"),
        ),
        (
            vec!["main.py"],
            "app/main.py",
            Err("is not part of this trace"),
        ),
        (
            vec!["/w/src/domain.py"],
            "main.py",
            Err("is not part of this trace"),
        ),
    ] {
        let daemon = origin_daemon(
            sources.clone(),
            json!({"path": "/w/src/main.py", "line": 3}),
            two_hop_chain("x = 1"),
        );
        let mut traces = HashMap::new();
        let arguments = json!({"trace_path": TRACE, "path": requested, "line": 3, "variable": "x"});
        let response =
            call_tool(&daemon.config(), &mut traces, "get_value_origin", arguments).await;
        let (text, is_error) = tool_text(&response);
        let breakpoints = daemon.sent("setBreakpoints");
        match resolved {
            Ok(path) => {
                assert!(!is_error, "{sources:?} {requested}: {text}");
                assert_eq!(
                    breakpoints[0]["source"]["path"], path,
                    "{sources:?} {requested}"
                );
            }
            Err(reason) => {
                assert!(is_error, "{sources:?} {requested}: {text}");
                assert!(text.contains(reason), "{sources:?} {requested}: {text}");
                assert!(breakpoints.is_empty(), "{sources:?} {requested}");
            }
        }
    }
}

/// A server that reads no host sources says why the hops on a file the
/// recording lists but carries no copy of have no source text; it says
/// nothing when those hops have text, or when it does read host sources.
#[tokio::test]
async fn origin_answers_say_why_source_text_is_missing() {
    let tmp = tempfile::tempdir().expect("scratch");
    let trace = tmp.path().join("trace");
    std::fs::create_dir_all(&trace).expect("trace dir");
    crate::trace_metadata::tests::write_trace_ct(
        &trace,
        "app.py",
        "/w",
        &[],
        &["/w/src/app.py"],
        &[],
    );
    let note = "source text is left empty for /w/src/app.py: the recording carries no copy \
                of it, and this server does not read sources from the host (it was started \
                without --allow-host-source-reads)";
    let arguments = json!({"trace_path": trace, "path": "app.py", "line": 12, "variable": "c"});

    let daemon = origin_daemon(vec!["/w/src/app.py"], line_12(), two_hop_chain(""));
    let mut traces = HashMap::new();
    let origin = call_tool(
        &daemon.config(),
        &mut traces,
        "get_value_origin",
        arguments.clone(),
    )
    .await;
    let (text, is_error) = tool_text(&origin);
    assert!(!is_error, "{origin}");
    assert!(text.contains(&format!("\n\nNote: {note}")), "{text}");
    let step = call_tool(
        &daemon.config(),
        &mut traces,
        "resolve_variable_step",
        arguments.clone(),
    )
    .await;
    let answer: Value = serde_json::from_str(tool_text(&step).0).expect("a JSON answer");
    assert_eq!(answer["sourceTextNote"], note, "{answer}");

    // Hops that do carry their text need no note.
    let daemon = origin_daemon(vec!["/w/src/app.py"], line_12(), two_hop_chain("    c = b"));
    let origin = call_tool(
        &daemon.config(),
        &mut traces,
        "get_value_origin",
        arguments.clone(),
    )
    .await;
    assert!(!tool_text(&origin).0.contains("Note:"), "{origin}");
    let step = call_tool(
        &daemon.config(),
        &mut traces,
        "resolve_variable_step",
        arguments.clone(),
    )
    .await;
    assert!(!tool_text(&step).0.contains("sourceTextNote"), "{step}");

    // Nor does a server that reads host sources: the setting is not why.
    let daemon = origin_daemon(vec!["/w/src/app.py"], line_12(), two_hop_chain(""));
    let config = McpServerConfig {
        host_source_reads: HostSourceReads::Allowed,
        ..daemon.config()
    };
    let origin = call_tool(&config, &mut traces, "get_value_origin", arguments).await;
    assert!(!tool_text(&origin).0.contains("Note:"), "{origin}");
}

// ---------------------------------------------------------------------------
// What a recording's source list lets the server read
// ---------------------------------------------------------------------------

/// A request with a `..` component is refused before any lookup, and a
/// source-list entry with one is ignored, even where the recorded working
/// directory would make the two name the same file.
#[test]
fn dot_dot_in_a_request_or_a_source_list_entry_is_refused() {
    let tmp = tempfile::tempdir().expect("scratch");
    let root = tmp.path();
    std::fs::create_dir_all(root.join("project")).expect("project dir");
    std::fs::write(root.join("a.py"), "outside").expect("write");
    std::fs::write(root.join("secret.txt"), "host secret").expect("write");
    // The recorded working directory is recording content, `..` and all.
    let workdir = format!("{}/project/..", root.display());
    let listed_entry = format!("{workdir}/secret.txt");
    let trace = root.join("trace");
    std::fs::create_dir_all(&trace).expect("trace dir");
    crate::trace_metadata::tests::write_trace_ct(
        &trace,
        "app.py",
        &workdir,
        &[],
        &["a.py", listed_entry.as_str()],
        &[],
    );
    let trace = trace.to_str().expect("UTF-8");

    // Names the listed relative entry `a.py` under that working directory.
    let request = format!("{workdir}/a.py");
    let err = read_source_from_trace_dir(trace, &request, HostSourceReads::Allowed)
        .expect_err("a request with `..` is refused");
    assert!(err.starts_with(NOT_IN_RECORDING), "{err}");

    // Names the listed absolute entry, which has a `..` component.
    let err = read_source_from_trace_dir(trace, "secret.txt", HostSourceReads::Allowed)
        .expect_err("an entry with `..` is ignored");
    assert!(err.starts_with(NOT_IN_RECORDING), "{err}");
    assert!(!err.contains("host secret"), "{err}");
}

/// A request may name an absolute source-list entry by its path relative
/// to the recorded working directory; it is then read from the host only
/// with host reads allowed.
#[test]
fn a_relative_request_names_an_absolute_entry_under_the_recorded_workdir() {
    let tmp = tempfile::tempdir().expect("scratch");
    let workdir = tmp.path().join("project");
    let source = workdir.join("src/main.py");
    std::fs::create_dir_all(source.parent().expect("a parent")).expect("src dir");
    std::fs::write(&source, "print('main')").expect("write");
    let trace = tmp.path().join("trace");
    std::fs::create_dir_all(&trace).expect("trace dir");
    crate::trace_metadata::tests::write_trace_ct(
        &trace,
        "main.py",
        workdir.to_str().expect("UTF-8"),
        &[],
        &[source.to_str().expect("UTF-8")],
        &[],
    );
    let trace = trace.to_str().expect("UTF-8");

    assert_eq!(
        read_source_from_trace_dir(trace, "src/main.py", HostSourceReads::Allowed)
            .expect("served from the host"),
        "print('main')"
    );
    let err = read_source_from_trace_dir(trace, "src/main.py", HostSourceReads::Refused)
        .expect_err("not without host reads");
    assert!(err.starts_with(NOT_EMBEDDED), "{err}");
}

/// A file the source list names but that is missing on this host is an I/O
/// failure on a file of the recording, not "not in the recording".
#[test]
fn a_listed_file_missing_on_disk_is_not_reported_as_outside_the_recording() {
    let tmp = tempfile::tempdir().expect("scratch");
    let gone = tmp.path().join("gone.py");
    let trace = tmp.path().join("trace");
    std::fs::create_dir_all(&trace).expect("trace dir");
    crate::trace_metadata::tests::write_trace_ct(
        &trace,
        "gone.py",
        "",
        &[],
        &[gone.to_str().expect("UTF-8")],
        &[],
    );
    let trace = trace.to_str().expect("UTF-8");

    let err = read_source_from_trace_dir(
        trace,
        gone.to_str().expect("UTF-8"),
        HostSourceReads::Allowed,
    )
    .expect_err("the file is not there");
    assert!(err.starts_with("source file not found"), "{err}");
    assert!(!err.starts_with(NOT_IN_RECORDING), "{err}");
}

/// An empty path names no file of the recording, and the refusal says it
/// is empty.  `Path` arithmetic alone would not refuse it: joined to the
/// recorded working directory it is that directory, so a recording whose
/// working directory is also a source-list entry (recording content can
/// name anything, a host file included) would otherwise have that entry
/// served for an empty path.
#[test]
fn an_empty_path_names_no_file_of_the_recording() {
    let tmp = tempfile::tempdir().expect("scratch");
    let host_file = tmp.path().join("notes.txt");
    std::fs::write(&host_file, "host notes").expect("write");
    let host_file = host_file.to_str().expect("UTF-8");
    let trace = tmp.path().join("trace");
    std::fs::create_dir_all(&trace).expect("trace dir");
    crate::trace_metadata::tests::write_trace_ct(
        &trace,
        "app.py",
        host_file,
        &[],
        &[host_file],
        &[],
    );
    let trace = trace.to_str().expect("UTF-8");

    for host_reads in [HostSourceReads::Refused, HostSourceReads::Allowed] {
        let err = read_source_from_trace_dir(trace, "", host_reads)
            .expect_err("an empty path names nothing");
        assert!(
            err.starts_with(NOT_IN_RECORDING) && err.contains("empty"),
            "{host_reads:?}: {err}"
        );
    }
}

/// The server serves a source file of up to 16 MiB from the file system,
/// whole, and refuses a longer one rather than truncating it.
#[test]
fn read_source_file_serves_at_most_sixteen_mebibytes() {
    let tmp = tempfile::tempdir().expect("scratch");
    let files = tmp.path().join("trace/files");
    std::fs::create_dir_all(&files).expect("files dir");
    let limit = usize::try_from(MAX_SOURCE_FILE_BYTES).expect("fits");
    assert_eq!(limit, 16 * 1024 * 1024, "the documented limit");
    std::fs::write(files.join("at-limit.txt"), "a".repeat(limit)).expect("write");
    std::fs::write(files.join("over-limit.txt"), "a".repeat(limit + 1)).expect("write");
    let trace = tmp.path().join("trace");
    let trace = trace.to_str().expect("UTF-8");

    let served = read_source_from_trace_dir(trace, "/at-limit.txt", HostSourceReads::Refused)
        .expect("a file of exactly the limit is served");
    assert_eq!(served.len(), limit);
    let err = read_source_from_trace_dir(trace, "/over-limit.txt", HostSourceReads::Refused)
        .expect_err("a longer file is refused");
    assert!(
        err.contains(&format!("is longer than the {limit} bytes")),
        "{err}"
    );
}
