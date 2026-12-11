use std::error::Error;
use std::io::Write;
use std::io::{BufRead, BufReader};
#[cfg(unix)]
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

#[cfg(windows)]
use std::net::TcpStream;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
use codetracer_trace_types::StepId;
use log::{debug, error, info, warn};
use serde::Deserialize;

use crate::ctfs_trace_reader::block_overlay::{CtfsBlockOverlay, FileBlockSink, OverlayMode};
use crate::ctfs_trace_reader::ctfs_container::LocalFileSource;
use crate::ctfs_trace_reader::materialization_cache::{
    EnsureOutcome, MaterializationCache, MaterializedInterval, Recreator,
};
use crate::ctfs_trace_reader::server_prep_encoding::{decode_linehits, decode_memwrites};
use crate::db::DbRecordEvent;
use crate::expr_loader::ExprLoader;
use crate::flow_supersession::FlowCancel;
use crate::lang::Lang;
#[cfg(windows)]
use crate::paths::CODETRACER_PATHS;
use crate::paths::log_path_in;
#[cfg(unix)]
use crate::paths::recreator_socket_path_in;
use crate::query::{
    MaterializeIntervalResponse, ReplayQuery, TtdTracepointEvalMode, TtdTracepointEvalRequest,
    TtdTracepointEvalResponseEnvelope, TtdTracepointFunctionCallRequest, TtdTracepointValueClass,
};
use crate::replay::ReplaySession;
use crate::task::{
    Action, Breakpoint, CallLine, CtLoadLocalsArguments, Events, HistoryResultWithRecord, LoadHistoryArg, Location,
    LocationWithSourcemap, NO_STEP_ID, ProgramEvent, VariableWithRecord,
};
use crate::value::ValueRecordWithType;

/// The licensing stop-reason code `ct-native-replay` writes when the free
/// tier's daily replay quota is exhausted.
///
/// Emitted by `codetracer-native-backend`'s
/// `src/licensing/cli.rs::emit_replay_start_block`, which writes
/// `{"result":"blocked","stop_reason":{"code":"daily_replay_limit_reached",
/// "count":<n>,"limit":<n>}}` to **stderr** and then exits with status 3.
/// `codetracer-native-backend/tests/licensing_integration_test.rs::
/// e2e_free_license_still_uses_daily_replay_limit` pins both the exit code and
/// the JSON shape, so this constant is a cross-repo contract: changing it here
/// without changing it there silently reverts issue #689.
pub const DAILY_REPLAY_LIMIT_REACHED: &str = "daily_replay_limit_reached";

/// The machine-readable reason a replay worker refused to start, parsed out of
/// the JSON line its licensing module writes to stderr before exiting.
///
/// `count` / `limit` are `Option` because only some stop reasons carry them
/// (the duration cap, for instance, carries a `session_kind` instead), and a
/// reader that requires them would drop every other reason on the floor.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct WorkerStopReason {
    /// The stable machine code, e.g. `daily_replay_limit_reached`.
    pub code: String,
    /// Replays already consumed today, when the reason is quota-shaped.
    #[serde(default)]
    pub count: Option<u64>,
    /// The daily allowance that was exceeded, when the reason is quota-shaped.
    #[serde(default)]
    pub limit: Option<u64>,
}

/// The envelope the worker writes around a [`WorkerStopReason`].
///
/// Deliberately tolerant: the worker interleaves free-form log lines with this
/// JSON, so every stderr line is attempted and non-JSON lines are skipped.
#[derive(Debug, Deserialize)]
struct WorkerStopLine {
    stop_reason: Option<WorkerStopReason>,
}

/// A replay worker that refused to start, carrying the reason when the worker
/// gave one.
///
/// This exists so callers can branch on *why* the launch failed instead of
/// substring-matching a formatted string. Before it, every worker refusal —
/// including a licensing quota block — reached the caller as
/// `"worker process exited with <status> before creating socket"`, which is
/// issue #689's cryptic message.
#[derive(Debug, Clone)]
pub struct ReplayWorkerStartError {
    /// The parsed stop reason, when the worker wrote a machine-readable one.
    pub stop_reason: Option<WorkerStopReason>,
    /// The error the worker exited with, in its own words (see
    /// [`worker_exit_error`]), when its stderr holds one: what the user is
    /// shown when there is no stop reason.
    pub worker_error: Option<String>,
    /// The untyped detail (transport error plus raw worker stderr), kept for
    /// diagnostics and for every failure the worker does not classify.
    pub detail: String,
    /// The pid of the worker that failed, for correlating with its stderr log.
    pub worker_pid: u32,
}

impl ReplayWorkerStartError {
    /// The machine code the worker reported, if any.
    pub fn code(&self) -> Option<&str> {
        self.stop_reason.as_ref().map(|reason| reason.code.as_str())
    }

    /// True when the worker refused because the free-tier daily replay quota
    /// is exhausted (issue #689).
    pub fn is_daily_replay_limit_reached(&self) -> bool {
        self.code() == Some(DAILY_REPLAY_LIMIT_REACHED)
    }
}

impl std::fmt::Display for ReplayWorkerStartError {
    /// The quota case renders the **only** user-facing wording the licensing
    /// spec specifies for the free-tier replay limit —
    /// `codetracer-specs/Planned-Features/CodeTracer-End-User-Licensing.md`
    /// §3.6 step 4. The limit is interpolated from the worker's own JSON
    /// rather than hardcoded so the sentence cannot go stale against
    /// `DEFAULT_FREE_TIER_DAILY_LIMIT`. No second vocabulary is invented here:
    /// the counters stay in the struct fields for whoever builds the GUI
    /// surface, which is not yet specified.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match &self.stop_reason {
            Some(reason) if reason.code == DAILY_REPLAY_LIMIT_REACHED => {
                let limit = reason.limit.unwrap_or(0);
                write!(
                    f,
                    "Free tier: {limit} replays per day. \
                     Visit https://codetracer.com/pricing to upgrade."
                )
            }
            Some(reason) => write!(
                f,
                "replay worker for pid {} refused to start: {}",
                self.worker_pid, reason.code
            ),
            // The worker said why: that, and that the replay did not start, is
            // what the user reads (`Multi-Window-Tab-Management.md` item 7).
            // Not the pid or the worker's log lines, which differ between
            // attempts and name source files of the worker; they are logged.
            None if self.worker_error.is_some() => write!(
                f,
                "The replay could not start: {}",
                self.worker_error.as_deref().unwrap_or_default()
            ),
            None => write!(
                f,
                "failed to initialize replay-worker transport for pid {}: {}",
                self.worker_pid, self.detail
            ),
        }
    }
}

impl Error for ReplayWorkerStartError {}

/// The error a replay worker exited with, from its stderr: a Rust `main` that
/// returns `Err` writes `Error: <the error's Debug form>` as its last words,
/// and a string error's Debug form is a quoted, escaped literal, which is read
/// back here. `None` when the worker wrote no such line.
pub fn worker_exit_error(stderr: &str) -> Option<String> {
    let line = stderr.lines().map(str::trim).find(|line| line.starts_with("Error: "))?;
    let error = line["Error: ".len()..].trim();
    let unquoted = if error.starts_with('"') {
        serde_json::from_str::<String>(error).unwrap_or_else(|_| error.trim_matches('"').to_string())
    } else {
        error.to_string()
    };
    (!unquoted.is_empty()).then_some(unquoted)
}

/// A replay worker that went away while a query was in flight: it closed its
/// connection without answering, or the connection broke under the query.
///
/// Returned by [`ReplayWorker::dispatch_replay_query`] instead of a bare
/// string so that a caller can tell "the worker answered with an error" (the
/// worker is still there and still positioned) from "the worker is gone" (its
/// replay position is lost with it). The flow preloader depends on that
/// difference: a flow whose worker died must be reported as a failure naming
/// the worker, not completed from a fresh worker that knows nothing of the
/// position the flow was walking (codetracer-pm issue 2026-10-21 "Rust rr flow
/// worker segfaults in LLDB, so the flow finds no variables").
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReplayWorkerDied {
    /// The worker's name (`stable`, `flow`, …), as passed to `replay-worker --name`.
    pub name: String,
    /// The worker's index, as passed to `replay-worker --index`.
    pub index: usize,
    /// The worker's process id, when the session spawned it.
    pub pid: Option<u32>,
    /// The kind of query that was in flight (`JumpToCall`, `Step`, …).
    pub query: String,
    /// How the process ended, as far as it could be observed: its exit
    /// status (`signal: 11 (SIGSEGV) (core dumped)`, `exit status: 3`) or why
    /// none is known.
    pub exit: String,
}

impl std::fmt::Display for ReplayWorkerDied {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "the `{}` replay worker (index {}", self.name, self.index)?;
        if let Some(pid) = self.pid {
            write!(f, ", pid {pid}")?;
        }
        write!(f, ") died while answering {}: {}", self.query, self.exit)
    }
}

impl Error for ReplayWorkerDied {}

/// How long to wait for a worker that closed its connection to finish
/// exiting, so its exit status can be reported.
///
/// This bounds an unusual case, not the common one. A worker killed by a
/// signal has normally exited completely by the time its connection reads
/// EOF: Linux writes the core dump before it closes the dying process's
/// files, so the socket closes after the core is written and the process can
/// be reaped at once (measured 2026-10-23 with `systemd-coredump`: EOF 1.2 s
/// after a SIGSEGV that dumped 250 MB, and `waitpid` succeeded immediately
/// after it). The wait matters for a worker that closed its end and is still
/// shutting down, for example tearing down LLDB and its `rr` replay. It is
/// stopped after the grace period, so a worker that never exits cannot hold
/// the session. Stopping it earlier would lose its exit status, the evidence
/// the death report carries.
const WORKER_EXIT_GRACE: Duration = Duration::from_secs(10);

/// How often a query waiting on a worker checks that the worker's process is
/// still there (see `dispatch_replay_query`).
#[cfg(any(unix, windows))]
const WORKER_EXIT_POLL: Duration = Duration::from_millis(200);

/// Whether the worker's process has exited. Its status stays with the
/// `Child`, so a later reap still reports how it ended.
#[cfg(any(unix, windows))]
fn worker_has_exited(process: Option<&mut Child>) -> bool {
    process.is_some_and(|child| matches!(child.try_wait(), Ok(Some(_))))
}

/// The kind of a serialized replay query, for naming it in a diagnostic
/// without repeating its payload: `ReplayQuery` is internally tagged
/// (`#[serde(tag = "kind")]`), so `{"kind":"JumpToCall",…}` → `JumpToCall`.
fn replay_query_kind(raw_json: &str) -> String {
    serde_json::from_str::<serde_json::Value>(raw_json)
        .ok()
        .and_then(|query| query.get("kind")?.as_str().map(str::to_string))
        .unwrap_or_else(|| "a replay query".to_string())
}

/// Scan a worker's stderr for the licensing module's machine-readable stop
/// reason.
///
/// Returns the **last** parseable reason: the worker may log several
/// decisions and the most recent one is the one that ended the process.
/// Lines that are not JSON, or are JSON without a `stop_reason`, are skipped
/// rather than treated as failures — the worker's stderr is a mixed stream.
pub fn parse_worker_stop_reason(stderr: &str) -> Option<WorkerStopReason> {
    stderr
        .lines()
        .filter_map(|line| {
            let trimmed = line.trim();
            if !trimmed.starts_with('{') {
                return None;
            }
            serde_json::from_str::<WorkerStopLine>(trimmed)
                .ok()
                .and_then(|parsed| parsed.stop_reason)
        })
        .next_back()
}

fn replay_query_timeout() -> Duration {
    std::env::var("CODETRACER_REPLAY_QUERY_TIMEOUT_SECS")
        .ok()
        .and_then(|raw| raw.parse::<u64>().ok())
        .filter(|seconds| *seconds > 0)
        .map(Duration::from_secs)
        .unwrap_or_else(|| Duration::from_secs(10))
}

/// The longest a query waits for a worker that is still working (see
/// [`WorkerProgress`]): `CODETRACER_REPLAY_QUERY_MAX_SECS`, 600 s by default.
fn replay_query_ceiling() -> Duration {
    std::env::var("CODETRACER_REPLAY_QUERY_MAX_SECS")
        .ok()
        .and_then(|raw| raw.parse::<u64>().ok())
        .filter(|seconds| *seconds > 0)
        .map(Duration::from_secs)
        .unwrap_or_else(|| Duration::from_secs(600))
}

fn is_read_timeout(e: &std::io::Error) -> bool {
    e.kind() == std::io::ErrorKind::WouldBlock || e.kind() == std::io::ErrorKind::TimedOut
}

/// Whether a replay worker that has not answered within the read timeout is
/// still working on the query: the CPU time of its process tree (the worker,
/// the rr it started and the program rr replays) grew since the last look.
/// A worker that hangs (blocked, deadlocked) uses no CPU and is given up on
/// at the read timeout, as before; a slow one is waited for, up to
/// [`replay_query_ceiling`].
///
/// Linux reads the CPU times from `/proc`. Elsewhere a worker is never
/// known to be working, so the read timeout alone decides, as before.
/// Whether a query that outlives its read timeout is waited on while the
/// worker is busy (`WorkerProgress`), rather than ending in a timeout that
/// replaces the worker.
///
/// Only a query that moves the replay holding the user's position: killing
/// that worker loses where the user stands, and those queries (a run to
/// entry, a step, a reverse continue) are the ones a loaded host makes slow.
/// The side replays (`flow`, `tracepoint`) hold no position of the user's,
/// and every other query is a read. For them the timeout stays the cure for
/// a worker that is busy but no longer answering: a CPU-using worker tree is
/// not proof that the query is being answered. Waiting on every query left
/// an MCR call trace's flow undrawn for over a minute, where the timeout and
/// a fresh worker had drawn it in seconds (C, D and Crystal sudoku,
/// 2026-11-15).
///
/// A call search (`SearchCalls`) is waited on too: it replays the whole
/// recording in a companion replay, so it is slow by nature, and a native
/// recording's call tree is one (`Handler::native_call_tree`). On a loaded
/// host a Rust or Nim program's search outlived the 10 s timeout while its
/// companion rr was still replaying (2026-12-03).
fn waits_on_a_busy_worker(worker_name: &str, raw_json: &str) -> bool {
    const SIDE_REPLAYS: &[&str] = &["flow", "tracepoint"];
    (!SIDE_REPLAYS.contains(&worker_name) && is_motion(raw_json)) || replay_query_kind(raw_json) == "SearchCalls"
}

/// Whether a serialized replay query moves the replay (see
/// [`waits_on_a_busy_worker`]).
fn is_motion(raw_json: &str) -> bool {
    const MOTIONS: &[&str] = &[
        "RunToEntry",
        "Step",
        "JumpToCall",
        "EventJump",
        "CallstackJump",
        "TracepointJump",
        "LocationJump",
        "RestoreAt",
        "SeekToGeid",
        "SeekToTicks",
        "ReverseContinue",
        "SaveReplayPosition",
        "RestoreReplayPosition",
    ];
    MOTIONS.contains(&replay_query_kind(raw_json).as_str())
}

struct WorkerProgress {
    pid: Option<u32>,
    last: Option<std::collections::HashMap<u32, u64>>,
    ceiling: Duration,
}

impl WorkerProgress {
    /// A progress record whose first look is put off until [`Self::begin`].
    /// A look reads `/proc/<pid>/status` for every process on the host (to
    /// find the processes rr traces, see `worker_tree_cpu_ticks`): tens of
    /// milliseconds on a busy host. Taken for every query, it was most of the
    /// cost of a flow step (a Pascal loop's 1,934 steps, 2026-11-18), for
    /// queries that answer in a few milliseconds and never wait.
    fn deferred(pid: Option<u32>) -> Self {
        Self {
            pid,
            last: None,
            ceiling: replay_query_ceiling(),
        }
    }

    /// Take the first look, unless one was taken.
    fn begin(&mut self) {
        if self.last.is_none() {
            self.last = self.pid.and_then(worker_tree_cpu_ticks);
        }
    }

    /// Whether the worker's processes used CPU since the last look: one of
    /// them that was there before has more CPU time, or one is new.
    ///
    /// Per process, not a total. rr discards the processes it is done with
    /// (an old replay session, a checkpoint), so a total over the live
    /// processes can fall while rr works, and a fall read as "no progress"
    /// gave up on a working worker.
    fn still_working(&mut self, waited: Duration) -> bool {
        if waited >= self.ceiling {
            return false;
        }
        let Some(now) = self.pid.and_then(worker_tree_cpu_ticks) else {
            return false;
        };
        let progressed = self.last.as_ref().is_some_and(|before| used_cpu_since(before, &now));
        self.last = Some(now);
        progressed
    }
}

/// Wait for a starting worker's socket: `connect` is tried until it answers,
/// `check` (superseded, exited) may end the wait with its error, and the wait
/// gives up after `base` only when the worker's processes did no work during
/// it. A worker that is busy starting is waited for, a `base` at a time, up to
/// the query ceiling (`WorkerProgress::still_working`).
///
/// A Windows portable MCR recording is why: its worker binds the socket only
/// once its `ct-mcr debugserver` has mapped the recording's START boundary
/// (34 MB over 9,430 pages, `stage0 START boundary applied`), which took 25 s
/// on an idle host and more than the 30 s `base` on a loaded one. Given up on
/// there, the launch failed and was retried from scratch, each retry adding
/// another 30 s and another emulator replay to the load, and
/// replay/portable-windows-recording-replays waited out its 300 s budget with
/// no location (2026-12-05, codetracer-pm five-desktop-reds issue).
fn wait_for_worker_socket<T>(
    mut connect: impl FnMut() -> Option<T>,
    mut check: impl FnMut() -> Result<(), String>,
    progress: &mut WorkerProgress,
    base: Duration,
) -> Result<T, String> {
    let started = Instant::now();
    let mut deadline = started + base;
    progress.begin();
    loop {
        if let Some(connected) = connect() {
            return Ok(connected);
        }
        check()?;
        if Instant::now() >= deadline {
            if progress.still_working(started.elapsed()) {
                info!(
                    "[rr-worker] no socket after {}s, but the worker is working: waiting another {}s",
                    started.elapsed().as_secs(),
                    base.as_secs()
                );
                deadline = Instant::now() + base;
                continue;
            }
            return Err(format!(
                "timeout after {}s waiting for the worker socket, with the worker idle",
                started.elapsed().as_secs()
            ));
        }
        thread::sleep(Duration::from_millis(10));
    }
}

/// Whether a process in `now` has more CPU time than in `before`, or was not
/// there before.
fn used_cpu_since(before: &std::collections::HashMap<u32, u64>, now: &std::collections::HashMap<u32, u64>) -> bool {
    now.iter()
        .any(|(pid, ticks)| before.get(pid).is_none_or(|earlier| ticks > earlier))
}

