//! DAP initialization sequence for freshly-started backends.
//!
//! When the daemon opens a trace via `ct/open-trace`, it spawns a backend
//! process and needs to run the standard DAP initialization handshake
//! before the session is ready for queries:
//!
//! 1. **initialize** — negotiate capabilities
//! 2. **launch** — tell the backend which trace to load
//! 3. **configurationDone** — signal that the client is ready
//!
//! After `configurationDone`, the backend sends a `stopped` event
//! indicating it has loaded the trace and is ready for navigation
//! commands.
//!
//! This module encapsulates that handshake so that the daemon's
//! command handlers stay focused on session management rather than
//! DAP protocol details.
//!
//! # References
//!
//! - DAP specification: <https://microsoft.github.io/debug-adapter-protocol/specification>

use std::path::{Path, PathBuf};
use std::time::Duration;

use serde_json::{Value, json};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender};

// ---------------------------------------------------------------------------
// Public types
// ---------------------------------------------------------------------------

/// Result of a successful DAP initialization sequence.
///
/// The fields are public so callers (e.g. future MCP server layers) can
/// inspect capabilities or the stopped event.  Currently the `ct/open-trace`
/// handler only checks for success/failure.
#[derive(Debug, Clone)]
#[allow(dead_code)]
pub struct DapInitResult {
    /// The capabilities object returned by the backend's `initialize` response.
    pub capabilities: Value,

    /// The `stopped` event sent by the backend after `configurationDone`.
    pub stopped_event: Value,

    /// The `initialize` and `launch` requests this sequence sent, so that
    /// the session manager can set the session up again on a restarted
    /// replay (`replay_supervision`).
    pub setup_requests: Vec<Value>,
}

/// Optional parameters for the DAP `launch` request.
///
/// When a trace directory contains an `rr/` subdirectory, the `replay-server`
/// needs the path to `ct-native-replay` (passed as `ctRRWorkerExe` in the
/// launch arguments) so it can spawn the RR replay worker.
///
/// Callers that don't need RR support can use `Default::default()`.
#[derive(Debug, Clone, Default)]
pub struct DapLaunchOptions {
    /// Path to the `ct-native-replay` binary, included as `ctRRWorkerExe`
    /// in the launch request when `Some`.
    pub ct_rr_worker_exe: Option<PathBuf>,
    /// Whether the replay server may read the recording's listed sources
    /// from this host, sent as the `launch` argument `hostSourceReads` when
    /// `Some`.  The daemon always sends it, as a session's host-read setting
    /// is part of its identity (`crate::session::SessionKey`); a replay
    /// server that receives no value keeps reading the host, which is what a
    /// client that launches it directly (the desktop GUI) expects.
    pub host_source_reads: Option<crate::session::HostSourceReads>,
}

// ---------------------------------------------------------------------------
// Per-step timeout
// ---------------------------------------------------------------------------

/// The environment variable that overrides the per-step DAP init timeout, in
/// whole seconds (1..=3600).
pub const DAP_INIT_TIMEOUT_ENV: &str = "CODETRACER_DAP_INIT_TIMEOUT_SECS";

/// The default per-step timeout. Large DB traces (e.g. 96 MB Python traces)
/// can take long to parse and post-process in replay-server's `setup()`.
pub const DAP_INIT_TIMEOUT_DEFAULT: std::time::Duration = std::time::Duration::from_secs(120);

/// The per-step DAP init timeout for a value of [`DAP_INIT_TIMEOUT_ENV`]
/// (`None` when unset). A native trace of a large binary on a loaded host can
/// need more than the default to reach its first stop: the rr replay of Agent
/// Harbor's 3 GB debug `ah` daemon did not answer `stopped` within 120 s at
/// load ~150. A value that is not a whole number of seconds in 1..=3600 is an
/// error, never a silent default.
pub fn dap_init_timeout_from(value: Option<&str>) -> Result<std::time::Duration, String> {
    let Some(raw) = value else {
        return Ok(DAP_INIT_TIMEOUT_DEFAULT);
    };
    match raw.trim().parse::<u64>() {
        Ok(secs) if (1..=3600).contains(&secs) => Ok(std::time::Duration::from_secs(secs)),
        _ => Err(format!(
            "{DAP_INIT_TIMEOUT_ENV}={raw:?} is not a whole number of seconds in 1..=3600"
        )),
    }
}

