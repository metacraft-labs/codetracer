//! The single-client session manager exits when its frontend's connection
//! ends, and the replays it started end with it.
//!
//! The session manager that the GUI's main process and `ct host`'s server
//! start (`session-manager` with no arguments) serves one connection, made to
//! `<tmp>/session-manager/<its pid>.sock`: its frontend's.  Once the frontend
//! has gone (its process exited or was killed) there is no one left to serve.
//! The read loop on that connection took end of file, which every read of a
//! closed socket returns at once, for an ordinary read of no bytes and read
//! again; it logged a read error and read again the same way; and `main`
//! waited only for Ctrl+C.  So after its frontend exited the manager spun on
//! a core for ever, and its replays stayed with it.
//!
//! The frontend goes in three ways here:
//!
//! * it closes the connection, and the manager's next read is end of file;
//! * it closes the connection with an answer it has not read: on Linux the
//!   manager's next read then fails with `ECONNRESET` (the kernel sets that
//!   error on the peer of a Unix socket closed with data still queued to be
//!   read), which is the read-error arm;
//! * it closes the connection while a replay runs: the manager exits, and the
//!   replay goes with it.
//!
//! What is real: the production `session-manager` binary, its socket and the
//! DAP framing the GUI writes.  The replay is the binary's own `mock-backend`,
//! which connects to its replay socket and then sleeps without reading it, so
//! it does not leave when that socket closes: only its parent can end it.

#![cfg(unix)]
#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

#[path = "support/mcp_harness.rs"]
mod mcp_harness;

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{ExitStatus, Stdio};
use std::time::Duration;

use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;
use tokio::process::{Child, Command};
use tokio::time::{Instant, sleep, timeout};

/// How long the manager may take to exit once its frontend has gone, and a
/// replay to end after it.  Each takes milliseconds; the bound only turns the
/// defect (they never end) into a failure instead of a hung test, on a loaded
/// host too.
const EXIT_TIMEOUT: Duration = Duration::from_secs(20);

/// How long an answer may take.  None of the requests here waits for a replay
/// to do any work, so each is answered in milliseconds.
const ANSWER_TIMEOUT: Duration = Duration::from_secs(20);

/// The variable that marks the processes one test starts: the manager and,
/// by inheritance, its replays.  A replay is found by it after the manager
/// has gone, when it is no longer the manager's child.
const RUN_TOKEN_VAR: &str = "CODETRACER_FRONTEND_DISCONNECT_TEST_RUN";

/// A single-client session manager started for one test.  Dropping it kills
/// every process of the test that is still running, so a failing test leaves
/// no manager and no replay behind.
struct SingleClientManager {
    process: Child,
    stderr_log: PathBuf,
    /// The value of [`RUN_TOKEN_VAR`] in its environment: unique to the test.
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    run_token: String,
}

impl SingleClientManager {
    /// Start the manager under `root`, as the GUI's main process does, and
    /// connect to it as its frontend.
    async fn start_and_connect(root: &Path) -> (Self, UnixStream) {
        let tmp = root.join("tmp");
        fs::create_dir_all(&tmp).unwrap();
        let stderr_log = root.join("session-manager.stderr");
        // The test directory is made for this test alone.
        let run_token = root.display().to_string();
        let mut process = Command::new(mcp_harness::server_binary())
            .env("CODETRACER_TMP_PATH", &tmp)
            .env("CODETRACER_HOME", root.join("home"))
            .env("TMPDIR", root)
            .env(RUN_TOKEN_VAR, &run_token)
            // Its log says why it stopped, for a failure's message.
            .env("RUST_LOG", "info")
            // It would start `ct record <replay>` instead of the replay.
            .env_remove("CODETRACER_RECORD_BACKEND")
            .stdout(Stdio::null())
            .stderr(fs::File::create(&stderr_log).unwrap())
            .kill_on_drop(true)
            .spawn()
            .expect("start the session manager");
        let pid = process.id().expect("the session manager's pid");
        let socket = tmp.join("session-manager").join(format!("{pid}.sock"));
        mcp_harness::wait_for_daemon_socket(&mut process, &socket, &stderr_log).await;
        let frontend = UnixStream::connect(&socket).await.unwrap();
        let manager = Self {
            process,
            stderr_log,
            run_token,
        };
        (manager, frontend)
    }

    /// The manager's log, for a failure's message.
    fn log(&self) -> String {
        fs::read_to_string(&self.stderr_log).unwrap_or_default()
    }

