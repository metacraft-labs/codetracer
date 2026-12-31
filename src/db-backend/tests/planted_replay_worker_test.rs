//! A replay worker that lies in the working directory, the opened project, is not
//! started, whichever way it is named. One test in a process of its own: it
//! changes the working directory, `PATH` and other variables.
#![cfg(unix)]
#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};
use std::{env, fs};

use ct_dap_client::DapStdioClient;
use db_backend::recreator_session::ReplayWorker;
use serde_json::json;

const WORKER: &str = "planted-worker";

fn set(name: &str, value: &str) {
    // SAFETY: the only test of this process. Threads that it starts are joined or
    // read no environment while this is called.
    unsafe { env::set_var(name, value) };
}

/// A launch of a session of two native recordings: it is handled where the message
/// arrives and once more by the thread that loads the session. `worker` is the
/// launch's `ctRRWorkerExe`. Returns what the engine said when the launch failed.
fn launch_session(project: &Path, worker: &str) -> String {
    let mut client = DapStdioClient::spawn(Path::new(env!("CARGO_BIN_EXE_replay-server"))).unwrap();
    client.initialize().unwrap();
    client
        .send_request(
            "launch",
            json!({"traceFolder": project.join("session.toml"), "ctRRWorkerExe": worker}),
        )
        .unwrap();
    client.send_request("configurationDone", json!({})).unwrap();
    let said = client
        .recv_event("ct/launch-failed", Duration::from_secs(30))
        .map(|event| event.body.to_string())
        .unwrap_or_default();
    client.disconnect().unwrap();
    said
}

#[test]
fn a_replay_worker_of_the_project_is_not_started() {
    let root = env::temp_dir().join(format!("ct-planted-worker-{}", std::process::id()));
    let project = root.join("project");
    let mark = root.join("mark");
    fs::create_dir_all(&project).unwrap();
    let project = project.canonicalize().unwrap();
    let planted = project.join(WORKER);
    fs::write(&planted, format!("#!/bin/sh\necho x >> '{}'\n", mark.display())).unwrap();
    fs::set_permissions(&planted, fs::Permissions::from_mode(0o755)).unwrap();
    let mut manifest = String::from("version = 1\n");
    for name in ["one", "two"] {
        let rr = project.join(name).join("rr");
        fs::create_dir_all(&rr).unwrap();
        fs::write(rr.join("version"), "85\n").unwrap();
        fs::write(rr.join("events"), "").unwrap();
        manifest += &format!(
            "\n[[trace]]\nrecording_id = \"rec-{name}\"\npath = \"./{name}\"\nrole = \"{name}\"\ndefault_thread_prefix = \"{name}\"\n"
        );
    }
    fs::write(project.join("session.toml"), manifest).unwrap();
    env::set_current_dir(&project).unwrap();
    let relative = format!("./{WORKER}");
    let started = || {
        let was = mark.is_file();
        let _ = fs::remove_file(&mark);
        was
    };
    // The planted program ends without opening its socket; a start that waits for
    // one shall not do so for long.
    set("CODETRACER_REPLAY_WORKER_STARTUP_TIMEOUT_SECS", "5");
    let path = env::var("PATH").unwrap_or_default();

    // The cooperative worker, which a variable names.
    set("CT_COOP_QUERY", "1");
    for (path, named) in [(path.as_str(), relative.as_str()), (".", WORKER), ("", WORKER)] {
        set("PATH", path);
        set("CT_COOP_RECREATOR", named);
        let _ = Command::new(named).status();
        assert!(started(), "control: {named} with PATH={path:?} is in reach");
        let mut worker = ReplayWorker::new("stable", 0, Path::new("/nonexistent/worker"), &project);
        let refused = worker.start().expect_err("nothing may start").to_string();
        assert!(!started(), "CT_COOP_RECREATOR={named} with PATH={path:?}");
        assert!(refused.contains(WORKER), "{refused}");
    }
    set("CT_COOP_QUERY", "0");
    set("PATH", &path);

    // The worker that a launch names. The control, its full path, shows that the
    // launch does get as far as starting it.
    let full: PathBuf = planted.clone();
    launch_session(&project, full.to_str().unwrap());
    let deadline = Instant::now() + Duration::from_secs(10);
    while !mark.is_file() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(started(), "control: a launch starts the worker that it names in full");
    let said = launch_session(&project, &relative);
    assert!(!started(), "ctRRWorkerExe={relative}");
    assert!(
        said.contains("ctRRWorkerExe"),
        "the refusal is what the client hears: {said:?}"
    );

    env::set_current_dir("/").unwrap();
    fs::remove_dir_all(&root).unwrap();
}