/// How long a client of the daemon (the MCP server, the CLI) waits for
/// `ct/open-trace`. With [`DAP_INIT_TIMEOUT_ENV`] set, the daemon's own bound
/// on the DAP init sequence (its four waits -- initialize, launch,
/// configurationDone, the first stop -- each bounded by the per-step timeout)
/// plus 30 s of slack: a shorter client wait abandoned a replay the daemon was
/// still bringing up (opening an rr trace of a 3 GB binary takes minutes).
/// Unset, the caller's own historical wait (`unset_secs`), so default
/// behaviour does not change: the MCP server answers one request at a time,
/// and a long default would hold every tool behind one slow open. An unusable
/// value counts as the default here; the daemon refuses it by name.
/// Not covered: an open that queues behind another client's open (the daemon
/// handles one at a time), and the variable differing between this client and
/// a daemon started earlier with another environment.
pub fn open_trace_deadline_secs(value: Option<&str>, unset_secs: u64) -> u64 {
    match value {
        None => unset_secs,
        Some(_) => {
            dap_init_timeout_from(value).unwrap_or(DAP_INIT_TIMEOUT_DEFAULT).as_secs() * 4 + 30
        }
    }
}

/// [`open_trace_deadline_secs`] for this process's environment.
pub fn open_trace_deadline_secs_from_env(unset_secs: u64) -> u64 {
    open_trace_deadline_secs(std::env::var(DAP_INIT_TIMEOUT_ENV).ok().as_deref(), unset_secs)
}

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

/// Errors that can occur during the DAP initialization sequence.
#[derive(Debug)]
pub enum DapInitError {
    /// Timed out waiting for a response or event from the backend.
    Timeout {
        /// Which step of the init sequence timed out.
        step: &'static str,
    },
    /// The backend channel was closed unexpectedly.
    ChannelClosed { step: &'static str },
    /// The backend returned an error response.
    BackendError { step: &'static str, message: String },
    /// Failed to send a message to the backend.
    SendFailed { step: &'static str },
    /// The backend ANSWERED, and what it answered was that the launch it had
    /// already acknowledged cannot succeed.
    ///
    /// This is a distinct state from [`Self::Timeout`] and the distinction is
    /// the whole point of the variant. `launch` is acknowledged `success: true`
    /// before any trace is opened, so a load that fails afterwards can only be
    /// reported out of band — the backend emits it as a `ct/notification` of
    /// kind `Error`. That event used to be collected as one more uninteresting
    /// message while the handshake waited out its full 120-second budget for a
    /// `stopped` event that was never coming, and the daemon then reported a
    /// timeout: "we could not look" delivered as "it never answered", with the
    /// reason the backend had already stated discarded on the way.
    LaunchRefused { message: String },
}

impl std::fmt::Display for DapInitError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Timeout { step } => write!(
                f,
                "DAP init timed out at step: {step} (each step waits {DAP_INIT_TIMEOUT_ENV} \
                 seconds, default 120, as set in the daemon's environment; a running daemon \
                 keeps the value it was started with)"
            ),
            Self::ChannelClosed { step } => {
                write!(f, "backend channel closed during DAP init at step: {step}")
            }
            Self::BackendError { step, message } => {
                write!(f, "backend error at step {step}: {message}")
            }
            Self::SendFailed { step } => {
                write!(f, "failed to send DAP message at step: {step}")
            }
            Self::LaunchRefused { message } => write!(f, "{message}"),
        }
    }
}

/// The DAP event the backend uses to report a failure for a `launch` it has
/// already acknowledged — `db-backend`'s
/// `dap_server::LAUNCH_FAILED_EVENT`, spelled here rather than imported
/// because this crate does not depend on `db-backend`.
///
/// NOT `ct/notification`. That event also carries kind-`Error` notifications
/// for traces that opened perfectly well — `dap_handler::complete_move` emits
/// one when the first step has a recorded error event — so keying on it would
/// abort working launches.
const LAUNCH_FAILED_EVENT: &str = "ct/launch-failed";

/// The refusal text carried by a `ct/launch-failed` event, or `None` for every
/// other message.
fn launch_refusal_text(msg: &Value) -> Option<String> {
    if msg.get("type").and_then(Value::as_str) != Some("event") {
        return None;
    }
    if msg.get("event").and_then(Value::as_str) != Some(LAUNCH_FAILED_EVENT) {
        return None;
    }
    let text = msg
        .get("body")?
        .get("message")
        .and_then(Value::as_str)?
        .trim();
    if text.is_empty() {
        None
    } else {
        Some(text.to_string())
    }
}