    /// Wait for the manager to exit, its frontend having gone, and return its
    /// exit status.  Panics, saying how much of a core it is using, when it
    /// is still running after [`EXIT_TIMEOUT`]: what the unfixed manager does.
    async fn exit_status(&mut self) -> ExitStatus {
        if let Ok(status) = timeout(EXIT_TIMEOUT, self.process.wait()).await {
            return status.expect("the session manager's exit status");
        }
        let pid = self.process.id().expect("a running manager's pid");
        let usage = match core_share(pid, Duration::from_secs(1)).await {
            Some(share) => format!(", using {:.0}% of a core", share * 100.0),
            None => String::new(),
        };
        panic!(
            "the manager kept running after its frontend disconnected: pid {pid} was still \
             running {EXIT_TIMEOUT:?} after its frontend closed the connection{usage}; its log:\n{}",
            self.log()
        );
    }
}

impl Drop for SingleClientManager {
    fn drop(&mut self) {
        let _ = self.process.start_kill();
        #[cfg(target_os = "linux")]
        for pid in processes_carrying(&self.run_token) {
            // SAFETY: kill(2) only sends a signal; `pid` carries this test's
            // run token, so it is a process this test started.
            unsafe {
                libc::kill(pid as libc::pid_t, libc::SIGKILL);
            }
        }
    }
}

/// One DAP request frame, as the GUI's main process writes it
/// (`index/traces.nim`, `startReplayProcess`).
fn frame(message: &Value) -> Vec<u8> {
    let body = message.to_string();
    format!("Content-Length: {}\r\n\r\n{body}", body.len()).into_bytes()
}

fn ping_request(seq: i64) -> Value {
    json!({"type": "request", "seq": seq, "command": "ct/ping"})
}

/// Read from `stream` until the response to `command` arrives, and return
/// it.  Panics, naming what did arrive, when none does within
/// [`ANSWER_TIMEOUT`].
async fn response_to(stream: &mut UnixStream, command: &str) -> Value {
    let deadline = Instant::now() + ANSWER_TIMEOUT;
    let mut received = Vec::new();
    let mut buffer = vec![0u8; 8192];
    loop {
        for message in mcp_harness::dap_messages(&received) {
            if message.get("type").and_then(Value::as_str) == Some("response")
                && message.get("command").and_then(Value::as_str) == Some(command)
            {
                return message;
            }
        }
        let left = deadline.saturating_duration_since(Instant::now());
        match timeout(left, stream.read(&mut buffer)).await {
            Ok(Ok(0)) => panic!(
                "the session manager closed the connection without answering {command}; \
                 it sent: {:?}",
                mcp_harness::dap_messages(&received)
            ),
            Ok(Ok(n)) => received.extend_from_slice(&buffer[..n]),
            Ok(Err(err)) => panic!("reading the session manager's answer: {err}"),
            Err(_) => panic!(
                "no answer to {command} within {ANSWER_TIMEOUT:?}; the session manager sent: {:?}",
                mcp_harness::dap_messages(&received)
            ),
        }
    }
}

/// The share of one core that process `pid` uses over `window`, from its CPU
/// time in `/proc/<pid>/stat`; `None` where there is no such file.
async fn core_share(pid: u32, window: Duration) -> Option<f64> {
    let before = cpu_ticks(pid)?;
    sleep(window).await;
    let after = cpu_ticks(pid)?;
    // SAFETY: sysconf(3) has no preconditions.
    let ticks_per_second = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
    if ticks_per_second <= 0 {
        return None;
    }
    Some(after.saturating_sub(before) as f64 / ticks_per_second as f64 / window.as_secs_f64())
}

/// The CPU time process `pid` has used, user and system, in clock ticks: the
/// `utime` and `stime` fields (14 and 15) of `/proc/<pid>/stat` (proc(5)).
fn cpu_ticks(pid: u32) -> Option<u64> {
    let stat = fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // Field 2, the command name, is in parentheses and may itself hold
    // spaces and parentheses: the fields after it follow the last `)`, the
    // first of them being field 3.
    let fields: Vec<&str> = stat.rsplit_once(')')?.1.split_whitespace().collect();
    let utime: u64 = fields.get(14 - 3)?.parse().ok()?;
    let stime: u64 = fields.get(15 - 3)?.parse().ok()?;
    Some(utime + stime)
}

