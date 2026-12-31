// println!/eprintln! bypass the logger: use the log macros. Output meant for
// the user carries an allow that says so (clippy.toml).
#![deny(clippy::print_stdout, clippy::print_stderr)]

#[macro_use]
extern crate log;

pub mod agent_digest_tools;
mod backend_manager;
pub mod boundary_log;
pub mod boundary_tools;
pub mod browser_stream_host;
pub mod browser_stream_receiver;
pub mod call_refs;
mod config;
mod dap_init;
mod dap_parser;
mod dive_in_slice;
mod errors;
pub mod mcp_server;
mod meta_dat;
pub mod observability_fetch;
pub mod origin_renderer;
mod paths;
pub mod python_bridge;
mod replay_supervision;
mod script_confinement;
mod script_executor;
mod session;
pub mod session_api;
mod trace_metadata;

use std::error::Error;
#[cfg(windows)]
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

/// Windows `CREATE_NO_WINDOW` flag — prevents console apps from creating
/// a visible console window when spawned as child processes.
#[cfg(windows)]
pub(crate) const CREATE_NO_WINDOW: u32 = 0x08000000;

use clap::{Parser, Subcommand};
use serde_json::{Value, json};
#[cfg(windows)]
use tokio::net::TcpStream;
#[cfg(unix)]
use tokio::net::UnixStream;
use tokio::{
    fs::{create_dir_all, read_to_string, remove_file, write},
    io::{AsyncReadExt, AsyncWriteExt},
    signal,
    sync::mpsc,
};

use crate::backend_manager::BackendManager;
use crate::config::{DaemonConfig, DaemonPaths};
use crate::dap_parser::DapParser;
use crate::paths::CODETRACER_PATHS;

/// Resolve a CLI-supplied trace-path argument to a daemon-friendly path
/// string.  If the argument looks like an HTTP(S) URL it is treated as
/// an observability dive-in URL and the recording is fetched (or read
/// from cache).  Otherwise the path is canonicalized as before.
async fn resolve_cli_trace_path(trace_path: &std::path::Path) -> Result<String, Box<dyn Error>> {
    let as_str = trace_path.to_string_lossy().into_owned();
    if observability_fetch::looks_like_url(&as_str) {
        let fetched = observability_fetch::fetch_recording_from_dive_in_url(&as_str)
            .await
            .map_err(|e| format!("failed to fetch dive-in URL: {e}"))?;
        return Ok(fetched.local_path.to_string_lossy().into_owned());
    }
    Ok(trace_path
        .canonicalize()
        .unwrap_or_else(|_| trace_path.to_path_buf())
        .to_string_lossy()
        .to_string())
}

#[derive(Parser, Debug)]
#[command(
    version,
    about = "CodeTracer session manager -- daemon, trace CLI, and MCP server.",
    long_about = "CodeTracer session manager.\n\n\
        Provides:\n  \
        - A daemon that manages replay backend processes (ct daemon start)\n  \
        - A CLI for inspecting recorded traces (ct trace query / ct trace info)\n  \
        - An MCP server for LLM agent integration (ct trace mcp)"
)]
struct Cli {
    #[command(subcommand)]
    command: Option<Commands>,

    /// Execute this command to start as ID 0 (legacy single-client mode)
    start: Option<String>,
}

#[derive(Subcommand, Debug)]
enum Commands {
    /// Run in daemon mode (multi-client, well-known socket)
    Daemon {
        #[command(subcommand)]
        action: DaemonAction,
    },
    /// Mock backend for testing (connects to a socket and sleeps).
    ///
    /// Used by integration tests to simulate a child replay process that
    /// connects back to the parent's Unix listener.  The last positional
    /// argument is treated as the socket path; any preceding arguments are
    /// ignored (this matches `start_replay`'s convention of appending the
    /// socket path as the final CLI argument).
    #[command(trailing_var_arg = true)]
    MockBackend {
        /// All positional arguments; the last one is the socket path.
        args: Vec<String>,
    },
    /// Mock DAP-speaking backend for integration tests.
    ///
    /// Like `mock-backend`, but speaks the DAP protocol: responds to
    /// `initialize`, `launch`, and `configurationDone` requests, sends
    /// a `stopped` event, and then loops responding to further requests
    /// with generic success responses.
    ///
    /// The last positional argument is the socket path (same convention
    /// as `start_replay`).
    #[command(trailing_var_arg = true)]
    MockDapBackend {
        /// All positional arguments; the last one is the socket path.
        args: Vec<String>,
    },
    /// Trace inspection and scripting commands.
    ///
    /// Connects to the daemon (auto-starting if needed) and provides CLI
    /// access to trace data.
    Trace {
        /// Read a file the recording's source list names from this host when
        /// the recording carries no copy of it.
        #[arg(long, global = true)]
        allow_host_source_reads: bool,
        #[command(subcommand)]
        action: TraceAction,
    },
    /// M26: launch the browser-recorder receiver host.
    ///
    /// Listens on a WebSocket endpoint (`ws://<bind>/ct-stream` by
    /// default) for newline-delimited JSON events produced by
    /// `@codetracer/runtime-browser`, converts each session into a
    /// legacy three-file JSON trace (`<program>.ct/{trace,trace_metadata,trace_paths}.json`)
    /// under `--out-dir`, and runs until the user sends Ctrl+C or sends
    /// a Close frame from the browser.
    ///
    /// Mirrors the `ct dev` / `ct record-web` invocation surface that
    /// the host-process choice closure for M26 documents
    /// (`codetracer-specs/Planned-Features/Value-Origin-Tracking.milestones.org`).
    RecordWeb {
        /// Bind address (default: `127.0.0.1:9230` — matching the
        /// browser-runtime endpoint default).
        #[arg(long, default_value = browser_stream_host::DEFAULT_BIND)]
        bind: String,
        /// Directory under which each browser session's `<program>.ct`
        /// recording lands.  Created on demand.
        #[arg(long, default_value = ".")]
        out_dir: PathBuf,
        /// Working directory recorded in each recording's metadata.
        /// Defaults to the host process's current working directory.
        #[arg(long)]
        workdir: Option<PathBuf>,
        /// Command spawned once per recording, fed the recording's
        /// boundary log (CTBL v1) on stdin, so snapshots and slices are
        /// derived while the page is still running.
        ///
        /// Repeat the flag once per word of the command line — the program
        /// first, then each argument — so no shell quoting rules are
        /// involved and an argument may safely begin with `-`.
        /// `{trace}` in any of them is replaced with the path the
        /// recording's `.ct` will be written to, which the daemon only
        /// knows once the page has announced its program name.
        ///
        /// Off by default: without it `record-web` spawns nothing.  The
        /// consumer's absence or failure costs seek performance only; the
        /// recording is the source of truth and is unaffected.  See
        /// `codetracer-specs/Recording-Backends/Browser-Recording-Container.md`
        /// §4, and `stream-snapshots-demo.sh` in the cross-process demo
        /// fixture for a worked example.
        #[arg(long = "snapshot-consumer", value_name = "WORD")]
        snapshot_consumer: Vec<String>,
        /// Exit by itself once no browser has been connected for this
        /// long, so the daemon cannot outlive whatever started it.
        ///
        /// Accepts `500ms`, `90s`, `10m`, `2h`, or a bare number of
        /// seconds.  `0`, `never` or `off` disables the watchdog — only
        /// appropriate for a host a human is supervising, since every
        /// caller of this subcommand detaches it with `setsid(1)` and can
        /// then be killed in ways that leave nothing able to reap it.
        ///
        /// Overridable per-invocation, and by
        /// `CODETRACER_RECORD_WEB_IDLE_TIMEOUT` for callers that cannot
        /// edit the command line.  The clock is reset by every connection
        /// and never runs while one is open, so it cannot interrupt a
        /// recording however long it takes.
        #[arg(long, value_name = "DURATION")]
        idle_timeout: Option<String>,
        /// Write the recording under this `recording_id` (a canonical
        /// lowercase UUIDv7) instead of a freshly minted one.
        ///
        /// For a caller that runs the host for exactly one recording whose
        /// identity it derives itself: CodeTracer's JS boundary replay runner
        /// derives the id of a materialised trace from the boundary session,
        /// so that materialising it again writes a byte-identical trace
        /// (`codetracer-specs/Recording-Backends/JS-Boundary-Recording.md`
        /// §12).  The host then writes one recording; a second is refused.
        #[arg(long, value_name = "UUIDV7")]
        recording_id: Option<String>,
    },
}

/// Environment fallback for `record-web --idle-timeout`.
const RECORD_WEB_IDLE_TIMEOUT_ENV: &str = "CODETRACER_RECORD_WEB_IDLE_TIMEOUT";

/// Parse a `record-web` idle-timeout specification.
///
/// Deliberately the same vocabulary `ct host --idle-timeout` already
/// accepts (see `src/ct/trace/host.nim::parseIdleTimeoutMs`), so the two
/// idle timeouts in this product do not disagree about what `10m` means:
/// an optional `ms`/`s`/`m`/`h` suffix, a bare number meaning seconds, and
/// `0`/`never`/`off` meaning "no watchdog".
///
/// Returns `Ok(None)` for the disabling forms and `Err` for anything it
/// cannot understand — a typo must not silently disable the watchdog.
fn parse_idle_timeout(spec: &str) -> Result<Option<std::time::Duration>, String> {
    let raw = spec.trim();
    if raw.is_empty() {
        return Err("idle timeout is empty".to_string());
    }
    let lowered = raw.to_ascii_lowercase();
    if lowered == "never" || lowered == "off" {
        return Ok(None);
    }

    let (digits, multiplier_ms) = if let Some(rest) = lowered.strip_suffix("ms") {
        (rest, 1u64)
    } else if let Some(rest) = lowered.strip_suffix('s') {
        (rest, 1_000)
    } else if let Some(rest) = lowered.strip_suffix('m') {
        (rest, 60_000)
    } else if let Some(rest) = lowered.strip_suffix('h') {
        (rest, 3_600_000)
    } else {
        (lowered.as_str(), 1_000)
    };

    let digits = digits.trim();
    let value: u64 = digits
        .parse()
        .map_err(|_| format!("invalid idle timeout `{spec}`: expected e.g. `90s`, `10m`, `off`"))?;
    let millis = value
        .checked_mul(multiplier_ms)
        .ok_or_else(|| format!("idle timeout `{spec}` overflows"))?;
    if millis == 0 {
        // `0` in any unit is the documented "disabled" spelling.
        return Ok(None);
    }
    Ok(Some(std::time::Duration::from_millis(millis)))
}

/// Resolve the effective `record-web` idle timeout: explicit flag first,
/// then the environment, then [`browser_stream_host::DEFAULT_IDLE_TIMEOUT`].
fn resolve_record_web_idle_timeout(
    flag: Option<&String>,
) -> Result<Option<std::time::Duration>, String> {
    if let Some(spec) = flag {
        return parse_idle_timeout(spec);
    }
    match std::env::var(RECORD_WEB_IDLE_TIMEOUT_ENV) {
        Ok(spec) => {
            parse_idle_timeout(&spec).map_err(|e| format!("{RECORD_WEB_IDLE_TIMEOUT_ENV}: {e}"))
        }
        Err(_) => Ok(Some(browser_stream_host::DEFAULT_IDLE_TIMEOUT)),
    }
}

/// Subcommands under `ct trace`.
#[derive(Subcommand, Debug)]
enum TraceAction {
    /// Execute a Python script against a trace.
    ///
    /// The script has access to a pre-bound `trace` variable (a
    /// `codetracer.Trace` instance) connected to the daemon.  Script
    /// stdout is printed to the terminal.
    ///
    /// Scripts can be provided in three ways:
    ///   ct trace query /path script.py          # from file
    ///   ct trace query /path -c "print('hi')"   # inline code
    ///   ct trace query /path <<'PYEOF'          # from stdin (HEREDOC)
    ///   trace.step_over()
    ///   print(trace.location)
    ///   PYEOF
    Query {
        /// Path to the trace directory.
        trace_path: PathBuf,

        /// Python script file to execute (omit when using `-c`).
        script_file: Option<PathBuf>,

        /// Inline Python code to execute.
        #[arg(short = 'c', long = "code")]
        code: Option<String>,

        /// Execution timeout in seconds (default: 120).
        #[arg(long, default_value_t = 120)]
        timeout: u64,

        /// Reusable session identifier for stateful debugging.
        ///
        /// When provided, the trace session is kept alive after the script
        /// finishes so that subsequent calls with the same session ID
        /// continue from the same execution position (breakpoints, ticks).
        /// Without this flag, each call creates and destroys its own session.
        #[arg(long)]
        session: Option<String>,

        /// Close a named session without running a script.
        ///
        /// Explicitly tears down the session and kills the backend process.
        /// Without this, sessions are cleaned up automatically by the
        /// daemon's TTL timer after an idle period.
        #[arg(long)]
        session_close: Option<String>,
    },
    /// Execute a Python script against a trace (M8 scripting parity).
    ///
    /// Convenience alias of `ct trace query` shaped for the
    /// `ct trace exec --script <file.py> <recording>` recipe documented
    /// in the M8 milestone. The script body sees the same `trace`
    /// binding (`codetracer.Trace` instance) as the MCP `exec_script`
    /// tool, so the same `value_origin(...)` script body runs
    /// end-to-end from a terminal.
    Exec {
        /// Path to the trace directory or recording id.
        trace_path: PathBuf,

        /// Python script file to execute.
        ///
        /// Optional — when omitted, behaves like `ct trace query` and
        /// reads the script from stdin.
        #[arg(long = "script", short = 's')]
        script: Option<PathBuf>,

        /// Inline Python code to execute (alternative to `--script`).
        #[arg(short = 'c', long = "code")]
        code: Option<String>,

        /// Execution timeout in seconds (default: 120).
        #[arg(long, default_value_t = 120)]
        timeout: u64,

        /// Reusable session identifier for stateful debugging — see
        /// the matching flag on `ct trace query`.
        #[arg(long)]
        session: Option<String>,
    },
    /// Print trace metadata (language, events, source files).
    Info {
        /// Path to the trace directory.
        trace_path: PathBuf,
    },
    /// Print the value-origin chain for a variable (M8 specialised CLI).
    ///
    /// Walks the backward dataflow chain for `--variable` ending at the
    /// first computational origin / literal / parameter-at-record-start
    /// terminator. Drives the same `ct/originChain` DAP request as the
    /// `Trace.value_origin(...)` Python binding and the `get_value_origin`
    /// MCP tool.
    Origin {
        /// Path to the trace directory.
        trace_path: PathBuf,

        /// Variable identifier to query (V1 is identifier-only).
        #[arg(long)]
        variable: String,

        /// Optional step id (defaults to "current").
        #[arg(long)]
        step: Option<i64>,

        /// Optional DAP frame id (defaults to "topmost frame").
        #[arg(long)]
        frame: Option<i64>,

        /// Maximum hops in this batch (default 16).
        #[arg(long, default_value_t = 16)]
        max_hops: u32,

        /// Output format.
        #[arg(long, default_value = "text", value_parser = ["json", "markdown", "text"])]
        format: String,

        /// Allow the backend to return a continuation token when the
        /// chain doesn't fit in `max_hops`.
        #[arg(long)]
        lazy: bool,
    },
    /// Say whether `exec_script` can run scripts confined on this host.
    ///
    /// Exits 0 and says so when it can.  Exits 1 naming the reason when it
    /// cannot (not Linux, Landlock missing or older than ABI 3, no seccomp):
    /// there, `trace mcp` refuses `exec_script` unless it was started with
    /// `--allow-unconfined-scripts`.  For harnesses that run agents and must
    /// fail before they start rather than opt out.
    CheckConfinement,
    /// Start the MCP (Model Context Protocol) server on stdio.
    ///
    /// The MCP server exposes CodeTracer trace querying as tools for
    /// LLM agents.  It communicates via JSON-RPC 2.0 over stdin/stdout,
    /// following the Model Context Protocol specification.
    ///
    /// All diagnostic logging goes to stderr; stdout is reserved
    /// exclusively for JSON-RPC messages.
    ///
    /// The server connects to the daemon (auto-starting if needed) to
    /// execute tool operations.
    Mcp {
        /// Let `read_source_file` read a file the recording's source list
        /// names from this host when the recording carries no copy of it.
        ///
        /// Off by default: the source list is part of the recording, so a
        /// recording made elsewhere can name any file on this machine.  Set
        /// it when reading your own recordings; leave it unset for an agent
        /// that reads recordings other people's traffic produced.
        #[arg(long)]
        allow_host_source_reads: bool,
        /// Let `exec_script` run a script with this server's own privileges.
        ///
        /// Off by default: a script is arbitrary Python, so it runs confined
        /// (it can write only a scratch directory made for the run and
        /// removed after it, open no socket, and query only its own trace),
        /// and where the host cannot confine it (an operating system or a
        /// kernel without Landlock ABI 3 and seccomp) it does not run.  Set it
        /// for your own scripts on such a host, or for scripts that must
        /// write files; leave it unset for an agent that reads recordings
        /// other people's traffic produced.
        #[arg(long)]
        allow_unconfined_scripts: bool,
        /// Offer only these tools (comma-separated names), for example to
        /// compare an agent with and without a tool.  A name this server
        /// does not have is an error.  Default: every tool.
        #[arg(long, value_delimiter = ',')]
        tools: Option<Vec<String>>,
    },
}