impl std::error::Error for DapInitError {}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

/// Sends a DAP request through the channel.
fn send_request(
    sender: &UnboundedSender<Value>,
    command: &str,
    seq: i64,
    arguments: Value,
    step: &'static str,
) -> Result<(), DapInitError> {
    let msg = json!({
        "type": "request",
        "command": command,
        "seq": seq,
        "arguments": arguments,
    });

    sender
        .send(msg)
        .map_err(|_| DapInitError::SendFailed { step })
}

/// Waits for a DAP response with the given `command` field, within the
/// specified timeout.
///
/// Messages that are not responses (e.g. events) are collected in the
/// `events_out` vector so that the caller can inspect them after the
/// sequence completes.
async fn wait_for_response(
    receiver: &mut UnboundedReceiver<Value>,
    expected_command: &str,
    timeout_duration: Duration,
    step: &'static str,
    events_out: &mut Vec<Value>,
) -> Result<Value, DapInitError> {
    let deadline = tokio::time::Instant::now() + timeout_duration;

    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(DapInitError::Timeout { step });
        }

        let msg = tokio::time::timeout(remaining, receiver.recv())
            .await
            .map_err(|_| DapInitError::Timeout { step })?
            .ok_or(DapInitError::ChannelClosed { step })?;

        let msg_type = msg.get("type").and_then(Value::as_str).unwrap_or("");

        match msg_type {
            "response" => {
                let cmd = msg.get("command").and_then(Value::as_str).unwrap_or("");
                if cmd == expected_command {
                    // Check if the response indicates an error.
                    let success = msg.get("success").and_then(Value::as_bool).unwrap_or(true);
                    if !success {
                        let error_msg = msg
                            .get("message")
                            .and_then(Value::as_str)
                            .unwrap_or("unknown error")
                            .to_string();
                        return Err(DapInitError::BackendError {
                            step,
                            message: error_msg,
                        });
                    }
                    return Ok(msg);
                }
                // Response for a different command — unusual but not fatal.
                // Collect it with events.
                log::warn!(
                    "DAP init: unexpected response for '{cmd}' while waiting for '{expected_command}'"
                );
                events_out.push(msg);
            }
            "event" => {
                events_out.push(msg);
            }
            _ => {
                // Unknown message type — collect it.
                events_out.push(msg);
            }
        }
    }
}

