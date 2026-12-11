//! A scripted DAP engine for this crate's integration tests.
//!
//! `DapStdioClient` starts what it takes for db-backend: the small `/bin/sh`
//! script written by [`engine_script`], reached through a symlink in the
//! engine's own directory (`program()`), so the script finds that directory
//! from `$0` and needs no environment of its own. The script joins its stdin
//! and stdout to two FIFOs, and the test plays the engine on the other side:
//! it reads the Content-Length-framed requests the client really wrote and
//! answers with framed messages of its choosing. Both directions go through
//! a parser and a framer of this file's own, not the crate's `transport`, so a
//! defect there cannot cancel itself out.
//!
//! Nothing inside the client is stubbed: the child process, its pipes, the
//! reader and stderr threads, the channel and the process-group teardown are
//! all the production code paths. Only the engine's side is scripted. The
//! subject of these tests is the client's half of the conversation; the real
//! engine's half is covered by db-backend's own DAP tests, and this crate (a
//! leaf that db-backend depends on) cannot build or find a real db-backend.
//!
//! The script leaves what it was started with where the test can read it: its
//! pid, arguments and environment and, on request, the pid of a grandchild it
//! starts in its own process group, so teardown tests can see what was reaped.
//!
//! On Linux an engine can instead be [`EngineOptions::through_proc`]: the
//! script then only holds its pipes open and the test reaches them through
//! `/proc/<pid>/fd`. The test then owns a reading end of the client's request
//! pipe, so what the client wrote stays readable after the engine's process
//! group has been killed. That is what makes the last request of a teardown
//! (`disconnect`) observable without racing the kill.

#![cfg(unix)]
#![allow(dead_code)] // each test binary uses its own part of the helper

use std::collections::HashMap;
use std::ffi::CString;
use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicI64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use ct_dap_client::client::DapStdioClient;
use ct_dap_client::types::{Location, MoveState};
use serde_json::{json, Value};

/// How long the test side waits for something the engine or the client is
/// about to do. Generous, because a process start on a loaded machine can
/// take a while; a correct run never waits it out.
pub const PATIENCE: Duration = Duration::from_secs(20);

/// The engine script, written once per test process.
///
/// Once, behind a `OnceLock`, because writing an executable while another
/// thread forks can leave the write descriptor open in that child and make an
/// exec of it fail with ETXTBSY. Each engine reaches it through a symlink,
/// which writes no executable.
///
/// The script reports before it serves, so by the time the test side has
/// opened both FIFOs (or found the pid, through `/proc`) the reports are
/// complete. Its stdin is copied to the `requests` FIFO by a background `cat`;
/// fd 3 carries it there because a non-interactive shell gives a background
/// job `/dev/null` as stdin.
fn engine_script() -> &'static Path {
    static SCRIPT: OnceLock<PathBuf> = OnceLock::new();
    SCRIPT.get_or_init(|| {
        let dir = scratch_root();
        std::fs::create_dir_all(&dir).expect("create the scripted engines' directory");
        let script = dir.join("scripted-engine.sh");
        std::fs::write(
            &script,
            r#"#!/bin/sh
# Started by DapStdioClient as `<engine dir>/db-backend dap-server --stdio`.
dir=$(dirname "$0")
echo "$@" > "$dir/args"
env > "$dir/env"
if [ -f "$dir/stderr" ]; then cat "$dir/stderr" >&2; fi
if [ -f "$dir/want-grandchild" ]; then
  sleep 600 < /dev/null > /dev/null 2>&1 &
  echo "$!" > "$dir/grandchild"
fi
echo "$$" > "$dir/pid.part" && mv "$dir/pid.part" "$dir/pid"
if [ -f "$dir/through-proc" ]; then exec sleep 600; fi
exec 3<&0
cat <&3 > "$dir/requests" &
exec cat "$dir/replies"
"#,
        )
        .expect("write the scripted engine");
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755))
            .expect("make the scripted engine executable");
        script
    })
}

/// Under cargo's scratch directory for integration tests, one directory per
/// test process.
fn scratch_root() -> PathBuf {
    PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
        .join("ct-dap-client-scripted-engine")
        .join(std::process::id().to_string())
}

/// What a scripted engine starts with, beyond its handler.
#[derive(Default)]
pub struct EngineOptions {
    /// Lines the engine writes to its stderr before serving.
    pub stderr_lines: Vec<String>,
    /// Start a grandchild (`sleep 600`) in the engine's process group.
    pub grandchild: bool,
    /// Reach the engine's pipes through `/proc/<pid>/fd` (Linux only); see
    /// the module documentation.
    pub through_proc: bool,
}

/// Decides the engine's answer to one request: the messages to send back,
/// in order (possibly none).
pub type Handler = Box<dyn FnMut(&Value) -> Vec<Value> + Send>;