#[derive(Subcommand, Debug)]
enum DaemonAction {
    /// Start the daemon (foreground)
    Start,
    /// Stop a running daemon
    Stop,
    /// Check daemon status
    Status,
    /// Connect to daemon, auto-starting if needed (used by CLI/MCP clients)
    Connect,
}

// ---------------------------------------------------------------------------
// PID-file helpers
// ---------------------------------------------------------------------------

/// Checks whether a process with the given PID is currently alive.
#[cfg(unix)]
fn is_pid_alive(pid: u32) -> bool {
    // SAFETY: signal 0 never kills anything; it only checks existence.
    unsafe { libc::kill(pid as libc::pid_t, 0) == 0 }
}

/// Checks whether a process with the given PID is currently alive.
///
/// On Windows, shells out to `tasklist` to check process existence.
/// TODO: Replace with a proper Win32 API call for better performance.
#[cfg(windows)]
fn is_pid_alive(pid: u32) -> bool {
    let Some(tasklist) = ct_home::tool_lookup::system_tool("tasklist.exe") else {
        return false;
    };
    std::process::Command::new(tasklist)
        .args(["/FI", &format!("PID eq {pid}"), "/NH"])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .output()
        .map(|o| {
            let output = String::from_utf8_lossy(&o.stdout);
            output.contains(&pid.to_string())
        })
        .unwrap_or(false)
}

/// Writes the current process PID to the daemon PID file.
///
/// If a PID file already exists *and* the recorded process is still alive,
/// returns an error so the caller can abort instead of running a second
/// daemon instance.
async fn write_pid_file(pid_path: &PathBuf) -> Result<(), Box<dyn Error>> {
    // Ensure the parent directory exists.
    if let Some(parent) = pid_path.parent() {
        create_dir_all(parent).await?;
    }

    // Check for a stale PID file.
    if pid_path.exists() {
        let contents = read_to_string(pid_path).await.unwrap_or_default();
        if let Ok(old_pid) = contents.trim().parse::<u32>()
            && is_pid_alive(old_pid)
        {
            return Err(Box::new(errors::DaemonAlreadyRunning(old_pid)));
        }
        // Stale — remove it and continue.
        let _ = remove_file(pid_path).await;
    }

    let pid = std::process::id();
    write(pid_path, pid.to_string()).await?;
    info!("PID file written: {} (pid={})", pid_path.display(), pid);
    Ok(())
}

/// Removes the PID file if it exists.
async fn remove_pid_file(pid_path: &PathBuf) {
    if let Err(err) = remove_file(pid_path).await {
        // It is fine if the file was already removed.
        if err.kind() != std::io::ErrorKind::NotFound {
            warn!("Could not remove PID file {}: {err}", pid_path.display());
        }
    }
}

// ---------------------------------------------------------------------------
// Port file helper (Windows)
// ---------------------------------------------------------------------------

/// Reads a port number from a port file.
///
/// On Windows, the daemon writes its TCP port to a file instead of creating
/// a Unix socket.  This helper reads and parses that file.
#[cfg(windows)]
async fn read_port_file(path: &PathBuf) -> Result<u16, Box<dyn Error>> {
    if !path.exists() {
        return Err(format!("port file does not exist: {}", path.display()).into());
    }
    let contents = read_to_string(path).await?;
    let port: u16 = contents
        .trim()
        .parse()
        .map_err(|e| format!("invalid port in {}: {e}", path.display()))?;
    Ok(port)
}

// ---------------------------------------------------------------------------
// Daemon stop / status / connect subcommands
// ---------------------------------------------------------------------------

/// Connects to the daemon socket and sends a `ct/daemon-shutdown` request.
///
/// Waits briefly for the acknowledgement response before returning.
#[cfg(unix)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn daemon_stop(socket_path: &PathBuf) -> Result<(), Box<dyn Error>> {
    let mut stream = match UnixStream::connect(socket_path).await {
        Ok(s) => s,
        Err(err) => {
            eprintln!(
                "Cannot connect to daemon at {}: {err}",
                socket_path.display()
            );
            eprintln!("Daemon is not running.");
            return Err(Box::new(err));
        }
    };

    let request = json!({
        "type": "request",
        "command": "ct/daemon-shutdown",
        "seq": 1
    });
    let bytes = DapParser::to_bytes(&request);
    stream.write_all(&bytes).await?;

    // Wait briefly for the ack.
    let mut buf = vec![0u8; 4096];
    let timeout = tokio::time::timeout(std::time::Duration::from_secs(5), stream.read(&mut buf));
    match timeout.await {
        Ok(Ok(n)) if n > 0 => {
            // We got a response — daemon acknowledged shutdown.
            println!("Daemon acknowledged shutdown.");
        }
        _ => {
            println!("Daemon may have shut down (no response received).");
        }
    }

    Ok(())
}

/// Connects to the daemon via TCP and sends a `ct/daemon-shutdown` request.
///
/// On Windows, `socket_path` is actually a port file containing the TCP port.
#[cfg(windows)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn daemon_stop(socket_path: &PathBuf) -> Result<(), Box<dyn Error>> {
    let port = read_port_file(socket_path).await?;
    let mut stream = match TcpStream::connect(format!("127.0.0.1:{port}")).await {
        Ok(s) => s,
        Err(err) => {
            eprintln!(
                "Cannot connect to daemon at 127.0.0.1:{port} (port file: {}): {err}",
                socket_path.display()
            );
            eprintln!("Daemon is not running.");
            return Err(Box::new(err));
        }
    };

    let request = json!({
        "type": "request",
        "command": "ct/daemon-shutdown",
        "seq": 1
    });
    let bytes = DapParser::to_bytes(&request);
    stream.write_all(&bytes).await?;

    let mut buf = vec![0u8; 4096];
    let timeout = tokio::time::timeout(std::time::Duration::from_secs(5), stream.read(&mut buf));
    match timeout.await {
        Ok(Ok(n)) if n > 0 => {
            println!("Daemon acknowledged shutdown.");
        }
        _ => {
            println!("Daemon may have shut down (no response received).");
        }
    }

    Ok(())
}

/// Checks whether the daemon is running and prints a human-readable status
/// line to stdout.
#[cfg(unix)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn daemon_status(socket_path: &PathBuf, pid_path: &PathBuf) {
    // First, check the PID file.
    let pid_info = if pid_path.exists() {
        match read_to_string(pid_path).await {
            Ok(contents) => contents.trim().parse::<u32>().ok(),
            Err(_) => None,
        }
    } else {
        None
    };

    // Try to connect to the daemon socket.
    match UnixStream::connect(socket_path).await {
        Ok(_stream) => {
            if let Some(pid) = pid_info {
                println!("Daemon is running (PID {pid}).");
            } else {
                println!("Daemon is running (PID unknown).");
            }
        }
        Err(_) => {
            println!("Daemon is not running.");
        }
    }
}

/// Checks whether the daemon is running via TCP connection on Windows.
#[cfg(windows)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn daemon_status(socket_path: &PathBuf, pid_path: &PathBuf) {
    let pid_info = if pid_path.exists() {
        match read_to_string(pid_path).await {
            Ok(contents) => contents.trim().parse::<u32>().ok(),
            Err(_) => None,
        }
    } else {
        None
    };

    // Try to connect to the daemon via TCP.
    let connected = if let Ok(port) = read_port_file(socket_path).await {
        TcpStream::connect(format!("127.0.0.1:{port}"))
            .await
            .is_ok()
    } else {
        false
    };

    if connected {
        if let Some(pid) = pid_info {
            println!("Daemon is running (PID {pid}).");
        } else {
            println!("Daemon is running (PID unknown).");
        }
    } else {
        println!("Daemon is not running.");
    }
}

/// Auto-daemonization: connects to the daemon, starting it if necessary.
#[cfg(unix)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn daemon_connect(socket_path: &PathBuf, pid_path: &PathBuf) -> Result<(), Box<dyn Error>> {
    // Try to connect to an existing daemon.
    if socket_path.exists() {
        if let Ok(stream) = UnixStream::connect(socket_path).await {
            drop(stream);
            println!("connected");
            return Ok(());
        }
        // Socket file exists but connection failed — stale.
        info!("Removing stale socket file: {}", socket_path.display());
        let _ = remove_file(socket_path).await;
    }

    // Also clean up a stale PID file if the process is dead.
    if pid_path.exists() {
        let contents = read_to_string(pid_path).await.unwrap_or_default();
        if let Ok(old_pid) = contents.trim().parse::<u32>()
            && !is_pid_alive(old_pid)
        {
            info!("Removing stale PID file for dead process {old_pid}");
            let _ = remove_file(pid_path).await;
        }
    }

    // Ensure the daemon socket directory exists.
    if let Some(parent) = socket_path.parent() {
        create_dir_all(parent).await?;
    }

    // Spawn `session-manager daemon start` as a detached process.
    let exe = std::env::current_exe()?;
    info!("Auto-starting daemon: {} daemon start", exe.display());

    // Build the command with the same environment (including TMPDIR) so that
    // the daemon uses the same paths.
    let mut daemon_cmd = std::process::Command::new(&exe);
    daemon_cmd
        .arg("daemon")
        .arg("start")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(windows)]
    daemon_cmd.creation_flags(CREATE_NO_WINDOW);
    let _child = daemon_cmd
        .spawn()
        .map_err(|e| format!("failed to spawn daemon: {e}"))?;

    // Poll for the socket file to appear and a successful connection.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    let mut delay = Duration::from_millis(50);

    loop {
        tokio::time::sleep(delay).await;

        if socket_path.exists()
            && let Ok(stream) = UnixStream::connect(socket_path).await
        {
            drop(stream);
            println!("connected");
            return Ok(());
        }

        if tokio::time::Instant::now() > deadline {
            return Err("timeout waiting for daemon to start".into());
        }

        // Exponential backoff: 50ms, 100ms, 200ms, ...
        delay = (delay * 2).min(Duration::from_millis(500));
    }
}

/// Auto-daemonization on Windows: connects to the daemon via TCP, starting
/// it if necessary.
#[cfg(windows)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn daemon_connect(socket_path: &PathBuf, pid_path: &PathBuf) -> Result<(), Box<dyn Error>> {
    // Try to connect to an existing daemon.
    if let Ok(port) = read_port_file(socket_path).await {
        if let Ok(stream) = TcpStream::connect(format!("127.0.0.1:{port}")).await {
            drop(stream);
            println!("connected");
            return Ok(());
        }
        // Port file exists but connection failed — stale.
        info!("Removing stale port file: {}", socket_path.display());
        let _ = remove_file(socket_path).await;
    }

    // Clean up a stale PID file if the process is dead.
    if pid_path.exists() {
        let contents = read_to_string(pid_path).await.unwrap_or_default();
        if let Ok(old_pid) = contents.trim().parse::<u32>()
            && !is_pid_alive(old_pid)
        {
            info!("Removing stale PID file for dead process {old_pid}");
            let _ = remove_file(pid_path).await;
        }
    }

    // Ensure the port file directory exists.
    if let Some(parent) = socket_path.parent() {
        create_dir_all(parent).await?;
    }

    // Spawn `session-manager daemon start` as a detached process.
    let exe = std::env::current_exe()?;
    info!("Auto-starting daemon: {} daemon start", exe.display());

    let mut daemon_cmd = std::process::Command::new(&exe);
    daemon_cmd
        .arg("daemon")
        .arg("start")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(windows)]
    daemon_cmd.creation_flags(CREATE_NO_WINDOW);
    let _child = daemon_cmd
        .spawn()
        .map_err(|e| format!("failed to spawn daemon: {e}"))?;

    // Poll for the port file to appear and a successful TCP connection.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    let mut delay = Duration::from_millis(50);

    loop {
        tokio::time::sleep(delay).await;

        if let Ok(port) = read_port_file(socket_path).await
            && let Ok(stream) = TcpStream::connect(format!("127.0.0.1:{port}")).await
        {
            drop(stream);
            println!("connected");
            return Ok(());
        }

        if tokio::time::Instant::now() > deadline {
            return Err("timeout waiting for daemon to start".into());
        }

        delay = (delay * 2).min(Duration::from_millis(500));
    }
}

// ---------------------------------------------------------------------------
// Mock backend (for integration tests)
// ---------------------------------------------------------------------------

/// A minimal mock backend that connects to a Unix socket and sleeps.
///
/// Used by integration tests to simulate a child replay process.  The real
/// replay backend connects to a listener socket created by `start_replay`;
/// this mock does the same but simply sleeps instead of speaking DAP.
#[cfg(unix)]
async fn run_mock_backend(socket_path: &str) -> Result<(), Box<dyn Error>> {
    let _stream = UnixStream::connect(socket_path).await?;
    // Keep the connection alive indefinitely (until killed).
    loop {
        tokio::time::sleep(Duration::from_secs(3600)).await;
    }
}

/// The variables the mock DAP backend's fake trace pretends to have
/// recorded.
///
/// These are exactly the names its `variables` / `scopes` responses
/// report (`x`, `y`, `point` in the default frame; `worker_id` and
/// `task_count` in the worker frame).  A watchpoint on any other name
/// must be refused as `VariableNotInTrace` — the mock does not get to
/// claim it recorded something it never reports.
///
/// Kept here rather than inside `ct-data-breakpoints` because it is the
/// mock's *vocabulary*, not a *rule*.  The rules are shared with the
/// real backend; a vocabulary is properly per-trace, and moving it into
/// the shared crate would only relocate the lie.
pub(crate) const MOCK_TRACE_VARIABLES: [&str; 5] = ["x", "y", "point", "worker_id", "task_count"];

/// The mock's view of itself for the shared admission rules.
///
/// `has_values` is true: the mock stands in for the materialised replay
/// session, which is the one backend that DOES keep a per-step value
/// table and can therefore answer a value-change watchpoint.
pub(crate) fn mock_trace_vocabulary() -> ct_data_breakpoints::FixedVocabulary {
    ct_data_breakpoints::FixedVocabulary::new(MOCK_TRACE_VARIABLES)
}

/// Decode one DAP `DataBreakpoint` JSON entry into the shared request
/// shape.  Mirrors `db_backend::dap_handler::Handler::decode_data_breakpoint`,
/// including the empty-string normalisation for `condition` /
/// `hitCondition` that keeps a frontend which cannot elide the key from
/// having every watchpoint refused.
pub(crate) fn decode_mock_data_breakpoint(
    bp: &serde_json::Value,
) -> ct_data_breakpoints::DataBreakpointRequest {
    ct_data_breakpoints::DataBreakpointRequest {
        data_id: bp
            .get("dataId")
            .and_then(serde_json::Value::as_str)
            .unwrap_or("")
            .to_string(),
        access_type: bp
            .get("accessType")
            .and_then(serde_json::Value::as_str)
            .map(str::to_string),
        condition: bp
            .get("condition")
            .and_then(serde_json::Value::as_str)
            .filter(|c| !c.is_empty())
            .map(str::to_string),
        hit_condition: bp
            .get("hitCondition")
            .and_then(serde_json::Value::as_str)
            .filter(|c| !c.is_empty())
            .map(str::to_string),
    }
}

/// The mock's `setDataBreakpoints` body, as
/// `(accepted_expressions, per_entry_results)`.
///
/// THE VERDICT IS NOT THIS MOCK'S TO MAKE.  It used to be: this
/// returned `verified: true` for every entry it was handed, while the
/// real replay backend had no `setDataBreakpoints` arm in its DAP
/// dispatch at all and refused every request with the free-text
/// fallthrough `command setDataBreakpoints not supported here`.
///
/// A test double more capable than the component it stands in for is a
/// blindfold: every test of the watchpoint path passed, against a
/// backend that could not do the thing being tested, and
/// `Trace.add_watchpoint` was broken for the whole life of the feature
/// without one test going red.
///
/// So the rules come from `ct_data_breakpoints::verdict` — the SAME
/// function `db_backend`'s real `Handler::set_data_breakpoints` calls.
/// The only thing this mock supplies is `vocabulary`: the variables its
/// fake trace pretends to record.  If you are tempted to special-case
/// something here, that is the exact instinct that produced the defect.
///
/// Extracted from the message loop so
/// `mock_matches_the_shared_data_breakpoint_verdict` can drive the real
/// mock code path rather than a re-implementation of it.
pub(crate) fn mock_set_data_breakpoints_results(
    bps: &[serde_json::Value],
    vocabulary: &ct_data_breakpoints::FixedVocabulary,
) -> (Vec<String>, Vec<serde_json::Value>) {
    let mut accepted: Vec<String> = Vec::new();
    let mut results: Vec<serde_json::Value> = Vec::with_capacity(bps.len());
    for bp in bps {
        let request = decode_mock_data_breakpoint(bp);
        match ct_data_breakpoints::verdict(&request, vocabulary) {
            Ok(watched) => {
                // Ids are assigned by position among the ACCEPTED
                // entries, matching the real backend, so the daemon can
                // pair each verdict back with the watchpoint id that
                // asked for it.
                let id = accepted.len() + 1;
                accepted.push(watched.name.clone());
                results.push(json!({
                    "id": id,
                    "verified": true,
                    "dataId": watched.name,
                }));
            }
            Err(refusal) => {
                results.push(json!({
                    "verified": false,
                    "message": refusal.description(),
                    "refusalCode": refusal.as_u32(),
                    "refusal": refusal.token(),
                    "dataId": request.data_id,
                }));
            }
        }
    }
    (accepted, results)
}