/// CPU ticks (user + system) of every process doing the worker's work: the
/// worker's descendants, and every process a tracer among them traces.
///
/// The traced ones are not always descendants. rr keeps a replay's
/// checkpoints as forks of the replayed process, and when it moves the
/// replay on it kills the old process and goes on with a fork, whose parent
/// is then gone: the fork is reparented (to init or a subreaper), still
/// traced by rr, and it is where the replay runs. Counted only by parentage,
/// the worker looked idle while rr replayed in that fork, and a reverse
/// continue on a loaded host was given up at its read timeout (under
/// `stress-ng --cpu 64` at load about 90, after 20.8 s).
#[cfg(target_os = "linux")]
fn worker_tree_cpu_ticks(pid: u32) -> Option<std::collections::HashMap<u32, u64>> {
    use std::collections::{HashMap, HashSet};
    let mut ticks: HashMap<u32, u64> = HashMap::new();
    let mut seen: HashSet<u32> = HashSet::new();
    let mut pending = vec![pid];
    // Processes traced by a process of the tree, by tracer: read once per
    // look, and only when the tree reaches them.
    let mut traced_by: Option<HashMap<u32, Vec<u32>>> = None;
    while let Some(current) = pending.pop() {
        if !seen.insert(current) || seen.len() > 4096 {
            continue;
        }
        let Some(cpu) = process_cpu_ticks(current) else {
            if current == pid {
                return None;
            }
            continue;
        };
        ticks.insert(current, cpu);
        if let Ok(tasks) = std::fs::read_dir(format!("/proc/{current}/task")) {
            for task in tasks.flatten() {
                if let Ok(children) = std::fs::read_to_string(task.path().join("children")) {
                    pending.extend(
                        children
                            .split_whitespace()
                            .filter_map(|child| child.parse::<u32>().ok()),
                    );
                }
            }
        }
        let traced = traced_by.get_or_insert_with(processes_by_tracer);
        if let Some(tracees) = traced.get(&current) {
            pending.extend(tracees.iter().copied());
        }
    }
    Some(ticks)
}

/// utime + stime of `pid`, from /proc/<pid>/stat.
#[cfg(target_os = "linux")]
fn process_cpu_ticks(pid: u32) -> Option<u64> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // The command name may hold spaces and parentheses: fields after the last ')'.
    let after_comm = &stat[stat.rfind(')')? + 1..];
    let fields: Vec<&str> = after_comm.split_whitespace().collect();
    let field = |index: usize| fields.get(index).and_then(|f| f.parse::<u64>().ok()).unwrap_or(0);
    Some(field(11) + field(12))
}

/// Every traced process of the host, by its tracer (`TracerPid` in
/// /proc/<pid>/status).
/// How many sweeps of `/proc` [`processes_by_tracer`] has made in this
/// process. Each reads every process's status, so a query that sweeps is
/// slow on a busy host; tests use the count to hold queries answered at once
/// to none (`tests/replay_query_proc_sweep_test.rs`).
static PROC_SWEEPS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// The number of `/proc` sweeps made so far (see [`PROC_SWEEPS`]).
pub fn proc_sweeps() -> usize {
    PROC_SWEEPS.load(std::sync::atomic::Ordering::Relaxed)
}

#[cfg(target_os = "linux")]
fn processes_by_tracer() -> std::collections::HashMap<u32, Vec<u32>> {
    PROC_SWEEPS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let mut by_tracer: std::collections::HashMap<u32, Vec<u32>> = std::collections::HashMap::new();
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return by_tracer;
    };
    for entry in entries.flatten() {
        let Some(pid) = entry.file_name().to_str().and_then(|name| name.parse::<u32>().ok()) else {
            continue;
        };
        let Ok(status) = std::fs::read_to_string(format!("/proc/{pid}/status")) else {
            continue;
        };
        let tracer = status
            .lines()
            .find_map(|line| line.strip_prefix("TracerPid:"))
            .and_then(|value| value.trim().parse::<u32>().ok())
            .unwrap_or(0);
        if tracer != 0 {
            by_tracer.entry(tracer).or_default().push(pid);
        }
    }
    by_tracer
}

#[cfg(not(target_os = "linux"))]
fn worker_tree_cpu_ticks(_pid: u32) -> Option<std::collections::HashMap<u32, u64>> {
    None
}

/// What each process doing the worker's work (see [`worker_tree_cpu_ticks`])
/// is doing now: `pid comm state wchan cpu-ticks`, one per process, by pid.
///
/// A motion query is given up when none of these used CPU for a whole
/// timeout. The state says why: waiting on the disk (`D`), stopped (`T`, `t`),
/// or asleep (`S`) and on what (`wchan`). A reverse continue that stalled
/// this way for 10 s at load 77-91 left nothing to tell those apart
/// (codetracer-pm issue
/// 2026-11-30-rr-origin-walk-first-reverse-continue-stalls-10-s-with-no-worker-cpu).
#[cfg(target_os = "linux")]
fn describe_worker_tree(pid: u32) -> String {
    let Some(ticks) = worker_tree_cpu_ticks(pid) else {
        return format!("process {pid} is gone");
    };
    let mut pids: Vec<u32> = ticks.keys().copied().collect();
    pids.sort_unstable();
    pids.iter()
        .map(|process| {
            let stat = std::fs::read_to_string(format!("/proc/{process}/stat")).unwrap_or_default();
            let comm = stat
                .find('(')
                .zip(stat.rfind(')'))
                .map_or("?", |(open, close)| &stat[open + 1..close]);
            let state = stat
                .rfind(')')
                .and_then(|close| stat[close + 1..].split_whitespace().next())
                .unwrap_or("?");
            let wchan = std::fs::read_to_string(format!("/proc/{process}/wchan")).unwrap_or_default();
            let wchan = if wchan.is_empty() || wchan == "0" {
                "-"
            } else {
                wchan.as_str()
            };
            format!("{process} {comm} {state} {wchan} {}", ticks[process])
        })
        .collect::<Vec<_>>()
        .join(", ")
}

#[cfg(not(target_os = "linux"))]
fn describe_worker_tree(_pid: u32) -> String {
    String::from("not read on this platform")
}

fn replay_worker_startup_timeout() -> Duration {
    std::env::var("CODETRACER_REPLAY_WORKER_STARTUP_TIMEOUT_SECS")
        .ok()
        .and_then(|raw| raw.parse::<u64>().ok())
        .filter(|seconds| *seconds > 0)
        .map(Duration::from_secs)
        .unwrap_or_else(|| replay_query_timeout().max(Duration::from_secs(30)))
}
use codetracer_trace_types::{TypeKind, TypeRecord, TypeSpecificInfo};

#[cfg(unix)]
type WorkerStream = UnixStream;

#[cfg(windows)]
type WorkerStream = TcpStream;

#[cfg(not(any(unix, windows)))]
type WorkerStream = ();

#[derive(Debug)]
pub struct RecreatorReplaySession {
    instruction_stepping: Option<bool>,
    pub stable: ReplayWorker,
    pub recreator_exe: PathBuf,
    pub rr_trace_folder: PathBuf,
    pub name: String,
    pub index: usize,
    /// The C-level location from the last `load_location` call, populated when
    /// the native backend applies Nim sourcemaps via `LoadLocationWithSourcemap`.
    last_c_location: Option<Location>,
    materialization_cache: MaterializationCache,
    materialization_cache_ctfs_path: Option<PathBuf>,
    /// Whether a query after the worker died may start a replacement. See
    /// [`RecreatorReplaySession::without_respawn_after_worker_death`].
    respawn_after_worker_death: bool,
    /// The replay positions handed out as the points cut-off value-origin
    /// chains continue from (`recreator_origin`, spec §5.3.1), oldest first.
    /// An rr position holds a checkpoint, a forked copy of the replayed
    /// process, so only the newest [`MAX_ORIGIN_CONTINUATIONS`] are kept:
    /// handing out one more lets go of the oldest.
    origin_continuations: std::collections::VecDeque<serde_json::Value>,
}

/// How many cut-off value-origin chains can be continued at once in one
/// replay (see `RecreatorReplaySession::origin_continuations`).
pub const MAX_ORIGIN_CONTINUATIONS: usize = 4;

#[derive(Debug)]
pub struct ReplayWorker {
    pub name: String,
    pub index: usize,
    pub active: bool,
    pub recreator_exe: PathBuf,
    pub rr_trace_folder: PathBuf,
    pub live_program: Option<PathBuf>,
    pub live_program_args: Vec<String>,
    pub live_cwd: Option<PathBuf>,
    pub live_recording_dir: Option<PathBuf>,
    /// M-REC-11: the run-id reserved for this worker (set by `start`,
    /// passed to the child via `$CODETRACER_RUN_ID`, and reused on the
    /// spawner side when computing the socket path).  Empty before
    /// `start` is called.
    run_id: String,
    /// The runtime base directory this worker's run directory (its socket
    /// and log) is under, chosen by `start` so that the socket fits in
    /// `sun_path` (`paths::worker_runtime_base_dir`) and handed to the
    /// worker as `$CODETRACER_RUNTIME_DIR`.  Empty before `start`.
    runtime_dir: PathBuf,
    /// M-REC-11: the trace's UUIDv7 — used by `start` to reserve a
    /// unique-within-this-process `run_id`.  May be empty for callers
    /// that have not yet been migrated; in that case the worker falls
    /// back to the legacy PID rendezvous.
    recording_id: String,
    process: Option<Child>,
    stream: Option<WorkerStream>,
    /// How this worker last died with a query in flight, until a later
    /// [`ReplayWorker::start`] replaces it. See [`ReplayWorkerDied`].
    last_death: Option<ReplayWorkerDied>,
    /// The cancellation token of the `ct/load-flow` this worker serves, for a
    /// flow worker (see [`RecreatorReplaySession::with_flow_cancel`]). Once
    /// the flow is superseded the worker is stopped at once, even with a
    /// query in flight, and is not started again.
    cancel: Option<FlowCancel>,
    /// The pid of the worker process while it runs, 0 when there is none:
    /// shared, so another thread can watch the worker without the session
    /// (see [`WorkerCpuWatch`]).
    live_pid: std::sync::Arc<std::sync::atomic::AtomicU32>,
    /// A motion of this worker's replay is waited for while the worker is
    /// busy, even on a side replay (see
    /// [`ReplaySession::set_waits_on_busy_motions`]).
    waits_on_busy_motions: bool,
    /// Whether this worker interrupts a motion on `SIGUSR1`
    /// (`ReplayQuery::SupportsMotionInterrupt`), asked once per worker
    /// process as it starts. An older worker would be KILLED by the signal
    /// (its default action), so it is never sent one.
    motion_interrupt: Option<bool>,
}

#[derive(Default, Debug, Clone)]
pub struct RecreatorArgs {
    pub worker_exe: PathBuf,
    pub rr_trace_folder: PathBuf,
    pub name: String,
    pub live_program: Option<PathBuf>,
    pub live_program_args: Vec<String>,
    pub live_cwd: Option<PathBuf>,
    pub live_recording_dir: Option<PathBuf>,
    /// M-REC-11: the trace's UUIDv7.  Empty string keeps the legacy
    /// pid-derived run-id behaviour for callers that have not yet been
    /// migrated to plumb the recording id.  When non-empty, the
    /// spawner reserves a unique-within-this-process `run_id` derived
    /// from this id and passes it to the worker via
    /// `$CODETRACER_RUN_ID`.
    pub recording_id: String,
}

/// The `CT_COOP_QUERY=1` route of [`ReplayWorker::start`]: the worker is
/// `ct-mcr replay-worker --coop-query`, taken from `CT_COOP_RECREATOR` (or
/// the worker executable when unset), with `CT_COOP_PROGRAM` /
/// `CT_COOP_FUNC` as its `--coop-program` / `--coop-func`.
#[derive(Debug, Default, Clone)]
struct CoopQueryArgs {
    exe: Option<PathBuf>,
    program: Option<String>,
    func: Option<String>,
}

#[derive(Debug, Deserialize)]
struct WorkerTransportEndpoint {
    transport: String,
    address: String,
}

impl ReplayWorker {
    pub fn new(name: &str, index: usize, recreator_exe: &Path, rr_trace_folder: &Path) -> ReplayWorker {
        Self::new_with_recording_id(name, index, recreator_exe, rr_trace_folder, "")
    }

    /// M-REC-11 entry point: build a worker bound to a known
    /// `recording_id`.  Pass an empty string to preserve the legacy
    /// PID-derived rendezvous behaviour.
    pub fn new_with_recording_id(
        name: &str,
        index: usize,
        recreator_exe: &Path,
        rr_trace_folder: &Path,
        recording_id: &str,
    ) -> ReplayWorker {
        info!("new replay {name} {index} recording_id={recording_id}");
        ReplayWorker {
            name: name.to_string(),
            index,
            active: false,
            recreator_exe: PathBuf::from(recreator_exe),
            rr_trace_folder: PathBuf::from(rr_trace_folder),
            live_program: None,
            live_program_args: Vec::new(),
            live_cwd: None,
            live_recording_dir: None,
            run_id: String::new(),
            runtime_dir: PathBuf::new(),
            recording_id: recording_id.to_string(),
            process: None,
            stream: None,
            live_pid: Default::default(),
            waits_on_busy_motions: false,
            last_death: None,
            cancel: None,
            motion_interrupt: None,
        }
    }

    /// The `replay-worker` command `start` runs for this worker: program and
    /// arguments, before `start` adds its environment and standard streams.
    /// `coop` is the `CT_COOP_QUERY` route, when it is asked for.
    fn worker_command(&self, coop: Option<&CoopQueryArgs>) -> Command {
        let exe_path = coop
            .and_then(|coop| coop.exe.clone())
            .unwrap_or_else(|| self.recreator_exe.clone());

        let mut command = Command::new(&exe_path);
        command
            .arg("replay-worker")
            .arg("--name")
            .arg(&self.name)
            .arg("--index")
            .arg(self.index.to_string());
        // The worker must not outlive this process. db-backend starts it as
        // a plain child and connects to its socket afterwards; a db-backend
        // that dies (or is killed) before connecting used to leave the worker
        // waiting in `accept` forever, with its `ct-mcr debugserver` or
        // `rr replay` child (codetracer-pm issue
        // `2026-10-22-orphaned-mcr-replay-worker-waits-in-accept-after-its-replay-server-is-gone.md`).
        // With `--parent-pid <this process>` the worker, while nothing is
        // connected, exits once this process is no longer its parent
        // (codetracer-pm `spec/CLI/ct-native-replay/README.md`,
        // `replay-worker` § "Lifetime before db-backend connects"). The
        // `CT_COOP_QUERY` route's `ct-mcr replay-worker` takes the same
        // option (`spec/CLI/ct-mcr/replay-worker.md`, "Lifetime of the query
        // server"). POSIX only: the Windows workers do not take it, and
        // `ct-mcr replay-worker` refuses it there.
        #[cfg(unix)]
        command.arg("--parent-pid").arg(std::process::id().to_string());
        if let Some(coop) = coop {
            command.arg("--coop-query");
            if let Some(program) = &coop.program {
                command.arg("--coop-program").arg(program);
            }
            if let Some(func) = &coop.func {
                command.arg("--coop-func").arg(func);
            }
            command.arg(&self.rr_trace_folder);
        } else if let Some(program) = &self.live_program {
            command.arg("--live-program").arg(program);
            if let Some(dir) = &self.live_recording_dir {
                command.arg("--live-recording-dir").arg(dir);
            }
            if let Some(cwd) = &self.live_cwd {
                command.arg("--live-cwd").arg(cwd);
            }
            for arg in &self.live_program_args {
                command.arg("--live-arg").arg(arg);
            }
        } else {
            command.arg(&self.rr_trace_folder);
        }
        command
    }

    pub fn start(&mut self) -> Result<(), Box<dyn Error>> {
        self.motion_interrupt = None;
        // A superseded flow starts no worker: its result would be discarded.
        self.refuse_if_superseded()?;
        if let Some(program) = &self.live_program {
            info!(
                "start: {} replay-worker --name {} --index {} --live-program {}",
                self.recreator_exe.display(),
                self.name,
                self.index,
                program.display()
            );
        } else {
            info!(
                "start: {} replay-worker --name {} --index {} {}",
                self.recreator_exe.display(),
                self.name,
                self.index,
                self.rr_trace_folder.display()
            );
        }

        // M-REC-11: reserve a process-unique run-id derived from the
        // trace's UUIDv7 (with a `-<seq>` suffix on collision).  Empty
        // recording_id keeps the legacy PID-derived behaviour for the
        // transitional period.  Stored on `self` so the spawner side
        // can compute the same socket path as the child in
        // `setup_worker_sockets` below.
        self.run_id = crate::paths::reserve_run_id_for_recording(&self.recording_id);

        // Redirect worker stderr to a log file for debugging.
        // Co-locate with the worker's UDS in the per-run directory so the
        // socket and its stderr log share lifecycle (XDG_RUNTIME_DIR on
        // Linux, fallback tmp_path elsewhere — see paths::run_dir_for).
        //
        // The base directory is chosen here, before the worker exists, so
        // that its socket fits in `sun_path`; both sides then use it (see
        // `paths::worker_runtime_base_dir`).
        let runtime_dir = crate::paths::runtime_base_dir()?;
        #[cfg(unix)]
        let runtime_dir = crate::paths::worker_runtime_base_dir(
            runtime_dir,
            &self.run_id,
            &crate::paths::recreator_socket_file_name("", &self.name, self.index),
        )?;
        self.runtime_dir = runtime_dir;
        let log_path = log_path_in(
            &self.runtime_dir,
            "ct-native-replay",
            &self.name,
            self.index,
            &self.run_id,
        )?;
        info!("worker stderr log: {}", log_path.display());
        let stderr_file = std::fs::File::create(&log_path)?;

        // Pillar-E Option-B: when the flow-test harness requests the
        // cooperative-symmetric query server (CT_COOP_QUERY=1), spawn the
        // recorder's `ct-mcr replay-worker --coop-query` instead of the
        // default `ct-native-replay` DYLD replay (which diverges/hangs on the
        // Rust trace).  The cooperative worker brings the SAME cooperatively-
        // linked program up symmetrically (no divergence), stops held at the
        // flow function, and answers the same JSON ReplayQuery protocol with
        // REAL values read from the held child's registers + memory.  The
        // coop env vars (CT_COOP_PROGRAM / CT_COOP_FUNC / CT_COOP_SOURCE) are
        // inherited by the child automatically.
        let coop = (std::env::var("CT_COOP_QUERY").as_deref() == Ok("1")).then(|| CoopQueryArgs {
            exe: std::env::var("CT_COOP_RECREATOR").ok().map(PathBuf::from),
            program: std::env::var("CT_COOP_PROGRAM").ok(),
            func: std::env::var("CT_COOP_FUNC").ok(),
        });
        let mut command = self.worker_command(coop.as_ref());
        // The directory the worker creates its socket in is the one
        // `setup_worker_sockets` connects to only if both resolve the same
        // base directory; name it to the worker rather than rely on that
        // (see `paths::runtime_base_dir`).
        let runtime_dir = self.runtime_dir.clone();
        let ct_worker = command
            // M-REC-11: the worker (ct-native-replay) reads
            // $CODETRACER_RUN_ID to compute the socket path; falls
            // back to getppid() only when unset (transitional).
            .env(crate::paths::CODETRACER_RUN_ID_ENV, &self.run_id)
            .env(crate::paths::CODETRACER_RUNTIME_DIR_ENV, &runtime_dir)
            .stdout(Stdio::null())
            .stderr(Stdio::from(stderr_file))
            .spawn()?;

        let worker_pid = ct_worker.id();
        info!("[rr-worker] spawned worker pid={}", worker_pid);
        self.process = Some(ct_worker);
        self.live_pid.store(worker_pid, std::sync::atomic::Ordering::Relaxed);
        if let Err(err) = self.setup_worker_sockets() {
            let worker_stderr = std::fs::read_to_string(&log_path)
                .ok()
                .map(|text| text.trim().to_string())
                .filter(|text| !text.is_empty());
            if let Some(child) = self.process.as_mut() {
                let _ = child.kill();
                let _ = child.wait();
            }
            self.process = None;
            self.live_pid.store(0, std::sync::atomic::Ordering::Relaxed);
            self.stream = None;
            self.active = false;
            // #689: the worker's stderr is not just a diagnostic blob — when
            // the licensing module refuses the replay it carries a
            // machine-readable stop reason. Parse it so the caller gets a
            // typed refusal instead of "worker process exited with <status>
            // before creating socket", which told the user nothing about the
            // quota they had hit.
            let stop_reason = worker_stderr.as_deref().and_then(parse_worker_stop_reason);
            let detail = match &worker_stderr {
                Some(stderr) => format!("{err}; worker stderr: {stderr}"),
                None => err.to_string(),
            };
            if let Some(reason) = &stop_reason {
                warn!(
                    "replay worker pid {worker_pid} refused to start with stop reason {reason:?}; \
                     raw detail: {detail}"
                );
            }
            warn!("replay worker pid {worker_pid} failed to start: {detail}");
            return Err(Box::new(ReplayWorkerStartError {
                stop_reason,
                worker_error: worker_stderr.as_deref().and_then(worker_exit_error),
                detail,
                worker_pid,
            }));
        }
        self.active = true;
        // A fresh worker replaces the one that died: the death no longer
        // describes this worker.
        self.last_death = None;
        // Whether a `pause` may signal this worker. A worker that predates the
        // query answers it with an error, and one that fails to answer is
        // found dead by the next query: neither is ever signalled.
        let supported = self.dispatch_replay_query(ReplayQuery::SupportsMotionInterrupt);
        if let Err(e) = &supported {
            info!("worker {}[{}] does not interrupt motions: {e}", self.name, self.index);
        }
        self.motion_interrupt = Some(supported.is_ok_and(|answer| answer.trim() == "true"));
        Ok(())
    }