/// The running processes whose environment sets [`RUN_TOKEN_VAR`] to
/// `run_token`: those one test started.  A process that has exited (a zombie
/// included) has no environment left to read, and another user's cannot be
/// read: neither is counted.
#[cfg(target_os = "linux")]
fn processes_carrying(run_token: &str) -> Vec<u32> {
    let variable = format!("{RUN_TOKEN_VAR}={run_token}");
    let Ok(processes) = fs::read_dir("/proc") else {
        return Vec::new();
    };
    processes
        .filter_map(|entry| entry.ok()?.file_name().to_str()?.parse::<u32>().ok())
        .filter(|pid| {
            fs::read(format!("/proc/{pid}/environ")).is_ok_and(|environ| {
                environ
                    .split(|byte| *byte == 0)
                    .any(|entry| entry == variable.as_bytes())
            })
        })
        .collect()
}

#[tokio::test]
async fn the_manager_exits_when_its_frontend_closes_the_connection() {
    let (_guard, root) = mcp_harness::short_root("ctfd");
    let (mut manager, mut frontend) = SingleClientManager::start_and_connect(&root).await;
    // The manager serves this frontend: it answers a request.
    frontend.write_all(&frame(&ping_request(1))).await.unwrap();
    let pong = response_to(&mut frontend, "ct/ping").await;
    assert_eq!(
        pong.get("success").and_then(Value::as_bool),
        Some(true),
        "{pong}"
    );

    // The frontend goes.
    drop(frontend);

    let status = manager.exit_status().await;
    assert!(
        status.success(),
        "the manager exited with {status} after its frontend closed the connection; its log:\n{}",
        manager.log()
    );
}

#[tokio::test]
async fn the_manager_exits_when_its_frontend_goes_with_an_answer_unread() {
    let (_guard, root) = mcp_harness::short_root("ctfd");
    let (mut manager, mut frontend) = SingleClientManager::start_and_connect(&root).await;
    frontend.write_all(&frame(&ping_request(1))).await.unwrap();
    // The first byte of the answer: it has arrived, and the rest of it is
    // still queued, unread, when the frontend goes.
    let mut first_byte = [0u8; 1];
    timeout(ANSWER_TIMEOUT, frontend.read_exact(&mut first_byte))
        .await
        .unwrap_or_else(|_| panic!("no answer to ct/ping within {ANSWER_TIMEOUT:?}"))
        .expect("reading the answer to ct/ping");

    drop(frontend);

    let status = manager.exit_status().await;
    assert!(
        status.success(),
        "the manager exited with {status} after its frontend went with an answer unread; \
         its log:\n{}",
        manager.log()
    );
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn the_managers_replay_ends_with_it_when_its_frontend_goes() {
    let (_guard, root) = mcp_harness::short_root("ctfd");
    let (mut manager, mut frontend) = SingleClientManager::start_and_connect(&root).await;
    let manager_pid = manager.process.id().expect("the session manager's pid");
    let server = mcp_harness::server_binary();
    let replay = server
        .to_str()
        .expect("a UTF-8 path to the session manager");
    frontend
        .write_all(&frame(&json!({
            "type": "request",
            "seq": 1,
            "command": "ct/start-replay",
            "arguments": [replay, "mock-backend"],
        })))
        .await
        .unwrap();
    let started = response_to(&mut frontend, "ct/start-replay").await;
    assert_eq!(
        started.get("success").and_then(Value::as_bool),
        Some(true),
        "the replay did not start: {started}; the manager's log:\n{}",
        manager.log()
    );
    let replays: Vec<u32> = processes_carrying(&manager.run_token)
        .into_iter()
        .filter(|pid| *pid != manager_pid)
        .collect();
    assert_eq!(
        replays.len(),
        1,
        "expected the one replay the manager started to be running beside it, found {replays:?}"
    );

    drop(frontend);

    let status = manager.exit_status().await;
    assert!(
        status.success(),
        "the manager exited with {status} after its frontend closed the connection; its log:\n{}",
        manager.log()
    );
    let deadline = Instant::now() + EXIT_TIMEOUT;
    loop {
        let left = processes_carrying(&manager.run_token);
        if left.is_empty() {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "the replay {replays:?} was still running {EXIT_TIMEOUT:?} after its manager \
             exited (running: {left:?}); the manager's log:\n{}",
            manager.log()
        );
        sleep(Duration::from_millis(50)).await;
    }
}
