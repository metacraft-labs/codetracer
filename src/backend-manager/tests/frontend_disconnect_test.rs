//! A single-client session manager whose frontend goes away exits, instead of
//! spinning on its closed socket (codetracer-pm issues/2026-12-07-an-orphaned-
//! session-manager-busy-loops-on-its-closed-frontend-socket.md).
//!
//! The real `session-manager` binary (`CARGO_BIN_EXE_*`) in its legacy
//! single-client mode, as `ct host` and the desktop start it: it listens on
//! `<CODETRACER_TMP_PATH>/session-manager/<pid>.sock`, the test connects as the
//! frontend does, then closes the connection, as a frontend that exited or was
//! killed does. The manager must then exit within a few seconds. Before the
//! fix it stayed, reading end-of-file in a loop at full speed on one core,
//! with its replay-server beside it, until something killed it.
//!
//! No mocks: the real binary and a real Unix socket. No `replay-server` is
//! started (no `--start`), which is what the frontend's first message would
//! do; the defect is in the frontend socket's read loop, before any replay.

#![cfg(unix)]

use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

const SESSION_MANAGER: &str = env!("CARGO_BIN_EXE_session-manager");

struct Manager {
    child: Child,
    _dir: tempfile::TempDir,
    socket: PathBuf,
}

impl Drop for Manager {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn start() -> Manager {
    let dir = tempfile::tempdir().expect("scratch dir");
    let child = Command::new(SESSION_MANAGER)
        .env("CODETRACER_TMP_PATH", dir.path())
        .env("CODETRACER_HOME", dir.path())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("start session-manager");
    let socket = dir
        .path()
        .join("session-manager")
        .join(format!("{}.sock", child.id()));
    Manager {
        child,
        _dir: dir,
        socket,
    }
}

fn exited_within(m: &mut Manager, limit: Duration) -> bool {
    let start = Instant::now();
    while start.elapsed() < limit {
        if m.child.try_wait().expect("try_wait").is_some() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    false
}

#[test]
fn a_manager_whose_frontend_disconnects_exits() {
    let mut m = start();
    let deadline = Instant::now() + Duration::from_secs(30);
    let stream = loop {
        match UnixStream::connect(&m.socket) {
            Ok(s) => break s,
            Err(_) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(50)),
            Err(e) => panic!("the manager never listened on {}: {e}", m.socket.display()),
        }
    };
    // Connected: the manager is serving this frontend and must stay up.
    assert!(
        !exited_within(&mut m, Duration::from_millis(500)),
        "the manager exited while its frontend was still connected"
    );
    drop(stream);
    assert!(
        exited_within(&mut m, Duration::from_secs(10)),
        "the manager kept running after its frontend disconnected"
    );
}