    #[cfg(unix)]
    fn setup_worker_sockets(&mut self) -> Result<(), Box<dyn Error>> {
        // M-REC-11: use the same run-id that was passed to the child
        // via $CODETRACER_RUN_ID in `start`, so spawner and worker
        // compute the same socket path.
        let socket_path = recreator_socket_path_in(&self.runtime_dir, "", &self.name, self.index, &self.run_id)?;

        info!("[rr-worker] connecting to socket {}", socket_path.display());

        let startup_timeout = replay_worker_startup_timeout();
        let mut progress = WorkerProgress::deferred(self.process.as_ref().map(Child::id));
        let stream = wait_for_worker_socket(
            || UnixStream::connect(&socket_path).ok(),
            || {
                self.refuse_if_superseded().map_err(|e| e.to_string())?;
                // Check if the worker process is still alive.
                if let Some(ref mut child) = self.process
                    && let Some(status) = child.try_wait().map_err(|e| e.to_string())?
                {
                    return Err(format!("worker process exited with {} before creating socket", status));
                }
                Ok(())
            },
            &mut progress,
            startup_timeout,
        )
        .map_err(|e| format!("{e} at {}", socket_path.display()))?;
        stream.set_read_timeout(Some(replay_query_timeout()))?;
        self.register_interrupt(&stream)?;
        self.stream = Some(stream);
        info!("[rr-worker] socket connected");
        Ok(())
    }

    #[cfg(windows)]
    fn setup_worker_sockets(&mut self) -> Result<(), Box<dyn Error>> {
        let startup_timeout = replay_worker_startup_timeout();
        let deadline = Instant::now() + startup_timeout;
        let poll_interval = Duration::from_millis(25);
        let mut last_error: Option<String> = None;
        let manifest_name = format!("ct_native_replay_{}_{}_from_.sock", self.name, self.index);
        let tmp_path = {
            CODETRACER_PATHS
                .lock()
                .map_err(|e| format!("failed to lock CODETRACER_PATHS: {e}"))?
                .tmp_path
                .clone()
        };
        // M-REC-11: the worker's preferred run directory is the one
        // that matches the run-id we reserved in `start` and passed via
        // $CODETRACER_RUN_ID.  We still consult sibling run-* dirs as a
        // best-effort fallback for races between spawn and manifest
        // write.
        let preferred_run_id = self.run_id.clone();
        info!(
            "try to resolve worker endpoint manifest for replay worker: {}",
            manifest_name
        );

        while Instant::now() < deadline {
            self.refuse_if_superseded()?;
            {
                let preferred_manifest = tmp_path.join(format!("run-{}", preferred_run_id)).join(&manifest_name);
                if preferred_manifest.exists() {
                    match std::fs::read_to_string(&preferred_manifest) {
                        Ok(payload) => {
                            let endpoint = match serde_json::from_str::<WorkerTransportEndpoint>(&payload) {
                                Ok(endpoint) => endpoint,
                                Err(err) => {
                                    last_error = Some(format!(
                                        "failed to parse worker endpoint manifest {}: {err}",
                                        preferred_manifest.display()
                                    ));
                                    thread::sleep(poll_interval);
                                    continue;
                                }
                            };

                            if endpoint.transport != "tcp" {
                                last_error = Some(format!(
                                    "unsupported worker transport '{}' in manifest {}; expected 'tcp'",
                                    endpoint.transport,
                                    preferred_manifest.display()
                                ));
                                thread::sleep(poll_interval);
                                continue;
                            }
                            if endpoint.address.trim().is_empty() {
                                last_error = Some(format!(
                                    "worker endpoint manifest {} has empty tcp address",
                                    preferred_manifest.display()
                                ));
                                thread::sleep(poll_interval);
                                continue;
                            }

                            match connect_tcp_endpoint_with_timeout(&endpoint.address, Duration::from_millis(250)) {
                                Ok(stream) => {
                                    self.register_interrupt(&stream)?;
                                    self.stream = Some(stream);
                                    info!(
                                        "worker stream is now setup via tcp {} using preferred manifest {}",
                                        endpoint.address,
                                        preferred_manifest.display()
                                    );
                                    return Ok(());
                                }
                                Err(err) => {
                                    last_error = Some(format!(
                                        "failed connecting to replay-worker tcp endpoint {} from preferred manifest {}: {}",
                                        endpoint.address,
                                        preferred_manifest.display(),
                                        err
                                    ));
                                }
                            }
                        }
                        Err(err) => {
                            last_error = Some(format!(
                                "failed reading worker endpoint manifest {}: {}",
                                preferred_manifest.display(),
                                err
                            ));
                        }
                    }
                }
            }

            // Fallback: scan sibling run-* dirs whose worker manifest matches our
            // <name>_<index> pair; the preferred run dir was already probed above.
            let mut candidates = Vec::new();
            if let Ok(run_dirs) = std::fs::read_dir(&tmp_path) {
                for run_dir in run_dirs.flatten() {
                    let path = run_dir.path();
                    if !path.is_dir() {
                        continue;
                    }
                    let Some(run_name) = path.file_name().and_then(|n| n.to_str()) else {
                        continue;
                    };
                    if !run_name.starts_with("run-") {
                        continue;
                    }
                    // Skip the preferred run dir (already tried above).
                    if run_name == format!("run-{}", preferred_run_id) {
                        continue;
                    }
                    let manifest_path = path.join(&manifest_name);
                    if manifest_path.exists() {
                        let modified = std::fs::metadata(&manifest_path).and_then(|m| m.modified()).ok();
                        candidates.push((manifest_path, modified));
                    }
                }
            }

            candidates.sort_by_key(|c| std::cmp::Reverse(c.1));

            for (manifest_path, _) in candidates {
                match std::fs::read_to_string(&manifest_path) {
                    Ok(payload) => {
                        let endpoint = match serde_json::from_str::<WorkerTransportEndpoint>(&payload) {
                            Ok(endpoint) => endpoint,
                            Err(err) => {
                                last_error = Some(format!(
                                    "failed to parse worker endpoint manifest {}: {err}",
                                    manifest_path.display()
                                ));
                                continue;
                            }
                        };

                        if endpoint.transport != "tcp" {
                            last_error = Some(format!(
                                "unsupported worker transport '{}' in manifest {}; expected 'tcp'",
                                endpoint.transport,
                                manifest_path.display()
                            ));
                            continue;
                        }
                        if endpoint.address.trim().is_empty() {
                            last_error = Some(format!(
                                "worker endpoint manifest {} has empty tcp address",
                                manifest_path.display()
                            ));
                            continue;
                        }

                        match connect_tcp_endpoint_with_timeout(&endpoint.address, Duration::from_millis(250)) {
                            Ok(stream) => {
                                self.register_interrupt(&stream)?;
                                self.stream = Some(stream);
                                info!(
                                    "worker stream is now setup via tcp {} using manifest {}",
                                    endpoint.address,
                                    manifest_path.display()
                                );
                                return Ok(());
                            }
                            Err(err) => {
                                last_error = Some(format!(
                                    "failed connecting to replay-worker tcp endpoint {} from manifest {}: {}",
                                    endpoint.address,
                                    manifest_path.display(),
                                    err
                                ));
                            }
                        }
                    }
                    Err(err) => {
                        last_error = Some(format!(
                            "failed reading worker endpoint manifest {}: {}",
                            manifest_path.display(),
                            err
                        ));
                    }
                }
            }
            thread::sleep(poll_interval);
        }

        Err(last_error
            .unwrap_or_else(|| {
                format!(
                    "timed out waiting for replay-worker endpoint manifest '{}' under {}",
                    manifest_name,
                    tmp_path.display()
                )
            })
            .into())
    }

    #[cfg(not(any(unix, windows)))]
    fn setup_worker_sockets(&mut self) -> Result<(), Box<dyn Error>> {
        Err("ct-rr worker transport is only supported on Unix and Windows platforms".into())
    }

    // for now: don't return a typed value here, only Ok(raw value) or an error
    #[cfg(any(unix, windows))]
    pub fn dispatch_replay_query(&mut self, query: ReplayQuery) -> Result<String, Box<dyn Error>> {
        let raw_json = serde_json::to_string(&query)?;
        // A superseded flow sends nothing more: stop its worker now rather
        // than when the session is dropped.
        if self.superseded().is_some() {
            self.abandon_connection();
            self.refuse_if_superseded()?;
        }

        let worker_pid = self.process.as_ref().map(Child::id);
        if self.stream.is_some() && worker_has_exited(self.process.as_mut()) {
            // The worker died between queries. Its socket can outlive it
            // (`rr` and the replayed program inherit it), so the send would
            // succeed and the answer never come.
            return Err(Box::new(
                self.record_death(&raw_json, "its process had exited before the query was sent"),
            ));
        }
        let Some(stream) = self.stream.as_mut() else {
            return Err(format!("the replay worker is not connected; cannot send: {raw_json}").into());
        };
        // Report the timeout actually installed on this connection, rather
        // than re-reading an environment variable after the query failed.
        let query_timeout = stream.read_timeout()?;
        let started_ms = crate::wall_clock::monotonic_ms();

        debug!("send to worker {raw_json}\n");
        // `clippy::unused_io_amount` catched we need write_all, not write
        if let Err(e) = stream.write_all(&format!("{raw_json}\n").into_bytes()) {
            if self.superseded().is_some() {
                self.abandon_connection();
                self.refuse_if_superseded()?;
            }
            // The worker's end of the socket is gone (EPIPE / ECONNRESET): it
            // died after answering the previous query.
            return Err(Box::new(
                self.record_death(&raw_json, &format!("sending the query failed ({e})")),
            ));
        }

        debug!("wait to read");

        // For a query that moves the user's replay, the read timeout is a
        // bound on a worker that stopped working, not on a slow one: when it
        // passes while the worker's process tree (the worker, rr and the
        // replayed program) is still using CPU, the wait goes on, up to
        // `replay_query_ceiling`. Killing a healthy worker for being slow lost
        // the user's position: on a loaded host an rr `RunToEntry` or reverse
        // continue took more than 10 s, the worker was stopped, and the next
        // query (a value-origin walk) found no worker. Every other query keeps
        // the plain timeout (`waits_on_a_busy_worker`).
        let waits_on_busy =
            waits_on_a_busy_worker(&self.name, &raw_json) || (self.waits_on_busy_motions && is_motion(&raw_json));
        // Its first look is taken once the answer is late (the first read
        // slice passes), so a query answered at once never pays for it.
        let mut progress = WorkerProgress::deferred(worker_pid);
        // A DAP `pause` raised while this MOTION runs (`move_cancel`): the
        // worker is told once, by `SIGUSR1`, to interrupt the replay where it
        // has got to; it then answers the motion as usual, from there.
        let interruptible = is_motion(&raw_json) && self.motion_interrupt == Some(true);
        let mut interrupt_sent = false;
        let mut line = Vec::new();
        // The wait is read in short slices, and between them the worker's
        // process is checked: a worker that exits while its socket stays open
        // (`rr` and the replayed program inherit the socket, so its peer end
        // does not close) sends no EOF, and without the check the query
        // waited out its whole timeout -- or, while that orphaned tree kept
        // using CPU, the busy-worker ceiling -- on a worker that was gone.
        let slice = query_timeout.map_or(WORKER_EXIT_POLL, |timeout| timeout.min(WORKER_EXIT_POLL));
        let _ = stream.set_read_timeout(Some(slice));
        let mut next_timeout_check = query_timeout;
        let mut worker_exited = false;
        let read_result = {
            let mut reader = BufReader::new(&mut *stream);
            loop {
                match reader.read_until(b'\n', &mut line) {
                    Err(e) if is_read_timeout(&e) => {
                        if worker_has_exited(self.process.as_mut()) {
                            worker_exited = true;
                            break Err(e);
                        }
                        if interruptible && !interrupt_sent && crate::move_cancel::requested() {
                            interrupt_sent = true;
                            if let Some(pid) = worker_pid {
                                info!("pause: interrupting worker {}[{}] pid {pid}", self.name, self.index);
                                // SAFETY: `kill` with a valid signal number has no
                                // memory-safety preconditions.
                                unsafe {
                                    libc::kill(pid as libc::pid_t, libc::SIGUSR1);
                                }
                            }
                        }
                        if waits_on_busy {
                            progress.begin();
                        }
                        let waited =
                            Duration::from_millis(crate::wall_clock::monotonic_ms().saturating_sub(started_ms));
                        let Some(timeout_at) = next_timeout_check else {
                            continue;
                        };
                        if waited < timeout_at {
                            continue;
                        }
                        if waits_on_busy && progress.still_working(waited) {
                            info!(
                                "worker {}[{}] has not answered {} yet but is still working; waiting on",
                                self.name,
                                self.index,
                                replay_query_kind(&raw_json)
                            );
                            next_timeout_check = query_timeout.map(|timeout| waited + timeout);
                            continue;
                        }
                        break Err(e);
                    }
                    other => break other,
                }
            }
        };
        let _ = stream.set_read_timeout(query_timeout);
        if worker_exited {
            return Err(Box::new(self.record_death(
                &raw_json,
                "its process exited without answering, while its connection was still open",
            )));
        }
        let mut res = String::from_utf8_lossy(&line).into_owned();
        // The flow this worker serves was superseded while the query was in
        // flight: its interrupter shut the socket down, so the read returned
        // (an end of file or an error) without the worker having answered.
        // Stop the worker now. The death path below would first wait up to
        // `WORKER_EXIT_GRACE` for a worker that is still busy with the query.
        if self.superseded().is_some() {
            self.abandon_connection();
            self.refuse_if_superseded()?;
        }
        if let Err(e) = read_result {
            // Capture these before cleanup kills/reaps the worker: that time
            // is not part of the query wait, and its PID is lost on cleanup.
            let elapsed = Duration::from_millis(crate::wall_clock::monotonic_ms().saturating_sub(started_ms));
            let worker_pid = self.process.as_ref().map(Child::id);
            let worker_tree = (is_read_timeout(&e) && waits_on_busy)
                .then(|| worker_pid.map(describe_worker_tree))
                .flatten();
            // The protocol pairs answers with queries by order alone. An
            // answer that did not arrive is still owed: the worker writes it
            // whenever it finishes, and the next query would read it as its
            // own. Nothing sent on this connection can be trusted any more,
            // so it is closed and the worker stopped; the next query starts a
            // fresh one.
            self.abandon_connection();
            let message = if is_read_timeout(&e) {
                let message = format!(
                    "dispatch_replay_query timed out (configured timeout {query_timeout:?}; elapsed {elapsed:?}) \
                     waiting for worker {}[{}] pid {worker_pid:?} response to: {raw_json}{}",
                    self.name,
                    self.index,
                    worker_tree.map_or(String::new(), |tree| format!(
                        "; its processes when it was given up (pid comm state wchan cpu-ticks): {tree}"
                    ))
                );
                warn!("{message}");
                message
            } else {
                format!("dispatch_replay_query IO error: {e}")
            };
            return Err(message.into());
        }

        res = String::from(res.trim()); // trim newlines/whitespace!

        debug!("res: `{res}`");

        if res.is_empty() {
            // EOF — the replay worker crashed or disconnected without
            // answering. It is marked inactive, so the next query attempt can
            // restart it (a session may refuse that, see
            // `RecreatorReplaySession::without_respawn_after_worker_death`),
            // and the error names the worker and how its process ended rather
            // than leaving an empty string to fail JSON parsing downstream.
            return Err(Box::new(
                self.record_death(&raw_json, "it closed its connection without answering"),
            ));
        }

        if res.starts_with("error:") {
            return Err(format!("dispatch_replay_query ct rr worker error: {}", res).into());
        }

        // TTD replay workers return JSON error envelopes like:
        //   {"status":"error","code":"...","message":"..."}
        // Detect these so they don't pass through as "success" and cause
        // downstream deserialization failures (e.g. "missing field `path`").
        if res.starts_with('{')
            && let Ok(envelope) = serde_json::from_str::<serde_json::Value>(&res)
            && envelope.get("status").and_then(|v| v.as_str()) == Some("error")
        {
            let code = envelope.get("code").and_then(|v| v.as_str()).unwrap_or("unknown");
            let message = envelope
                .get("message")
                .and_then(|v| v.as_str())
                .unwrap_or("(no message)");
            return Err(format!("dispatch_replay_query ct rr worker error: [{code}] {message}").into());
        }

        Ok(res)
    }