#[derive(Default)]
struct State {
    /// The engine's answering end, once connected.
    replies: Option<File>,
    /// Every request the client sent, in order.
    requests: Vec<Value>,
    /// The request stream has ended: the client's writing end is closed.
    closed: bool,
}

struct Shared {
    state: Mutex<State>,
    changed: Condvar,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Wait until `ready` holds, panicking with `what` after [`PATIENCE`].
    fn wait_until(&self, what: &str, ready: impl Fn(&State) -> bool) -> MutexGuard<'_, State> {
        let deadline = Instant::now() + PATIENCE;
        let mut state = self.lock();
        while !ready(&state) {
            let remaining = deadline.saturating_duration_since(Instant::now());
            assert!(
                !remaining.is_zero(),
                "the scripted engine waited {PATIENCE:?} for {what}; requests so far: {:?}",
                state.requests
            );
            state = self
                .changed
                .wait_timeout(state, remaining)
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .0;
        }
        state
    }
}

/// The test's side of one scripted engine: its directory, the thread that
/// answers requests with the handler, and what the engine script reported.
pub struct ScriptedEngine {
    dir: PathBuf,
    shared: Arc<Shared>,
}

impl ScriptedEngine {
    /// An engine that answers every request with `handler`.
    pub fn new(handler: impl FnMut(&Value) -> Vec<Value> + Send + 'static) -> Self {
        Self::with_options(EngineOptions::default(), handler)
    }

    pub fn with_options(
        options: EngineOptions,
        handler: impl FnMut(&Value) -> Vec<Value> + Send + 'static,
    ) -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let script = engine_script();
        let dir = scratch_root().join(format!("engine-{}", NEXT.fetch_add(1, Ordering::SeqCst)));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create the engine directory");
        std::os::unix::fs::symlink(script, dir.join("db-backend"))
            .expect("link the engine program");
        if !options.stderr_lines.is_empty() {
            let mut text = options.stderr_lines.join("\n");
            text.push('\n');
            std::fs::write(dir.join("stderr"), text).expect("write the engine's stderr");
        }
        if options.grandchild {
            std::fs::write(dir.join("want-grandchild"), "").expect("ask for a grandchild");
        }
        if options.through_proc {
            // Only Linux has the `/proc/<pid>/fd` links this mode goes through.
            if cfg!(not(target_os = "linux")) {
                panic!("an engine reached through /proc needs Linux");
            }
            std::fs::write(dir.join("through-proc"), "").expect("ask for /proc access");
        } else {
            for fifo in ["requests", "replies"] {
                make_fifo(&dir.join(fifo));
            }
        }

        let shared = Arc::new(Shared {
            state: Mutex::new(State::default()),
            changed: Condvar::new(),
        });
        let serving = Arc::clone(&shared);
        let engine_dir = dir.clone();
        let handler: Handler = Box::new(handler);
        let through_proc = options.through_proc;
        // Detached: it ends with the request stream. If the script never
        // starts, it stays blocked waiting for it and the test fails on its
        // own wait instead.
        thread::spawn(move || {
            let Some((requests, replies)) = connect(&engine_dir, through_proc) else {
                return;
            };
            serve(requests, replies, &serving, handler);
        });

