//! A replay worker is asked whether a DAP `pause` may interrupt its motions
//! (`SupportsMotionInterrupt`) only just before a motion a pause can stop,
//! once per worker process. A worker that answered yes is sent `SIGUSR1` once
//! when the pause comes; one that refused the question is never signalled;
//! one that dies while asked fails the motion with how it ended.
//!
//! The question used to be asked by `ReplayWorker::start` on every
//! connection. That put a query of the session's own in front of every
//! caller's first one, and its failure had no caller to go to: a worker that
//! died answering it, or was stopped for not answering in time, left `start`
//! returning Ok with no worker, and the next query failed with "the replay
//! worker is not connected" instead of how the worker ended
//! (`replay_worker_exit_test.rs`, `replay_worker_busy_query_test.rs`,
//! `replay_query_proc_sweep_test.rs` and `replay_query_test_budget_test.rs`
//! all went red). Their sessions run no move a pause can stop, so they must
//! see no question at all; this file pins the moves that can be stopped.
//!
//! The worker on the other end of the socket is this test, which records the
//! kind of every query it is sent and answers by kind. The spawned "worker"
//! process is a `/bin/sh` stub that stays alive and writes a line to a file
//! for each `SIGUSR1` it receives (justified: what is tested is the session's
//! half of the protocol, which needs a worker whose answers and signal
//! handling are scripted; `rr_pause_test.rs` drives the real worker end to
//! end, and needs rr). This file holds one test because a case's pause flag
//! is installed on the test's own thread; its cases run one after another.

#![cfg(unix)]

use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use db_backend::move_cancel;
use db_backend::paths::recreator_socket_path;
use db_backend::query::ReplayQuery;
use db_backend::recreator_session::ReplayWorker;
use db_backend::task::Action;

/// How the socket's other end answers `SupportsMotionInterrupt`.
#[derive(Clone, Copy, Debug)]
enum Answer {
    /// `true`: the worker interrupts a motion on `SIGUSR1`.
    Supported,
    /// An error line, as a worker that predates the query answers it.
    Refused,
    /// Nothing: the connection is held open, as by a worker that dies first.
    Never,
}

/// How long a held motion waits for the worker's `SIGUSR1` before it is
/// answered anyway (so a worker that is never signalled still answers).
const HOLD: Duration = Duration::from_secs(2);

/// How long the session may take to notice a worker that exited.
const PROMPTLY: Duration = Duration::from_secs(5);

fn step() -> ReplayQuery {
    ReplayQuery::Step {
        action: Action::Next,
        forward: true,
    }
}

fn write_script(dir: &Path, name: &str, script: &str) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, script).expect("write stub worker");
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).expect("chmod stub worker");
    path
}

/// A worker that stays alive, writes `ready` to `signals` once its handler is
/// installed, and `usr1` for each `SIGUSR1` it receives.
fn write_signal_recording_worker(dir: &Path, signals: &Path) -> PathBuf {
    let signals = signals.display();
    write_script(
        dir,
        "signal-recording-worker",
        &format!(
            "#!/bin/sh\ntrap 'echo usr1 >> \"{signals}\"' USR1\necho ready >> \"{signals}\"\nwhile :; do sleep 0.05; done\n"
        ),
    )
}

fn lines_of(signals: &Path, line: &str) -> usize {
    std::fs::read_to_string(signals)
        .unwrap_or_default()
        .lines()
        .filter(|l| *l == line)
        .count()
}

fn wait_for_line(signals: &Path, line: &str, patience: Duration) -> bool {
    let deadline = Instant::now() + patience;
    while Instant::now() < deadline {
        if lines_of(signals, line) > 0 {
            return true;
        }
        thread::sleep(Duration::from_millis(10));
    }
    false
}