/// A DAP-speaking mock backend for integration tests.
///
/// Connects to the parent's listener socket, reads DAP messages, and
/// responds to the standard initialization sequence (`initialize`,
/// `launch`, `configurationDone`) with success responses plus a
/// `stopped` event.  After initialization, handles navigation commands
/// (`next`, `stepIn`, `stepOut`, `stepBack`, `continue`,
/// `reverseContinue`, `ct/goto-ticks`) with stateful tracking: each
/// command updates the mock's current position (file, line, ticks) and
/// emits a `stopped` event.  `stackTrace` returns the current position.
///
/// This enables end-to-end testing of the `ct/open-trace` and
/// `ct/py-navigate` flows without needing a real replay-server binary.
#[cfg(unix)]
async fn run_mock_dap_backend(socket_path: &str) -> Result<(), Box<dyn Error>> {
    use tokio::io::AsyncReadExt as _;

    let stream = UnixStream::connect(socket_path).await?;
    let (mut read_half, mut write_half) = tokio::io::split(stream);

    let mut parser = DapParser::new();
    let mut buf = vec![0u8; 8 * 1024];
    let mut init_done = false;

    // Stateful mock position for navigation commands.
    //
    // The mock simulates a small program across three files:
    // - "main.nim" (main function, lines 1-100)
    // - "helpers.nim" (helper function, lines 10-50)
    // - "process.nim" (process function, lines 20-80)
    let mut current_file = "main.nim".to_string();
    let mut current_line: i64 = 1;
    let current_column: i64 = 1;
    let mut current_ticks: i64 = 100;
    let mut end_of_trace = false;
    // Track call depth for step_in / step_out simulation.
    let mut call_depth: i32 = 0;

    // Breakpoint and watchpoint tracking for the mock backend.
    //
    // `breakpoints` stores (file, line) pairs received via setBreakpoints.
    // `watchpoints` stores watched expressions received via setDataBreakpoints.
    // When `continue` is called, the mock checks for the next breakpoint
    // line after the current position.  When `reverseContinue` is called,
    // it checks for the previous breakpoint line.  If a watchpoint is
    // active, `continue` simulates a variable change at line 5.
    let mut breakpoints: Vec<(String, i64)> = Vec::new();
    let mut watchpoints: Vec<String> = Vec::new();

    // Multi-process simulation state.
    //
    // `is_multi_process` is determined by the trace folder path: if it
    // contains "multi" then the mock simulates a multi-process trace
    // with two processes.  `selected_process_id` tracks which process
    // is currently selected (affects locals and other query responses).
    let mut is_multi_process = false;
    let mut selected_process_id: i64 = 1;

    loop {
        let cnt = read_half.read(&mut buf).await?;
        if cnt == 0 {
            // EOF — parent closed the connection.
            break;
        }

        parser.add_bytes(&buf[..cnt]);

        loop {
            let msg = match parser.get_message() {
                Some(Ok(msg)) => msg,
                Some(Err(e)) => {
                    warn!("mock-dap-backend: bad DAP message: {e}");
                    continue;
                }
                None => break,
            };

            let msg_type = msg
                .get("type")
                .and_then(serde_json::Value::as_str)
                .unwrap_or("");
            let command = msg
                .get("command")
                .and_then(serde_json::Value::as_str)
                .unwrap_or("");
            let seq = msg
                .get("seq")
                .and_then(serde_json::Value::as_i64)
                .unwrap_or(0);

            if msg_type != "request" {
                // Ignore non-request messages.
                continue;
            }

            match command {
                "initialize" => {
                    let response = json!({
                        "type": "response",
                        "command": "initialize",
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "supportsConfigurationDoneRequest": true,
                            "supportsStepBack": true,
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                "launch" => {
                    // Detect multi-process mode from the trace folder path.
                    // If the traceFolder argument contains "multi", the mock
                    // simulates a multi-process trace with two processes.
                    let trace_folder = msg
                        .get("arguments")
                        .and_then(|a| a.get("traceFolder"))
                        .and_then(serde_json::Value::as_str)
                        .unwrap_or("");
                    if trace_folder.contains("multi") {
                        is_multi_process = true;
                    }

                    let response = json!({
                        "type": "response",
                        "command": "launch",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                "configurationDone" => {
                    let response = json!({
                        "type": "response",
                        "command": "configurationDone",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;

                    // Send the stopped event after configurationDone.
                    if !init_done {
                        let stopped = json!({
                            "type": "event",
                            "event": "stopped",
                            "body": {
                                "reason": "entry",
                                "threadId": 1,
                            }
                        });
                        write_half.write_all(&DapParser::to_bytes(&stopped)).await?;
                        init_done = true;
                    }
                }
                // --- Navigation commands ---
                // Each navigation command: update state, send success response,
                // then send a "stopped" event.
                "next" => {
                    // step_over: advance one line, increment ticks.
                    end_of_trace = false;
                    current_line += 1;
                    current_ticks += 10;

                    let response = json!({
                        "type": "response",
                        "command": "next",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;

                    let stopped = json!({
                        "type": "event",
                        "event": "stopped",
                        "body": {"reason": "step", "threadId": 1}
                    });
                    write_half.write_all(&DapParser::to_bytes(&stopped)).await?;
                }
                "stepIn" => {
                    // step_in: dive into a function (change file to helpers.nim).
                    end_of_trace = false;
                    call_depth += 1;
                    current_file = "helpers.nim".to_string();
                    current_line = 10;
                    current_ticks += 10;

                    let response = json!({
                        "type": "response",
                        "command": "stepIn",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;

                    let stopped = json!({
                        "type": "event",
                        "event": "stopped",
                        "body": {"reason": "step", "threadId": 1}
                    });
                    write_half.write_all(&DapParser::to_bytes(&stopped)).await?;
                }
                "stepOut" => {
                    // step_out: return to caller (main.nim).
                    end_of_trace = false;
                    if call_depth > 0 {
                        call_depth -= 1;
                    }
                    current_file = "main.nim".to_string();
                    current_line += 1;
                    current_ticks += 10;

                    let response = json!({
                        "type": "response",
                        "command": "stepOut",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;

                    let stopped = json!({
                        "type": "event",
                        "event": "stopped",
                        "body": {"reason": "step", "threadId": 1}
                    });
                    write_half.write_all(&DapParser::to_bytes(&stopped)).await?;
                }
                "stepBack" => {
                    // step_back: go back one line, decrement ticks.
                    end_of_trace = false;
                    current_line = (current_line - 1).max(1);
                    current_ticks = (current_ticks - 10).max(100);

                    let response = json!({
                        "type": "response",
                        "command": "stepBack",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;

                    let stopped = json!({
                        "type": "event",
                        "event": "stopped",
                        "body": {"reason": "step", "threadId": 1}
                    });
                    write_half.write_all(&DapParser::to_bytes(&stopped)).await?;
                }
                "continue" => {
                    // continue_forward: check for breakpoints/watchpoints ahead
                    // of the current position, otherwise jump to end of trace.

                    // Find the nearest breakpoint line > current_line in the
                    // current file.
                    let next_bp = breakpoints
                        .iter()
                        .filter(|(f, l)| f == &current_file && *l > current_line)
                        .map(|(_, l)| *l)
                        .min();

                    // Simulate a watchpoint trigger: if any watchpoint is active
                    // and we haven't yet reached line 5, the variable "changes"
                    // at line 5.
                    let wp_trigger = if !watchpoints.is_empty() && current_line < 5 {
                        Some(5i64)
                    } else {
                        None
                    };

                    // Pick the nearest stop point.
                    let stop_line = match (next_bp, wp_trigger) {
                        (Some(bp), Some(wp)) => bp.min(wp),
                        (Some(bp), None) => bp,
                        (None, Some(wp)) => wp,
                        (None, None) => 100, // end of trace
                    };

                    let stop_reason;
                    if stop_line >= 100 && next_bp.is_none() && wp_trigger.is_none() {
                        // No breakpoint or watchpoint hit; jump to end of trace.
                        end_of_trace = true;
                        current_line = 100;
                        current_ticks = 99999;
                        stop_reason = "end";
                    } else {
                        end_of_trace = false;
                        current_ticks += (stop_line - current_line) * 10;
                        current_line = stop_line;
                        stop_reason = "breakpoint";
                    }

                    let response = json!({
                        "type": "response",
                        "command": "continue",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;

                    let stopped = json!({
                        "type": "event",
                        "event": "stopped",
                        "body": {"reason": stop_reason, "threadId": 1}
                    });
                    write_half.write_all(&DapParser::to_bytes(&stopped)).await?;
                }
                "reverseContinue" => {
                    // continue_reverse: check for breakpoints behind the
                    // current position, otherwise jump to start of trace.

                    let prev_bp = breakpoints
                        .iter()
                        .filter(|(f, l)| f == &current_file && *l < current_line)
                        .map(|(_, l)| *l)
                        .max();

                    let stop_reason;
                    match prev_bp {
                        Some(line) => {
                            end_of_trace = false;
                            current_ticks -= (current_line - line) * 10;
                            current_line = line;
                            stop_reason = "breakpoint";
                        }
                        None => {
                            end_of_trace = true;
                            current_line = 1;
                            current_ticks = 100;
                            stop_reason = "start";
                        }
                    }

                    let response = json!({
                        "type": "response",
                        "command": "reverseContinue",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;

                    let stopped = json!({
                        "type": "event",
                        "event": "stopped",
                        "body": {"reason": stop_reason, "threadId": 1}
                    });
                    write_half.write_all(&DapParser::to_bytes(&stopped)).await?;
                }
                "ct/goto-ticks" => {
                    // goto_ticks: jump to a specific ticks value.
                    end_of_trace = false;
                    let requested_ticks = msg
                        .get("arguments")
                        .and_then(|a| a.get("ticks"))
                        .and_then(serde_json::Value::as_i64)
                        .unwrap_or(100);
                    current_ticks = requested_ticks;
                    // Derive a line number from ticks for deterministic testing.
                    current_line = ((requested_ticks - 100) / 10) + 1;

                    let response = json!({
                        "type": "response",
                        "command": "ct/goto-ticks",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;

                    let stopped = json!({
                        "type": "event",
                        "event": "stopped",
                        "body": {"reason": "goto", "threadId": 1}
                    });
                    write_half.write_all(&DapParser::to_bytes(&stopped)).await?;
                }
                "ct/reverseStepIn" | "ct/reverseStepOut" => {
                    // Reverse step variants: decrement ticks, adjust position.
                    end_of_trace = false;
                    current_line = (current_line - 1).max(1);
                    current_ticks = (current_ticks - 10).max(100);

                    let response = json!({
                        "type": "response",
                        "command": command,
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;

                    let stopped = json!({
                        "type": "event",
                        "event": "stopped",
                        "body": {"reason": "step", "threadId": 1}
                    });
                    write_half.write_all(&DapParser::to_bytes(&stopped)).await?;
                }
                // --- ct/load-locals: returns mock local variables ---
                //
                // The response format mirrors the CodeTracer extension that
                // returns variables already expanded to the requested depth
                // with children included inline.
                //
                // In multi-process mode, the returned variables depend on
                // the currently selected process:
                // - Process 1 ("main"): x=42, y=20, point
                // - Process 2 ("child"): worker_id=7, task_count=3
                "ct/load-locals" => {
                    // The daemon sends `depthLimit` (matching the real
                    // backend's CtLoadLocalsArguments schema); fall back
                    // to the legacy `depth` key for older callers.
                    let depth = msg
                        .get("arguments")
                        .and_then(|a| a.get("depthLimit").or_else(|| a.get("depth")))
                        .and_then(serde_json::Value::as_i64)
                        .unwrap_or(3);

                    let mut variables = if is_multi_process && selected_process_id == 2 {
                        // Process 2 ("child") has different variables.
                        vec![
                            json!({"name": "worker_id", "value": "7", "type": "int", "children": []}),
                            json!({"name": "task_count", "value": "3", "type": "int", "children": []}),
                        ]
                    } else {
                        // Process 1 ("main") or single-process mode.
                        // Build the "point" variable with nested children.
                        // When depth > 1, the children are populated; when
                        // depth == 1, only top-level variables are returned
                        // (children are empty).
                        let point_children = if depth > 1 {
                            json!([
                                {"name": "x", "value": "1", "type": "int", "children": []},
                                {"name": "y", "value": "2", "type": "int", "children": []},
                            ])
                        } else {
                            json!([])
                        };
                        vec![
                            json!({"name": "x", "value": "42", "type": "int", "children": []}),
                            json!({"name": "y", "value": "20", "type": "int", "children": []}),
                            json!({"name": "point", "value": "Point{x: 1, y: 2}", "type": "Point",
                             "children": point_children}),
                        ]
                    };

                    // When the daemon translates ct/py-evaluate into a
                    // ct/load-locals request, it includes the expression
                    // in `watchExpressions`.  The mock resolves each
                    // watch expression and prepends the result to the
                    // variables list so format_evaluate_response can
                    // find it as the first entry.
                    if let Some(watch_arr) = msg
                        .get("arguments")
                        .and_then(|a| a.get("watchExpressions"))
                        .and_then(serde_json::Value::as_array)
                    {
                        let mut watch_results: Vec<Value> = Vec::new();
                        for watch in watch_arr {
                            let expr = watch.as_str().unwrap_or("");
                            match expr {
                                "x" => watch_results.push(json!({
                                    "name": "x", "value": "42", "type": "int", "children": []
                                })),
                                "y" => watch_results.push(json!({
                                    "name": "y", "value": "20", "type": "int", "children": []
                                })),
                                "x + y" => watch_results.push(json!({
                                    "name": "x + y", "value": "30", "type": "int", "children": []
                                })),
                                _ => {
                                    // Unknown expression — include a
                                    // sentinel with empty value so the
                                    // formatter can detect the failure.
                                    watch_results.push(json!({
                                        "name": expr,
                                        "value": "",
                                        "type": "",
                                        "children": [],
                                        "_watch_error": true
                                    }));
                                }
                            }
                        }
                        // Prepend watch results so they appear first.
                        watch_results.append(&mut variables);
                        variables = watch_results;
                    }

                    let response = json!({
                        "type": "response",
                        "command": "ct/load-locals",
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "variables": serde_json::Value::Array(variables),
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- evaluate: evaluates expressions against mock state ---
                "evaluate" => {
                    let expression = msg
                        .get("arguments")
                        .and_then(|a| a.get("expression"))
                        .and_then(serde_json::Value::as_str)
                        .unwrap_or("");

                    let response = match expression {
                        "x" => json!({
                            "type": "response",
                            "command": "evaluate",
                            "request_seq": seq,
                            "success": true,
                            "body": {"result": "42", "type": "int"}
                        }),
                        "y" => json!({
                            "type": "response",
                            "command": "evaluate",
                            "request_seq": seq,
                            "success": true,
                            "body": {"result": "20", "type": "int"}
                        }),
                        "x + y" => json!({
                            "type": "response",
                            "command": "evaluate",
                            "request_seq": seq,
                            "success": true,
                            "body": {"result": "30", "type": "int"}
                        }),
                        other => json!({
                            "type": "response",
                            "command": "evaluate",
                            "request_seq": seq,
                            "success": false,
                            "message": format!("cannot evaluate: {other}")
                        }),
                    };
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- ct/run-tracepoints: simulate tracepoint execution ---
                //
                // When the daemon sends ct/run-tracepoints, the mock backend
                // emits per-tracepoint ct/updated-trace events followed by a
                // single ct/tracepoint-results event containing simulated
                // Stop results.  This mirrors the real replay-server's behavior
                // in handler.rs::run_tracepoints().
                "ct/run-tracepoints" => {
                    let args = msg.get("arguments");
                    let session = args.and_then(|a| a.get("session"));
                    let tracepoints = session
                        .and_then(|s| s.get("tracepoints"))
                        .and_then(serde_json::Value::as_array)
                        .cloned()
                        .unwrap_or_default();
                    let session_id = session
                        .and_then(|s| s.get("id"))
                        .and_then(serde_json::Value::as_u64)
                        .unwrap_or(1) as usize;

                    // Emit per-tracepoint ct/updated-trace events (same as
                    // the real backend).
                    for tp in &tracepoints {
                        let tp_id = tp
                            .get("tracepointId")
                            .and_then(serde_json::Value::as_u64)
                            .unwrap_or(0) as usize;
                        let updated_trace = json!({
                            "type": "event",
                            "event": "ct/updated-trace",
                            "seq": 0,
                            "body": {
                                "updateID": tp_id,
                                "firstUpdate": true,
                                "sessionID": session_id,
                                "tracepointErrors": {},
                                "count": 0,
                                "totalCount": 0,
                                "refreshEventLog": false
                            }
                        });
                        write_half
                            .write_all(&DapParser::to_bytes(&updated_trace))
                            .await?;
                    }

                    // Build simulated Stop results — two hits per tracepoint.
                    let mut results = Vec::new();
                    for tp in &tracepoints {
                        let tp_id = tp
                            .get("tracepointId")
                            .and_then(serde_json::Value::as_u64)
                            .unwrap_or(0);
                        let tp_line = tp
                            .get("line")
                            .and_then(serde_json::Value::as_i64)
                            .unwrap_or(1);
                        let tp_path = tp
                            .get("name")
                            .and_then(serde_json::Value::as_str)
                            .unwrap_or("main.nim");

                        for iteration in 0..2u64 {
                            results.push(json!({
                                "tracepointId": tp_id,
                                "time": 0,
                                "line": tp_line,
                                "path": tp_path,
                                "offset": 0,
                                "address": format!("{tp_path}:{tp_line}"),
                                "resultIndex": iteration,
                                "event": 0,
                                "mode": 0,
                                "locals": [
                                    {
                                        "first": "x",
                                        "second": format!("{}", 10 + iteration * 5)
                                    },
                                    {
                                        "first": "y",
                                        "second": format!("{}", 20 + iteration * 5)
                                    }
                                ],
                                "whenMax": 0,
                                "whenMin": 0,
                                "errorMessage": "",
                                "eventType": 0,
                                "description": "",
                                "rrTicks": 100 + iteration * 50,
                                "functionName": "main",
                                "key": ""
                                // No `lang` (LRS-1): a real db-backend's
                                // `Stop` no longer carries one.
                            }));
                        }
                    }

                    // Emit the aggregate ct/tracepoint-results event.
                    let results_event = json!({
                        "type": "event",
                        "event": "ct/tracepoint-results",
                        "seq": 0,
                        "body": {
                            "sessionId": session_id,
                            "results": results,
                            "errors": {}
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&results_event))
                        .await?;

                    // Then the request's own answer, after the events, as
                    // the real replay-server sends it.
                    let response = json!({
                        "type": "response",
                        "command": "ct/run-tracepoints",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- ct/load-flow: returns mock flow/omniscience data ---
                //
                // Simulates a loop body with `i` from 0 to 4 and `x = i * 2`.
                // In "call" mode, returns additional steps for function entry
                // and exit (spanning the full function).  In "line" mode,
                // returns only the steps for the specific queried line.
                "ct/load-flow" => {
                    let args = msg.get("arguments");
                    // The daemon now sends `location.line` instead of top-level `line`.
                    let line = args
                        .and_then(|a| a.get("location"))
                        .and_then(|loc| loc.get("line"))
                        .and_then(serde_json::Value::as_i64)
                        .or_else(|| {
                            args.and_then(|a| a.get("line"))
                                .and_then(serde_json::Value::as_i64)
                        })
                        .unwrap_or(1);
                    // The daemon now sends `flowMode` as an integer (0=Call, 1=Diff)
                    // instead of a string `mode`.
                    let flow_mode = args
                        .and_then(|a| a.get("flowMode"))
                        .and_then(serde_json::Value::as_u64)
                        .unwrap_or(0); // default to Call
                    let is_call_mode = flow_mode == 0;

                    // Generate mock flow data with a loop (i from 0 to 4, x = i * 2).
                    let mut steps = vec![];

                    if is_call_mode {
                        // Call mode: return steps spanning the full function (more steps).
                        // Include a step at function entry before the loop.
                        steps.push(json!({
                            "line": 5, "ticks": 50, "loopId": 0, "iteration": 0,
                            "beforeValues": {}, "afterValues": {"i": "0", "x": "0"}
                        }));

                        // Loop iterations: i from 0 to 4, x = i * 2.
                        for i in 0..5i64 {
                            let x = i * 2;
                            let prev_x = if i > 0 { (i - 1) * 2 } else { 0 };
                            steps.push(json!({
                                "line": line, "ticks": 100 + i * 10,
                                "loopId": 1, "iteration": i,
                                "beforeValues": {"i": format!("{i}"), "x": format!("{prev_x}")},
                                "afterValues": {"i": format!("{i}"), "x": format!("{x}")}
                            }));
                        }

                        // Post-loop step at function exit.
                        steps.push(json!({
                            "line": 15, "ticks": 200, "loopId": 0, "iteration": 0,
                            "beforeValues": {"x": "8"}, "afterValues": {"result": "8"}
                        }));
                    } else {
                        // Line mode: only return steps for the specific line (fewer steps).
                        for i in 0..5i64 {
                            let x = i * 2;
                            steps.push(json!({
                                "line": line, "ticks": 100 + i * 10,
                                "loopId": 1, "iteration": i,
                                "beforeValues": {"i": format!("{i}")},
                                "afterValues": {"x": format!("{x}")}
                            }));
                        }
                    }

                    let loops = json!([{
                        "id": 1, "startLine": 8, "endLine": 12, "iterationCount": 5
                    }]);

                    let response = json!({
                        "type": "response",
                        "command": "ct/load-flow",
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "steps": steps,
                            "loops": loops,
                            "finished": true,
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- stackTrace: returns current mock position ---
                //
                // When call_depth > 0 (after stepIn), returns multiple frames
                // to simulate a real call stack.  The top frame is the current
                // position, and additional frames represent the call chain.
                "stackTrace" => {
                    let mut frames = vec![json!({
                        "id": 0,
                        "name": if call_depth > 0 { "helper" } else { "main" },
                        "source": {"path": current_file},
                        "line": current_line,
                        "column": current_column,
                        "ticks": current_ticks,
                        "endOfTrace": end_of_trace,
                    })];

                    // Add caller frames when we are inside a function call.
                    if call_depth > 0 {
                        frames.push(json!({
                            "id": 1,
                            "name": "main",
                            "source": {"path": "main.nim"},
                            "line": 5,
                            "column": 1,
                            "ticks": current_ticks - 10,
                            "endOfTrace": false,
                        }));
                    }

                    let total_frames = frames.len();
                    let response = json!({
                        "type": "response",
                        "command": "stackTrace",
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "stackFrames": frames,
                            "totalFrames": total_frames,
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- setBreakpoints: update tracked breakpoints for a file ---
                //
                // The DAP `setBreakpoints` command replaces ALL breakpoints
                // for a single source file.  We extract the source path and
                // the breakpoint lines, store them, and return verified
                // breakpoints.
                "setBreakpoints" => {
                    let source_path = msg
                        .get("arguments")
                        .and_then(|a| a.get("source"))
                        .and_then(|s| s.get("path"))
                        .and_then(serde_json::Value::as_str)
                        .unwrap_or("")
                        .to_string();

                    let bp_array = msg
                        .get("arguments")
                        .and_then(|a| a.get("breakpoints"))
                        .and_then(serde_json::Value::as_array);

                    // Remove all existing breakpoints for this file.
                    breakpoints.retain(|(f, _)| f != &source_path);

                    let mut result_bps = vec![];
                    if let Some(bps) = bp_array {
                        for (i, bp) in bps.iter().enumerate() {
                            let line = bp
                                .get("line")
                                .and_then(serde_json::Value::as_i64)
                                .unwrap_or(0);
                            breakpoints.push((source_path.clone(), line));
                            result_bps.push(json!({
                                "id": i + 1,
                                "verified": true,
                                "line": line,
                            }));
                        }
                    }

                    let response = json!({
                        "type": "response",
                        "command": "setBreakpoints",
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "breakpoints": result_bps,
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- setDataBreakpoints: update tracked watchpoints ---
                //
                // Replaces all data breakpoints (watchpoints).  Each entry
                // has a `dataId` field containing the watched expression.
                //
                // THE VERDICT IS NOT THIS MOCK'S TO MAKE.  It used to be:
                // this arm answered `verified: true` for every entry it was
                // handed, while the real replay backend had no
                // `setDataBreakpoints` arm in its DAP dispatch at all and
                // refused every request with the free-text fallthrough
                // `command setDataBreakpoints not supported here`.
                //
                // A test double more capable than the component it stands
                // in for is a blindfold: every test of the watchpoint path
                // passed, against a backend that could not do the thing
                // being tested, and `Trace.add_watchpoint` was broken for
                // the whole life of the feature without one test going red.
                //
                // So the rules come from `ct_data_breakpoints::verdict` —
                // the SAME function `db_backend`'s real
                // `Handler::set_data_breakpoints` calls.  The only thing
                // this mock supplies is its own vocabulary: the variables
                // its fake trace pretends to record.  If you are tempted to
                // special-case something here, that is the exact instinct
                // that produced the defect.
                "setDataBreakpoints" => {
                    let bp_array = msg
                        .get("arguments")
                        .and_then(|a| a.get("breakpoints"))
                        .and_then(serde_json::Value::as_array);

                    let (accepted, result_bps) = mock_set_data_breakpoints_results(
                        bp_array.map_or(&[], |a| a.as_slice()),
                        &mock_trace_vocabulary(),
                    );
                    watchpoints = accepted;

                    let response = json!({
                        "type": "response",
                        "command": "setDataBreakpoints",
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "breakpoints": result_bps,
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- ct/load-calltrace-section: returns mock call trace ---
                //
                // Returns a deterministic list of calls that can be sliced
                // by start/count.  The mock simulates three functions:
                // main, helper, and process.
                "ct/load-calltrace-section" => {
                    let args = msg.get("arguments");
                    let start = args
                        .and_then(|a| a.get("start"))
                        .and_then(serde_json::Value::as_i64)
                        .unwrap_or(0) as usize;
                    let count = args
                        .and_then(|a| a.get("count"))
                        .and_then(serde_json::Value::as_i64)
                        .unwrap_or(20) as usize;

                    let all_calls = vec![
                        json!({"id": 0, "name": "main", "location": {"path": "main.nim", "line": 1, "column": 1}, "returnValue": "0", "childrenCount": 2, "depth": 0}),
                        json!({"id": 1, "name": "helper", "location": {"path": "helpers.nim", "line": 10, "column": 1}, "returnValue": "42", "childrenCount": 0, "depth": 1}),
                        json!({"id": 2, "name": "process", "location": {"path": "process.nim", "line": 20, "column": 1}, "returnValue": null, "childrenCount": 1, "depth": 1}),
                    ];

                    let sliced: Vec<_> = all_calls.into_iter().skip(start).take(count).collect();

                    let response = json!({
                        "type": "response",
                        "command": "ct/load-calltrace-section",
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "calls": sliced,
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- ct/search-calltrace: search mock call trace by name ---
                "ct/search-calltrace" => {
                    let args = msg.get("arguments");
                    let query = args
                        .and_then(|a| a.get("query"))
                        .and_then(serde_json::Value::as_str)
                        .unwrap_or("");

                    let all_calls = vec![
                        json!({"id": 0, "name": "main", "location": {"path": "main.nim", "line": 1, "column": 1}, "returnValue": "0", "childrenCount": 2, "depth": 0}),
                        json!({"id": 1, "name": "helper", "location": {"path": "helpers.nim", "line": 10, "column": 1}, "returnValue": "42", "childrenCount": 0, "depth": 1}),
                        json!({"id": 2, "name": "process", "location": {"path": "process.nim", "line": 20, "column": 1}, "returnValue": null, "childrenCount": 1, "depth": 1}),
                    ];

                    let matched: Vec<_> = all_calls
                        .into_iter()
                        .filter(|c| c["name"].as_str().unwrap_or("").contains(query))
                        .collect();

                    let response = json!({
                        "type": "response",
                        "command": "ct/search-calltrace",
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "calls": matched,
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- ct/event-load: returns mock events with optional filter ---
                //
                // Returns a mix of stdout and stderr events.  Supports
                // typeFilter to return only events of a specific type,
                // and start/count for pagination.
                "ct/event-load" => {
                    let args = msg.get("arguments");
                    let start = args
                        .and_then(|a| a.get("start"))
                        .and_then(serde_json::Value::as_i64)
                        .unwrap_or(0) as usize;
                    let count = args
                        .and_then(|a| a.get("count"))
                        .and_then(serde_json::Value::as_i64)
                        .unwrap_or(100) as usize;
                    let type_filter = args
                        .and_then(|a| a.get("typeFilter"))
                        .and_then(serde_json::Value::as_str);

                    let all_events = vec![
                        json!({"id": 0, "type": "stdout", "ticks": 100, "content": "Hello, World!\n", "location": {"path": "main.nim", "line": 5, "column": 1}}),
                        json!({"id": 1, "type": "stderr", "ticks": 200, "content": "warning: unused var\n", "location": {"path": "main.nim", "line": 8, "column": 1}}),
                        json!({"id": 2, "type": "stdout", "ticks": 300, "content": "Done.\n", "location": {"path": "main.nim", "line": 12, "column": 1}}),
                    ];

                    let filtered: Vec<_> = if let Some(tf) = type_filter {
                        all_events
                            .into_iter()
                            .filter(|e| e["type"].as_str().unwrap_or("") == tf)
                            .collect()
                    } else {
                        all_events
                    };

                    let sliced: Vec<_> = filtered.into_iter().skip(start).take(count).collect();

                    let response = json!({
                        "type": "response",
                        "command": "ct/event-load",
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "events": sliced,
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- ct/load-terminal: returns mock terminal output ---
                "ct/load-terminal" => {
                    let response = json!({
                        "type": "response",
                        "command": "ct/load-terminal",
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "output": "Hello, World!\nDone.\n"
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- source (DAP) / ct/read-source: mock source file content ---
                //
                // Returns different content based on the requested path,
                // simulating a multi-file project.  The daemon's
                // `ct/py-read-source` sends DAP `source` (the path in
                // `source.path`), which the real replay server answers;
                // `ct/read-source` (the path in `path`) is kept for clients
                // that still send it.
                "source" | "ct/read-source" => {
                    let args = msg.get("arguments");
                    let path = args
                        .and_then(|a| a.get("source"))
                        .and_then(|s| s.get("path"))
                        .or_else(|| args.and_then(|a| a.get("path")))
                        .and_then(serde_json::Value::as_str)
                        .unwrap_or("main.nim");

                    let content = if path.contains("main") {
                        "proc main() =\n  echo \"Hello, World!\"\n  let x = 42\n  echo \"Done.\"\n"
                    } else if path.contains("helper") {
                        "proc helper(n: int): int =\n  return n * 2\n"
                    } else {
                        "# unknown source\n"
                    };

                    let response = json!({
                        "type": "response",
                        "command": command,
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "content": content,
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- ct/list-processes: returns the list of processes ---
                //
                // In multi-process mode (trace folder contains "multi"),
                // returns two processes.  Otherwise returns a single process.
                "ct/list-processes" => {
                    let processes = if is_multi_process {
                        json!([
                            {"id": 1, "name": "main", "command": "/usr/bin/prog"},
                            {"id": 2, "name": "child", "command": "/usr/bin/prog --worker"},
                        ])
                    } else {
                        json!([
                            {"id": 1, "name": "main", "command": "/usr/bin/prog"},
                        ])
                    };

                    let response = json!({
                        "type": "response",
                        "command": "ct/list-processes",
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "processes": processes,
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                // --- ct/select-replay: switches the selected process ---
                //
                // Updates the internal `selected_process_id` so that
                // subsequent queries (locals, evaluate, etc.) return
                // data from the selected process.
                "ct/select-replay" => {
                    let process_id = msg
                        .get("arguments")
                        .and_then(|a| a.get("processId"))
                        .and_then(serde_json::Value::as_i64)
                        .unwrap_or(1);
                    selected_process_id = process_id;

                    let response = json!({
                        "type": "response",
                        "command": "ct/select-replay",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                _ => {
                    // Generic success response for any other command.
                    let response = json!({
                        "type": "response",
                        "command": command,
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
            }
        }
    }

    Ok(())
}

/// Mock backend for Windows using TCP — connects to the given address and sleeps.
#[cfg(windows)]
async fn run_mock_backend(socket_path: &str) -> Result<(), Box<dyn Error>> {
    let _stream = TcpStream::connect(socket_path).await?;
    loop {
        tokio::time::sleep(Duration::from_secs(3600)).await;
    }
}

/// Mock DAP-speaking backend for Windows using TCP.
///
/// Connects to the parent's TCP listener, speaks DAP protocol.
#[cfg(windows)]
async fn run_mock_dap_backend(socket_path: &str) -> Result<(), Box<dyn Error>> {
    use tokio::io::AsyncReadExt as _;

    let stream = TcpStream::connect(socket_path).await?;
    let (mut read_half, mut write_half) = tokio::io::split(stream);

    let mut parser = DapParser::new();
    let mut buf = vec![0u8; 8 * 1024];
    let mut init_done = false;

    // Stateful mock position for navigation commands (simplified for
    // Windows — the full mock on Unix has more navigation logic).
    let _current_file = "main.nim".to_string();
    let _current_line: i64 = 1;
    let _current_column: i64 = 1;
    let _current_ticks: i64 = 100;
    let _end_of_trace = false;
    let _call_depth: i32 = 0;

    let _breakpoints: Vec<(String, i64)> = Vec::new();
    let _watchpoints: Vec<String> = Vec::new();

    let mut _is_multi_process = false;
    let _selected_process_id: i64 = 1;

    loop {
        let cnt = read_half.read(&mut buf).await?;
        if cnt == 0 {
            break;
        }

        parser.add_bytes(&buf[..cnt]);

        loop {
            let msg = match parser.get_message() {
                Some(Ok(msg)) => msg,
                Some(Err(e)) => {
                    warn!("mock-dap-backend: bad DAP message: {e}");
                    continue;
                }
                None => break,
            };

            let msg_type = msg
                .get("type")
                .and_then(serde_json::Value::as_str)
                .unwrap_or("");
            let command = msg
                .get("command")
                .and_then(serde_json::Value::as_str)
                .unwrap_or("");
            let seq = msg
                .get("seq")
                .and_then(serde_json::Value::as_i64)
                .unwrap_or(0);

            if msg_type != "request" {
                continue;
            }

            match command {
                "initialize" => {
                    let response = json!({
                        "type": "response",
                        "command": "initialize",
                        "request_seq": seq,
                        "success": true,
                        "body": {
                            "supportsConfigurationDoneRequest": true,
                            "supportsStepBack": true,
                        }
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                "launch" => {
                    let trace_folder = msg
                        .get("arguments")
                        .and_then(|a| a.get("traceFolder"))
                        .and_then(serde_json::Value::as_str)
                        .unwrap_or("");
                    if trace_folder.contains("multi") {
                        _is_multi_process = true;
                    }

                    let response = json!({
                        "type": "response",
                        "command": "launch",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
                "configurationDone" => {
                    let response = json!({
                        "type": "response",
                        "command": "configurationDone",
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;

                    if !init_done {
                        let stopped = json!({
                            "type": "event",
                            "event": "stopped",
                            "body": {
                                "reason": "entry",
                                "threadId": 1,
                            }
                        });
                        write_half.write_all(&DapParser::to_bytes(&stopped)).await?;
                        init_done = true;
                    }
                }
                _ => {
                    let response = json!({
                        "type": "response",
                        "command": command,
                        "request_seq": seq,
                        "success": true,
                        "body": {}
                    });
                    write_half
                        .write_all(&DapParser::to_bytes(&response))
                        .await?;
                }
            }
        }
    }

    Ok(())
}

// ---------------------------------------------------------------------------
// Daemon logging
// ---------------------------------------------------------------------------

/// Configures logging for daemon mode.
///
/// If a log file path is configured (via [`DaemonConfig`]), writes logs to
/// that file.  Otherwise, writes to `~/.codetracer/daemon.log`.  Falls back
/// to stderr if file logging cannot be set up.
#[allow(clippy::print_stdout, clippy::print_stderr)] // before the logger exists, not logging
fn init_daemon_logging(config: &DaemonConfig) {
    let log_path = config.log_file.clone().or_else(|| {
        // `$CODETRACER_HOME/state/daemon.log`, else `~/.codetracer/daemon.log`
        // (on Windows, HOME is not set by default; prefer USERPROFILE).
        ct_home::area_or(ct_home::Area::State, || {
            std::env::var("HOME")
                .or_else(|_| std::env::var("USERPROFILE"))
                .ok()
                .map(|home| PathBuf::from(home).join(".codetracer"))
        })
        .map(|dir| dir.join("daemon.log"))
    });

    if let Some(path) = log_path {
        // Ensure the parent directory exists.
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }

        let dir = path
            .parent()
            .unwrap_or_else(|| std::path::Path::new("."))
            .to_path_buf();
        let basename = path
            .file_stem()
            .unwrap_or_else(|| std::ffi::OsStr::new("daemon"))
            .to_string_lossy()
            .to_string();

        match flexi_logger::Logger::try_with_str("info") {
            Ok(logger) => {
                let result = logger
                    .log_to_file(
                        flexi_logger::FileSpec::default()
                            .directory(dir)
                            .basename(basename),
                    )
                    .start();
                match result {
                    Ok(_handle) => {
                        // Logger started, _handle kept alive by being moved
                        // into main's scope (we leak it intentionally since
                        // the daemon runs for the entire process lifetime).
                        std::mem::forget(_handle);
                        return;
                    }
                    Err(e) => {
                        eprintln!("Warning: could not start file logging: {e}");
                    }
                }
            }
            Err(e) => {
                eprintln!("Warning: could not configure logger: {e}");
            }
        }
    }

    // Fallback: basic stderr logging.
    flexi_logger::init();
}

// ---------------------------------------------------------------------------
// CLI helpers: DAP communication from the CLI client
// ---------------------------------------------------------------------------

/// Sends a DAP request over `stream` and reads the response.
///
/// Returns the parsed JSON response.  Times out after `deadline` seconds.
#[cfg(unix)]
async fn cli_dap_request(
    stream: &mut UnixStream,
    command: &str,
    seq: i64,
    arguments: serde_json::Value,
    deadline_secs: u64,
) -> Result<serde_json::Value, Box<dyn Error>> {
    let request = json!({
        "type": "request",
        "command": command,
        "seq": seq,
        "arguments": arguments,
    });
    let bytes = DapParser::to_bytes(&request);
    stream.write_all(&bytes).await?;

    // Read messages until we find the response matching our request.
    //
    // The daemon broadcasts events (e.g., "stopped", "initialized") to ALL
    // connected clients.  When `ct/exec-script` spawns a Python subprocess
    // that opens a trace on a new connection, the resulting backend events
    // may arrive on the CLI's connection before the actual exec-script
    // response.  We must skip those interleaved events/unrelated responses.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(deadline_secs);
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(format!("timeout waiting for {command} response").into());
        }

        let msg = tokio::time::timeout(remaining, cli_dap_read(stream))
            .await
            .map_err(|_| format!("timeout waiting for {command} response"))??;

        // Skip events — we only want the response to our request.
        let msg_type = msg.get("type").and_then(Value::as_str).unwrap_or("");
        if msg_type == "event" {
            continue;
        }

        // Match on request_seq to ensure this is the response to OUR request,
        // not a stale response from a previous interaction.
        if msg_type == "response" {
            let resp_seq = msg.get("request_seq").and_then(Value::as_i64).unwrap_or(-1);
            if resp_seq != seq {
                continue;
            }
        }

        return Ok(cli_with_host_reads_hint(msg, cli_host_source_reads()));
    }
}

/// Reads a single DAP-framed JSON message from `stream`.
///
/// Minimal parser: reads `Content-Length` header, then the JSON body.
#[cfg(unix)]
async fn cli_dap_read(stream: &mut UnixStream) -> Result<serde_json::Value, Box<dyn Error>> {
    let mut header_buf = Vec::with_capacity(256);
    let mut single = [0u8; 1];

    loop {
        let n = stream.read(&mut single).await?;
        if n == 0 {
            return Err("EOF while reading DAP header".into());
        }
        header_buf.push(single[0]);
        if header_buf.len() >= 4 && header_buf.ends_with(b"\r\n\r\n") {
            break;
        }
        if header_buf.len() > 8192 {
            return Err("DAP header too large".into());
        }
    }

    let header_str = String::from_utf8_lossy(&header_buf);
    let prefix = "Content-Length: ";
    let line = header_str
        .lines()
        .find(|l| l.starts_with(prefix))
        .ok_or("missing Content-Length in DAP header")?;
    let content_length: usize = line[prefix.len()..]
        .trim()
        .parse()
        .map_err(|e| format!("bad Content-Length: {e}"))?;

    let mut body_buf = vec![0u8; content_length];
    stream.read_exact(&mut body_buf).await?;

    Ok(serde_json::from_slice(&body_buf)?)
}

/// Ensures the daemon is running and returns a connected socket.
///
/// If the daemon socket does not exist or a connection attempt fails, this
/// function auto-starts the daemon by spawning `session-manager daemon start`
/// as a background process and polling for the socket.
#[cfg(unix)]
async fn ensure_daemon_connected(
    socket_path: &PathBuf,
    pid_path: &PathBuf,
) -> Result<UnixStream, Box<dyn Error>> {
    let stream = ensure_daemon_connected_unverified(socket_path, pid_path).await?;
    // The daemon runs this command's script and opens its trace: it must be
    // a process of this user, not one that took the socket's place.
    backend_manager::check_peer_is_this_user(&stream)
        .map_err(|refusal| format!("refusing the daemon's socket: {refusal}"))?;
    Ok(stream)
}

/// [`ensure_daemon_connected`] without the check of who answered.
#[cfg(unix)]
async fn ensure_daemon_connected_unverified(
    socket_path: &PathBuf,
    pid_path: &PathBuf,
) -> Result<UnixStream, Box<dyn Error>> {
    // First try to connect to an already-running daemon.
    if socket_path.exists() {
        if let Ok(stream) = UnixStream::connect(socket_path).await {
            return Ok(stream);
        }
        // Socket file exists but connection failed — stale.
        let _ = remove_file(socket_path).await;
    }

    // Clean up stale PID file if the process is dead.
    if pid_path.exists() {
        let contents = read_to_string(pid_path).await.unwrap_or_default();
        if let Ok(old_pid) = contents.trim().parse::<u32>()
            && !is_pid_alive(old_pid)
        {
            let _ = remove_file(pid_path).await;
        }
    }

    // Ensure the parent directory exists.
    if let Some(parent) = socket_path.parent() {
        create_dir_all(parent).await?;
    }

    // Spawn the daemon.
    let exe = std::env::current_exe()?;
    let mut daemon_cmd = std::process::Command::new(&exe);
    daemon_cmd
        .arg("daemon")
        .arg("start")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(windows)]
    daemon_cmd.creation_flags(CREATE_NO_WINDOW);
    let _child = daemon_cmd
        .spawn()
        .map_err(|e| format!("failed to spawn daemon: {e}"))?;

    // Poll for the socket with exponential backoff.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    let mut delay = Duration::from_millis(50);

    loop {
        tokio::time::sleep(delay).await;

        if socket_path.exists()
            && let Ok(stream) = UnixStream::connect(socket_path).await
        {
            return Ok(stream);
        }

        if tokio::time::Instant::now() > deadline {
            return Err("timeout waiting for daemon to start".into());
        }

        delay = (delay * 2).min(Duration::from_millis(500));
    }
}

/// Sends a DAP request over a TCP `stream` and reads the response (Windows).
#[cfg(windows)]
async fn cli_dap_request(
    stream: &mut TcpStream,
    command: &str,
    seq: i64,
    arguments: serde_json::Value,
    deadline_secs: u64,
) -> Result<serde_json::Value, Box<dyn Error>> {
    let request = json!({
        "type": "request",
        "command": command,
        "seq": seq,
        "arguments": arguments,
    });
    let bytes = DapParser::to_bytes(&request);
    stream.write_all(&bytes).await?;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(deadline_secs);
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(format!("timeout waiting for {command} response").into());
        }

        let msg = tokio::time::timeout(remaining, cli_dap_read(stream))
            .await
            .map_err(|_| format!("timeout waiting for {command} response"))??;

        let msg_type = msg.get("type").and_then(Value::as_str).unwrap_or("");
        if msg_type == "event" {
            continue;
        }

        if msg_type == "response" {
            let resp_seq = msg.get("request_seq").and_then(Value::as_i64).unwrap_or(-1);
            if resp_seq != seq {
                continue;
            }
        }

        return Ok(cli_with_host_reads_hint(msg, cli_host_source_reads()));
    }
}

/// Reads a single DAP-framed JSON message from a TCP `stream` (Windows).
#[cfg(windows)]
async fn cli_dap_read(stream: &mut TcpStream) -> Result<serde_json::Value, Box<dyn Error>> {
    let mut header_buf = Vec::with_capacity(256);
    let mut single = [0u8; 1];

    loop {
        let n = stream.read(&mut single).await?;
        if n == 0 {
            return Err("EOF while reading DAP header".into());
        }
        header_buf.push(single[0]);
        if header_buf.len() >= 4 && header_buf.ends_with(b"\r\n\r\n") {
            break;
        }
        if header_buf.len() > 8192 {
            return Err("DAP header too large".into());
        }
    }

    let header_str = String::from_utf8_lossy(&header_buf);
    let prefix = "Content-Length: ";
    let line = header_str
        .lines()
        .find(|l| l.starts_with(prefix))
        .ok_or("missing Content-Length in DAP header")?;
    let content_length: usize = line[prefix.len()..]
        .trim()
        .parse()
        .map_err(|e| format!("bad Content-Length: {e}"))?;

    let mut body_buf = vec![0u8; content_length];
    stream.read_exact(&mut body_buf).await?;

    Ok(serde_json::from_slice(&body_buf)?)
}

/// Ensures the daemon is running and returns a connected TCP stream (Windows).
///
/// If the daemon port file does not exist or a connection attempt fails, this
/// function auto-starts the daemon and polls for the port file.
#[cfg(windows)]
async fn ensure_daemon_connected(
    socket_path: &PathBuf,
    pid_path: &PathBuf,
) -> Result<TcpStream, Box<dyn Error>> {
    // First try to connect to an already-running daemon.
    if let Ok(port) = read_port_file(socket_path).await {
        if let Ok(stream) = TcpStream::connect(format!("127.0.0.1:{port}")).await {
            return Ok(stream);
        }
        // Port file exists but connection failed — stale.
        let _ = remove_file(socket_path).await;
    }

    // Clean up stale PID file if the process is dead.
    if pid_path.exists() {
        let contents = read_to_string(pid_path).await.unwrap_or_default();
        if let Ok(old_pid) = contents.trim().parse::<u32>()
            && !is_pid_alive(old_pid)
        {
            let _ = remove_file(pid_path).await;
        }
    }

    // Ensure the parent directory exists.
    if let Some(parent) = socket_path.parent() {
        create_dir_all(parent).await?;
    }

    // Spawn the daemon.
    let exe = std::env::current_exe()?;
    let mut daemon_cmd = std::process::Command::new(&exe);
    daemon_cmd
        .arg("daemon")
        .arg("start")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(windows)]
    daemon_cmd.creation_flags(CREATE_NO_WINDOW);
    let _child = daemon_cmd
        .spawn()
        .map_err(|e| format!("failed to spawn daemon: {e}"))?;

    // Poll for the port file with exponential backoff.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    let mut delay = Duration::from_millis(50);

    loop {
        tokio::time::sleep(delay).await;

        if let Ok(port) = read_port_file(socket_path).await
            && let Ok(stream) = TcpStream::connect(format!("127.0.0.1:{port}")).await
        {
            return Ok(stream);
        }

        if tokio::time::Instant::now() > deadline {
            return Err("timeout waiting for daemon to start".into());
        }

        delay = (delay * 2).min(Duration::from_millis(500));
    }
}

// ---------------------------------------------------------------------------
// Trace CLI implementations
// ---------------------------------------------------------------------------

/// The host-read setting of this `ct trace` run: refused unless the command
/// line gave `--allow-host-source-reads` (`Commands::Trace`). Only that flag
/// sets it; no request, script or recording does.
static CLI_HOST_SOURCE_READS: std::sync::OnceLock<session::HostSourceReads> =
    std::sync::OnceLock::new();

/// The setting `--allow-host-source-reads` names: given, host reads are
/// allowed; absent, refused.
fn host_reads_from_flag(allowed: bool) -> session::HostSourceReads {
    if allowed {
        session::HostSourceReads::Allowed
    } else {
        session::HostSourceReads::Refused
    }
}

fn cli_host_source_reads() -> session::HostSourceReads {
    CLI_HOST_SOURCE_READS
        .get()
        .copied()
        .unwrap_or(session::HostSourceReads::Refused)
}

/// `args` for a daemon request the `ct trace` commands make for a trace,
/// marked with this run's host-read setting (`cli_host_source_reads`),
/// whatever `args` held.
fn cli_trace_request(args: Value) -> Value {
    cli_trace_request_with(args, cli_host_source_reads())
}

fn cli_trace_request_with(mut args: Value, reads: session::HostSourceReads) -> Value {
    reads.mark_request(&mut args);
    args
}

/// The backend `ct/open-trace` answered with (`body.backendId`), which the
/// daemon routes a later request to by its `replay-id`.
fn cli_opened_backend_id(open_resp: &Value) -> Result<u64, Box<dyn Error>> {
    open_resp
        .get("body")
        .and_then(|b| b.get("backendId"))
        .and_then(Value::as_u64)
        .ok_or_else(|| "ct/open-trace answered without a backendId".into())
}

/// What the replay says when it does not read a source from this host.
const CLI_HOST_READS_REFUSED_MARK: &str = "host source reads are off";

/// Appended to that refusal in what `ct trace` prints.
const CLI_HOST_READS_HINT: &str = " (the recording carries no copy of the file; \
    `--allow-host-source-reads` reads it from this host)";

/// `msg` with [`CLI_HOST_READS_HINT`] after each refusal it carries, when
/// host reads are refused for this run.
fn cli_with_host_reads_hint(msg: Value, reads: session::HostSourceReads) -> Value {
    if reads.is_allowed() {
        return msg;
    }
    match msg {
        Value::String(text) if text.contains(CLI_HOST_READS_REFUSED_MARK)
            && !text.contains(CLI_HOST_READS_HINT) =>
        {
            Value::String(text + CLI_HOST_READS_HINT)
        }
        Value::Array(items) => Value::Array(
            items
                .into_iter()
                .map(|item| cli_with_host_reads_hint(item, reads))
                .collect(),
        ),
        Value::Object(map) => Value::Object(
            map.into_iter()
                .map(|(key, value)| (key, cli_with_host_reads_hint(value, reads)))
                .collect(),
        ),
        other => other,
    }
}

/// Implements `ct trace query`.
///
/// Reads the script (from a file or inline `-c`), connects to the daemon,
/// sends `ct/exec-script`, and prints the result.
#[cfg(unix)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn run_trace_query(
    trace_path: &std::path::Path,
    script_file: Option<&std::path::Path>,
    code: Option<&str>,
    timeout_secs: u64,
    session_id: Option<&str>,
    daemon_socket_path: &PathBuf,
    daemon_pid_path: &PathBuf,
) -> Result<(), Box<dyn Error>> {
    // Determine the script content.
    let script = match (script_file, code) {
        (_, Some(inline)) => inline.to_string(),
        (Some(path), None) => std::fs::read_to_string(path)
            .map_err(|e| format!("cannot read script file '{}': {e}", path.display()))?,
        (None, None) => {
            // No script file or inline code — read from stdin.
            // This enables shell HEREDOC syntax:
            //   ct trace query /path <<'PYEOF'
            //   trace.step_over()
            //   print(trace.location)
            //   PYEOF
            use std::io::{IsTerminal, Read};
            if std::io::stdin().is_terminal() {
                eprintln!(
                    "error: no script provided.\n\n\
                     Usage:\n  \
                     ct trace query <trace> script.py\n  \
                     ct trace query <trace> -c 'print(trace.location)'\n  \
                     ct trace query <trace> <<'PYEOF'\n  \
                     trace.step_over()\n  \
                     print(trace.location)\n  \
                     PYEOF"
                );
                std::process::exit(1);
            }
            let mut buf = String::new();
            std::io::stdin()
                .read_to_string(&mut buf)
                .map_err(|e| format!("failed to read script from stdin: {e}"))?;
            if buf.trim().is_empty() {
                eprintln!("error: stdin was empty (no script to execute)");
                std::process::exit(1);
            }
            buf
        }
    };

    let mut stream = ensure_daemon_connected(daemon_socket_path, daemon_pid_path).await?;

    let trace_path_str = resolve_cli_trace_path(trace_path).await?;

    // Send ct/exec-script request.
    //
    // Use a generous timeout for the DAP-level response — the script
    // timeout is enforced by the daemon, and we need to wait at least
    // that long plus overhead for trace opening.
    let resp = cli_dap_request(
        &mut stream,
        "ct/exec-script",
        1,
        cli_trace_request(json!({
            "tracePath": trace_path_str,
            "script": script,
            "timeout": timeout_secs,
            "sessionId": session_id,
            // The command line runs the user's own script with the user's
            // own authority, as it reads host sources: unconfined.  An agent
            // reaches scripts through `trace mcp`, which confines them.
            "unconfinedScripts": true,
        })),
        timeout_secs + 30, // daemon-side timeout + overhead for open-trace
    )
    .await?;

    if resp.get("success").and_then(Value::as_bool) != Some(true) {
        let message = resp
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("unknown error");
        eprintln!("error: {message}");
        std::process::exit(1);
    }

    let body = resp.get("body").cloned().unwrap_or(json!({}));
    let stdout = body.get("stdout").and_then(Value::as_str).unwrap_or("");
    let stderr = body.get("stderr").and_then(Value::as_str).unwrap_or("");
    let exit_code = body.get("exitCode").and_then(Value::as_i64).unwrap_or(0);
    let timed_out = body
        .get("timedOut")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    // Print stdout to the terminal.
    if !stdout.is_empty() {
        print!("{stdout}");
    }

    // Print stderr to the terminal's stderr.
    if !stderr.is_empty() {
        eprint!("{stderr}");
    }

    if timed_out {
        eprintln!("error: script execution timed out after {timeout_secs} seconds");
    }

    if exit_code != 0 {
        std::process::exit(exit_code as i32);
    }

    Ok(())
}

/// Implements `ct trace query --session-close`.
///
/// Connects to the daemon and sends `ct/close-trace` to explicitly
/// tear down a session and kill the backend process.
#[cfg(unix)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn run_session_close(
    trace_path: &std::path::Path,
    daemon_socket_path: &PathBuf,
    daemon_pid_path: &PathBuf,
) -> Result<(), Box<dyn Error>> {
    let mut stream = ensure_daemon_connected(daemon_socket_path, daemon_pid_path).await?;

    let trace_path_str = resolve_cli_trace_path(trace_path).await?;

    let resp = cli_dap_request(
        &mut stream,
        "ct/close-trace",
        1,
        cli_trace_request(json!({"tracePath": trace_path_str})),
        10,
    )
    .await?;

    if resp.get("success").and_then(Value::as_bool) != Some(true) {
        let message = resp
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("unknown error");
        eprintln!("error: {message}");
        std::process::exit(1);
    }

    eprintln!("Session closed.");
    Ok(())
}

/// Implements `ct trace info`.
///
/// Connects to the daemon, opens the trace (if not already open), sends
/// `ct/trace-info`, and pretty-prints the metadata.
#[cfg(unix)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn run_trace_info(
    trace_path: &std::path::Path,
    daemon_socket_path: &PathBuf,
    daemon_pid_path: &PathBuf,
) -> Result<(), Box<dyn Error>> {
    let mut stream = ensure_daemon_connected(daemon_socket_path, daemon_pid_path).await?;

    let trace_path_str = resolve_cli_trace_path(trace_path).await?;

    // First, open the trace so that trace-info has session data to return.
    // Large traces (e.g. 96 MB Python traces) may take a while to load:
    // 180 s, or with CODETRACER_DAP_INIT_TIMEOUT_SECS set, the daemon's own
    // bound on its DAP init (`dap_init::open_trace_deadline_secs`).
    let open_resp = cli_dap_request(
        &mut stream,
        "ct/open-trace",
        1,
        cli_trace_request(json!({"tracePath": trace_path_str})),
        crate::dap_init::open_trace_deadline_secs_from_env(180),
    )
    .await?;

    if open_resp.get("success").and_then(Value::as_bool) != Some(true) {
        let message = open_resp
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("failed to open trace");
        eprintln!("error: {message}");
        std::process::exit(1);
    }

    // Now query trace-info.
    let info_resp = cli_dap_request(
        &mut stream,
        "ct/trace-info",
        2,
        cli_trace_request(json!({"tracePath": trace_path_str})),
        10,
    )
    .await?;

    if info_resp.get("success").and_then(Value::as_bool) != Some(true) {
        let message = info_resp
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("failed to get trace info");
        eprintln!("error: {message}");
        std::process::exit(1);
    }

    let body = info_resp.get("body").cloned().unwrap_or(json!({}));

    // Pretty-print in table format.
    println!("Trace Information");
    println!("=================");
    println!();
    if let Some(path) = body.get("tracePath").and_then(Value::as_str) {
        println!("  Path:          {path}");
    }
    if let Some(lang) = body.get("language").and_then(Value::as_str) {
        println!("  Language:      {lang}");
    }
    if let Some(events) = body.get("totalEvents").and_then(Value::as_u64) {
        println!("  Total events:  {events}");
    }
    if let Some(program) = body.get("program").and_then(Value::as_str) {
        println!("  Program:       {program}");
    }
    if let Some(workdir) = body.get("workdir").and_then(Value::as_str) {
        println!("  Working dir:   {workdir}");
    }
    if let Some(files) = body.get("sourceFiles").and_then(Value::as_array) {
        println!("  Source files:  ({} files)", files.len());
        for file in files {
            if let Some(path) = file.as_str() {
                println!("    - {path}");
            }
        }
    }
    println!();

    Ok(())
}

/// Implements `ct trace origin` (M8 specialised CLI subcommand).
///
/// Opens the trace, issues a `ct/originChain` DAP request, and emits the
/// resulting chain in the requested format (json / markdown / text).
/// The text and markdown renderers live in
/// [`crate::origin_renderer`] so the CLI output is identical to the
/// strings the Python `OriginChain.to_text()` / `to_markdown()`
/// methods produce.
#[cfg(unix)]
#[allow(clippy::too_many_arguments)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn run_trace_origin(
    trace_path: &std::path::Path,
    variable: &str,
    step: Option<i64>,
    frame: Option<i64>,
    max_hops: u32,
    format: &str,
    lazy: bool,
    daemon_socket_path: &PathBuf,
    daemon_pid_path: &PathBuf,
) -> Result<(), Box<dyn Error>> {
    let mut stream = ensure_daemon_connected(daemon_socket_path, daemon_pid_path).await?;

    let trace_path_str = resolve_cli_trace_path(trace_path).await?;

    // Open the trace first (idempotent if already open). Reuses the
    // generous timeout from `run_trace_info` because large traces can
    // take a while to load.
    let open_resp = cli_dap_request(
        &mut stream,
        "ct/open-trace",
        1,
        cli_trace_request(json!({"tracePath": trace_path_str})),
        crate::dap_init::open_trace_deadline_secs_from_env(180),
    )
    .await?;
    if open_resp.get("success").and_then(Value::as_bool) != Some(true) {
        let message = open_resp
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("failed to open trace");
        eprintln!("error: {message}");
        std::process::exit(1);
    }

    let mut origin_args = json!({
        "variableName": variable,
        "variablePath": [],
        "frameId": frame.unwrap_or(-1),
        "stepId": step.unwrap_or(-1),
        "threadId": 0,
        "maxHops": max_hops,
        "lazy": lazy,
        "sessionId": "",
        "classifySource": true,
    });
    // Forward through the daemon → backend bridge. The daemon does NOT
    // own a `ct/originChain` route today (see `backend_manager.rs`); it
    // falls back to forwarding unknown commands to the currently
    // selected replay. That is exactly what we want: the request
    // reaches the db-backend, which honours the `meta_dat` + project
    // overlay (`meta_dat/origin-patterns/`) loaded at session start
    // (commit ea6f55c3).
    // The backend this trace was opened on, with this run's host-read
    // setting (`cli_trace_request` on the open), as the MCP server routes it:
    // never another client's replay.
    origin_args["replay-id"] = json!(cli_opened_backend_id(&open_resp)?);

    let origin_resp = cli_dap_request(&mut stream, "ct/originChain", 2, origin_args, 30).await?;
    if origin_resp.get("success").and_then(Value::as_bool) != Some(true) {
        let message = origin_resp
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("ct/originChain failed");
        eprintln!("error: {message}");
        std::process::exit(1);
    }

    let body = origin_resp.get("body").cloned().unwrap_or(json!({}));

    match format {
        "json" => {
            // Emit canonical JSON exactly as the backend produced it —
            // pretty-printed for human consumption but byte-stable so
            // CI tests can diff it.
            let pretty = serde_json::to_string_pretty(&body).unwrap_or_else(|_| body.to_string());
            println!("{pretty}");
        }
        "markdown" => {
            println!("{}", origin_renderer::render_markdown(&body));
        }
        _ => {
            // "text" or anything unrecognised — render the spec §3.2
            // ASCII chain layout.
            println!("{}", origin_renderer::render_text(&body));
        }
    }

    Ok(())
}

#[cfg(windows)]
#[allow(clippy::too_many_arguments)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn run_trace_origin(
    trace_path: &std::path::Path,
    variable: &str,
    step: Option<i64>,
    frame: Option<i64>,
    max_hops: u32,
    format: &str,
    lazy: bool,
    daemon_socket_path: &PathBuf,
    daemon_pid_path: &PathBuf,
) -> Result<(), Box<dyn Error>> {
    let mut stream = ensure_daemon_connected(daemon_socket_path, daemon_pid_path).await?;

    let trace_path_str = resolve_cli_trace_path(trace_path).await?;
    let open_resp = cli_dap_request(
        &mut stream,
        "ct/open-trace",
        1,
        cli_trace_request(json!({"tracePath": trace_path_str})),
        crate::dap_init::open_trace_deadline_secs_from_env(180),
    )
    .await?;
    if open_resp.get("success").and_then(Value::as_bool) != Some(true) {
        let message = open_resp
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("failed to open trace");
        eprintln!("error: {message}");
        std::process::exit(1);
    }

    let mut origin_args = json!({
        "variableName": variable,
        "variablePath": [],
        "frameId": frame.unwrap_or(-1),
        "stepId": step.unwrap_or(-1),
        "threadId": 0,
        "maxHops": max_hops,
        "lazy": lazy,
        "sessionId": "",
        "classifySource": true,
    });
    // The backend this trace was opened on, with this run's host-read
    // setting (`cli_trace_request` on the open), as the MCP server routes it:
    // never another client's replay.
    origin_args["replay-id"] = json!(cli_opened_backend_id(&open_resp)?);

    let origin_resp = cli_dap_request(&mut stream, "ct/originChain", 2, origin_args, 30).await?;
    if origin_resp.get("success").and_then(Value::as_bool) != Some(true) {
        let message = origin_resp
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("ct/originChain failed");
        eprintln!("error: {message}");
        std::process::exit(1);
    }

    let body = origin_resp.get("body").cloned().unwrap_or(json!({}));

    match format {
        "json" => {
            let pretty = serde_json::to_string_pretty(&body).unwrap_or_else(|_| body.to_string());
            println!("{pretty}");
        }
        "markdown" => {
            println!("{}", origin_renderer::render_markdown(&body));
        }
        _ => {
            println!("{}", origin_renderer::render_text(&body));
        }
    }

    Ok(())
}

/// Implements `ct trace query` on Windows (TCP-based daemon connection).
#[cfg(windows)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn run_trace_query(
    trace_path: &std::path::Path,
    script_file: Option<&std::path::Path>,
    code: Option<&str>,
    timeout_secs: u64,
    session_id: Option<&str>,
    daemon_socket_path: &PathBuf,
    daemon_pid_path: &PathBuf,
) -> Result<(), Box<dyn Error>> {
    let script = match (script_file, code) {
        (_, Some(inline)) => inline.to_string(),
        (Some(path), None) => std::fs::read_to_string(path)
            .map_err(|e| format!("cannot read script file '{}': {e}", path.display()))?,
        (None, None) => {
            use std::io::{IsTerminal, Read};
            if std::io::stdin().is_terminal() {
                eprintln!(
                    "error: no script provided.\n\n\
                     Usage:\n  \
                     ct trace query <trace> script.py\n  \
                     ct trace query <trace> -c 'print(trace.location)'\n  \
                     ct trace query <trace> <<'PYEOF'\n  \
                     trace.step_over()\n  \
                     print(trace.location)\n  \
                     PYEOF"
                );
                std::process::exit(1);
            }
            let mut buf = String::new();
            std::io::stdin()
                .read_to_string(&mut buf)
                .map_err(|e| format!("failed to read script from stdin: {e}"))?;
            if buf.trim().is_empty() {
                eprintln!("error: stdin was empty (no script to execute)");
                std::process::exit(1);
            }
            buf
        }
    };

    let mut stream = ensure_daemon_connected(daemon_socket_path, daemon_pid_path).await?;

    let trace_path_str = resolve_cli_trace_path(trace_path).await?;

    let resp = cli_dap_request(
        &mut stream,
        "ct/exec-script",
        1,
        cli_trace_request(json!({
            "tracePath": trace_path_str,
            "script": script,
            "timeout": timeout_secs,
            "sessionId": session_id,
            // The command line runs the user's own script with the user's
            // own authority, as it reads host sources: unconfined.  An agent
            // reaches scripts through `trace mcp`, which confines them.
            "unconfinedScripts": true,
        })),
        timeout_secs + 30,
    )
    .await?;

    if resp.get("success").and_then(Value::as_bool) != Some(true) {
        let message = resp
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("unknown error");
        eprintln!("error: {message}");
        std::process::exit(1);
    }

    let body = resp.get("body").cloned().unwrap_or(json!({}));
    let stdout = body.get("stdout").and_then(Value::as_str).unwrap_or("");
    let stderr = body.get("stderr").and_then(Value::as_str).unwrap_or("");
    let exit_code = body.get("exitCode").and_then(Value::as_i64).unwrap_or(0);
    let timed_out = body
        .get("timedOut")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !stdout.is_empty() {
        print!("{stdout}");
    }
    if !stderr.is_empty() {
        eprint!("{stderr}");
    }
    if timed_out {
        eprintln!("error: script execution timed out after {timeout_secs} seconds");
    }
    if exit_code != 0 {
        std::process::exit(exit_code as i32);
    }

    Ok(())
}

/// Implements `ct trace query --session-close` on Windows.
#[cfg(windows)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn run_session_close(
    trace_path: &std::path::Path,
    daemon_socket_path: &PathBuf,
    daemon_pid_path: &PathBuf,
) -> Result<(), Box<dyn Error>> {
    let mut stream = ensure_daemon_connected(daemon_socket_path, daemon_pid_path).await?;

    let trace_path_str = resolve_cli_trace_path(trace_path).await?;

    let resp = cli_dap_request(
        &mut stream,
        "ct/close-trace",
        1,
        cli_trace_request(json!({"tracePath": trace_path_str})),
        10,
    )
    .await?;

    if resp.get("success").and_then(Value::as_bool) != Some(true) {
        let message = resp
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("unknown error");
        eprintln!("error: {message}");
        std::process::exit(1);
    }

    eprintln!("Session closed.");
    Ok(())
}

/// Implements `ct trace info` on Windows.
#[cfg(windows)]
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn run_trace_info(
    trace_path: &std::path::Path,
    daemon_socket_path: &PathBuf,
    daemon_pid_path: &PathBuf,
) -> Result<(), Box<dyn Error>> {
    let mut stream = ensure_daemon_connected(daemon_socket_path, daemon_pid_path).await?;

    let trace_path_str = resolve_cli_trace_path(trace_path).await?;

    let open_resp = cli_dap_request(
        &mut stream,
        "ct/open-trace",
        1,
        cli_trace_request(json!({"tracePath": trace_path_str})),
        crate::dap_init::open_trace_deadline_secs_from_env(180),
    )
    .await?;

    if open_resp.get("success").and_then(Value::as_bool) != Some(true) {
        let message = open_resp
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("failed to open trace");
        eprintln!("error: {message}");
        std::process::exit(1);
    }

    let info_resp = cli_dap_request(
        &mut stream,
        "ct/trace-info",
        2,
        cli_trace_request(json!({"tracePath": trace_path_str})),
        10,
    )
    .await?;

    if info_resp.get("success").and_then(Value::as_bool) != Some(true) {
        let message = info_resp
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("failed to get trace info");
        eprintln!("error: {message}");
        std::process::exit(1);
    }

    let body = info_resp.get("body").cloned().unwrap_or(json!({}));

    println!("Trace Information");
    println!("=================");
    println!();
    if let Some(path) = body.get("tracePath").and_then(Value::as_str) {
        println!("  Path:          {path}");
    }
    if let Some(lang) = body.get("language").and_then(Value::as_str) {
        println!("  Language:      {lang}");
    }
    if let Some(events) = body.get("totalEvents").and_then(Value::as_u64) {
        println!("  Total events:  {events}");
    }
    if let Some(program) = body.get("program").and_then(Value::as_str) {
        println!("  Program:       {program}");
    }
    if let Some(workdir) = body.get("workdir").and_then(Value::as_str) {
        println!("  Working dir:   {workdir}");
    }
    if let Some(files) = body.get("sourceFiles").and_then(Value::as_array) {
        println!("  Source files:  ({} files)", files.len());
        for file in files {
            if let Some(path) = file.as_str() {
                println!("    - {path}");
            }
        }
    }
    println!();

    Ok(())
}

// ---------------------------------------------------------------------------
// `ct record-web` / `ct dev` — M26 browser-recorder receiver host
// ---------------------------------------------------------------------------

/// Run the M26 browser-stream receiver host.  Binds the WebSocket
/// listener, prints the bound endpoint to stderr (so callers can wire it
/// into a dev workflow), and runs until Ctrl+C.
///
/// On Unix we install a SIGINT/SIGTERM handler that triggers the graceful
/// shutdown path on the host; on Windows we use the Ctrl+C handler.
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
async fn run_record_web(
    bind: &str,
    out_dir: &Path,
    workdir: Option<&Path>,
    stream_consumer: browser_stream_host::StreamConsumerConfig,
    idle_timeout: Option<std::time::Duration>,
    recording_id: Option<browser_stream_host::PinnedRecordingId>,
) -> Result<(), Box<dyn Error>> {
    let bind_addr: std::net::SocketAddr = bind
        .parse()
        .map_err(|e| format!("invalid --bind address `{bind}`: {e}"))?;
    let out_dir = out_dir.to_path_buf();
    std::fs::create_dir_all(&out_dir)
        .map_err(|e| format!("failed to create --out-dir `{}`: {e}", out_dir.display()))?;
    let workdir = workdir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")));
    let config = browser_stream_host::BrowserStreamHostConfig {
        bind: bind_addr,
        out_dir: out_dir.clone(),
        workdir,
        stream_consumer: stream_consumer.clone(),
        idle_timeout,
        recording_id: recording_id.clone(),
    };
    let host = browser_stream_host::BrowserStreamHost::new(config);
    let mut running = host.bind().await?;
    eprintln!(
        "codetracer browser-stream host listening on ws://{}{}",
        running.local_addr,
        browser_stream_host::DEFAULT_ENDPOINT_PATH,
    );
    eprintln!("writing recorded `.ct` files under: {}", out_dir.display());
    if let Some(id) = &recording_id {
        eprintln!("the recording carries the recording id {}", id.as_str());
    }
    if !stream_consumer.command.is_empty() {
        eprintln!(
            "streaming each recording into: {}",
            stream_consumer.command.join(" "),
        );
    }
    match idle_timeout {
        Some(timeout) => eprintln!(
            "exiting automatically after {:.0}s with no browser connected",
            timeout.as_secs_f64(),
        ),
        None => eprintln!("idle timeout disabled: this host runs until it is signalled"),
    }

    // Three ways to stop, all of which must flush in-flight recordings:
    //
    //   * SIGINT  — the fixture scripts' graceful `kill -INT` after the
    //     page has been driven, and an operator's Ctrl+C.
    //   * SIGTERM — what a `kill`, a process-group teardown or a
    //     supervisor sends.  This was documented as handled but was not:
    //     the default disposition killed the host outright, losing
    //     whatever had not yet been written.
    //   * the idle watchdog — nobody has been connected long enough that
    //     the only remaining explanation is that our launcher died in a
    //     way that left nothing to reap us.
    //
    // SIGKILL is deliberately absent: it cannot be handled, which is
    // precisely why the watchdog has to exist.
    let stop_reason = wait_for_stop(&mut running).await?;
    eprintln!("\ncodetracer browser-stream host: {stop_reason}, shutting down...");
    running.stop().await?;
    Ok(())
}

/// Block until something asks the browser-stream host to stop, and say
/// which thing it was.  Split out of [`run_record_web`] so the two signal
/// implementations do not duplicate the shutdown sequence.
#[cfg(unix)]
async fn wait_for_stop(
    running: &mut browser_stream_host::RunningHost,
) -> Result<&'static str, Box<dyn Error>> {
    use tokio::signal::unix::{SignalKind, signal as unix_signal};

    let mut terminate = unix_signal(SignalKind::terminate())?;
    Ok(tokio::select! {
        _ = signal::ctrl_c() => "received Ctrl+C",
        _ = terminate.recv() => "received SIGTERM",
        _ = running.idle_shutdown() => "idle timeout expired",
    })
}

#[cfg(not(unix))]
async fn wait_for_stop(
    running: &mut browser_stream_host::RunningHost,
) -> Result<&'static str, Box<dyn Error>> {
    Ok(tokio::select! {
        _ = signal::ctrl_c() => "received Ctrl+C",
        _ = running.idle_shutdown() => "idle timeout expired",
    })
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    let cli = Cli::parse();

    // Resolve the daemon's paths once, for the daemon and every client verb
    // alike (`DaemonConfig::daemon_paths`): an override such as
    // `CODETRACER_DAEMON_SOCKET` must move both sides or neither.
    let daemon_config = DaemonConfig::load();
    let DaemonPaths {
        socket: daemon_socket_path,
        pid: daemon_pid_path,
    } = daemon_config.daemon_paths(&*CODETRACER_PATHS.lock()?);

    // ------------------------------------------------------------------
    // MockBackend subcommand (used by integration tests)
    // ------------------------------------------------------------------
    if let Some(Commands::MockBackend { args }) = &cli.command {
        flexi_logger::init();
        let socket_path = args
            .last()
            .ok_or("mock-backend: no arguments provided (expected socket path as last arg)")?;
        return run_mock_backend(socket_path).await;
    }

    // ------------------------------------------------------------------
    // MockDapBackend subcommand (used by M2+ integration tests)
    // ------------------------------------------------------------------
    if let Some(Commands::MockDapBackend { args }) = &cli.command {
        flexi_logger::init();
        let socket_path = args
            .last()
            .ok_or("mock-dap-backend: no arguments provided (expected socket path as last arg)")?;
        return run_mock_dap_backend(socket_path).await;
    }

    // ------------------------------------------------------------------
    // Trace subcommands (ct trace query / ct trace info)
    // ------------------------------------------------------------------
    if let Some(Commands::Trace {
        allow_host_source_reads,
        action,
    }) = &cli.command
    {
        flexi_logger::init();
        let _ = CLI_HOST_SOURCE_READS.set(host_reads_from_flag(*allow_host_source_reads));
        match action {
            #[cfg(unix)]
            TraceAction::Query {
                trace_path,
                script_file,
                code,
                timeout,
                session,
                session_close,
            } => {
                if let Some(_close_id) = session_close {
                    return run_session_close(trace_path, &daemon_socket_path, &daemon_pid_path)
                        .await;
                }
                return run_trace_query(
                    trace_path,
                    script_file.as_deref(),
                    code.as_deref(),
                    *timeout,
                    session.as_deref(),
                    &daemon_socket_path,
                    &daemon_pid_path,
                )
                .await;
            }
            #[cfg(windows)]
            TraceAction::Query {
                trace_path,
                script_file,
                code,
                timeout,
                session,
                session_close,
            } => {
                if let Some(_close_id) = session_close {
                    return run_session_close(trace_path, &daemon_socket_path, &daemon_pid_path)
                        .await;
                }
                return run_trace_query(
                    trace_path,
                    script_file.as_deref(),
                    code.as_deref(),
                    *timeout,
                    session.as_deref(),
                    &daemon_socket_path,
                    &daemon_pid_path,
                )
                .await;
            }
            #[cfg(unix)]
            TraceAction::Info { trace_path } => {
                return run_trace_info(trace_path, &daemon_socket_path, &daemon_pid_path).await;
            }
            #[cfg(windows)]
            TraceAction::Info { trace_path } => {
                return run_trace_info(trace_path, &daemon_socket_path, &daemon_pid_path).await;
            }
            TraceAction::Exec {
                trace_path,
                script,
                code,
                timeout,
                session,
            } => {
                return run_trace_query(
                    trace_path,
                    script.as_deref(),
                    code.as_deref(),
                    *timeout,
                    session.as_deref(),
                    &daemon_socket_path,
                    &daemon_pid_path,
                )
                .await;
            }
            TraceAction::Origin {
                trace_path,
                variable,
                step,
                frame,
                max_hops,
                format,
                lazy,
            } => {
                return run_trace_origin(
                    trace_path,
                    variable,
                    *step,
                    *frame,
                    *max_hops,
                    format,
                    *lazy,
                    &daemon_socket_path,
                    &daemon_pid_path,
                )
                .await;
            }
            TraceAction::CheckConfinement => match script_confinement::probe() {
                Ok(()) => {
                    cli_println(format_args!("exec_script scripts can be confined on this host"));
                    return Ok(());
                }
                Err(reason) => {
                    cli_eprintln(format_args!("exec_script scripts cannot be confined on this host: {reason}"));
                    std::process::exit(1);
                }
            },
            TraceAction::Mcp {
                allow_host_source_reads,
                allow_unconfined_scripts,
                tools,
            } => {
                if let Some(names) = tools
                    && let Err(e) = mcp_server::check_tool_names(names)
                {
                    cli_eprintln(format_args!("trace mcp --tools: {e}"));
                    std::process::exit(2);
                }
                // MCP server: redirect all logging to stderr only.
                // stdout is reserved exclusively for JSON-RPC transport.
                if let Err(e) = flexi_logger::Logger::try_with_str("info")
                    .and_then(|l| l.log_to_stderr().start())
                {
                    cli_eprintln(format_args!("Warning: could not configure MCP logging: {e}"));
                }
                let config = mcp_server::McpServerConfig {
                    daemon_socket_path: daemon_socket_path.clone(),
                    daemon_pid_path: daemon_pid_path.clone(),
                    host_source_reads: host_reads_from_flag(*allow_host_source_reads),
                    unconfined_scripts: *allow_unconfined_scripts,
                    tool_allow_list: tools.clone(),
                };
                return mcp_server::run_mcp_server(config).await;
            }
        }
    }

    // ------------------------------------------------------------------
    // RecordWeb subcommand (M26: browser-recorder receiver host)
    // ------------------------------------------------------------------
    if let Some(Commands::RecordWeb {
        bind,
        out_dir,
        workdir,
        snapshot_consumer,
        idle_timeout,
        recording_id,
    }) = &cli.command
    {
        flexi_logger::init();
        let stream_consumer = browser_stream_host::StreamConsumerConfig {
            command: snapshot_consumer.clone(),
        };
        stream_consumer.validate()?;
        // A bad spec is fatal rather than a fallback to the default: a
        // caller who asked for a specific watchdog and got a different one
        // would have no way to tell.
        let idle_timeout = resolve_record_web_idle_timeout(idle_timeout.as_ref())?;
        let recording_id = recording_id
            .as_deref()
            .map(browser_stream_host::PinnedRecordingId::new)
            .transpose()
            .map_err(|e| format!("--recording-id: {e}"))?;
        return run_record_web(
            bind,
            out_dir,
            workdir.as_deref(),
            stream_consumer,
            idle_timeout,
            recording_id,
        )
        .await;
    }

    // ------------------------------------------------------------------
    // Daemon subcommands
    // ------------------------------------------------------------------
    if let Some(Commands::Daemon { action }) = cli.command {
        match action {
            DaemonAction::Start => {
                // Configuration from env vars / config file / defaults, the
                // same value the paths above were resolved from.
                let config = daemon_config;

                // Detach from the controlling terminal (if any) so that the
                // daemon survives the parent process exiting.
                // SAFETY: setsid() is safe to call; it creates a new session
                // if the calling process is not already a process group leader.
                // If it fails (e.g. when already a session leader), we simply
                // ignore the error — the daemon still works, just without full
                // terminal detachment.
                #[cfg(unix)]
                unsafe {
                    libc::setsid();
                }
                // TODO: On Windows, consider using CREATE_NEW_PROCESS_GROUP
                // or a Windows service for proper daemon detachment.

                // Configure daemon-mode logging (file-based).
                init_daemon_logging(&config);

                // Write PID file (fails if a daemon is already running).
                write_pid_file(&daemon_pid_path).await?;

                let (mgr, mut shutdown_rx) =
                    BackendManager::new_daemon(daemon_socket_path.clone(), config).await?;

                // Optionally auto-start a replay if requested.
                if let Some(cmd) = cli.start {
                    let mut locked = mgr.lock().await;
                    locked.start_replay(&cmd, &[]).await?;
                }

                // Wait for shutdown signal (Ctrl-C, ct/daemon-shutdown, or auto-shutdown).
                tokio::select! {
                    _ = signal::ctrl_c() => {
                        info!("Ctrl+C detected. Shutting down daemon...");
                    }
                    _ = shutdown_rx.recv() => {
                        info!("Shutdown request received. Exiting daemon...");
                    }
                }

                // Clean up: remove socket and PID files.
                let _ = remove_file(&daemon_socket_path).await;
                remove_pid_file(&daemon_pid_path).await;

                info!("Daemon stopped.");
            }
            DaemonAction::Stop => {
                flexi_logger::init();
                daemon_stop(&daemon_socket_path).await?;
            }
            DaemonAction::Status => {
                flexi_logger::init();
                daemon_status(&daemon_socket_path, &daemon_pid_path).await;
            }
            DaemonAction::Connect => {
                flexi_logger::init();
                daemon_connect(&daemon_socket_path, &daemon_pid_path).await?;
            }
        }
        return Ok(());
    }

    // ------------------------------------------------------------------
    // Legacy single-client mode (original behaviour, unchanged)
    // ------------------------------------------------------------------
    flexi_logger::init();

    // The manager shuts down when its one frontend disconnects (or on
    // Ctrl+C). Its replays go with it: their children are `kill_on_drop`.
    let (shutdown_send, mut shutdown_recv) = mpsc::unbounded_channel::<()>();

    let mgr = BackendManager::new(shutdown_send).await?;

    if let Some(cmd) = cli.start {
        let mut mgr = mgr.lock().await;
        // TODO: add args to cmd
        mgr.start_replay(&cmd, &[]).await?;
    }

    tokio::select! {
        _ = signal::ctrl_c() => {
            cli_println(format_args!("Ctrl+C detected. Shutting down..."));
        },
        _ = shutdown_recv.recv() => {},
    }

    Ok(())
}

/// Tests for the `record-web --idle-timeout` specification parser.
///
/// A typo here is dangerous in a specific way: silently falling back to
/// "no watchdog" would restore the orphaned-daemon leak while leaving the
/// flag present and apparently honoured.  The parser therefore rejects
/// what it cannot understand, and these cases pin that.
/// Mock/real parity for DAP data breakpoints (watchpoints).
///
/// # Why this module exists
///
/// For the whole life of the watchpoint feature the ONLY implementation
/// of `setDataBreakpoints` in this tree was the mock DAP backend a few
/// hundred lines above, and it answered `verified: true` for every
/// entry it was handed.  The real replay backend had no
/// `setDataBreakpoints` arm in its DAP dispatch at all: the command
/// fell through to `dap_command_to_step_action` and came back as
/// `command setDataBreakpoints not supported here`.
///
/// So the test double could do something the product could not, and
/// every test that exercised the watchpoint path passed for that
/// reason.  `Trace.add_watchpoint` returned a plausible integer for a
/// watchpoint nothing had accepted, `continue_forward()` then ran to
/// the end of the trace and raised `StopIteration`, and no test in the
/// tree could see any of it.
///
/// These tests are the missing half.  `db-backend`'s
/// `tests/dap_data_breakpoints_test.rs::conformance_cases_agree_with_the_real_backend`
/// drives the REAL backend through
/// `ct_data_breakpoints::conformance_cases()`; this module drives the
/// MOCK through the same table.  Either one going red means the two
/// have diverged again.
/// A line of command output on stdout, for the places that print it outside a
/// command function that allows `println!` as a whole (clippy.toml).
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
pub(crate) fn cli_println(line: std::fmt::Arguments<'_>) {
    println!("{line}");
}

/// A line of command output on stderr: a refusal or a notice for the user, not
/// a log record.
#[allow(clippy::print_stdout, clippy::print_stderr)] // CLI output, not logging
pub(crate) fn cli_eprintln(line: std::fmt::Arguments<'_>) {
    eprintln!("{line}");
}

#[cfg(test)]
mod mock_data_breakpoint_parity_tests {
    use super::{MOCK_TRACE_VARIABLES, mock_set_data_breakpoints_results, mock_trace_vocabulary};
    use ct_data_breakpoints::{DataBreakpointRefusal, TraceVocabulary, conformance_cases, verdict};
    use serde_json::json;

    /// Render a shared `DataBreakpointRequest` as the DAP JSON the
    /// daemon actually puts on the wire in `handle_py_add_watchpoint`.
    fn as_wire_entry(request: &ct_data_breakpoints::DataBreakpointRequest) -> serde_json::Value {
        let mut entry = json!({ "dataId": request.data_id });
        if let Some(a) = &request.access_type {
            entry["accessType"] = json!(a);
        }
        if let Some(c) = &request.condition {
            entry["condition"] = json!(c);
        }
        if let Some(h) = &request.hit_condition {
            entry["hitCondition"] = json!(h);
        }
        entry
    }

    /// STRICT — the mock's `setDataBreakpoints` must answer exactly
    /// what the shared admission rules say, case for case.
    ///
    /// The mock is driven through its REAL code path
    /// (`mock_set_data_breakpoints_results`, which the message loop
    /// calls), not a re-implementation of it, so a future edit to the
    /// mock that reintroduces a special case shows up here.
    #[test]
    fn mock_matches_the_shared_data_breakpoint_verdict() {
        let mut checked = 0usize;
        for (request, vocabulary, expected) in conformance_cases() {
            let (accepted, results) =
                mock_set_data_breakpoints_results(&[as_wire_entry(&request)], &vocabulary);
            assert_eq!(results.len(), 1, "one entry in, one verdict out");
            let verified = results[0]["verified"]
                .as_bool()
                .expect("verified is a bool");
            let refusal_code = results[0]["refusalCode"].as_u64().map(|c| c as u32);

            match &expected {
                Ok(watched) => {
                    assert!(
                        verified,
                        "the mock refused {request:?}, which the shared rules ACCEPT. A mock less \
                         capable than the real backend hides working behaviour; a mock more \
                         capable than it hides broken behaviour. Neither is acceptable."
                    );
                    assert_eq!(
                        refusal_code, None,
                        "an accepted entry carries no refusal code"
                    );
                    assert_eq!(
                        accepted,
                        vec![watched.name.clone()],
                        "the mock must install the name the rules admitted"
                    );
                }
                Err(refusal) => {
                    assert!(
                        !verified,
                        "the mock answered verified:true for {request:?}, which the shared rules \
                         REFUSE with {}. This is the exact defect this module exists to catch: a \
                         test double claiming a capability the real backend does not have.",
                        refusal.token()
                    );
                    assert_eq!(
                        refusal_code,
                        Some(refusal.as_u32()),
                        "the mock must report the same closed-set refusal the rules produced \
                         ({}) for {request:?}",
                        refusal.token()
                    );
                    assert!(
                        accepted.is_empty(),
                        "a refused entry must not be installed; the mock kept {accepted:?}"
                    );
                }
            }
            checked += 1;
        }
        // A zero here would mean this test asserted nothing at all.
        assert!(
            checked >= 15,
            "only {checked} conformance cases were exercised against the mock; the shared table \
             has stopped covering the rules it is supposed to pin"
        );
    }

    /// STRICT — the mock must refuse a watchpoint on a variable its own
    /// fake trace never reports.
    ///
    /// This is the specific shape of the original inversion: the mock
    /// accepted ANY `dataId`, including names nothing in its own
    /// `variables` response had ever mentioned.
    #[test]
    fn the_mock_refuses_a_variable_it_does_not_pretend_to_record() {
        let (accepted, results) = mock_set_data_breakpoints_results(
            &[json!({ "dataId": "a_name_the_mock_never_reports" })],
            &mock_trace_vocabulary(),
        );
        assert_eq!(results[0]["verified"].as_bool(), Some(false));
        assert_eq!(
            results[0]["refusalCode"].as_u64().map(|c| c as u32),
            Some(DataBreakpointRefusal::VariableNotInTrace.as_u32())
        );
        assert!(accepted.is_empty());
    }

    /// STRICT — every name the mock's vocabulary claims must actually
    /// be watchable through the mock.
    ///
    /// Guards the other direction: a vocabulary that has drifted away
    /// from what the mock's `variables` response reports would make the
    /// mock refuse things the real backend accepts, which hides
    /// working behaviour just as effectively as the reverse hid broken
    /// behaviour.
    #[test]
    fn every_variable_the_mock_claims_to_record_is_watchable() {
        let vocabulary = mock_trace_vocabulary();
        for name in MOCK_TRACE_VARIABLES {
            assert!(
                vocabulary.knows_variable(name),
                "`{name}` is in MOCK_TRACE_VARIABLES but the vocabulary does not know it"
            );
            let (accepted, results) =
                mock_set_data_breakpoints_results(&[json!({ "dataId": name })], &vocabulary);
            assert_eq!(
                results[0]["verified"].as_bool(),
                Some(true),
                "the mock refused `{name}`, which its own fake trace reports as a variable"
            );
            assert_eq!(accepted, vec![name.to_string()]);
        }
    }

    /// STRICT — a `read` watchpoint must be refused by the mock for the
    /// reason that is INTRINSIC to replay, not merely unimplemented.
    ///
    /// A recording samples what each variable held at each step; it does
    /// not record reads, which leave no trace in the data.  If the mock
    /// ever accepts one, a test could "prove" a read watchpoint works
    /// against a product that can never deliver it.
    #[test]
    fn the_mock_refuses_a_read_watchpoint() {
        let (_, results) = mock_set_data_breakpoints_results(
            &[json!({ "dataId": "x", "accessType": "read" })],
            &mock_trace_vocabulary(),
        );
        assert_eq!(results[0]["verified"].as_bool(), Some(false));
        assert_eq!(
            results[0]["refusalCode"].as_u64().map(|c| c as u32),
            Some(DataBreakpointRefusal::AccessTypeNotRecorded.as_u32())
        );
    }

    /// STRICT — the mock's decode must agree with the shared rules on
    /// the empty-string normalisation for `condition` / `hitCondition`.
    ///
    /// A frontend whose strict types cannot elide the key ships `""` to
    /// mean "no condition".  Treating that as a condition would refuse
    /// every watchpoint such a client sets — and the two sides
    /// disagreeing about it would be a silent per-client divergence.
    #[test]
    fn an_empty_condition_string_is_not_a_condition() {
        let (accepted, results) = mock_set_data_breakpoints_results(
            &[json!({ "dataId": "x", "condition": "", "hitCondition": "" })],
            &mock_trace_vocabulary(),
        );
        assert_eq!(
            results[0]["verified"].as_bool(),
            Some(true),
            "an empty-string condition means `no condition`, not `a condition I cannot honour`"
        );
        assert_eq!(accepted, vec!["x".to_string()]);
        // And the shared rules agree, from the other side.
        assert!(
            verdict(
                &ct_data_breakpoints::DataBreakpointRequest::new("x"),
                &mock_trace_vocabulary()
            )
            .is_ok()
        );
    }
}


#[cfg(test)]
mod cli_host_source_reads_tests {
    use super::{
        CLI_HOST_READS_HINT, Cli, Commands, TraceAction, cli_host_source_reads, cli_trace_request_with,
        cli_with_host_reads_hint, session::HostSourceReads,
    };
    use clap::Parser;
    use serde_json::json;

    fn trace_flag(args: &[&str]) -> bool {
        match Cli::try_parse_from(args).expect("parses").command {
            Some(Commands::Trace { allow_host_source_reads, .. }) => allow_host_source_reads,
            _ => panic!("not a trace command"),
        }
    }

    #[test]
    fn host_reads_are_refused_unless_the_command_line_allows_them() {
        // Nothing in this test binary sets the run's setting.
        assert_eq!(cli_host_source_reads(), HostSourceReads::Refused);
        assert!(!trace_flag(&["ct", "trace", "info", "/t"]));
        assert!(trace_flag(&["ct", "trace", "--allow-host-source-reads", "info", "/t"]));
        assert!(trace_flag(&["ct", "trace", "info", "/t", "--allow-host-source-reads"]));
    }

    #[test]
    fn the_flag_names_the_setting() {
        assert_eq!(super::host_reads_from_flag(true), HostSourceReads::Allowed);
        assert_eq!(super::host_reads_from_flag(false), HostSourceReads::Refused);
    }

    #[test]
    fn the_mcp_server_reads_no_host_file_unless_its_command_line_says_so() {
        let mcp_flag = |args: &[&str]| match Cli::try_parse_from(args).expect("parses").command {
            Some(Commands::Trace {
                action: TraceAction::Mcp { allow_host_source_reads, .. },
                ..
            }) => allow_host_source_reads,
            _ => panic!("not the mcp command"),
        };
        assert!(!mcp_flag(&["ct", "trace", "mcp"]));
        assert!(mcp_flag(&["ct", "trace", "mcp", "--allow-host-source-reads"]));
    }

    #[test]
    fn the_run_setting_is_refused_by_default() {
        // `cli_trace_request` itself, not only its helper.
        let marked = super::cli_trace_request(json!({"tracePath": "/t", "hostSourceReads": true}));
        assert_eq!(marked["hostSourceReads"], json!(false));
    }

    #[test]
    fn the_origin_query_goes_to_the_backend_the_open_named() {
        let open = json!({"success": true, "body": {"backendId": 3}});
        assert_eq!(super::cli_opened_backend_id(&open).unwrap(), 3);
        assert!(super::cli_opened_backend_id(&json!({"success": true, "body": {}})).is_err());
    }

    #[test]
    fn a_request_carries_the_run_setting_whatever_it_held() {
        let asked = json!({"tracePath": "/t", "hostSourceReads": true});
        let refused = cli_trace_request_with(asked.clone(), HostSourceReads::Refused);
        assert_eq!(refused["hostSourceReads"], json!(false));
        assert_eq!(refused["tracePath"], json!("/t"));
        let allowed = cli_trace_request_with(json!({"tracePath": "/t"}), HostSourceReads::Allowed);
        assert_eq!(allowed["hostSourceReads"], json!(true));
    }

    #[test]
    fn a_refusal_names_the_option_when_reads_are_refused() {
        let refusal = "/a/x.py: the recording carries no copy of this source, and this session does \
                       not read sources from the replay host (host source reads are off)";
        let msg = json!({"success": false, "message": refusal,
                         "body": {"stderr": [refusal, "other text"], "line": 3}});
        let hinted = cli_with_host_reads_hint(msg.clone(), HostSourceReads::Refused);
        let message = hinted["message"].as_str().unwrap();
        assert!(message.ends_with(CLI_HOST_READS_HINT), "{message}");
        assert!(message.contains("--allow-host-source-reads"));
        assert!(message.contains("carries no copy of the file"));
        assert!(hinted["body"]["stderr"][0].as_str().unwrap().ends_with(CLI_HOST_READS_HINT));
        assert_eq!(hinted["body"]["stderr"][1], json!("other text"));
        assert_eq!(hinted["body"]["line"], json!(3));
        // Once only, and never with reads allowed.
        assert_eq!(cli_with_host_reads_hint(hinted.clone(), HostSourceReads::Refused), hinted);
        assert_eq!(cli_with_host_reads_hint(msg.clone(), HostSourceReads::Allowed), msg);
    }
}

#[cfg(test)]
mod idle_timeout_parsing_tests {
    use super::parse_idle_timeout;
    use std::time::Duration;

    #[test]
    fn units_parse_the_way_ct_host_parses_them() {
        // Same vocabulary as `src/ct/trace/host.nim::parseIdleTimeoutMs`,
        // so the product's two idle timeouts agree about what `10m` means.
        assert_eq!(
            parse_idle_timeout("500ms"),
            Ok(Some(Duration::from_millis(500)))
        );
        assert_eq!(parse_idle_timeout("90s"), Ok(Some(Duration::from_secs(90))));
        assert_eq!(
            parse_idle_timeout("10m"),
            Ok(Some(Duration::from_secs(600)))
        );
        assert_eq!(
            parse_idle_timeout("2h"),
            Ok(Some(Duration::from_secs(7200)))
        );
    }

    #[test]
    fn a_bare_number_means_seconds() {
        assert_eq!(parse_idle_timeout("45"), Ok(Some(Duration::from_secs(45))));
    }

    #[test]
    fn the_documented_spellings_disable_the_watchdog() {
        assert_eq!(parse_idle_timeout("0"), Ok(None));
        assert_eq!(parse_idle_timeout("0s"), Ok(None));
        assert_eq!(parse_idle_timeout("never"), Ok(None));
        assert_eq!(parse_idle_timeout("off"), Ok(None));
        assert_eq!(parse_idle_timeout("OFF"), Ok(None));
    }

    #[test]
    fn surrounding_whitespace_is_tolerated() {
        assert_eq!(
            parse_idle_timeout("  30s  "),
            Ok(Some(Duration::from_secs(30)))
        );
    }

    /// The case that matters most: an unparseable spec must be an error,
    /// never a silent "disabled".
    #[test]
    fn a_spec_that_cannot_be_understood_is_an_error_not_a_disabled_watchdog() {
        for bad in ["", "   ", "abc", "10 minutes", "-5s", "s", "1x", "3.5s"] {
            assert!(
                parse_idle_timeout(bad).is_err(),
                "`{bad}` should be rejected rather than silently disabling the watchdog"
            );
        }
    }

    #[test]
    fn an_overflowing_spec_is_rejected() {
        assert!(parse_idle_timeout("99999999999999999999h").is_err());
    }
}