        ScriptedEngine { dir, shared }
    }

    /// The program to hand to the client (or to a runner) in db-backend's
    /// place.
    pub fn program(&self) -> PathBuf {
        self.dir.join("db-backend")
    }

    /// Spawn a client whose engine is this one.
    pub fn spawn_client(&self) -> DapStdioClient {
        DapStdioClient::spawn(&self.program())
            .expect("spawn the client against the scripted engine")
    }

    /// Every request the client has sent so far, in order.
    pub fn requests(&self) -> Vec<Value> {
        self.shared.lock().requests.clone()
    }

    /// The commands of every request so far, in order.
    pub fn commands(&self) -> Vec<String> {
        self.requests()
            .iter()
            .map(|request| request["command"].as_str().unwrap_or("<none>").to_string())
            .collect()
    }

    /// Wait until the client has sent a request with `command`; return the
    /// first such request.
    pub fn wait_for_request(&self, command: &str) -> Value {
        let state = self
            .shared
            .wait_until(&format!("a `{command}` request"), |state| {
                state.requests.iter().any(|r| r["command"] == command)
            });
        state
            .requests
            .iter()
            .find(|r| r["command"] == command)
            .cloned()
            .expect("the request just waited for")
    }

    /// The only request with `command`, which must have been sent.
    pub fn the_request(&self, command: &str) -> Value {
        let matching: Vec<Value> = self
            .requests()
            .into_iter()
            .filter(|r| r["command"] == command)
            .collect();
        assert_eq!(
            matching.len(),
            1,
            "expected exactly one `{command}` request; sent: {:?}",
            self.commands()
        );
        matching.into_iter().next().expect("one request")
    }

    /// Send `message` to the client now, unasked.
    pub fn send(&self, message: &Value) {
        let mut state = self
            .shared
            .wait_until("the engine to connect", |state| state.replies.is_some());
        if let Some(replies) = state.replies.as_mut() {
            let _ = replies.write_all(&frame(message));
        }
    }

    /// Wait until the request stream has ended: every writing end of the
    /// client's request pipe is closed.
    pub fn wait_until_closed(&self) {
        drop(
            self.shared
                .wait_until("the request stream to end", |state| state.closed),
        );
    }

    /// Wait until the engine script has started and the test side holds its
    /// pipes.
    fn wait_until_connected(&self) {
        drop(
            self.shared
                .wait_until("the engine to connect", |state| state.replies.is_some()),
        );
    }

    /// The pid of the engine script (the client's direct child).
    pub fn pid(&self) -> i32 {
        self.wait_until_connected();
        read_pid(&self.dir.join("pid"))
    }

    /// The pid of the grandchild started with [`EngineOptions::grandchild`].
    pub fn grandchild_pid(&self) -> i32 {
        self.wait_until_connected();
        read_pid(&self.dir.join("grandchild"))
    }

    /// The arguments the engine script was started with.
    pub fn args(&self) -> String {
        self.wait_until_connected();
        std::fs::read_to_string(self.dir.join("args"))
            .expect("read the engine's arguments")
            .trim_end()
            .to_string()
    }

    /// The engine script's environment.
    pub fn environment(&self) -> HashMap<String, String> {
        self.wait_until_connected();
        std::fs::read_to_string(self.dir.join("env"))
            .expect("read the engine's environment")
            .lines()
            .filter_map(|line| line.split_once('='))
            .map(|(name, value)| (name.to_string(), value.to_string()))
            .collect()
    }
}

impl Drop for ScriptedEngine {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn make_fifo(path: &Path) {
    let c_path = CString::new(path.as_os_str().as_bytes()).expect("FIFO path without NUL");
    // SAFETY: `c_path` is a valid NUL-terminated path that outlives the call.
    let rc = unsafe { libc::mkfifo(c_path.as_ptr(), 0o600) };
    assert_eq!(
        rc,
        0,
        "mkfifo {}: {}",
        path.display(),
        std::io::Error::last_os_error()
    );
}

fn read_pid(path: &Path) -> i32 {
    std::fs::read_to_string(path)
        .unwrap_or_else(|e| panic!("read {}: {e}", path.display()))
        .trim()
        .parse()
        .unwrap_or_else(|e| panic!("pid in {}: {e}", path.display()))
}

/// Open the engine's request stream (for reading) and its answering end (for
/// writing). Through FIFOs, each `open` blocks until the script opens the
/// other end. Through `/proc`, wait for the script's pid and open its stdin
/// and stdout.
fn connect(dir: &Path, through_proc: bool) -> Option<(File, File)> {
    if through_proc {
        let deadline = Instant::now() + PATIENCE;
        let pid_file = dir.join("pid");
        while !pid_file.exists() {
            if Instant::now() > deadline {
                return None;
            }
            thread::sleep(Duration::from_millis(10));
        }
        let pid = read_pid(&pid_file);
        let requests = File::open(format!("/proc/{pid}/fd/0")).ok()?;
        let replies = OpenOptions::new()
            .write(true)
            .open(format!("/proc/{pid}/fd/1"))
            .ok()?;
        Some((requests, replies))
    } else {
        let requests = File::open(dir.join("requests")).ok()?;
        let replies = OpenOptions::new()
            .write(true)
            .open(dir.join("replies"))
            .ok()?;
        Some((requests, replies))
    }
}

/// Answer each request in turn with the handler, until the stream ends.
fn serve(requests: File, replies: File, shared: &Shared, mut handler: Handler) {
    shared.lock().replies = Some(replies);
    shared.changed.notify_all();

    let mut reader = BufReader::new(requests);
    while let Some(request) = read_frame(&mut reader) {
        let answer = handler(&request);
        let mut state = shared.lock();
        // Recorded before it is answered, so a test that has seen the answer
        // also sees the request.
        state.requests.push(request);
        if let Some(replies) = state.replies.as_mut() {
            for message in &answer {
                // The client may already be gone; that is its test's business.
                let _ = replies.write_all(&frame(message));
            }
        }
        drop(state);
        shared.changed.notify_all();
    }
    let mut state = shared.lock();
    state.closed = true;
    // Let the client's reader see the end of its stream too.
    state.replies = None;
    drop(state);
    shared.changed.notify_all();
}

/// Read one Content-Length-framed message, or `None` at the end of the
/// stream. A body that is not JSON is recorded as `{"malformed": <text>}`,
/// so a test sees what the client wrote instead of a silent stop.
fn read_frame(reader: &mut impl BufRead) -> Option<Value> {
    let mut length: Option<usize> = None;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).ok()? == 0 {
            return None;
        }
        let line = line.trim_end_matches(['\r', '\n']);
        if line.is_empty() {
            if length.is_some() {
                break;
            }
            continue;
        }
        if let Some((name, value)) = line.split_once(':') {
            if name.trim().eq_ignore_ascii_case("content-length") {
                length = value.trim().parse().ok();
            }
        }
    }
    let mut body = vec![0u8; length?];
    reader.read_exact(&mut body).ok()?;
    Some(
        serde_json::from_slice(&body)
            .unwrap_or_else(|_| json!({ "malformed": String::from_utf8_lossy(&body) })),
    )
}