/// Waits for a `stopped` event within the given timeout.
///
/// Consumes any non-stopped events or responses that arrive before it.
async fn wait_for_stopped_event(
    receiver: &mut UnboundedReceiver<Value>,
    timeout_duration: Duration,
    step: &'static str,
    events_out: &mut Vec<Value>,
) -> Result<Value, DapInitError> {
    let deadline = tokio::time::Instant::now() + timeout_duration;

    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(DapInitError::Timeout { step });
        }

        let msg = tokio::time::timeout(remaining, receiver.recv())
            .await
            .map_err(|_| DapInitError::Timeout { step })?
            .ok_or(DapInitError::ChannelClosed { step })?;

        let msg_type = msg.get("type").and_then(Value::as_str).unwrap_or("");

        if msg_type == "event" {
            let event_name = msg.get("event").and_then(Value::as_str).unwrap_or("");
            if event_name == "stopped" {
                return Ok(msg);
            }
        }

        // THE WAIT ENDS ON A STATED REFUSAL, not only on the clock. The
        // backend has already answered `launch` `success: true`, so this event
        // is the only form its "and then the trace would not open" can take;
        // collecting it and waiting out the remaining budget turns a named
        // cause into a timeout. See [`DapInitError::LaunchRefused`].
        if let Some(message) = launch_refusal_text(&msg) {
            events_out.push(msg);
            return Err(DapInitError::LaunchRefused { message });
        }

        // Not the stopped event — collect it and keep waiting.
        events_out.push(msg);
    }
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Runs the DAP initialization sequence on a freshly-started backend.
///
/// Sends: `initialize` -> `launch` -> `configurationDone`
/// Waits for: each response and the initial `stopped` event.
///
/// The `trace_folder` is passed to the `launch` request's `arguments`
/// so the backend knows which trace to load.  When the trace is an RR
/// recording, the caller should populate `opts.ct_rr_worker_exe` with
/// the path to `ct-native-replay` so that the backend can start the RR
/// replay worker (the replay-server expects `ctRRWorkerExe` in the launch
/// arguments).
///
/// The `timeout` duration is applied to each individual wait step (not
/// the total sequence), so the maximum wall-clock time is approximately
/// `4 * timeout`.
///
/// # Errors
///
/// Returns [`DapInitError`] if any step times out, the backend returns
/// an error, or the channel is closed unexpectedly.
pub async fn run_dap_init(
    sender: &UnboundedSender<Value>,
    receiver: &mut UnboundedReceiver<Value>,
    trace_folder: &Path,
    timeout: Duration,
    opts: &DapLaunchOptions,
) -> Result<DapInitResult, DapInitError> {
    let mut collected_events: Vec<Value> = Vec::new();

    // Step 1: initialize
    send_request(sender, "initialize", 1, json!({}), "initialize-send")?;

    let init_response = wait_for_response(
        receiver,
        "initialize",
        timeout,
        "initialize-response",
        &mut collected_events,
    )
    .await?;

    // Extract capabilities from the response body (or the response itself
    // if the backend returns them at the top level).
    let capabilities = init_response
        .get("body")
        .cloned()
        .unwrap_or(Value::Object(serde_json::Map::new()));

    // Step 2: launch
    //
    // Build launch arguments.  The replay-server's `LaunchRequestArguments`
    // struct expects `traceFolder`, `program`, `pid`, and optionally
    // `ctRRWorkerExe` for RR-based traces.
    //
    // The `trace_file` field tells replay-server which events file to
    // load.  Probe in priority order — but bypass the CTFS probe when
    // the bundle is clearly a replay-worker recording (`rr/` directory
    // for Linux RR or `ttd-trace-manifest.json` for Windows TTD)
    // because for those recorders the `.ct` file is a metadata-only
    // sidecar (the M-REC-1.5 meta.dat wrapper) and the actual replay
    // payload lives in the `rr/` directory / `.run` file.  Treating
    // the metadata `.ct` as the trace file would route those bundles
    // through the MCR debugserver path and fail with "ct-mcr binary
    // not found".
    //
    //   1. `trace.bin`              (legacy materialized binary)
    //   2. `<program>.ct` CTFS      (current materialized convention —
    //                                only when not a replay-worker bundle)
    //   3. `trace.ct`               (default fallback so the error path
    //                                reports the canonical name; a
    //                                folder holding test-oracle
    //                                `trace.json` output is refused by
    //                                the db-backend whatever is sent)
    //
    // For CTFS we send the actual filename rather than a hard-coded
    // `trace.ct` because recorders such as the Ruby native gem name
    // the container after the recorded program (`ruby.ct`,
    // `noir_test.ct`, etc.).
    //
    // Reference: codetracer/src/replay-server/src/dap.rs — `LaunchRequestArguments`
    let trace_folder_str = trace_folder.to_string_lossy().to_string();

    let is_manifest_file = trace_folder.is_file()
        && trace_folder
            .extension()
            .is_some_and(|ext| ext == "toml");
    let has_manifest_in_dir = trace_folder.is_dir() && trace_folder.join("session.toml").is_file();

    // Replay-worker bundles (RR, TTD) carry a metadata-only `.ct`
    // sidecar that must NOT be advertised as the trace file.
    let is_replay_worker_bundle =
        trace_folder.join("rr").is_dir() || trace_folder.join("ttd-trace-manifest.json").is_file();

    let ctfs_file = if is_replay_worker_bundle || is_manifest_file || has_manifest_in_dir {
        None
    } else {
        std::fs::read_dir(trace_folder)
            .ok()
            .into_iter()
            .flatten()
            .filter_map(|e| e.ok())
            .map(|e| e.path())
            .find(|p| p.is_file() && p.extension().is_some_and(|ext| ext == "ct"))
            .and_then(|p| p.file_name().map(|f| f.to_string_lossy().to_string()))
    };

    let trace_file = if is_manifest_file {
        None
    } else if has_manifest_in_dir {
        Some("session.toml")
    } else if trace_folder.join("trace.bin").is_file() {
        Some("trace.bin")
    } else {
        Some(ctfs_file.as_deref().unwrap_or("trace.ct"))
    };

    let mut launch_args = json!({
        "traceFolder": trace_folder_str,
        "program": "main",
        "pid": std::process::id(),
    });
    if let Some(tf) = trace_file {
        launch_args["trace_file"] = json!(tf);
    }
    if let Some(worker_exe) = &opts.ct_rr_worker_exe {
        launch_args["ctRRWorkerExe"] = json!(worker_exe.to_string_lossy());
    }
    if let Some(reads) = opts.host_source_reads {
        launch_args[crate::session::HostSourceReads::REQUEST_FIELD] = json!(reads.is_allowed());
    }
    let launch_request = json!({"type": "request", "command": "launch", "seq": 2,
                                "arguments": launch_args.clone()});
    send_request(sender, "launch", 2, launch_args, "launch-send")?;

    wait_for_response(
        receiver,
        "launch",
        timeout,
        "launch-response",
        &mut collected_events,
    )
    .await?;

    // Step 3: configurationDone
    send_request(
        sender,
        "configurationDone",
        3,
        json!({}),
        "configurationDone-send",
    )?;

    wait_for_response(
        receiver,
        "configurationDone",
        timeout,
        "configurationDone-response",
        &mut collected_events,
    )
    .await?;

    // Step 4: wait for the stopped event
    // Check if a stopped event was already collected during earlier waits.
    let stopped_event = {
        let mut found = None;
        collected_events.retain(|ev| {
            if found.is_none()
                && ev.get("type").and_then(Value::as_str) == Some("event")
                && ev.get("event").and_then(Value::as_str) == Some("stopped")
            {
                found = Some(ev.clone());
                false // remove from collected
            } else {
                true
            }
        });

        match found {
            Some(ev) => ev,
            None => {
                wait_for_stopped_event(receiver, timeout, "stopped-event", &mut collected_events)
                    .await?
            }
        }
    };

    Ok(DapInitResult {
        capabilities,
        stopped_event,
        setup_requests: vec![
            json!({"type": "request", "command": "initialize", "seq": 1, "arguments": {}}),
            launch_request,
            json!({"type": "request", "command": "configurationDone", "seq": 3, "arguments": {}}),
        ],
    })
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {

    use super::*;

    #[test]
    fn dap_init_timeout_defaults_to_120_s_and_takes_a_valid_override() {
        use std::time::Duration;
        assert_eq!(super::dap_init_timeout_from(None), Ok(Duration::from_secs(120)));
        assert_eq!(super::dap_init_timeout_from(Some("600")), Ok(Duration::from_secs(600)));
        assert_eq!(super::dap_init_timeout_from(Some(" 30 ")), Ok(Duration::from_secs(30)));
        for bad in ["0", "3601", "-5", "1.5", "ten", ""] {
            assert!(super::dap_init_timeout_from(Some(bad)).is_err(), "{bad:?} must be refused");
        }
    }

    #[test]
    fn a_client_waits_for_open_trace_as_long_as_the_daemon_bounds_its_init() {
        // Unset: the caller's historical wait, unchanged.
        assert_eq!(super::open_trace_deadline_secs(None, 30), 30);
        assert_eq!(super::open_trace_deadline_secs(None, 180), 180);
        // Set: the daemon's own bound plus slack.
        assert_eq!(super::open_trace_deadline_secs(Some("900"), 30), 900 * 4 + 30);
        assert_eq!(super::open_trace_deadline_secs(Some("bogus"), 30), 120 * 4 + 30);
    }

    use tokio::sync::mpsc;

    /// Helper: creates a channel pair and returns (sender-to-backend, receiver-from-backend,
    /// sender-from-backend, receiver-at-backend).
    fn make_channels() -> (
        UnboundedSender<Value>,
        UnboundedReceiver<Value>,
        UnboundedSender<Value>,
        UnboundedReceiver<Value>,
    ) {
        let (to_backend_tx, to_backend_rx) = mpsc::unbounded_channel();
        let (from_backend_tx, from_backend_rx) = mpsc::unbounded_channel();
        (
            to_backend_tx,
            from_backend_rx,
            from_backend_tx,
            to_backend_rx,
        )
    }

    /// Simulates a backend that responds to the DAP init sequence.
    async fn mock_backend_responder(mut rx: UnboundedReceiver<Value>, tx: UnboundedSender<Value>) {
        // Wait for initialize request.
        let init_req = rx.recv().await.expect("init request");
        let init_seq = init_req.get("seq").and_then(Value::as_i64).unwrap_or(0);
        tx.send(json!({
            "type": "response",
            "command": "initialize",
            "request_seq": init_seq,
            "success": true,
            "body": {
                "supportsConfigurationDoneRequest": true,
            }
        }))
        .unwrap();

        // Wait for launch request.
        let launch_req = rx.recv().await.expect("launch request");
        let launch_seq = launch_req.get("seq").and_then(Value::as_i64).unwrap_or(0);
        tx.send(json!({
            "type": "response",
            "command": "launch",
            "request_seq": launch_seq,
            "success": true,
            "body": {}
        }))
        .unwrap();

        // Wait for configurationDone request.
        let cfg_req = rx.recv().await.expect("configurationDone request");
        let cfg_seq = cfg_req.get("seq").and_then(Value::as_i64).unwrap_or(0);
        tx.send(json!({
            "type": "response",
            "command": "configurationDone",
            "request_seq": cfg_seq,
            "success": true,
            "body": {}
        }))
        .unwrap();

        // Send the stopped event.
        tx.send(json!({
            "type": "event",
            "event": "stopped",
            "body": {
                "reason": "entry",
                "threadId": 1,
            }
        }))
        .unwrap();
    }

    #[tokio::test]
    async fn test_run_dap_init_success() {
        let (to_backend_tx, mut from_backend_rx, from_backend_tx, to_backend_rx) = make_channels();

        // Spawn mock backend.
        tokio::spawn(mock_backend_responder(to_backend_rx, from_backend_tx));

        let result = run_dap_init(
            &to_backend_tx,
            &mut from_backend_rx,
            Path::new("/tmp/test-trace"),
            Duration::from_secs(5),
            &DapLaunchOptions::default(),
        )
        .await;

        assert!(result.is_ok(), "DAP init should succeed, got: {result:?}");
        let init_result = result.unwrap();

        // Check capabilities.
        assert_eq!(
            init_result
                .capabilities
                .get("supportsConfigurationDoneRequest")
                .and_then(Value::as_bool),
            Some(true),
        );

        // Check stopped event.
        assert_eq!(
            init_result
                .stopped_event
                .get("event")
                .and_then(Value::as_str),
            Some("stopped"),
        );
    }

    #[tokio::test]
    async fn test_run_dap_init_timeout() {
        let (to_backend_tx, mut from_backend_rx, _from_backend_tx, _to_backend_rx) =
            make_channels();

        // Don't spawn a responder — the init sequence should time out.
        let result = run_dap_init(
            &to_backend_tx,
            &mut from_backend_rx,
            Path::new("/tmp/test-trace"),
            Duration::from_millis(100),
            &DapLaunchOptions::default(),
        )
        .await;

        assert!(result.is_err(), "DAP init should time out");
        match result.unwrap_err() {
            DapInitError::Timeout { step } => {
                assert_eq!(step, "initialize-response");
            }
            other => panic!("expected Timeout, got: {other}"),
        }
    }

    #[tokio::test]
    async fn test_run_dap_init_backend_error() {
        let (to_backend_tx, mut from_backend_rx, from_backend_tx, mut to_backend_rx) =
            make_channels();

        // Spawn a mock that returns an error for initialize.
        tokio::spawn(async move {
            let init_req = to_backend_rx.recv().await.expect("init request");
            let init_seq = init_req.get("seq").and_then(Value::as_i64).unwrap_or(0);
            from_backend_tx
                .send(json!({
                    "type": "response",
                    "command": "initialize",
                    "request_seq": init_seq,
                    "success": false,
                    "message": "unsupported protocol version",
                }))
                .unwrap();
        });

        let result = run_dap_init(
            &to_backend_tx,
            &mut from_backend_rx,
            Path::new("/tmp/test-trace"),
            Duration::from_secs(5),
            &DapLaunchOptions::default(),
        )
        .await;

        assert!(result.is_err());
        match result.unwrap_err() {
            DapInitError::BackendError { step, message } => {
                assert_eq!(step, "initialize-response");
                assert!(message.contains("unsupported protocol version"));
            }
            other => panic!("expected BackendError, got: {other}"),
        }
    }

    #[tokio::test]
    async fn test_run_dap_init_channel_closed() {
        let (to_backend_tx, mut from_backend_rx, from_backend_tx, _to_backend_rx) = make_channels();

        // Drop the sender immediately to simulate channel closure.
        drop(from_backend_tx);

        let result = run_dap_init(
            &to_backend_tx,
            &mut from_backend_rx,
            Path::new("/tmp/test-trace"),
            Duration::from_secs(5),
            &DapLaunchOptions::default(),
        )
        .await;

        assert!(result.is_err());
        match result.unwrap_err() {
            DapInitError::ChannelClosed { .. } => {}
            other => panic!("expected ChannelClosed, got: {other}"),
        }
    }
}