    #[cfg(not(any(unix, windows)))]
    pub fn dispatch_replay_query(&mut self, _query: ReplayQuery) -> Result<String, Box<dyn Error>> {
        Err("ct-rr worker transport is only supported on Unix and Windows platforms".into())
    }
}

impl ReplayWorker {
    /// How this worker last died with a query in flight, if it has not been
    /// restarted since.
    pub fn last_death(&self) -> Option<&ReplayWorkerDied> {
        self.last_death.as_ref()
    }

    /// Serve the `ct/load-flow` that `cancel` belongs to (see
    /// [`RecreatorReplaySession::with_flow_cancel`]).
    pub fn set_flow_cancel(&mut self, cancel: Option<FlowCancel>) {
        self.cancel = cancel;
    }

    /// The request that superseded the flow this worker serves, if one has.
    fn superseded(&self) -> Option<i64> {
        self.cancel.as_ref().and_then(FlowCancel::superseded_by)
    }

    /// `Err` naming the superseding request once the flow is superseded.
    fn refuse_if_superseded(&self) -> Result<(), Box<dyn Error>> {
        match self.superseded() {
            Some(newer_seq) => Err(format!(
                "the {}[{}] replay worker was stopped: its flow was superseded by ct/load-flow request {newer_seq}",
                self.name, self.index
            )
            .into()),
            None => Ok(()),
        }
    }

    /// Let a cancel of the flow this worker serves interrupt a query blocked
    /// on `stream`: shutting the socket down makes the read return at once.
    /// The registered handle is a duplicate of the socket, so it is shut down
    /// (not closed) and cannot reach any other connection.
    #[cfg(any(unix, windows))]
    fn register_interrupt(&self, stream: &WorkerStream) -> Result<(), Box<dyn Error>> {
        if let Some(cancel) = &self.cancel {
            let handle = stream.try_clone()?;
            cancel.on_supersede(Box::new(move || {
                let _ = handle.shutdown(std::net::Shutdown::Both);
            }));
        }
        Ok(())
    }

    /// Record that the worker went away while answering `raw_json`: drop the
    /// connection, reap the process to learn how it ended, and remember the
    /// death (see [`ReplayWorkerDied`]). `connection` says what was observed
    /// on the socket.
    fn record_death(&mut self, raw_json: &str, connection: &str) -> ReplayWorkerDied {
        self.stream = None;
        self.active = false;
        let pid = self.process.as_ref().map(Child::id);
        self.live_pid.store(0, std::sync::atomic::Ordering::Relaxed);
        let process_end = match self.process.take() {
            Some(mut child) => reap_worker(&mut child, WORKER_EXIT_GRACE),
            None => "the session holds no process handle for it".to_string(),
        };
        let death = ReplayWorkerDied {
            name: self.name.clone(),
            index: self.index,
            pid,
            query: replay_query_kind(raw_json),
            exit: format!("{connection}; {process_end}"),
        };
        error!("{death}");
        self.last_death = Some(death.clone());
        death
    }

    /// Close the connection to the worker and stop it. Used when the
    /// connection can no longer be trusted to pair answers with queries.
    fn abandon_connection(&mut self) {
        self.stream = None;
        if let Some(child) = self.process.as_mut() {
            let _ = child.kill();
            let _ = child.wait();
        }
        self.process = None;
        self.live_pid.store(0, std::sync::atomic::Ordering::Relaxed);
        self.active = false;
    }

    /// Wait for a motion of this worker's replay while the worker is busy,
    /// even on a side replay (see [`ReplaySession::set_waits_on_busy_motions`]).
    pub fn set_waits_on_busy_motions(&mut self, on: bool) {
        self.waits_on_busy_motions = on;
    }

    /// A watch on this worker's CPU time, usable from another thread.
    pub fn cpu_watch(&self) -> WorkerCpuWatch {
        WorkerCpuWatch {
            pid: self.live_pid.clone(),
            watched_pid: 0,
            last: None,
        }
    }
}

/// Whether a replay worker is working: its process tree (the worker, the rr
/// it started, the processes rr traces) used CPU since the last look.
///
/// A flow walk's heartbeat (`dap_handler::FlowHeartbeat`) beats only while
/// this holds, so a worker that hangs -- alive and asleep -- still leaves the
/// front-end in silence, and it gives up within its own budget.
#[derive(Debug)]
pub struct WorkerCpuWatch {
    pid: std::sync::Arc<std::sync::atomic::AtomicU32>,
    watched_pid: u32,
    last: Option<std::collections::HashMap<u32, u64>>,
}

impl WorkerCpuWatch {
    /// A watch on `pid` and its process tree, for a worker started elsewhere.
    pub fn of_pid(pid: u32) -> WorkerCpuWatch {
        WorkerCpuWatch {
            pid: std::sync::Arc::new(std::sync::atomic::AtomicU32::new(pid)),
            watched_pid: 0,
            last: None,
        }
    }

    /// Whether the worker's processes used CPU since the last call. The first
    /// look at a worker (and the first after it was replaced) answers false:
    /// it has nothing to compare with.
    pub fn advanced(&mut self) -> bool {
        let pid = self.pid.load(std::sync::atomic::Ordering::Relaxed);
        if pid == 0 {
            self.last = None;
            return false;
        }
        let Some(now) = worker_tree_cpu_ticks(pid) else {
            self.last = None;
            return false;
        };
        let advanced = self.watched_pid == pid && self.last.as_ref().is_some_and(|before| used_cpu_since(before, &now));
        self.watched_pid = pid;
        self.last = Some(now);
        advanced
    }
}

/// Wait up to `grace` for a worker that closed its connection to exit, and
/// describe how it ended: `the process ended with signal: 11 (SIGSEGV) (core
/// dumped)` (std's `ExitStatus` display). A worker still running after `grace`
/// is stopped, since nothing can be paired with its answers any more.
///
/// The grace is measured through [`crate::wall_clock`], not `Instant`: this
/// function is not inside a `#[cfg(unix)]` / `#[cfg(windows)]` item, so it is
/// compiled into the wasm build, where a raw `std::time` read traps
/// (`tests/wall_clock_sweep_test.rs`).
fn reap_worker(child: &mut Child, grace: Duration) -> String {
    let started_ms = crate::wall_clock::monotonic_ms();
    let grace_ms = u64::try_from(grace.as_millis()).unwrap_or(u64::MAX);
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return format!("the process ended with {status}"),
            Ok(None) if crate::wall_clock::monotonic_ms().saturating_sub(started_ms) < grace_ms => {
                thread::sleep(Duration::from_millis(20))
            }
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return format!(
                    "the process was still running {}s after its connection ended, so it was stopped",
                    grace.as_secs()
                );
            }
            Err(e) => return format!("its exit status could not be read: {e}"),
        }
    }
}

impl Drop for ReplayWorker {
    fn drop(&mut self) {
        self.abandon_connection();
    }
}

#[cfg(windows)]
fn connect_tcp_endpoint_with_timeout(address: &str, timeout: Duration) -> Result<TcpStream, Box<dyn Error>> {
    use std::net::ToSocketAddrs;

    let mut last_error: Option<String> = None;
    for resolved in address
        .to_socket_addrs()
        .map_err(|e| format!("failed to resolve replay-worker endpoint '{address}': {e}"))?
    {
        match TcpStream::connect_timeout(&resolved, timeout) {
            Ok(stream) => return Ok(stream),
            Err(err) => {
                last_error = Some(format!("{} ({})", resolved, err));
            }
        }
    }

    Err(last_error
        .unwrap_or_else(|| format!("no socket addresses resolved for replay-worker endpoint '{address}'"))
        .into())
}

/// LLDB's POSIX regular expressions differ from the Rust expressions the
/// DAP endpoint accepts. A finite set of literal match prefixes safely narrows
/// the pending resolver; the full Rust expression still decides each result.
/// When no such set exists, all entries are candidates rather than omitting
/// valid calls. Prefix extraction's contract is documented by regex-syntax.
pub(crate) fn call_search_name_filter(pattern: &str) -> Result<String, Box<dyn Error>> {
    let hir = regex_syntax::Parser::new().parse(pattern)?;
    let extracted = regex_syntax::hir::literal::Extractor::new().extract(&hir);
    let Some(literals) = extracted.literals() else {
        return Ok(".*".to_string());
    };
    if literals.is_empty() {
        return Ok(".*".to_string());
    }
    let mut alternatives = Vec::new();
    for literal in literals {
        let Ok(text) = std::str::from_utf8(literal.as_bytes()) else {
            return Ok(".*".to_string());
        };
        if text.is_empty() || text.contains('\0') {
            return Ok(".*".to_string());
        }
        let mut escaped = String::new();
        for character in text.chars() {
            if matches!(
                character,
                '.' | '^' | '$' | '*' | '+' | '?' | '(' | ')' | '[' | ']' | '{' | '}' | '|' | '\\'
            ) {
                escaped.push('\\');
            }
            escaped.push(character);
        }
        alternatives.push(escaped);
    }
    Ok(format!("({})", alternatives.join("|")))
}

impl RecreatorReplaySession {
    /// Keep `mark` as the point a cut-off value-origin chain continues from.
    /// When that makes more than [`MAX_ORIGIN_CONTINUATIONS`], the oldest is
    /// let go (`ReplayQuery::ForgetReplayPosition`): its chain can no longer
    /// be continued, and says so when asked (`take_origin_continuation`).
    pub fn hold_origin_continuation(&mut self, mark: serde_json::Value) {
        self.origin_continuations.push_back(mark);
        while self.origin_continuations.len() > MAX_ORIGIN_CONTINUATIONS {
            if let Some(oldest) = self.origin_continuations.pop_front()
                && let Err(e) = self
                    .stable
                    .dispatch_replay_query(ReplayQuery::ForgetReplayPosition { mark: oldest })
            {
                warn!("origin_chain: letting go of an old continuation point failed: {e}");
            }
        }
    }

    /// Take back a point [`Self::hold_origin_continuation`] holds, to
    /// continue its chain from. `false` when it is not held: let go for a
    /// newer one, continued already (an rr point is good for one return), or
    /// handed out by a worker that has since been replaced.
    pub fn take_origin_continuation(&mut self, mark: &serde_json::Value) -> bool {
        match self.origin_continuations.iter().position(|held| held == mark) {
            Some(index) => {
                self.origin_continuations.remove(index);
                true
            }
            None => false,
        }
    }

    /// Forget every held continuation point without asking the worker: it
    /// is gone, and its points with it.
    fn drop_origin_continuations(&mut self) {
        self.origin_continuations.clear();
    }
}

impl RecreatorReplaySession {
    pub fn new(name: &str, index: usize, ct_rr_args: RecreatorArgs) -> RecreatorReplaySession {
        let mut stable = ReplayWorker::new_with_recording_id(
            name,
            index,
            &ct_rr_args.worker_exe,
            &ct_rr_args.rr_trace_folder,
            &ct_rr_args.recording_id,
        );
        stable.live_program = ct_rr_args.live_program.clone();
        stable.live_program_args = ct_rr_args.live_program_args.clone();
        stable.live_cwd = ct_rr_args.live_cwd.clone();
        stable.live_recording_dir = ct_rr_args.live_recording_dir.clone();
        RecreatorReplaySession {
            instruction_stepping: None,
            name: name.to_string(),
            index,
            // M-REC-11: propagate the trace's recording_id to the
            // worker; empty falls back to the legacy PID rendezvous.
            stable,
            recreator_exe: ct_rr_args.worker_exe.clone(),
            rr_trace_folder: ct_rr_args.rr_trace_folder.clone(),
            last_c_location: None,
            materialization_cache: MaterializationCache::new(),
            materialization_cache_ctfs_path: default_materialization_cache_ctfs_path(&ct_rr_args.rr_trace_folder),
            respawn_after_worker_death: true,
            origin_continuations: std::collections::VecDeque::new(),
        }
    }

    /// Make the worker's death final for this session: once it died with a
    /// query in flight, every later query fails with that same
    /// [`ReplayWorkerDied`] instead of starting a fresh worker.
    ///
    /// For sessions whose queries only make sense as a sequence from one
    /// replay position, such as a flow walk. A replacement worker starts at
    /// the beginning of the recording, so a walk continued on it would mix a
    /// position it never reached into its answer: before this existed, a flow
    /// whose worker died in `JumpToCall` fell back to `RunToEntry` on a
    /// replacement and returned the first steps of `main` as the flow.
    pub fn without_respawn_after_worker_death(mut self) -> Self {
        self.respawn_after_worker_death = false;
        self
    }

    /// Run this session for the `ct/load-flow` whose token is `cancel`: when
    /// a newer request supersedes the flow, a query in flight returns at once
    /// with an error, the worker is stopped (killed and reaped), and no
    /// further query starts a worker (`flow_supersession`).
    pub fn with_flow_cancel(mut self, cancel: Option<FlowCancel>) -> Self {
        self.stable.set_flow_cancel(cancel);
        self
    }

    /// A session for a new worker named `name`, with an index reserved through
    /// [`crate::paths::reserve_worker_index`] so no other worker this process
    /// creates shares its `(name, index)` socket. Production code creates
    /// sessions through this; [`RecreatorReplaySession::new`] with an explicit
    /// index is for callers that own the namespace (tests).
    pub fn with_reserved_index(name: &str, ct_rr_args: RecreatorArgs) -> RecreatorReplaySession {
        Self::new(name, crate::paths::reserve_worker_index(name), ct_rr_args)
    }

    /// The `(name, index)` pair that names this session's worker socket.
    pub fn worker_identity(&self) -> (&str, usize) {
        (&self.name, self.index)
    }

    pub fn ensure_active_stable(&mut self) -> Result<(), Box<dyn Error>> {
        // start stable process if not active, store fields, setup ipc? store in stable
        if !self.stable.active {
            if !self.respawn_after_worker_death
                && let Some(death) = self.stable.last_death()
            {
                return Err(Box::new(death.clone()));
            }
            info!("[rr-dispatcher] starting worker for '{}'", self.name);
            // The points a dead worker handed out went with it.
            self.drop_origin_continuations();
            let res = self.stable.start();
            if let Err(e) = res {
                error!("can't start ct rr worker for {}! error is {:?}", self.name, e);
                return Err(e);
            }
            info!("[rr-dispatcher] worker started successfully");
        }
        // check again:
        if !self.stable.active {
            return Err("stable started, but still not active without an obvious error".into());
        }

        Ok(())
    }

    fn load_location_directly(&mut self) -> Result<Location, Box<dyn Error>> {
        Ok(serde_json::from_str::<Location>(
            &self.stable.dispatch_replay_query(ReplayQuery::LoadLocation)?,
        )?)
    }

    /// Try to load location with sourcemap translation (for Nim).
    /// Falls back to plain LoadLocation if the worker does not support it.
    fn load_location_with_sourcemap(&mut self) -> Result<Location, Box<dyn Error>> {
        match self
            .stable
            .dispatch_replay_query(ReplayQuery::LoadLocationWithSourcemap)
        {
            Ok(response) => {
                let lws = serde_json::from_str::<LocationWithSourcemap>(&response)?;
                // Store the c_location for the frontend's assembly and C views.
                if !lws.c_location.path.is_empty() {
                    self.last_c_location = Some(lws.c_location);
                } else {
                    self.last_c_location = None;
                }
                Ok(lws.location)
            }
            Err(e) => {
                // Fall back to plain LoadLocation if the worker doesn't support
                // the sourcemap query (e.g. older replay workers).
                warn!("LoadLocationWithSourcemap failed ({e}), falling back to LoadLocation");
                self.last_c_location = None;
                self.load_location_directly()
            }
        }
    }

    /// Gate a live query through the materialization cache using the production
    /// replay-worker boundary. On a cache miss this sends
    /// `ReplayQuery::MaterializeInterval` to the worker via `ReplayWorker`'s
    /// [`Recreator`] implementation, records the returned writes, and persists
    /// them into the CTFS container when this session was launched from one.
    pub fn ensure_materialized_for_live_query(
        &mut self,
        tick_lo: u64,
        tick_hi: u64,
    ) -> Result<EnsureOutcome, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let outcome = self
            .materialization_cache
            .ensure_interval_materialized(&mut self.stable, tick_lo, tick_hi)?;
        if outcome == EnsureOutcome::CacheMiss {
            self.persist_materialization_cache()?;
        }
        Ok(outcome)
    }

    fn persist_materialization_cache(&mut self) -> Result<(), Box<dyn Error>> {
        let Some(path) = &self.materialization_cache_ctfs_path else {
            return Ok(());
        };
        let backing = Box::new(LocalFileSource::open(path)?);
        let mut overlay = CtfsBlockOverlay::new(backing, OverlayMode::Persist)?;
        self.materialization_cache.persist(&mut overlay)?;
        let mut sink = FileBlockSink::open(path)?;
        self.materialization_cache.flush(&mut overlay, &mut sink)?;
        Ok(())
    }
}

fn default_materialization_cache_ctfs_path(path: &Path) -> Option<PathBuf> {
    if path.extension().and_then(|ext| ext.to_str()) == Some("ct") {
        Some(path.to_path_buf())
    } else {
        None
    }
}

impl ReplaySession for RecreatorReplaySession {
    fn cpu_watch(&self) -> Option<WorkerCpuWatch> {
        Some(self.stable.cpu_watch())
    }

    fn set_waits_on_busy_motions(&mut self, on: bool) {
        self.stable.set_waits_on_busy_motions(on);
    }

    fn supports_instruction_stepping(&mut self) -> bool {
        if let Some(supported) = self.instruction_stepping {
            return supported;
        }
        let capability = (|| -> Result<bool, Box<dyn Error>> {
            self.ensure_active_stable()?;
            let answer = self
                .stable
                .dispatch_replay_query(ReplayQuery::SupportsInstructionStepping)?;
            Ok(serde_json::from_str(&answer)?)
        })();
        match capability {
            Ok(supported) => {
                self.instruction_stepping = Some(supported);
                supported
            }
            Err(error) => {
                // Older and cooperative workers may not implement the
                // negotiation query. Never advertise motions on inference
                // from a file extension or a language name.
                warn!("instruction stepping capability unavailable: {error}");
                false
            }
        }
    }

    fn load_location(&mut self, _expr_loader: &mut ExprLoader) -> Result<Location, Box<dyn Error>> {
        self.ensure_active_stable()?;
        self.load_location_with_sourcemap()
    }

    fn last_c_location(&self) -> Option<Location> {
        self.last_c_location.clone()
    }