/// A worker `name` running `stub`, connected to this test's end of its
/// socket, which answers `SupportsMotionInterrupt` as `answer` says and every
/// other query with `"answer N"`. A motion (`Step`) is answered at once, or,
/// when `hold_motions` is set, once `signals` shows a `SIGUSR1` (or after
/// [`HOLD`]). Returns the worker, the kinds of the queries received so far,
/// and the socket path.
fn connect(
    name: &str,
    temp: &Path,
    stub: &Path,
    answer: Answer,
    hold_motions: Option<PathBuf>,
) -> (ReplayWorker, Arc<Mutex<Vec<String>>>, PathBuf) {
    let trace_folder = temp.join("trace");
    std::fs::create_dir_all(&trace_folder).expect("create trace folder");
    let socket_path = recreator_socket_path("", name, 0, &std::process::id().to_string()).expect("socket path");
    let _ = std::fs::remove_file(&socket_path);
    let listener = UnixListener::bind(&socket_path).expect("bind worker socket");
    let received = Arc::new(Mutex::new(Vec::new()));
    let seen = received.clone();
    thread::spawn(move || {
        let Ok((stream, _)) = listener.accept() else {
            return;
        };
        let mut writer = stream.try_clone().expect("clone worker stream");
        let mut reader = BufReader::new(stream);
        let mut line = String::new();
        let mut index = 0;
        while reader.read_line(&mut line).map(|n| n > 0).unwrap_or(false) {
            let query: serde_json::Value = serde_json::from_str(&line).expect("a JSON query");
            let kind = query["kind"].as_str().unwrap_or("?").to_string();
            seen.lock().unwrap().push(kind.clone());
            let reply = match (kind.as_str(), answer) {
                ("SupportsMotionInterrupt", Answer::Supported) => "true".to_string(),
                ("SupportsMotionInterrupt", Answer::Refused) => {
                    "error: unknown replay query SupportsMotionInterrupt".to_string()
                }
                ("SupportsMotionInterrupt", Answer::Never) => {
                    // Hold the connection open, answering nothing, until the
                    // session closes it.
                    line.clear();
                    continue;
                }
                ("Step", _) => {
                    if let Some(signals) = &hold_motions {
                        wait_for_line(signals, "usr1", HOLD);
                    }
                    format!("\"answer {index}\"")
                }
                _ => format!("\"answer {index}\""),
            };
            if writer.write_all(format!("{reply}\n").as_bytes()).is_err() {
                return;
            }
            index += 1;
            line.clear();
        }
    });
    let mut worker = ReplayWorker::new(name, 0, stub, &trace_folder);
    worker.start().expect("the session connects to the worker socket");
    (worker, received, socket_path)
}

fn kinds(received: &Arc<Mutex<Vec<String>>>) -> Vec<String> {
    received.lock().unwrap().clone()
}

/// Run `motion` under a pause flag that is raised `after` it is sent (never,
/// for `None`), as the DAP dispatcher installs one for a `continue` or `next`.
fn under_pause(
    worker: &mut ReplayWorker,
    motion: ReplayQuery,
    after: Option<Duration>,
) -> Result<String, Box<dyn std::error::Error>> {
    let flag = Arc::new(AtomicBool::new(false));
    move_cancel::set(Some(flag.clone()));
    let raiser = after.map(|delay| {
        let flag = flag.clone();
        thread::spawn(move || {
            thread::sleep(delay);
            flag.store(true, Ordering::SeqCst);
        })
    });
    let result = worker.dispatch_replay_query(motion);
    move_cancel::set(None);
    if let Some(raiser) = raiser {
        raiser.join().expect("flag raiser");
    }
    result
}