/// Frame `message` the way the DAP base protocol does.
pub fn frame(message: &Value) -> Vec<u8> {
    let body = serde_json::to_string(message).expect("serialize a DAP message");
    let mut out = format!("Content-Length: {}\r\n\r\n", body.len()).into_bytes();
    out.extend_from_slice(body.as_bytes());
    out
}

fn next_engine_seq() -> i64 {
    static SEQ: AtomicI64 = AtomicI64::new(1);
    SEQ.fetch_add(1, Ordering::SeqCst)
}

/// A successful response to `request`, carrying `body`.
pub fn response(request: &Value, body: Value) -> Value {
    json!({
        "seq": next_engine_seq(),
        "type": "response",
        "request_seq": request["seq"],
        "success": true,
        "command": request["command"],
        "body": body,
    })
}

/// A failed response to `request`, carrying `message`.
pub fn failure(request: &Value, message: &str) -> Value {
    json!({
        "seq": next_engine_seq(),
        "type": "response",
        "request_seq": request["seq"],
        "success": false,
        "command": request["command"],
        "message": message,
    })
}

/// An event named `name` with `body`.
pub fn event(name: &str, body: Value) -> Value {
    json!({ "seq": next_engine_seq(), "type": "event", "event": name, "body": body })
}

/// The `stopped` event db-backend sends when execution stops.
pub fn stopped() -> Value {
    event("stopped", json!({ "reason": "step", "threadId": 1 }))
}

/// A move state stopped at `path:line`.
pub fn move_state(path: &str, line: i64) -> MoveState {
    MoveState {
        status: "stopped".to_string(),
        location: Location {
            path: path.to_string(),
            line,
            function_name: "main".to_string(),
            ..Location::default()
        },
        ..MoveState::default()
    }
}

/// A `ct/complete-move` event whose move state stops at `path:line`.
pub fn complete_move(path: &str, line: i64) -> Value {
    event(
        "ct/complete-move",
        serde_json::to_value(move_state(path, line)).expect("serialize a move state"),
    )
}

/// What db-backend answers a stdio step (`continue`, `next`, ...) with:
/// `stopped`, then `ct/complete-move`, then the request's own response.
pub fn step_answer(request: &Value, path: &str, line: i64) -> Vec<Value> {
    vec![
        stopped(),
        complete_move(path, line),
        response(request, json!(0)),
    ]
}

/// Whether the process `pid` is gone: no such process or, on Linux, only a
/// zombie left for a parent that is not this test to reap.
pub fn process_is_gone(pid: i32) -> bool {
    // SAFETY: signal 0 only checks that the pid exists and may be signalled.
    let exists = unsafe { libc::kill(pid, 0) } == 0;
    if !exists {
        return true;
    }
    if cfg!(target_os = "linux") {
        // `/proc/<pid>/stat` is `<pid> (<comm>) <state> ...`; `comm` may
        // contain spaces, so the state is the first field after the last `)`.
        if let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) {
            if let Some((_, rest)) = stat.rsplit_once(')') {
                return matches!(rest.trim_start().chars().next(), Some('Z' | 'X'));
            }
        }
    }
    false
}

/// Wait up to [`PATIENCE`] for `pid` to be gone; whether it went.
pub fn wait_for_process_to_go(pid: i32) -> bool {
    let deadline = Instant::now() + PATIENCE;
    while Instant::now() < deadline {
        if process_is_gone(pid) {
            return true;
        }
        thread::sleep(Duration::from_millis(20));
    }
    process_is_gone(pid)
}

/// Wait until the client has captured at least `count` lines of the engine's
/// stderr (its stderr thread reads them asynchronously); return them all.
pub fn wait_for_stderr(client: &DapStdioClient, count: usize) -> Vec<String> {
    let deadline = Instant::now() + PATIENCE;
    loop {
        let lines = client.recent_stderr(usize::MAX);
        if lines.len() >= count || Instant::now() > deadline {
            return lines;
        }
        thread::sleep(Duration::from_millis(10));
    }
}