    fn run_to_entry(&mut self) -> Result<(), Box<dyn Error>> {
        self.ensure_active_stable()?;
        // The worker removes the breakpoints its run to entry set for itself
        // and keeps every other one. A `DeleteBreakpoints` here used to clear
        // them, and with them the user's: a breakpoint set before "run to
        // entry" was gone after it, and the next continue ran to the end of
        // the recording (`test_rr_run_to_entry_twice_then_continue_to_a_breakpoint`).
        let _ok = self.stable.dispatch_replay_query(ReplayQuery::RunToEntry)?;
        Ok(())
    }

    fn load_events(&mut self) -> Result<Events, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let events = serde_json::from_str::<Events>(&self.stable.dispatch_replay_query(ReplayQuery::LoadAllEvents)?)?;
        Ok(events)
        // Ok(Events {
        //     events: vec![],
        //     first_events: vec![],
        //     contents: "".to_string(),
        // })
    }

    fn step(&mut self, action: Action, forward: bool) -> Result<bool, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let res = serde_json::from_str::<bool>(
            &self
                .stable
                .dispatch_replay_query(ReplayQuery::Step { action, forward })?,
        )?;
        Ok(res)
    }

    fn load_locals(&mut self, arg: CtLoadLocalsArguments) -> Result<Vec<VariableWithRecord>, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let res = serde_json::from_str::<Vec<VariableWithRecord>>(
            &self
                .stable
                .dispatch_replay_query(ReplayQuery::LoadLocals { arg: arg.into() })?,
        )?;
        Ok(res)
    }

    fn load_value(
        &mut self,
        expression: &str,
        depth_limit: Option<usize>,
        lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let res = serde_json::from_str::<ValueRecordWithType>(&self.stable.dispatch_replay_query(
            ReplayQuery::LoadValue {
                expression: expression.to_string(),
                depth_limit,
                lang,
            },
        )?)?;
        Ok(res)
    }

    fn load_value_limited(
        &mut self,
        expression: &str,
        depth_limit: Option<usize>,
        count_limit: Option<usize>,
        lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        self.ensure_active_stable()?;
        Ok(serde_json::from_str::<ValueRecordWithType>(
            &self.stable.dispatch_replay_query(ReplayQuery::LoadValueLimited {
                expression: expression.to_string(),
                depth_limit,
                count_limit,
                lang,
            })?,
        )?)
    }

    fn load_stop_position(&mut self) -> Option<String> {
        self.ensure_active_stable().ok()?;
        let answer = self.stable.dispatch_replay_query(ReplayQuery::LoadStopPosition);
        match answer.and_then(|json| Ok(serde_json::from_str::<String>(&json)?)) {
            Ok(position) if !position.is_empty() => Some(position),
            Ok(_) => None,
            Err(e) => {
                warn!("load_stop_position: the worker named no stop: {e}");
                None
            }
        }
    }

    fn load_return_value(
        &mut self,
        depth_limit: Option<usize>,
        lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let res = serde_json::from_str::<ValueRecordWithType>(
            &self
                .stable
                .dispatch_replay_query(ReplayQuery::LoadReturnValue { depth_limit, lang })?,
        )?;
        Ok(res)
    }

    fn load_step_events(&mut self, _step_id: StepId, _exact: bool) -> Vec<DbRecordEvent> {
        // TODO: maybe cache events directly in replay for now, and use the same logic for them as in Db?
        // or directly embed Db? or separate events in a separate EventList?
        warn!("load_step_events not implemented for rr traces");
        vec![]
    }

    fn load_asm_function(
        &mut self,
        function: &crate::task::FunctionLocation,
    ) -> Result<crate::task::Instructions, Box<dyn Error>> {
        self.ensure_active_stable()?;
        Ok(serde_json::from_str(&self.stable.dispatch_replay_query(
            ReplayQuery::LoadAsmFunction {
                name: function.name.clone(),
                path: function.path.clone(),
            },
        )?)?)
    }

    fn load_callstack(&mut self) -> Result<Vec<CallLine>, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let res =
            serde_json::from_str::<Vec<CallLine>>(&self.stable.dispatch_replay_query(ReplayQuery::LoadCallstack)?)?;
        Ok(res)
    }

    fn search_calls(&mut self, pattern: &str, limit: usize) -> Result<(Vec<crate::task::Call>, usize), Box<dyn Error>> {
        if self.stable.live_program.is_some() {
            return Err("call search requires a completed recording".into());
        }
        // Search belongs to the existing replay operation. The native worker
        // owns the isolated scan context, so queries preserve the browsing
        // cursor and do not start another licensed replay session.
        let filter = call_search_name_filter(pattern)?;
        self.ensure_active_stable()?;
        Ok(serde_json::from_str(&self.stable.dispatch_replay_query(
            ReplayQuery::SearchCalls {
                pattern: pattern.to_owned(),
                filter,
                limit,
            },
        )?)?)
    }

    fn load_history(&mut self, arg: &LoadHistoryArg) -> Result<(Vec<HistoryResultWithRecord>, i64), Box<dyn Error>> {
        self.ensure_active_stable()?;
        let res = serde_json::from_str::<(Vec<HistoryResultWithRecord>, i64)>(
            &self
                .stable
                .dispatch_replay_query(ReplayQuery::LoadHistory { arg: arg.clone() })?,
        )?;
        Ok(res)
    }

    /// Seek the replay to the step id `current_step_id` reported, which for
    /// an rr recording is the current thread's rr tick count (`trace.ticks`).
    ///
    /// The worker answers `SeekToTicks` with rr's `vRun;;t<ticks>` restart:
    /// the replay stops at the first point at which the thread's tick count
    /// equals `ticks` (rr `GdbServer::restart_session`, `RESTART_FROM_TICKS`),
    /// and the worker then resyncs LLDB with one `stepi`, which adds a tick
    /// only when the instruction there is itself a counted branch.
    /// Ticks count retired conditional branches, so several consecutive
    /// stops can share one value, and the seek lands on the earliest of them.
    /// A tick count the recording never reaches is refused, and the refusal
    /// is returned as an error with the replay left where it was.
    fn jump_to(&mut self, step_id: StepId) -> Result<bool, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let response = self
            .stable
            .dispatch_replay_query(ReplayQuery::SeekToTicks { ticks: step_id.0 })?;
        parse_bool_or_status_response(&response)
    }

    fn location_jump(&mut self, location: &Location) -> Result<(), Box<dyn Error>> {
        self.ensure_active_stable()?;
        let _ = self.stable.dispatch_replay_query(ReplayQuery::LocationJump {
            location: location.clone(),
        })?;
        Ok(())
    }

    fn add_breakpoint(
        &mut self,
        path: &str,
        line: i64,
        column: Option<i64>,
        condition: Option<String>,
    ) -> Result<Breakpoint, Box<dyn Error>> {
        self.ensure_active_stable()?;
        // The Nim stable-side `AddBreakpoint` query is currently
        // line-only (M1 only wires the column through the materialised
        // path).  We still record the column on the returned
        // `Breakpoint` so the DAP response surfaces it and the Continue
        // stop check (which lives in the materialised path) sees a
        // consistent record once the stable side is taught about the
        // column in a follow-up.  M9 follows the same pattern for the
        // `condition` field: surfaced on the response, enforced on the
        // materialised path.
        let mut breakpoint =
            serde_json::from_str::<Breakpoint>(&self.stable.dispatch_replay_query(ReplayQuery::AddBreakpoint {
                path: path.to_string(),
                line,
            })?)?;
        breakpoint.column = column;
        breakpoint.condition = condition;
        Ok(breakpoint)
    }

    fn delete_breakpoint(&mut self, breakpoint: &Breakpoint) -> Result<bool, Box<dyn Error>> {
        self.ensure_active_stable()?;
        Ok(serde_json::from_str::<bool>(&self.stable.dispatch_replay_query(
            ReplayQuery::DeleteBreakpoint {
                breakpoint: breakpoint.clone(),
            },
        )?)?)
    }

    fn delete_breakpoints(&mut self) -> Result<bool, Box<dyn Error>> {
        self.ensure_active_stable()?;
        Ok(serde_json::from_str::<bool>(
            &self.stable.dispatch_replay_query(ReplayQuery::DeleteBreakpoints)?,
        )?)
    }

    fn toggle_breakpoint(&mut self, breakpoint: &Breakpoint) -> Result<Breakpoint, Box<dyn Error>> {
        self.ensure_active_stable()?;
        Ok(serde_json::from_str::<Breakpoint>(
            &self.stable.dispatch_replay_query(ReplayQuery::ToggleBreakpoint {
                breakpoint: breakpoint.clone(),
            })?,
        )?)
    }

    fn enable_breakpoints(&mut self) -> Result<(), Box<dyn Error>> {
        self.ensure_active_stable()?;
        let _ = self.stable.dispatch_replay_query(ReplayQuery::EnableBreakpoints)?;
        Ok(())
    }

    fn disable_breakpoints(&mut self) -> Result<(), Box<dyn Error>> {
        self.ensure_active_stable()?;
        let _ = self.stable.dispatch_replay_query(ReplayQuery::DisableBreakpoints)?;
        Ok(())
    }

    fn jump_to_call(&mut self, location: &Location) -> Result<Location, Box<dyn Error>> {
        self.ensure_active_stable()?;
        Ok(serde_json::from_str::<Location>(&self.stable.dispatch_replay_query(
            ReplayQuery::JumpToCall {
                location: location.clone(),
            },
        )?)?)
    }

    fn event_jump(&mut self, event: &ProgramEvent) -> Result<bool, Box<dyn Error>> {
        self.ensure_active_stable()?;
        Ok(serde_json::from_str::<bool>(&self.stable.dispatch_replay_query(
            ReplayQuery::EventJump {
                program_event: event.clone(),
            },
        )?)?)
    }

    fn callstack_jump(&mut self, depth: usize) -> Result<(), Box<dyn Error>> {
        self.ensure_active_stable()?;
        self.stable
            .dispatch_replay_query(ReplayQuery::CallstackJump { depth })?;
        Ok(())
    }

    fn current_step_id(&mut self) -> StepId {
        // cache location or step_id and return
        // OR always load from worker
        // TODO: return result or do something else or cache ?
        //
        // A failure to reach the worker or to load its location is reported
        // as NO_STEP_ID, not a panic. This runs inside request handlers on
        // the replay-server's `stable` thread: a panic there killed the
        // thread, so the request being handled was never answered and every
        // later one queued behind it (the cached-session reset of an rr
        // replay that had run on to `_exit` hung each next navigation this
        // way). With NO_STEP_ID the handler goes on to `complete_move`,
        // whose location load fails with the worker's error, and the request
        // is answered with it.
        let location = self.ensure_active_stable().and_then(|_| self.load_location_directly());
        match location {
            Ok(location) => StepId(location.rr_ticks.0),
            Err(e) => {
                error!("current_step_id: can't load the worker's location: {e:?}");
                // hard to change all callsites to handle result for now
                //   but not sure if NO_STEP_ID is much better: however this is only for rr cases
                //   so we *should* try to not directly index into db.steps with it even if not NO_STEP_ID?
                error!("  for now returning NO_STEP_ID");
                StepId(NO_STEP_ID)
            }
        }
    }

    fn tracepoint_jump(&mut self, event: &ProgramEvent) -> Result<(), Box<dyn Error>> {
        self.ensure_active_stable()?;
        self.stable
            .dispatch_replay_query(ReplayQuery::TracepointJump { event: event.clone() })?;
        Ok(())
    }

    fn evaluate_call_expression(
        &mut self,
        call_expression: &str,
        _lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let request = TtdTracepointEvalRequest {
            mode: TtdTracepointEvalMode::EmulatedFunction,
            expression: None,
            function_call: Some(TtdTracepointFunctionCallRequest {
                target_expression: String::new(),
                call_expression: Some(call_expression.to_string()),
                signature: None,
                arguments: vec![],
                return_address: None,
            }),
        };

        let response_json = self
            .stable
            .dispatch_replay_query(ReplayQuery::TtdTracepointEvaluate { request })?;
        let response: TtdTracepointEvalResponseEnvelope = serde_json::from_str(&response_json)?;

        if let Some(diag) = response.diagnostic {
            return Err(format!(
                "tracepoint call evaluation failed: {}{}",
                diag.message,
                diag.detail
                    .as_ref()
                    .map(|detail| format!(" ({detail})"))
                    .unwrap_or_default()
            )
            .into());
        }

        if let Some(value) = tracepoint_response_value(&response) {
            return Ok(value);
        }

        Err("tracepoint call evaluation did not return a value".into())
    }

    fn recording_head(&mut self) -> Result<u64, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let response = self.stable.dispatch_replay_query(ReplayQuery::GetRecordingHead)?;
        parse_recording_head_response(&response)
    }

    fn restore_at(
        &mut self,
        geid: u64,
        tid: Option<u32>,
        tick: Option<u64>,
        phase: Option<String>,
    ) -> Result<bool, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let response = self
            .stable
            .dispatch_replay_query(ReplayQuery::RestoreAt { geid, tid, tick, phase })?;
        parse_bool_or_status_response(&response)
    }

    fn seek_to_geid(&mut self, geid: u64) -> Result<bool, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let response = self.stable.dispatch_replay_query(ReplayQuery::SeekToGeid { geid })?;
        parse_bool_or_status_response(&response)
    }

    fn worker_death(&self) -> Option<String> {
        self.stable.last_death().map(ToString::to_string)
    }

    fn serves_geid_positions(&self) -> bool {
        true
    }

    /// Forward `GetProcessInfo` to the replay worker.
    ///
    /// The native-backend worker either shells out to `rr ps` (for RR traces)
    /// or reads the recorded process table (for in-process MCR). On any
    /// failure we fall back to a synthetic single-process list so the DAP
    /// `threads` request still returns a non-empty array.
    fn list_processes(&mut self) -> Result<Vec<crate::task::ProcessInfo>, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let response = self.stable.dispatch_replay_query(ReplayQuery::GetProcessInfo)?;
        let processes: Vec<crate::task::ProcessInfo> =
            serde_json::from_str(&response).map_err(|e| -> Box<dyn Error> {
                format!("GetProcessInfo: failed to parse worker response: {e}; payload: {response}").into()
            })?;
        if processes.is_empty() {
            // Worker returned `[]` (rr ps unavailable or recording metadata
            // missing). Fall back to one synthetic process so the DAP layer
            // still surfaces at least one thread to the client.
            return Ok(vec![crate::task::ProcessInfo {
                pid: 0,
                ppid: 0,
                exit_code: None,
                command: "main".to_string(),
                replayed: true,
            }]);
        }
        Ok(processes)
    }

    fn as_any_mut(&mut self) -> &mut dyn std::any::Any {
        self
    }

    fn omniscient_db(&self) -> Option<&dyn crate::omniscient_db::OmniscientDb> {
        Some(&self.materialization_cache)
    }
}

impl Recreator for RecreatorReplaySession {
    fn re_execute_and_materialize(
        &mut self,
        tick_lo: u64,
        tick_hi: u64,
    ) -> Result<MaterializedInterval, Box<dyn Error>> {
        self.ensure_active_stable()?;
        let response = self
            .stable
            .dispatch_replay_query(ReplayQuery::MaterializeInterval { tick_lo, tick_hi })?;
        materialized_interval_from_worker_response(tick_lo, tick_hi, &response)
    }
}

impl Recreator for ReplayWorker {
    fn re_execute_and_materialize(
        &mut self,
        tick_lo: u64,
        tick_hi: u64,
    ) -> Result<MaterializedInterval, Box<dyn Error>> {
        if !self.active {
            return Err("replay worker is not active".into());
        }
        let response = self.dispatch_replay_query(ReplayQuery::MaterializeInterval { tick_lo, tick_hi })?;
        materialized_interval_from_worker_response(tick_lo, tick_hi, &response)
    }
}

fn materialized_interval_from_worker_response(
    expected_lo: u64,
    expected_hi: u64,
    response: &str,
) -> Result<MaterializedInterval, Box<dyn Error>> {
    let envelope: MaterializeIntervalResponse = serde_json::from_str(response)?;
    if envelope.tick_lo != expected_lo || envelope.tick_hi != expected_hi {
        return Err(format!(
            "MaterializeInterval response interval mismatch: requested [{expected_lo}, {expected_hi}), got [{}, {})",
            envelope.tick_lo, envelope.tick_hi
        )
        .into());
    }
    if envelope.format != "WLOG" {
        return Err(format!("MaterializeInterval unsupported memwrites format '{}'", envelope.format).into());
    }

    let image = BASE64_STANDARD
        .decode(envelope.memwrites_base64.as_bytes())
        .map_err(|e| format!("MaterializeInterval memwrites_base64 decode failed: {e}"))?;
    let writes = decode_memwrites(&image)
        .map_err(|e| format!("MaterializeInterval memwrites.tc decode failed: {e}"))?
        .into_iter()
        .filter(|(_, write)| write.tick >= expected_lo && write.tick < expected_hi)
        .collect();
    let line_hits = match envelope.linehits_base64 {
        Some(linehits_base64) => {
            let image = BASE64_STANDARD
                .decode(linehits_base64.as_bytes())
                .map_err(|e| format!("MaterializeInterval linehits_base64 decode failed: {e}"))?;
            decode_linehits(&image)
                .map_err(|e| format!("MaterializeInterval linehits.tc decode failed: {e}"))?
                .into_iter()
                .flat_map(|(file_id, line, ticks)| {
                    // The LOCATION travels; the cache turns it into an address
                    // in its own space when it ingests it, so nothing outside
                    // that space builds a `linehits.tc` key.
                    ticks
                        .into_iter()
                        .filter(move |tick| *tick >= expected_lo && *tick < expected_hi)
                        .map(move |tick| {
                            (
                                (file_id, line),
                                crate::ctfs_trace_reader::interval_tagged_map::LineHitEntry { tick },
                            )
                        })
                })
                .collect()
        }
        None => Vec::new(),
    };
    Ok(MaterializedInterval { writes, line_hits })
}

fn parse_recording_head_response(response: &str) -> Result<u64, Box<dyn Error>> {
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(response) {
        for key in ["rrTicks", "recordingHead", "head", "geid"] {
            if let Some(head) = value.get(key).and_then(|v| v.as_u64()) {
                return Ok(head);
            }
        }
        if let Some(text) = value.as_str()
            && let Some(head) = parse_geid_text(text)
        {
            return Ok(head);
        }
    }

    if let Some(head) = parse_geid_text(response) {
        return Ok(head);
    }

    Err(format!("GetRecordingHead: could not parse worker response: {response}").into())
}

fn parse_bool_or_status_response(response: &str) -> Result<bool, Box<dyn Error>> {
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(response) {
        if let Some(b) = value.as_bool() {
            return Ok(b);
        }
        if let Some(status) = value.get("status").and_then(|v| v.as_str()) {
            return Ok(status == "ok" || status == "stopped");
        }
        if value.get("error").is_some() {
            return Ok(false);
        }
    }

    let trimmed = response.trim();
    Ok(trimmed == "true"
        || trimmed.starts_with("T05")
        || trimmed.starts_with("T0")
        || trimmed.contains("\"status\":\"ok\""))
}

