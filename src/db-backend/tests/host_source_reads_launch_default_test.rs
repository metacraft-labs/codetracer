//! A launch's `hostSourceReads` decides whether the session reads a recorded
//! source where it points on this host, and only `true` allows it.
//!
//! The recording names two sources. `own.py` exists only on this host: the
//! recording carries no copy of it. `copied.py` has a copy in the trace
//! folder's `files/`. Each case runs the real `replay-server` binary over
//! real DAP stdio framing, launches the recording, waits for `stopped` and
//! asks for both sources:
//!
//! * `hostSourceReads: true` (a recording made on this machine) shows
//!   `own.py` from this host;
//! * no `hostSourceReads`, and `hostSourceReads: false`, refuse `own.py`
//!   with the host-reads refusal, and still serve `copied.py` from the
//!   recording's copy, so the refusal is not a broken `source` request;
//! * a second `launch` of the same recording in the same server takes its
//!   own setting, in both directions;
//! * a recording whose `files` is a link to a folder holding the copy has no
//!   copies: the copy there is not served, and the answer is the one a
//!   recording without `files/` gets.

#![cfg(unix)]
#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::io::BufReader;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use codetracer_trace_types::*;
use codetracer_trace_writer::ctfs_writer::CtfsTraceWriter;
use codetracer_trace_writer::trace_writer::TraceWriter;
use db_backend::dap::{self, DapClient, DapMessage};
use db_backend::source_access::HOST_READS_REFUSED;
use db_backend::transport::DapTransport;
use serde_json::{Value, json};

/// Upper bound for one launch to reach `stopped`, and for one answer.
const BUDGET: Duration = Duration::from_secs(90);

const OWN_TEXT: &str = "print('own, on this host only')\n";
const COPIED_HOST_TEXT: &str = "print('copied: the host file')\n";
const COPIED_COPY_TEXT: &str = "print('copied: the recording copy')\n";

/// A trace folder whose recording steps through `own` and `copied`, with a
/// copy of `copied` only.
struct Recording {
    _dir: tempfile::TempDir,
    folder: PathBuf,
    own: PathBuf,
    copied: PathBuf,
}

fn write_recording() -> Recording {
    let dir = tempfile::tempdir().unwrap();
    let worktree = dir.path().join("worktree");
    std::fs::create_dir_all(&worktree).unwrap();
    let own = worktree.join("own.py");
    let copied = worktree.join("copied.py");
    std::fs::write(&own, OWN_TEXT).unwrap();
    std::fs::write(&copied, COPIED_HOST_TEXT).unwrap();

    let folder = dir.path().join("recording");
    std::fs::create_dir_all(&folder).unwrap();
    let copy = folder
        .join("files")
        .join(copied.strip_prefix("/").expect("a temp path is absolute"));
    std::fs::create_dir_all(copy.parent().unwrap()).unwrap();
    std::fs::write(&copy, COPIED_COPY_TEXT).unwrap();

    let mut writer = CtfsTraceWriter::new("test_program", &[]);
    let base = folder.join("trace");
    TraceWriter::begin_writing_trace_events(&mut writer, &base).unwrap();
    TraceWriter::start(&mut writer, &own, Line(1));
    let main_fn = TraceWriter::ensure_function_id(&mut writer, "main", &own, Line(1));
    let helper = TraceWriter::ensure_function_id(&mut writer, "helper", &copied, Line(1));
    TraceWriter::register_call(&mut writer, main_fn, vec![]);
    TraceWriter::register_step(&mut writer, &own, Line(1));
    TraceWriter::register_call(&mut writer, helper, vec![]);
    TraceWriter::register_step(&mut writer, &copied, Line(1));
    TraceWriter::register_return(&mut writer, ValueRecord::None { type_id: NONE_TYPE_ID });
    TraceWriter::register_step(&mut writer, &own, Line(1));
    TraceWriter::register_return(&mut writer, ValueRecord::None { type_id: NONE_TYPE_ID });
    TraceWriter::finish_writing_trace_events(&mut writer).unwrap();
    assert!(folder.join("trace.ct").is_file(), "the writer made no trace.ct");

    Recording {
        _dir: dir,
        folder,
        own,
        copied,
    }
}

fn is_stopped(message: &DapMessage) -> bool {
    matches!(message, DapMessage::Event(e) if e.event == "stopped")
}

/// One `replay-server` with the recording launched and stopped.
struct Server {
    child: Child,
    writer: std::process::ChildStdin,
    rx: mpsc::Receiver<Result<DapMessage, String>>,
    client: DapClient,
}

impl Server {
    fn launch(recording: &Recording, host_source_reads: Option<bool>) -> Server {
        let mut child = Command::new(env!("CARGO_BIN_EXE_replay-server"))
            .arg("dap-server")
            .arg("--stdio")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap_or_else(|err| panic!("failed to spawn replay-server: {err}"));
        let writer = child.stdin.take().expect("child stdin");
        let stdout = child.stdout.take().expect("child stdout");
        let (tx, rx) = mpsc::channel::<Result<DapMessage, String>>();
        thread::spawn(move || {
            let mut reader = BufReader::new(stdout);
            loop {
                let message = dap::read_dap_message_from_reader(&mut reader).map_err(|err| err.to_string());
                let failed = message.is_err();
                if tx.send(message).is_err() || failed {
                    break;
                }
            }
        });
        let mut server = Server {
            child,
            writer,
            rx,
            client: DapClient::default(),
        };
        for (command, arguments) in [("initialize", json!({})), ("configurationDone", json!({}))] {
            let request = server.client.request(command, arguments);
            server.writer.send(&request).expect("send DAP request");
        }
        server.relaunch(recording, host_source_reads);
        server
    }