#[test]
fn a_worker_is_asked_about_pause_only_before_a_motion_a_pause_can_stop() {
    let temp = tempfile::tempdir().expect("create temp dir");
    let pid = std::process::id();
    let mut sockets = Vec::new();

    // No pause flag: the session sends the caller's queries and nothing else.
    // Under a flag, a read is still sent alone; the first motion is preceded
    // by the question, and a later motion of the same process is not.
    let signals = temp.path().join("signals-plain");
    let stub = write_signal_recording_worker(temp.path(), &signals);
    let (mut worker, received, socket) = connect(&format!("ask-{pid}"), temp.path(), &stub, Answer::Supported, None);
    sockets.push(socket);
    worker
        .dispatch_replay_query(step())
        .expect("a motion with no pause flag");
    worker
        .dispatch_replay_query(ReplayQuery::LoadLocation)
        .expect("a read with no pause flag");
    assert_eq!(
        kinds(&received),
        ["Step", "LoadLocation"],
        "with no move a pause can stop, the session asked the worker something of its own"
    );
    under_pause(&mut worker, ReplayQuery::LoadLocation, None).expect("a read under a pause flag");
    under_pause(&mut worker, step(), None).expect("the first motion under a pause flag");
    under_pause(&mut worker, step(), None).expect("a later motion under a pause flag");
    assert_eq!(
        kinds(&received),
        [
            "Step",
            "LoadLocation",
            "LoadLocation",
            "SupportsMotionInterrupt",
            "Step",
            "Step"
        ],
        "the question goes once, just before the first motion a pause can stop"
    );
    assert_eq!(
        lines_of(&signals, "usr1"),
        0,
        "no pause was raised, yet the worker was signalled"
    );
    drop(worker);

    // A worker that answered `true` is signalled once when the pause comes,
    // and the motion is answered from where it stopped.
    let signals = temp.path().join("signals-supported");
    let stub = write_signal_recording_worker(temp.path(), &signals);
    let (mut worker, received, socket) = connect(
        &format!("supported-{pid}"),
        temp.path(),
        &stub,
        Answer::Supported,
        Some(signals.clone()),
    );
    sockets.push(socket);
    assert!(
        wait_for_line(&signals, "ready", PROMPTLY),
        "the stub worker did not start"
    );
    let answer = under_pause(&mut worker, step(), Some(Duration::from_millis(300)));
    assert_eq!(answer.as_deref().ok(), Some("\"answer 1\""), "{answer:?}");
    assert_eq!(kinds(&received), ["SupportsMotionInterrupt", "Step"]);
    assert_eq!(
        lines_of(&signals, "usr1"),
        1,
        "a worker that interrupts motions must be signalled once by a pause"
    );
    drop(worker);

    // A worker that refused the question is never signalled: SIGUSR1 would
    // end a worker that does not handle it. Its motion runs to its answer.
    let signals = temp.path().join("signals-refused");
    let stub = write_signal_recording_worker(temp.path(), &signals);
    let (mut worker, received, socket) = connect(
        &format!("refused-{pid}"),
        temp.path(),
        &stub,
        Answer::Refused,
        Some(signals.clone()),
    );
    sockets.push(socket);
    assert!(
        wait_for_line(&signals, "ready", PROMPTLY),
        "the stub worker did not start"
    );
    let answer = under_pause(&mut worker, step(), Some(Duration::from_millis(300)));
    assert_eq!(answer.as_deref().ok(), Some("\"answer 1\""), "{answer:?}");
    assert_eq!(kinds(&received), ["SupportsMotionInterrupt", "Step"]);
    assert_eq!(
        lines_of(&signals, "usr1"),
        0,
        "a worker that refused the question was signalled"
    );
    drop(worker);

    // A worker that dies while asked: the motion is never sent, and it fails
    // at once with how the worker ended, not with "not connected".
    let stub = write_script(temp.path(), "short-lived-worker", "#!/bin/sh\nsleep 1\nexit 7\n");
    let (mut worker, received, socket) = connect(&format!("dies-{pid}"), temp.path(), &stub, Answer::Never, None);
    sockets.push(socket);
    let started = Instant::now();
    let error = under_pause(&mut worker, step(), None)
        .expect_err("a motion on a worker that died while asked")
        .to_string();
    assert!(
        started.elapsed() < PROMPTLY,
        "the motion failed only after {:?}: {error}",
        started.elapsed()
    );
    assert!(
        error.contains("exit status: 7"),
        "the error does not say how the worker ended: {error}"
    );
    assert!(worker.last_death().is_some(), "the session did not record the death");
    assert_eq!(
        kinds(&received),
        ["SupportsMotionInterrupt"],
        "the motion was sent to a worker that had died"
    );
    drop(worker);

    // The run directory is this test process's own (named after its pid): it
    // holds the sockets and the stubs' logs, and nothing else uses it.
    if let Some(run_dir) = sockets.first().and_then(|socket| socket.parent()) {
        let _ = std::fs::remove_dir_all(run_dir);
    }
}