fn parse_geid_text(text: &str) -> Option<u64> {
    let marker = "geid:";
    let start = text.find(marker)? + marker.len();
    let digits: String = text[start..].chars().take_while(|ch| ch.is_ascii_digit()).collect();
    digits.parse().ok()
}

fn tracepoint_response_value(response: &TtdTracepointEvalResponseEnvelope) -> Option<ValueRecordWithType> {
    response
        .value
        .clone()
        .or_else(|| response.return_value.clone())
        .or_else(|| tracepoint_return_value_from_class(response))
}

fn tracepoint_return_value_from_class(response: &TtdTracepointEvalResponseEnvelope) -> Option<ValueRecordWithType> {
    let raw = response.return_value_u64?;
    let class = response.return_value_class.unwrap_or(TtdTracepointValueClass::U64);

    let (kind, lang_type) = match class {
        TtdTracepointValueClass::Void => return None,
        TtdTracepointValueClass::Bool => (TypeKind::Bool, "bool"),
        TtdTracepointValueClass::I64 => (TypeKind::Int, "i64"),
        TtdTracepointValueClass::U64 => (TypeKind::Int, "u64"),
        TtdTracepointValueClass::Pointer => (TypeKind::Raw, "pointer"),
    };

    let typ = TypeRecord {
        kind,
        lang_type: lang_type.to_string(),
        specific_info: TypeSpecificInfo::None,
    };

    Some(match class {
        TtdTracepointValueClass::Void => return None,
        TtdTracepointValueClass::Bool => ValueRecordWithType::Bool { b: raw != 0, typ },
        TtdTracepointValueClass::I64 => {
            let signed = i64::from_ne_bytes(raw.to_ne_bytes());
            ValueRecordWithType::Int { i: signed, typ }
        }
        TtdTracepointValueClass::U64 => ValueRecordWithType::Int { i: raw as i64, typ },
        TtdTracepointValueClass::Pointer => ValueRecordWithType::Raw {
            r: format!("0x{raw:016x}"),
            typ,
        },
    })
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests {
    use super::*;
    use codetracer_trace_types::{TypeKind, TypeRecord, TypeSpecificInfo};

    /// A worker whose work runs in a process it traces but is not the parent
    /// of (rr's reparented checkpoint fork, `worker_tree_cpu_ticks`) is seen
    /// working. The "worker" here is a python tracer that, as rr does, keeps a
    /// process whose parent has gone: an intermediate starts a busy loop in a
    /// session of its own, the tracer seizes it, and the intermediate exits.
    /// The tracer itself only waits, so all the CPU is the orphan's.
    ///
    /// CONTROL: without the traced processes the orphan is not part of the
    /// worker, and the worker reads as idle (asserted below on the parentage
    /// walk alone).
    #[cfg(target_os = "linux")]
    #[test]
    fn a_worker_is_working_while_a_process_it_traces_runs_elsewhere() {
        const TRACER: &str = r#"
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
r, w = os.pipe(); gr, gw = os.pipe()
mid = os.fork()
if mid == 0:
    orphan = os.fork()
    if orphan == 0:
        os.setsid()
        while True:
            pass
    os.write(w, f"{orphan}\n".encode()); os.read(gr, 1); os._exit(0)
orphan = int(os.read(r, 64).decode())
if libc.ptrace(0x4206, orphan, None, None) != 0:
    sys.exit("PTRACE_SEIZE failed: errno %d" % ctypes.get_errno())
print(orphan, flush=True)
os.write(gw, b"x"); os.waitpid(mid, 0)
while True:
    try:
        _, st = os.waitpid(orphan, 0x40000000)
    except ChildProcessError:
        break
    if os.WIFEXITED(st) or os.WIFSIGNALED(st):
        break
    libc.ptrace(7, orphan, None, os.WSTOPSIG(st) if os.WIFSTOPPED(st) else 0)
"#;
        let Ok(mut tracer) = std::process::Command::new("python3")
            .arg("-c")
            .arg(TRACER)
            .stdout(std::process::Stdio::piped())
            .spawn()
        else {
            panic!("python3 is required (the codetracer dev shell has it)");
        };
        let mut first = String::new();
        std::io::BufRead::read_line(&mut std::io::BufReader::new(tracer.stdout.take().unwrap()), &mut first).unwrap();
        let orphan: u32 = first.trim().parse().unwrap_or_else(|_| panic!("tracer said {first:?}"));
        let cleanup = |tracer: &mut std::process::Child| {
            unsafe { libc::kill(orphan as i32, libc::SIGKILL) };
            let _ = tracer.kill();
            let _ = tracer.wait();
        };

        let tree = worker_tree_cpu_ticks(tracer.id()).unwrap();
        let mut progress = WorkerProgress::deferred(Some(tracer.id()));
        progress.begin();
        std::thread::sleep(Duration::from_millis(500));
        let working = progress.still_working(Duration::from_secs(11));

        // The control: the parentage walk alone (no tracer map) does not
        // reach the orphan, so its CPU is not the worker's.
        let only_children: Vec<u32> = std::fs::read_dir(format!("/proc/{}/task", tracer.id()))
            .unwrap()
            .flatten()
            .filter_map(|task| std::fs::read_to_string(task.path().join("children")).ok())
            .flat_map(|children| {
                children
                    .split_whitespace()
                    .filter_map(|c| c.parse::<u32>().ok())
                    .collect::<Vec<_>>()
            })
            .collect();
        cleanup(&mut tracer);

        assert!(
            !only_children.contains(&orphan),
            "the busy process must not be a child of the worker, or this tests nothing"
        );
        assert!(
            tree.contains_key(&orphan),
            "the traced orphan {orphan} is part of the worker: {tree:?}"
        );
        assert!(working, "a worker whose traced process burns CPU is working");
    }

    /// A worker that is busy starting (here: a process burning CPU, whose
    /// "socket" appears only after three `base` periods) is waited for: the
    /// wait goes on while the worker works. The same wait with an idle worker
    /// gives up after one `base`, naming the idle worker.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_starting_worker_that_is_working_is_waited_for_past_the_startup_timeout() {
        let base = Duration::from_millis(400);
        let ready_at = Instant::now() + base * 3;

        let mut busy = std::process::Command::new("sh")
            .args(["-c", "while :; do :; done"])
            .spawn()
            .expect("sh");
        let mut progress = WorkerProgress::deferred(Some(busy.id()));
        let waited = Instant::now();
        let busy_result = wait_for_worker_socket(
            || (Instant::now() >= ready_at).then_some("connected"),
            || Ok(()),
            &mut progress,
            base,
        );
        let busy_waited = waited.elapsed();
        let _ = busy.kill();
        let _ = busy.wait();
        assert_eq!(busy_result, Ok("connected"), "a working worker is waited for");
        assert!(busy_waited >= base * 3, "it was waited for past base: {busy_waited:?}");

        let mut idle = std::process::Command::new("sleep").arg("30").spawn().expect("sleep");
        let mut progress = WorkerProgress::deferred(Some(idle.id()));
        let waited = Instant::now();
        let idle_result = wait_for_worker_socket(|| None::<&str>, || Ok(()), &mut progress, base);
        let idle_waited = waited.elapsed();
        let _ = idle.kill();
        let _ = idle.wait();
        let err = idle_result.expect_err("an idle worker is given up on");
        assert!(err.contains("with the worker idle"), "{err}");
        assert!(
            idle_waited < base * 3,
            "given up after one base, not more: {idle_waited:?}"
        );
    }

    /// The wait still ends at once on what `check` reports (a worker that
    /// exited, a superseded flow), whatever its progress.
    #[test]
    fn a_starting_worker_that_exited_ends_the_wait_with_its_error() {
        let mut progress = WorkerProgress::deferred(None);
        let result = wait_for_worker_socket(
            || None::<()>,
            || Err("worker process exited with exit status: 3 before creating socket".to_string()),
            &mut progress,
            Duration::from_secs(30),
        );
        assert_eq!(
            result,
            Err("worker process exited with exit status: 3 before creating socket".to_string())
        );
    }

    /// A stalled query's error says what each process of the worker was
    /// doing: here a sleeping child, by name and state.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_worker_tree_is_described_by_each_process_state() {
        let mut parent = std::process::Command::new("sh")
            .args(["-c", "sleep 30 & wait"])
            .spawn()
            .expect("sh");
        // Wait for both processes to be asleep, not merely present: right after
        // the fork and exec they are still Running (`R`) on a loaded host, and
        // the asserts below are about the sleeping states.
        let asleep = |described: &str| {
            described.starts_with(&format!("{} sh S ", parent.id()))
                && described.split(", ").any(|process| process.contains(" sleep S "))
        };
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        let mut described = describe_worker_tree(parent.id());
        while !asleep(&described) && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
            described = describe_worker_tree(parent.id());
        }
        for process in described.split(", ").filter(|process| process.contains(" sleep ")) {
            if let Some(child) = process.split(' ').next().and_then(|pid| pid.parse::<i32>().ok()) {
                unsafe { libc::kill(child, libc::SIGKILL) };
            }
        }
        let _ = parent.kill();
        let _ = parent.wait();
        assert!(described.starts_with(&format!("{} sh S ", parent.id())), "{described}");
        assert!(
            described.split(", ").any(|process| process.contains(" sleep S ")),
            "the sleeping child is named with its state: {described}"
        );
        assert_eq!(
            describe_worker_tree(parent.id()),
            format!("process {} is gone", parent.id())
        );
    }

    /// A process of the worker that ends between two looks (rr discarding an
    /// old session) does not hide the work the others did, and a worker
    /// whose processes all stood still is idle.
    #[test]
    fn a_process_that_ends_does_not_hide_progress() {
        let before: std::collections::HashMap<u32, u64> = [(1, 100), (2, 5000)].into_iter().collect();
        let moved: std::collections::HashMap<u32, u64> = [(1, 101)].into_iter().collect();
        assert!(
            used_cpu_since(&before, &moved),
            "pid 1 used CPU although the total fell from 5100 to 101"
        );
        let still: std::collections::HashMap<u32, u64> = [(1, 100)].into_iter().collect();
        assert!(!used_cpu_since(&before, &still), "nothing moved");
        let new_process: std::collections::HashMap<u32, u64> = [(1, 100), (3, 0)].into_iter().collect();
        assert!(used_cpu_since(&before, &new_process), "a new process is work");
    }

    #[test]
    fn call_search_filter_never_excludes_a_rust_regex_match() {
        let names = [
            "scale",
            "SCALE",
            "calculate_sum",
            "namespace::scale",
            "foo+bar",
            "17_scale",
            "λ_scale",
            "fooscale",
            "unrelated",
            "",
            "\0",
        ];
        for pattern in [
            "^scale$",
            "(?i:^scale$)",
            "^(?:scale|calculate_sum)$",
            r"foo\+bar",
            r"^\d+_scale$",
            ".*scale",
            "^λ.*",
            "(foo)?scale",
            r"\x00",
        ] {
            let original = regex::Regex::new(pattern).unwrap();
            let filter = call_search_name_filter(pattern).unwrap();
            let candidates = regex::Regex::new(&filter).unwrap();
            for name in names {
                assert!(
                    !original.is_match(name) || candidates.is_match(name),
                    "{pattern:?} matches {name:?}, but its candidate filter {filter:?} excludes it"
                );
            }
        }
        assert!(call_search_name_filter("[").is_err());
    }

    #[test]
    fn tracepoint_return_value_prefers_complex_payload() {
        let typ = TypeRecord {
            kind: TypeKind::Struct,
            lang_type: "Pair".to_string(),
            specific_info: TypeSpecificInfo::Struct { fields: vec![] },
        };
        let complex = ValueRecordWithType::Struct {
            field_values: vec![],
            typ: typ.clone(),
        };
        let response = TtdTracepointEvalResponseEnvelope {
            mode: TtdTracepointEvalMode::EmulatedFunction,
            replay_state_preserved: true,
            value: None,
            return_value: Some(complex.clone()),
            return_value_class: Some(TtdTracepointValueClass::U64),
            return_value_u64: Some(123),
            invocation: None,
            diagnostic: None,
        };

        let derived = tracepoint_response_value(&response).expect("value");
        assert_eq!(
            serde_json::to_string(&derived).unwrap(),
            serde_json::to_string(&complex).unwrap()
        );
    }

    #[test]
    fn tracepoint_return_value_bool() {
        let response = TtdTracepointEvalResponseEnvelope {
            mode: TtdTracepointEvalMode::EmulatedFunction,
            replay_state_preserved: true,
            value: None,
            return_value: None,
            return_value_class: Some(TtdTracepointValueClass::Bool),
            return_value_u64: Some(1),
            invocation: None,
            diagnostic: None,
        };

        let value = tracepoint_return_value_from_class(&response).expect("bool value");
        match value {
            ValueRecordWithType::Bool { b, .. } => assert!(b),
            other => panic!("unexpected value type: {other:?}"),
        }
    }

    #[test]
    fn tracepoint_return_value_i64() {
        let response = TtdTracepointEvalResponseEnvelope {
            mode: TtdTracepointEvalMode::EmulatedFunction,
            replay_state_preserved: true,
            value: None,
            return_value: None,
            return_value_class: Some(TtdTracepointValueClass::I64),
            return_value_u64: Some(u64::MAX),
            invocation: None,
            diagnostic: None,
        };

        let value = tracepoint_return_value_from_class(&response).expect("i64 value");
        match value {
            ValueRecordWithType::Int { i, .. } => assert_eq!(i, -1),
            other => panic!("unexpected value type: {other:?}"),
        }
    }

    #[test]
    fn tracepoint_return_value_pointer() {
        let response = TtdTracepointEvalResponseEnvelope {
            mode: TtdTracepointEvalMode::EmulatedFunction,
            replay_state_preserved: true,
            value: None,
            return_value: None,
            return_value_class: Some(TtdTracepointValueClass::Pointer),
            return_value_u64: Some(0x1234),
            invocation: None,
            diagnostic: None,
        };

        let value = tracepoint_return_value_from_class(&response).expect("pointer value");
        match value {
            ValueRecordWithType::Raw { r, .. } => assert_eq!(r, "0x0000000000001234"),
            other => panic!("unexpected value type: {other:?}"),
        }
    }

    fn memwrite(tick: u64, new_value: u64) -> crate::ctfs_trace_reader::interval_tagged_map::MemWriteEntry {
        crate::ctfs_trace_reader::interval_tagged_map::MemWriteEntry {
            tick,
            pc: 0xCAFE,
            size: 8,
            old_value: 0,
            new_value,
        }
    }

    #[test]
    fn materialize_interval_response_decodes_wlog_and_clips_to_requested_range() {
        let image = crate::ctfs_trace_reader::server_prep_encoding::encode_memwrites(
            &crate::ctfs_trace_reader::server_prep_encoding::CollapsedMemwrites {
                per_address: vec![(
                    0x4000,
                    vec![memwrite(9, 1), memwrite(10, 2), memwrite(19, 3), memwrite(20, 4)],
                )],
            },
        );
        let response = MaterializeIntervalResponse {
            tick_lo: 10,
            tick_hi: 20,
            format: "WLOG".to_string(),
            memwrites_base64: BASE64_STANDARD.encode(image),
            linehits_base64: None,
        };

        let materialized =
            materialized_interval_from_worker_response(10, 20, &serde_json::to_string(&response).unwrap()).unwrap();

        assert_eq!(materialized.writes.len(), 2);
        assert_eq!(materialized.writes[0].0, 0x4000);
        assert_eq!(materialized.writes[0].1, memwrite(10, 2));
        assert_eq!(materialized.writes[1].1, memwrite(19, 3));
    }

    #[test]
    fn test_db_backend_decodes_rr_memwrite_response_exactly() {
        let inside_first = crate::ctfs_trace_reader::interval_tagged_map::MemWriteEntry {
            tick: 200,
            pc: 0x401120,
            size: 8,
            old_value: 0x0102_0304_0506_0708,
            new_value: 0x1122_3344,
        };
        let inside_second = crate::ctfs_trace_reader::interval_tagged_map::MemWriteEntry {
            tick: 201,
            pc: 0x40112B,
            size: 8,
            old_value: 0x1122_3344,
            new_value: 0x1122_3355,
        };
        let before = crate::ctfs_trace_reader::interval_tagged_map::MemWriteEntry {
            tick: 199,
            pc: 0x401110,
            size: 8,
            old_value: 0,
            new_value: 1,
        };
        let after = crate::ctfs_trace_reader::interval_tagged_map::MemWriteEntry {
            tick: 202,
            pc: 0x401133,
            size: 8,
            old_value: 0x1122_3355,
            new_value: 0x1122_3366,
        };
        let image = crate::ctfs_trace_reader::server_prep_encoding::encode_memwrites(
            &crate::ctfs_trace_reader::server_prep_encoding::CollapsedMemwrites {
                per_address: vec![(0x404030, vec![before, inside_first, inside_second, after])],
            },
        );
        let response = MaterializeIntervalResponse {
            tick_lo: 200,
            tick_hi: 202,
            format: "WLOG".to_string(),
            memwrites_base64: BASE64_STANDARD.encode(image),
            linehits_base64: None,
        };

        let materialized =
            materialized_interval_from_worker_response(200, 202, &serde_json::to_string(&response).unwrap()).unwrap();

        assert_eq!(
            materialized.writes,
            vec![(0x404030, inside_first), (0x404030, inside_second)]
        );
        assert!(
            !materialized.writes.is_empty(),
            "RR memwrite response must not be accepted through an empty-success fallback"
        );
    }

    #[test]
    fn materialize_interval_response_decodes_linehits_and_clips_to_requested_range() {
        let memwrites_image = crate::ctfs_trace_reader::server_prep_encoding::encode_memwrites(
            &crate::ctfs_trace_reader::server_prep_encoding::CollapsedMemwrites { per_address: vec![] },
        );
        let linehits_image = crate::ctfs_trace_reader::server_prep_encoding::encode_linehits(
            &crate::ctfs_trace_reader::server_prep_encoding::CollapsedLinehits {
                per_line: vec![(7, 100, vec![9, 10, 19, 20])],
            },
        );
        let response = MaterializeIntervalResponse {
            tick_lo: 10,
            tick_hi: 20,
            format: "WLOG".to_string(),
            memwrites_base64: BASE64_STANDARD.encode(memwrites_image),
            linehits_base64: Some(BASE64_STANDARD.encode(linehits_image)),
        };

        let materialized =
            materialized_interval_from_worker_response(10, 20, &serde_json::to_string(&response).unwrap()).unwrap();

        assert_eq!(
            materialized.line_hits,
            vec![
                (
                    (7, 100),
                    crate::ctfs_trace_reader::interval_tagged_map::LineHitEntry { tick: 10 }
                ),
                (
                    (7, 100),
                    crate::ctfs_trace_reader::interval_tagged_map::LineHitEntry { tick: 19 }
                ),
            ]
        );
    }

    #[test]
    fn test_db_backend_decodes_rr_linehit_response_exactly() {
        let inside_write = crate::ctfs_trace_reader::interval_tagged_map::MemWriteEntry {
            tick: 301,
            pc: 0x40112B,
            size: 8,
            old_value: 0x1122_3344,
            new_value: 0x1122_3355,
        };
        let memwrites_image = crate::ctfs_trace_reader::server_prep_encoding::encode_memwrites(
            &crate::ctfs_trace_reader::server_prep_encoding::CollapsedMemwrites {
                per_address: vec![(0x404030, vec![inside_write])],
            },
        );
        let linehits_image = crate::ctfs_trace_reader::server_prep_encoding::encode_linehits(
            &crate::ctfs_trace_reader::server_prep_encoding::CollapsedLinehits {
                per_line: vec![(11, 71, vec![299, 300]), (11, 72, vec![301, 302])],
            },
        );
        let response = MaterializeIntervalResponse {
            tick_lo: 300,
            tick_hi: 302,
            format: "WLOG".to_string(),
            memwrites_base64: BASE64_STANDARD.encode(memwrites_image),
            linehits_base64: Some(BASE64_STANDARD.encode(linehits_image)),
        };

        let materialized =
            materialized_interval_from_worker_response(300, 302, &serde_json::to_string(&response).unwrap()).unwrap();

        assert_eq!(materialized.writes, vec![(0x404030, inside_write)]);
        assert_eq!(
            materialized.line_hits,
            vec![
                (
                    (11, 71),
                    crate::ctfs_trace_reader::interval_tagged_map::LineHitEntry { tick: 300 },
                ),
                (
                    (11, 72),
                    crate::ctfs_trace_reader::interval_tagged_map::LineHitEntry { tick: 301 },
                ),
            ]
        );
        assert!(
            !materialized.line_hits.is_empty(),
            "RR linehit response must not be accepted through an empty-success fallback"
        );
    }

    #[test]
    fn materialize_interval_response_rejects_interval_mismatch() {
        let image = crate::ctfs_trace_reader::server_prep_encoding::encode_memwrites(
            &crate::ctfs_trace_reader::server_prep_encoding::CollapsedMemwrites { per_address: vec![] },
        );
        let response = MaterializeIntervalResponse {
            tick_lo: 11,
            tick_hi: 20,
            format: "WLOG".to_string(),
            memwrites_base64: BASE64_STANDARD.encode(image),
            linehits_base64: None,
        };

        let err = materialized_interval_from_worker_response(10, 20, &serde_json::to_string(&response).unwrap())
            .unwrap_err()
            .to_string();
        assert!(err.contains("interval mismatch"));
    }

    #[cfg(unix)]
    #[test]
    fn recreator_session_dispatches_materialize_interval_to_worker_boundary() {
        use std::io::{BufRead, Write};
        use std::os::unix::net::UnixStream;

        let image = crate::ctfs_trace_reader::server_prep_encoding::encode_memwrites(
            &crate::ctfs_trace_reader::server_prep_encoding::CollapsedMemwrites {
                per_address: vec![(0x5000, vec![memwrite(12, 99)])],
            },
        );
        let linehits_image = crate::ctfs_trace_reader::server_prep_encoding::encode_linehits(
            &crate::ctfs_trace_reader::server_prep_encoding::CollapsedLinehits {
                per_line: vec![(2, 30, vec![12])],
            },
        );
        let response = MaterializeIntervalResponse {
            tick_lo: 10,
            tick_hi: 20,
            format: "WLOG".to_string(),
            memwrites_base64: BASE64_STANDARD.encode(image),
            linehits_base64: Some(BASE64_STANDARD.encode(linehits_image)),
        };
        let response_json = serde_json::to_string(&response).unwrap();

        let (client, mut server) = UnixStream::pair().unwrap();
        let worker = std::thread::spawn(move || {
            let mut line = String::new();
            {
                let mut reader = std::io::BufReader::new(&mut server);
                reader.read_line(&mut line).unwrap();
            }
            assert_eq!(
                line.trim(),
                r#"{"kind":"MaterializeInterval","tick_lo":10,"tick_hi":20}"#
            );
            server.write_all(format!("{response_json}\n").as_bytes()).unwrap();
        });

        let mut session = RecreatorReplaySession {
            instruction_stepping: None,
            stable: ReplayWorker {
                name: "materialize-test".to_string(),
                index: 0,
                active: true,
                recreator_exe: PathBuf::new(),
                rr_trace_folder: PathBuf::new(),
                live_program: None,
                live_program_args: vec![],
                live_cwd: None,
                live_recording_dir: None,
                run_id: "test-run".to_string(),
                runtime_dir: PathBuf::new(),
                recording_id: "test-recording".to_string(),
                process: None,
                stream: Some(client),
                live_pid: Default::default(),
                waits_on_busy_motions: false,
                last_death: None,
                cancel: None,
                motion_interrupt: None,
            },
            recreator_exe: PathBuf::new(),
            rr_trace_folder: PathBuf::new(),
            name: "materialize-test".to_string(),
            index: 0,
            last_c_location: None,
            materialization_cache: MaterializationCache::new(),
            materialization_cache_ctfs_path: None,
            respawn_after_worker_death: true,
            origin_continuations: std::collections::VecDeque::new(),
        };

        let materialized = session.re_execute_and_materialize(10, 20).unwrap();
        worker.join().unwrap();

        assert_eq!(materialized.writes, vec![(0x5000, memwrite(12, 99))]);
        assert_eq!(
            materialized.line_hits,
            vec![(
                (2, 30),
                crate::ctfs_trace_reader::interval_tagged_map::LineHitEntry { tick: 12 },
            )]
        );
    }

    #[cfg(unix)]
    #[test]
    fn recreator_session_live_gate_uses_worker_boundary_and_cache() {
        use crate::replay::ReplaySession;
        use std::io::{BufRead, Write};
        use std::os::unix::net::UnixStream;

        let image = crate::ctfs_trace_reader::server_prep_encoding::encode_memwrites(
            &crate::ctfs_trace_reader::server_prep_encoding::CollapsedMemwrites {
                per_address: vec![(0x6000, vec![memwrite(12, 77)])],
            },
        );
        let response = MaterializeIntervalResponse {
            tick_lo: 0,
            tick_hi: 20,
            format: "WLOG".to_string(),
            memwrites_base64: BASE64_STANDARD.encode(image),
            linehits_base64: None,
        };
        let response_json = serde_json::to_string(&response).unwrap();

        let (client, mut server) = UnixStream::pair().unwrap();
        let worker = std::thread::spawn(move || {
            let mut line = String::new();
            {
                let mut reader = std::io::BufReader::new(&mut server);
                reader.read_line(&mut line).unwrap();
            }
            assert_eq!(
                line.trim(),
                r#"{"kind":"MaterializeInterval","tick_lo":0,"tick_hi":20}"#
            );
            server.write_all(format!("{response_json}\n").as_bytes()).unwrap();
        });

        let mut session = RecreatorReplaySession {
            instruction_stepping: None,
            stable: ReplayWorker {
                name: "live-gate-test".to_string(),
                index: 0,
                active: true,
                recreator_exe: PathBuf::new(),
                rr_trace_folder: PathBuf::new(),
                live_program: None,
                live_program_args: vec![],
                live_cwd: None,
                live_recording_dir: None,
                run_id: "test-run".to_string(),
                runtime_dir: PathBuf::new(),
                recording_id: "test-recording".to_string(),
                process: None,
                stream: Some(client),
                live_pid: Default::default(),
                waits_on_busy_motions: false,
                last_death: None,
                cancel: None,
                motion_interrupt: None,
            },
            recreator_exe: PathBuf::new(),
            rr_trace_folder: PathBuf::new(),
            name: "live-gate-test".to_string(),
            index: 0,
            last_c_location: None,
            materialization_cache: MaterializationCache::new(),
            materialization_cache_ctfs_path: None,
            respawn_after_worker_death: true,
            origin_continuations: std::collections::VecDeque::new(),
        };

        assert_eq!(
            session.ensure_materialized_for_live_query(0, 20).unwrap(),
            EnsureOutcome::CacheMiss
        );
        assert_eq!(
            session.ensure_materialized_for_live_query(0, 20).unwrap(),
            EnsureOutcome::CacheHit,
            "covered interval is served without sending a second worker query"
        );
        worker.join().unwrap();

        let db = session.omniscient_db().expect("session exposes live cache");
        assert!(db.is_present());
        assert_eq!(db.last_write_before(0x6000, 8, 13).unwrap().new_value, 77);
    }

    /// A `ReplayWorker` whose "process" is a real `sh` holding the other end of
    /// a real socket as its stdin: it reads one query line and then runs
    /// `then` (for example `kill -KILL $$`).
    ///
    /// Not a mock of `ct-native-replay`: what these tests exercise is how the
    /// session observes a worker going away — EOF on a real socket and a real
    /// exit status from `waitpid` — and both are the kernel's, whatever the
    /// process was. Making a real `ct-native-replay` die on cue would need a
    /// crashing replay, which is what the end-to-end
    /// `rust_flow_integration` test covers.
    #[cfg(unix)]
    fn worker_that_reads_one_query_then(then: &str, name: &str) -> ReplayWorker {
        use std::os::fd::OwnedFd;
        let (client, server) = UnixStream::pair().unwrap();
        // Bounded, so a regression that stops seeing EOF fails instead of hanging.
        client.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
        let child = Command::new("sh")
            .arg("-c")
            .arg(format!("read -r query; {then}"))
            .stdin(Stdio::from(OwnedFd::from(server)))
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        let mut worker = ReplayWorker::new(
            name,
            1,
            Path::new("/nonexistent/ct-native-replay"),
            Path::new("/nonexistent/trace"),
        );
        worker.process = Some(child);
        worker.stream = Some(client);
        worker.active = true;
        worker
    }

    #[cfg(unix)]
    fn expect_death<'a>(err: &'a (dyn Error + 'static)) -> &'a ReplayWorkerDied {
        err.downcast_ref::<ReplayWorkerDied>()
            .unwrap_or_else(|| panic!("expected a ReplayWorkerDied, got: {err}"))
    }

    /// A flow superseded while its worker is busy with a query does not wait
    /// for the answer (up to the read timeout, which a step over a large call
    /// of an MCR recording reaches): the query returns at once naming the
    /// superseding request, the worker is killed and reaped, and no later
    /// query starts a new one (`flow_supersession`).
    #[cfg(unix)]
    /// A call search replays the whole recording, so its worker is waited on
    /// while it works, whichever worker runs it; a plain read is not.
    #[test]
    fn a_call_search_waits_on_its_busy_worker() {
        let query = |q: ReplayQuery| serde_json::to_string(&q).unwrap();
        let search = query(ReplayQuery::SearchCalls {
            pattern: "mean".into(),
            filter: "(mean)".into(),
            limit: 0,
        });
        assert!(waits_on_a_busy_worker("stable", &search));
        assert!(waits_on_a_busy_worker("flow", &search));
        assert!(!waits_on_a_busy_worker("stable", &query(ReplayQuery::LoadCallstack)));
    }

    #[test]
    fn a_superseded_flow_stops_its_busy_worker_at_once() {
        use crate::flow_supersession::FlowCancel;
        // `exec`: the busy "worker" is the process the session holds, so
        // killing it leaves nothing behind.
        let mut worker = worker_that_reads_one_query_then("exec sleep 60", "flow");
        let pid = worker.process.as_ref().unwrap().id();
        let cancel = FlowCancel::new();
        worker.set_flow_cancel(Some(cancel.clone()));
        let stream = worker.stream.as_ref().unwrap().try_clone().unwrap();
        worker.register_interrupt(&stream).unwrap();

        let canceller = {
            let cancel = cancel.clone();
            thread::spawn(move || {
                thread::sleep(Duration::from_millis(300));
                cancel.supersede(42)
            })
        };
        let started = Instant::now();
        let err = worker
            .dispatch_replay_query(ReplayQuery::Step {
                action: Action::Next,
                forward: true,
            })
            .expect_err("a superseded flow's query is not answered");
        let waited = started.elapsed();
        assert!(canceller.join().unwrap(), "the cancel took effect");
        assert!(
            err.to_string().contains("superseded by ct/load-flow request 42"),
            "the error names the superseding request: {err}"
        );
        // The helper's own read timeout is 30 s and the "worker" sleeps 60 s:
        // only the interrupt ends the wait this early.
        assert!(waited < Duration::from_secs(10), "the query returned after {waited:?}");
        assert!(worker.process.is_none() && !worker.active, "the worker is stopped");
        // Reaped, not left as a zombie or running: its pid is gone.
        assert!(
            !Path::new(&format!("/proc/{pid}")).exists(),
            "the worker process {pid} is still there"
        );
        // And nothing starts again for this flow.
        let again = worker.start().expect_err("a superseded flow starts no worker");
        assert!(again.to_string().contains("superseded"), "{again}");
    }

    /// A worker that dies with a query in flight is reported as a death that
    /// names it, the query and the signal — not as an anonymous "disconnected",
    /// which is what let a SIGSEGV in the `flow` worker pass for an empty flow.
    #[cfg(unix)]
    #[test]
    fn a_worker_killed_mid_query_is_reported_as_a_death_naming_it_and_the_signal() {
        let mut worker = worker_that_reads_one_query_then("kill -KILL $$", "flow");
        let pid = worker.process.as_ref().unwrap().id();

        let err = worker
            .dispatch_replay_query(ReplayQuery::RunToEntry)
            .expect_err("a worker that dies without answering cannot have answered");
        let death = expect_death(err.as_ref()).clone();

        assert_eq!(death.name, "flow");
        assert_eq!(death.index, 1);
        assert_eq!(death.pid, Some(pid));
        assert_eq!(death.query, "RunToEntry");
        assert!(
            death.exit.contains("SIGKILL"),
            "the exit must name the signal: {}",
            death.exit
        );
        let message = death.to_string();
        assert!(
            message.contains("the `flow` replay worker") && message.contains("died while answering RunToEntry"),
            "got: {message}"
        );
        assert!(!worker.active, "a dead worker must not be reported active");
        assert_eq!(worker.last_death(), Some(&death));
    }

    #[cfg(unix)]
    #[test]
    fn a_worker_that_exits_mid_query_is_reported_with_its_exit_status() {
        let mut worker = worker_that_reads_one_query_then("exit 3", "stable");
        let err = worker
            .dispatch_replay_query(ReplayQuery::LoadLocation)
            .expect_err("a worker that exits without answering cannot have answered");
        let death = expect_death(err.as_ref());
        assert_eq!(death.query, "LoadLocation");
        assert!(
            death.exit.contains("exit status: 3"),
            "the exit must carry the status: {}",
            death.exit
        );
    }

    /// The worker's own error is what a start failure shows the user, read
    /// back from the `Error: "…"` line a failing Rust `main` writes, among
    /// the worker's log lines.
    #[test]
    fn a_start_failure_shows_the_workers_own_error() {
        let stderr = "src/rr_engine.rs:253 2026-11-12T06:22:45.597 [INFO] - start rr replay\n\
                      Error: \"rr could not replay this recording: rr: Trace file `/t/version' not found.\"\n\
                      src/main_non_windows.inc.rs:695 2026-11-12T06:22:45.655 [ERROR] - replay error\n";
        let error = ReplayWorkerStartError {
            stop_reason: None,
            worker_error: worker_exit_error(stderr),
            detail: format!("worker exited; worker stderr: {stderr}"),
            worker_pid: 42,
        };
        assert_eq!(
            error.to_string(),
            "The replay could not start: rr could not replay this recording: rr: Trace file `/t/version' not found."
        );
        assert_eq!(worker_exit_error("no error line here\n"), None);
    }

    /// A session built `without_respawn_after_worker_death` answers every
    /// query after the death with that death, instead of starting a fresh
    /// worker at the beginning of the recording. The worker executable here
    /// does not exist, so a respawn attempt would fail with a start error
    /// rather than the death: the assertion distinguishes the two.
    #[cfg(unix)]
    #[test]
    fn a_session_without_respawn_keeps_reporting_its_workers_death() {
        let mut session = RecreatorReplaySession::new(
            "flow",
            1,
            RecreatorArgs {
                worker_exe: PathBuf::from("/nonexistent/ct-native-replay"),
                rr_trace_folder: PathBuf::from("/nonexistent/trace"),
                ..RecreatorArgs::default()
            },
        )
        .without_respawn_after_worker_death();
        session.stable = worker_that_reads_one_query_then("kill -KILL $$", "flow");

        let first = session.run_to_entry().expect_err("the worker died answering it");
        let first = expect_death(first.as_ref()).clone();
        let later = session
            .run_to_entry()
            .expect_err("a dead worker must not be silently replaced");
        assert_eq!(expect_death(later.as_ref()), &first);
        assert_eq!(session.worker_death(), Some(first.to_string()));
    }

    /// The arguments of `command`, as strings.
    #[cfg(unix)]
    fn args_of(command: &Command) -> Vec<String> {
        command.get_args().map(|a| a.to_string_lossy().into_owned()).collect()
    }

    /// Every route `start` spawns names this process as the worker's parent,
    /// so a worker db-backend dies before connecting to does not outlive it
    /// (codetracer-pm issue
    /// `2026-10-22-orphaned-mcr-replay-worker-waits-in-accept-after-its-replay-server-is-gone.md`).
    /// The command is inspected rather than run: what the worker does with
    /// the option is `ct-native-replay`'s and `ct-mcr`'s to test, and both
    /// do, against their real binaries.
    #[cfg(unix)]
    #[test]
    fn every_worker_route_is_started_with_this_process_as_its_parent_pid() {
        let own_pid = std::process::id().to_string();
        let expect_parent_pid = |args: &[String], route: &str| {
            let at = args
                .iter()
                .position(|a| a == "--parent-pid")
                .unwrap_or_else(|| panic!("{route}: no --parent-pid in {args:?}"));
            assert_eq!(args.get(at + 1), Some(&own_pid), "{route}: {args:?}");
        };

        let trace = ReplayWorker::new("stable", 0, Path::new("/x/ct-native-replay"), Path::new("/x/trace.ct"));
        let command = trace.worker_command(None);
        assert_eq!(command.get_program(), "/x/ct-native-replay");
        let args = args_of(&command);
        expect_parent_pid(&args, "trace");
        assert_eq!(args.first().map(String::as_str), Some("replay-worker"));
        assert_eq!(
            args.last().map(String::as_str),
            Some("/x/trace.ct"),
            "the trace stays last"
        );

        let mut live = ReplayWorker::new("stable", 1, Path::new("/x/ct-native-replay"), Path::new(""));
        live.live_program = Some(PathBuf::from("/x/program"));
        let args = args_of(&live.worker_command(None));
        expect_parent_pid(&args, "live");
        assert!(
            args.windows(2).any(|w| w == ["--live-program", "/x/program"]),
            "{args:?}"
        );

        // `ct-mcr replay-worker --coop-query` serves a socket, so it takes
        // `--parent-pid` too.
        let coop = CoopQueryArgs {
            exe: Some(PathBuf::from("/x/ct-mcr")),
            program: Some("/x/program".to_string()),
            func: Some("main".to_string()),
        };
        let command = trace.worker_command(Some(&coop));
        assert_eq!(command.get_program(), "/x/ct-mcr");
        let args = args_of(&command);
        expect_parent_pid(&args, "coop-query");
        assert!(args.iter().any(|a| a == "--coop-query"), "{args:?}");
        assert_eq!(
            args.last().map(String::as_str),
            Some("/x/trace.ct"),
            "the trace stays last"
        );
    }

    /// A session whose `stable` worker is a real `sh` on the other end of a
    /// real socket: it reads one query line, writes it to `query_log`, and
    /// answers `reply` on the same socket, then waits for the session to
    /// close it.
    ///
    /// A scripted worker, justified as `worker_that_reads_one_query_then` is:
    /// what these tests check is what the session sends for a call and what
    /// it does with the worker's answer, on the real wire protocol. The
    /// answers that matter are failures (a refused seek, a location the
    /// worker cannot load), and a real `ct-native-replay` gives them only
    /// from a broken replay; the end-to-end rr behaviour is covered by
    /// backend-manager's real-recording tests (`test_cli_trace_query_rr_goto_ticks`).
    #[cfg(unix)]
    fn session_with_worker_answering(reply: &str, query_log: &Path) -> RecreatorReplaySession {
        use std::os::fd::OwnedFd;
        let (client, server) = UnixStream::pair().unwrap();
        // Bounded, so a regression that stops answering fails instead of hanging.
        client.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
        let child = Command::new("sh")
            .arg("-c")
            .arg(r#"read -r query; printf '%s\n' "$query" > "$1"; printf '%s\n' "$2" >&0; read -r rest"#)
            .arg("sh")
            .arg(query_log)
            .arg(reply)
            .stdin(Stdio::from(OwnedFd::from(server)))
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        let mut session = RecreatorReplaySession::new(
            "stable",
            0,
            RecreatorArgs {
                worker_exe: PathBuf::from("/nonexistent/ct-native-replay"),
                rr_trace_folder: PathBuf::from("/nonexistent/trace"),
                ..RecreatorArgs::default()
            },
        )
        .without_respawn_after_worker_death();
        session.stable.process = Some(child);
        session.stable.stream = Some(client);
        session.stable.active = true;
        session
    }

    #[cfg(unix)]
    fn query_log_path(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("recreator-session-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("query.json")
    }

    /// `jump_to` (`ct/goto-ticks`) seeks the worker to the tick count it was
    /// given. It used to answer every jump with `RunToEntry`, which put the
    /// replay at the entry at best and, from a later point, at `_exit`.
    #[cfg(unix)]
    #[test]
    fn an_rr_jump_to_seeks_the_worker_to_the_given_ticks() {
        let log = query_log_path("jump-to");
        let mut session = session_with_worker_answering("true", &log);

        assert!(session.jump_to(StepId(46674)).expect("the worker answered the seek"));

        let sent: serde_json::Value =
            serde_json::from_str(std::fs::read_to_string(&log).unwrap().trim()).expect("one JSON query");
        assert_eq!(sent, serde_json::json!({"kind": "SeekToTicks", "ticks": 46674}));
    }

    /// A seek the worker refuses (rr answers `E01` for a tick count the
    /// recording never reaches) is an error, not a jump that went elsewhere.
    #[cfg(unix)]
    #[test]
    fn a_refused_rr_seek_is_an_error() {
        let log = query_log_path("refused-seek");
        let mut session = session_with_worker_answering(
            "error: run query error: \"rr refused to seek the replay to `t999999999`\"",
            &log,
        );

        let err = session
            .jump_to(StepId(999_999_999))
            .expect_err("a refused seek must not report success");
        assert!(err.to_string().contains("rr refused to seek"), "got: {err}");

        // The error is the seek's own refusal: the query the worker refused
        // was the seek, not a run-to-entry that failed in its place.
        let sent: serde_json::Value =
            serde_json::from_str(std::fs::read_to_string(&log).unwrap().trim()).expect("one JSON query");
        assert_eq!(sent, serde_json::json!({"kind": "SeekToTicks", "ticks": 999_999_999}));
    }

    /// A worker that cannot load its location makes `current_step_id` report
    /// NO_STEP_ID. It used to panic, which killed the replay-server thread
    /// serving the request, so that request and every later one went
    /// unanswered.
    #[cfg(unix)]
    #[test]
    fn current_step_id_reports_no_step_id_when_the_worker_cannot_load_its_location() {
        let log = query_log_path("step-id");
        let mut session = session_with_worker_answering(
            "error: run query error: \"can't parse rr `when-ticks`: can't parse response line\"",
            &log,
        );

        assert_eq!(session.current_step_id(), StepId(NO_STEP_ID));
    }

    /// A session whose `stable` worker is a thread of this test at the other end of a real
    /// socket pair, speaking the worker's line protocol: it reads each query line and writes
    /// back the line `answer` gives for it. It runs until the session closes its end (drop the
    /// session, then join), and returns the queries it read, in order.
    ///
    /// A thread, not a process: unlike `session_with_worker_answering`, nothing is spawned.
    /// What these tests check is what the session sends and what it does with the answers,
    /// on the real wire protocol (`dispatch_replay_query`).
    #[cfg(unix)]
    fn session_with_thread_worker(
        mut answer: impl FnMut(&serde_json::Value) -> String + Send + 'static,
    ) -> (RecreatorReplaySession, thread::JoinHandle<Vec<serde_json::Value>>) {
        let (client, server) = UnixStream::pair().unwrap();
        // Bounded, so a regression that waits for an answer the script never gives fails
        // instead of hanging.
        client.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
        let worker = thread::spawn(move || {
            let mut writer = server.try_clone().unwrap();
            let mut reader = BufReader::new(server);
            let mut queries = Vec::new();
            loop {
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap_or(0) == 0 {
                    // The session closed its end.
                    return queries;
                }
                let query: serde_json::Value = serde_json::from_str(line.trim()).unwrap();
                let reply = answer(&query);
                queries.push(query);
                writer.write_all(format!("{reply}\n").as_bytes()).unwrap();
            }
        });
        let mut session = RecreatorReplaySession::new(
            "stable",
            0,
            RecreatorArgs {
                worker_exe: PathBuf::from("/nonexistent/ct-native-replay"),
                rr_trace_folder: PathBuf::from("/nonexistent/trace"),
                ..RecreatorArgs::default()
            },
        )
        .without_respawn_after_worker_death();
        session.stable.stream = Some(client);
        session.stable.active = true;
        (session, worker)
    }

    /// [`session_with_thread_worker`] answering the queries with `answers`, one each, in order.
    /// A query past the last answer is refused.
    #[cfg(unix)]
    fn session_with_thread_worker_answering(
        answers: Vec<String>,
    ) -> (RecreatorReplaySession, thread::JoinHandle<Vec<serde_json::Value>>) {
        let mut answers = answers.into_iter();
        session_with_thread_worker(move |query| {
            answers
                .next()
                .unwrap_or_else(|| format!("error: the script has no answer for {query}"))
        })
    }

    /// The queries the thread worker of `session` read, once the session has let go of it.
    #[cfg(unix)]
    fn queries_sent_by(
        session: RecreatorReplaySession,
        worker: thread::JoinHandle<Vec<serde_json::Value>>,
    ) -> Vec<serde_json::Value> {
        drop(session);
        worker
            .join()
            .expect("the scripted worker runs until the session lets go of it")
    }

    /// A worker that refuses the `SupportsInstructionStepping` query (an older or cooperative
    /// worker) is not reported as supporting instruction stepping. Support is never guessed.
    /// CONTROL: a worker that answers `true` is reported as supporting it, so a session that
    /// never reports support cannot pass this test.
    #[cfg(unix)]
    #[test]
    fn a_worker_that_refuses_the_instruction_stepping_query_is_not_advertised_as_supporting_it() {
        let (mut session, worker) =
            session_with_thread_worker_answering(vec!["error: unknown query SupportsInstructionStepping".to_string()]);
        assert!(
            !session.supports_instruction_stepping(),
            "a refused query must not report instruction-stepping support"
        );
        assert_eq!(
            queries_sent_by(session, worker),
            vec![serde_json::json!({"kind": "SupportsInstructionStepping"})],
            "the session asked the worker"
        );

        let (mut session, worker) = session_with_thread_worker_answering(vec!["true".to_string()]);
        assert!(
            session.supports_instruction_stepping(),
            "a worker that says `true` is reported as supporting it"
        );
        queries_sent_by(session, worker);
    }

    /// A call the worker reports as failed (a `diagnostic`) is an error carrying the worker's
    /// message and detail. The tracepoint executor shows it as "Call expression failed". The
    /// raw return value the envelope also carries is not the call's result.
    #[cfg(unix)]
    #[test]
    fn a_call_expression_the_worker_reports_as_failed_is_an_error() {
        let reply = serde_json::to_string(&TtdTracepointEvalResponseEnvelope {
            mode: TtdTracepointEvalMode::EmulatedFunction,
            replay_state_preserved: true,
            value: None,
            return_value: None,
            return_value_class: Some(TtdTracepointValueClass::U64),
            return_value_u64: Some(7),
            invocation: None,
            diagnostic: Some(crate::query::TtdTracepointEvalDiagnostic {
                code: "call_faulted".to_string(),
                message: "the call faulted".to_string(),
                detail: Some("SIGSEGV at 0x0".to_string()),
            }),
        })
        .unwrap();
        let (mut session, worker) = session_with_thread_worker_answering(vec![reply]);

        let err = session
            .evaluate_call_expression("compute(3)", Lang::C)
            .expect_err("a call the worker reports as failed must not yield a value");
        assert_eq!(
            err.to_string(),
            "tracepoint call evaluation failed: the call faulted (SIGSEGV at 0x0)"
        );

        let queries = queries_sent_by(session, worker);
        assert_eq!(queries.len(), 1, "{queries:?}");
        assert_eq!(queries[0]["kind"], "TtdTracepointEvaluate");
        assert_eq!(queries[0]["request"]["mode"], "emulated_function");
        assert_eq!(queries[0]["request"]["function_call"]["call_expression"], "compute(3)");
    }

    /// The session returns the worker's process table unchanged. An empty table (`rr ps`
    /// unavailable, no recording metadata) becomes one synthetic `main` process, so the DAP
    /// `threads` request still names a thread.
    #[cfg(unix)]
    #[test]
    fn an_empty_process_table_becomes_one_synthetic_process_and_a_real_one_is_kept() {
        let recorded = vec![
            crate::task::ProcessInfo {
                pid: 4100,
                ppid: 0,
                exit_code: Some(0),
                command: "./fork_parent".to_string(),
                replayed: true,
            },
            crate::task::ProcessInfo {
                pid: 4101,
                ppid: 4100,
                exit_code: Some(0),
                command: "(forked without exec)".to_string(),
                replayed: false,
            },
        ];
        let (mut session, worker) =
            session_with_thread_worker_answering(vec!["[]".to_string(), serde_json::to_string(&recorded).unwrap()]);

        assert_eq!(
            session.list_processes().expect("an empty table is not an error"),
            vec![crate::task::ProcessInfo {
                pid: 0,
                ppid: 0,
                exit_code: None,
                command: "main".to_string(),
                replayed: true,
            }]
        );
        assert_eq!(session.list_processes().expect("the worker's table"), recorded);
        assert_eq!(
            queries_sent_by(session, worker),
            vec![serde_json::json!({"kind": "GetProcessInfo"}); 2]
        );
    }

    /// `recreator_origin::run_rr_origin_chain` for `c`, with `max_hops` on the request, on a
    /// thread worker scripted as the replay of the C `simple_trivial_chain` fixture
    /// (`tests/fixtures/origin/c/simple_trivial_chain`: `c = b`, `b = a`, `a = 10`), stopped
    /// where it prints `c`. Each reverse continue stops at the next earlier write, reported at
    /// the write's own line of the recorded `/main.c`, which is read from the fixture directory
    /// passed as the bundled-sources root. Returns the chain and every query the worker was
    /// sent, in order.
    ///
    /// The end-to-end rr behaviour is covered by `tests/origin_rr_dap_test.rs`.
    #[cfg(unix)]
    fn walk_scripted_origin_chain(max_hops: u32) -> (crate::task::OriginChain, Vec<serde_json::Value>) {
        let fixture_dir =
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/origin/c/simple_trivial_chain");
        let text = std::fs::read_to_string(fixture_dir.join("main.c")).unwrap();
        // The 1-based line that is exactly `statement`. Not a substring match: the fixture's
        // header comment repeats `int a = 10; int b = a; int c = b`.
        let line_of = |statement: &str| -> i64 {
            let index = text
                .lines()
                .position(|line| line.trim() == statement)
                .unwrap_or_else(|| panic!("the fixture has no line `{statement}`"));
            index as i64 + 1
        };
        // Where the replay stands after 0, 1, 2 and 3 reverse continues: the `printf` the chain
        // is asked at, then the writes of `c`, `b` and `a`.
        let stops: [i64; 4] = [
            line_of(r#"printf("%d\n", c);"#),
            line_of("int c = b;"),
            line_of("int b = a;"),
            line_of("int a = 10;"),
        ];
        let mut saved_marks = 0u32;
        let mut reverse_continues = 0usize;
        let (mut session, worker) =
            session_with_thread_worker(move |query| match query["kind"].as_str().unwrap_or_default() {
                "SaveReplayPosition" => {
                    saved_marks += 1;
                    serde_json::json!({ "checkpoint": saved_marks }).to_string()
                }
                "LoadLocationWithSourcemap" => serde_json::json!({
                    "location": { "path": "/main.c", "line": stops[reverse_continues] },
                    "cLocation": {}
                })
                .to_string(),
                "EvaluateWithAddress" => match query["expression"].as_str() {
                    Some("c") => r#"{"address":4096,"size":4}"#.to_string(),
                    Some("b") => r#"{"address":4100,"size":4}"#.to_string(),
                    Some("a") => r#"{"address":4104,"size":4}"#.to_string(),
                    other => format!("error: the script has no storage for {other:?}"),
                },
                "CurrentThread" | "AddWatchpoint" => "1".to_string(),
                "ReverseContinue" if reverse_continues + 1 < stops.len() => {
                    reverse_continues += 1;
                    r#"{"reason":"watchpoint","watchpointId":1}"#.to_string()
                }
                "ReverseContinue" => r#"{"reason":"recording-start"}"#.to_string(),
                "DeleteWatchpoints" | "DeleteWatchpoint" | "RestoreReplayPosition" | "ForgetReplayPosition" => {
                    "true".to_string()
                }
                other => format!("error: the script has no answer for {other}"),
            });

        let mut expr_loader = ExprLoader::new(crate::task::CoreTrace::default());
        let patterns = origin_classifier::PatternSet::built_in();
        let args = crate::task::CtOriginChainArguments {
            variable_name: "c".to_string(),
            // At the current stop, as the desktop asks. Its rrTicks is 0, so the walk does not
            // go through the materialization gate.
            step_id: -1,
            max_hops,
            ..crate::task::CtOriginChainArguments::default()
        };
        let budget = crate::task::OriginBudget {
            max_hops: crate::recreator_origin::RR_DEFAULT_MAX_HOPS,
            // Far above what the walk takes: these tests are not about the request's time limit.
            wall_clock_ms: 600_000,
            max_steps_scanned: crate::task::DEFAULT_ORIGIN_MAX_STEPS_SCANNED,
        };
        let chain = crate::recreator_origin::run_rr_origin_chain(
            &mut session,
            &args,
            &budget,
            &mut expr_loader,
            &patterns,
            Some(fixture_dir.as_path()),
        )
        .expect("the scripted worker answers every query of the walk");
        (chain, queries_sent_by(session, worker))
    }

    /// The walk follows `c <- b <- a = 10`, and afterwards the replay is back where the chain
    /// was asked (`recreator_origin::run_rr_origin_chain`): the point is remembered before
    /// anything moves the replay, and the walk's last query returns to it.
    #[cfg(unix)]
    #[test]
    fn an_rr_origin_walk_returns_the_replay_to_the_point_it_was_asked_at() {
        let (chain, queries) = walk_scripted_origin_chain(crate::task::DEFAULT_ORIGIN_MAX_HOPS);

        let hops: Vec<(crate::task::OriginKind, String)> = chain
            .hops
            .iter()
            .map(|hop| (hop.kind, hop.source_expr.clone()))
            .collect();
        assert_eq!(
            hops,
            vec![
                (crate::task::OriginKind::TrivialCopy, "b".to_string()),
                (crate::task::OriginKind::TrivialCopy, "a".to_string()),
                (crate::task::OriginKind::Literal, "10".to_string()),
            ],
            "the walk follows c <- b <- a = 10: {chain:?}"
        );
        assert_eq!(chain.terminator.kind, crate::task::TerminatorKind::Literal, "{chain:?}");
        assert_eq!(
            queries.first().map(|query| query["kind"].clone()),
            Some(serde_json::json!("SaveReplayPosition")),
            "the point is remembered before anything moves the replay: {queries:?}"
        );
        let last = queries.last().expect("the walk asked the worker");
        assert_eq!(
            last["kind"], "RestoreReplayPosition",
            "the walk's last query returns the replay to the queried point: {queries:?}"
        );
        assert_eq!(
            last["mark"],
            serde_json::json!({ "checkpoint": 1 }),
            "it returns to the mark it saved first: {queries:?}"
        );
    }

    /// `max_hops` bounds one request: a chain longer than the request's hop budget stops after
    /// exactly that many hops, cut off and continuable, and the walk does not look for a write
    /// past it.
    #[cfg(unix)]
    #[test]
    fn an_rr_origin_walk_stops_at_the_requests_hop_budget() {
        let (chain, queries) = walk_scripted_origin_chain(1);

        assert_eq!(
            chain
                .hops
                .iter()
                .map(|hop| hop.source_expr.as_str())
                .collect::<Vec<_>>(),
            vec!["b"],
            "a budget of one hop walks exactly one: {chain:?}"
        );
        assert!(chain.truncated, "a chain cut off by its hop budget says so: {chain:?}");
        assert_eq!(
            chain.terminator.kind,
            crate::task::TerminatorKind::OutOfBudget,
            "{chain:?}"
        );
        assert!(
            chain.continuation_token.is_some(),
            "a chain cut off by its hop budget can be continued: {chain:?}"
        );
        assert_eq!(
            queries
                .iter()
                .filter(|query| query["kind"] == "ReverseContinue")
                .count(),
            1,
            "the walk does not look for a write past its budget: {queries:?}"
        );
    }
}