    /// A `launch` of the recording with `host_source_reads`, until `stopped`.
    fn relaunch(&mut self, recording: &Recording, host_source_reads: Option<bool>) {
        let mut launch = json!({ "traceFolder": recording.folder });
        if let Some(value) = host_source_reads {
            launch["hostSourceReads"] = json!(value);
        }
        let request = self.client.request("launch", launch);
        self.writer.send(&request).expect("send DAP request");
        self.until(is_stopped, "stopped");
    }

    /// Messages until `wanted` matches one; that one.
    fn until(&mut self, wanted: impl Fn(&DapMessage) -> bool, what: &str) -> DapMessage {
        let deadline = Instant::now() + BUDGET;
        let mut seen: Vec<String> = Vec::new();
        loop {
            let remaining = deadline
                .checked_duration_since(Instant::now())
                .unwrap_or_else(|| panic!("no {what} within {BUDGET:?}; messages seen: {seen:?}"));
            let message = match self.rx.recv_timeout(remaining) {
                Ok(Ok(message)) => message,
                Ok(Err(err)) => panic!("DAP stream failed: {err}; messages seen: {seen:?}"),
                Err(_) => panic!("no {what} within {BUDGET:?}; messages seen: {seen:?}"),
            };
            if wanted(&message) {
                return message;
            }
            seen.push(match &message {
                DapMessage::Event(e) => format!("event {}", e.event),
                DapMessage::Response(r) => format!("response {} success={}", r.command, r.success),
                _ => "other".to_string(),
            });
        }
    }

    /// The `source` answer for `path`: whether it succeeded, its content, and
    /// its failure message.
    fn source(&mut self, path: &Path) -> (bool, String, String) {
        let request = self
            .client
            .request("source", json!({ "source": { "path": path }, "sourceReference": 0 }));
        let seq = match &request {
            DapMessage::Request(r) => r.base.seq,
            _ => unreachable!("a request"),
        };
        self.writer.send(&request).expect("send DAP request");
        let answer = self.until(
            |m| matches!(m, DapMessage::Response(r) if r.command == "source" && r.request_seq == seq),
            "source response",
        );
        let DapMessage::Response(response) = answer else {
            unreachable!("matched a response")
        };
        let content = response
            .body
            .get("content")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        (response.success, content, response.message.unwrap_or_default())
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.child.kill().ok();
        self.child.wait().ok();
    }
}

#[test]
fn an_own_recording_launched_with_host_reads_shows_a_source_it_carries_no_copy_of() {
    let recording = write_recording();
    let mut server = Server::launch(&recording, Some(true));
    let (ok, content, message) = server.source(&recording.own);
    assert!(ok, "hostSourceReads: true refused a host source: {message}");
    assert_eq!(content, OWN_TEXT);
}

#[test]
fn a_launch_without_host_source_reads_reads_only_the_recordings_copies() {
    let recording = write_recording();
    for host_source_reads in [None, Some(false)] {
        let mut server = Server::launch(&recording, host_source_reads);
        let (ok, content, message) = server.source(&recording.own);
        assert!(
            !ok,
            "hostSourceReads {host_source_reads:?} read a source from this host: {content:?}"
        );
        assert!(
            message.contains(HOST_READS_REFUSED),
            "hostSourceReads {host_source_reads:?}: the refusal does not say host reads are off: {message}"
        );
        // Control: the recording's own copy is still served.
        let (ok, content, message) = server.source(&recording.copied);
        assert!(ok, "the recording's copy was refused: {message}");
        assert_eq!(content, COPIED_COPY_TEXT);
    }
}

#[test]
fn a_second_launch_of_the_recording_takes_its_own_setting() {
    let recording = write_recording();
    let mut server = Server::launch(&recording, None);
    let (ok, _, _) = server.source(&recording.own);
    assert!(!ok, "a launch without hostSourceReads read a source from this host");

    server.relaunch(&recording, Some(true));
    let (ok, content, message) = server.source(&recording.own);
    assert!(
        ok,
        "a second launch with hostSourceReads: true refused a host source: {message}"
    );
    assert_eq!(content, OWN_TEXT);

    server.relaunch(&recording, Some(false));
    let (ok, content, message) = server.source(&recording.own);
    assert!(
        !ok,
        "a third launch with hostSourceReads: false read a host source: {content:?}"
    );
    assert!(
        message.contains(HOST_READS_REFUSED),
        "the refusal does not say host reads are off: {message}"
    );
}

#[test]
fn a_files_link_out_of_the_recording_holds_no_copies() {
    let recording = write_recording();
    let files = recording.folder.join("files");
    let elsewhere = recording.folder.parent().expect("a parent").join("elsewhere");
    std::fs::rename(&files, &elsewhere).expect("move the copies out");
    std::os::unix::fs::symlink(&elsewhere, &files).expect("link files");

    let mut server = Server::launch(&recording, None);
    let (ok, content, message) = server.source(&recording.copied);
    assert!(!ok, "a copy behind a files link was served: {content:?}");
    assert!(
        message.contains(HOST_READS_REFUSED),
        "the answer is not the one for a recording without copies: {message}"
    );
}
