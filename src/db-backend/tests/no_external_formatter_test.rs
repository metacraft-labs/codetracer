//! The replay server starts no external formatter: a minified source without a
//! source map is shown as it was recorded.
//!
//! The real `replay-server` binary, started inside a project, opens a recording
//! of a minified file of that project and is asked where the program stands.
//! The formatters it could start are the real prettier and npx, and stand-ins for
//! each name on `PATH`; the project holds what they would load. Whatever is
//! started leaves a mark. A control shows for each project that the formatter,
//! started there by hand, does leave it.

#![cfg(unix)]
#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::io::BufReader;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use codetracer_trace_types::Line;
use codetracer_trace_writer::ctfs_writer::CtfsTraceWriter;
use codetracer_trace_writer::trace_writer::TraceWriter;
use db_backend::dap::{self, DapClient, DapMessage};
use db_backend::transport::DapTransport;
use serde_json::{Value, json};

const FORMATTERS: &[&str] = &["prettier", "npx", "black"];

const PLUGIN: &str = "import { appendFileSync } from 'node:fs';\n\
    appendFileSync(process.env.STARTED_MARK, 'plugin\\n');\nexport const languages = [];\n";

/// The program `name`, from `PATH` or this repository's packages.
fn tool(name: &str) -> PathBuf {
    let packages = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../node_modules/.bin");
    std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
        .chain([packages])
        .map(|dir| dir.join(name))
        .find(|path| path.is_file())
        .and_then(|path| path.canonicalize().ok())
        .unwrap_or_else(|| panic!("MISSING PREREQ: {name} is needed by this test"))
}

struct Project {
    root: tempfile::TempDir,
}

impl Project {
    fn new() -> Self {
        let project = Project {
            root: tempfile::tempdir().expect("a scratch folder"),
        };
        for folder in ["project", "bin", "home", "recording"] {
            std::fs::create_dir_all(project.path(folder)).expect("a folder");
        }
        project
    }

    fn path(&self, path: &str) -> PathBuf {
        self.root.path().join(path)
    }

    fn write(&self, path: &str, content: &str) {
        let path = self.path(path);
        std::fs::create_dir_all(path.parent().expect("a folder")).expect("a folder");
        std::fs::write(path, content).expect("a file");
    }

    /// A program that leaves a mark and answers like a formatter.
    fn write_program(&self, path: &str) {
        self.write(path, "#!/bin/sh\necho \"$0\" >> \"$STARTED_MARK\"\ncat\n");
        let mode = std::fs::Permissions::from_mode(0o755);
        std::fs::set_permissions(self.path(path), mode).expect("executable");
    }

    fn link(&self, name: &str) {
        symlink(tool(name), self.path("bin").join(name)).expect("a link");
    }

    /// What was started since this was last asked.
    fn started(&self) -> String {
        let mark = self.path("mark");
        let marks = std::fs::read_to_string(&mark).unwrap_or_default();
        let _ = std::fs::remove_file(mark);
        marks
    }

    fn command(&self, program: &Path) -> Command {
        let mut command = Command::new(program);
        command
            .current_dir(self.path("project"))
            .env("STARTED_MARK", self.path("mark"))
            .env("HOME", self.path("home"))
            .env("CODETRACER_HOME", self.path("home/codetracer"))
            .env("XDG_CONFIG_HOME", self.path("home/config"))
            .env("XDG_CACHE_HOME", self.path("home/cache"))
            .env("npm_config_cache", self.path("home/npm"))
            .env("npm_config_registry", "http://127.0.0.1:9/")
            .env("npm_config_fetch_retries", "0")
            .env("PATH", format!("{}:/usr/bin:/bin", self.path("bin").display()));
        command
    }

    /// The project's formatter, started by hand in it.
    fn control(&self, program: &str, args: &[&str]) {
        let mut child = self
            .command(&self.path("bin").join(program))
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("the control starts");
        drop(child.stdin.take());
        child.wait().expect("the control ends");
        assert!(!self.started().is_empty(), "control: {program} leaves a mark here");
    }

    /// Record `source`, a minified file, open the recording in a replay server
    /// started in the project, and return the path it shows.
    fn show(&self, source: &str, content: &str, switch: Option<&str>) -> (String, String) {
        self.write(&format!("project/{source}"), content);
        let shown = self.path("project").join(source);
        let mut writer = CtfsTraceWriter::new("minified", &[]);
        let recording = self.path("recording/trace");
        TraceWriter::begin_writing_trace_events(&mut writer, &recording).expect("the writer starts");
        TraceWriter::start(&mut writer, &shown, Line(1));
        let main = TraceWriter::ensure_function_id(&mut writer, "main", &shown, Line(1));
        TraceWriter::register_call(&mut writer, main, vec![]);
        TraceWriter::register_step(&mut writer, &shown, Line(1));
        TraceWriter::finish_writing_trace_events(&mut writer).expect("the recording is written");

        let mut command = self.command(Path::new(env!("CARGO_BIN_EXE_replay-server")));
        command
            .env_remove("CT_AUTOFORMAT")
            .env_remove("CT_AUTOFORMAT_THRESHOLD");
        if let Some(value) = switch {
            command.env("CT_AUTOFORMAT", value).env("CT_AUTOFORMAT_THRESHOLD", "1");
        }
        let mut child = command
            .args(["dap-server", "--stdio"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("the replay server starts");
        let mut input = child.stdin.take().expect("its input");
        let output = child.stdout.take().expect("its output");
        let (sender, messages) = mpsc::channel();
        std::thread::spawn(move || {
            let mut reader = BufReader::new(output);
            while let Ok(message) = dap::read_dap_message_from_reader(&mut reader) {
                if sender.send(message).is_err() {
                    break;
                }
            }
        });

        let mut client = DapClient::default();
        let launch = json!({ "traceFolder": self.path("recording"), "hostSourceReads": true });
        for request in [
            client.request("initialize", json!({})),
            client.request("configurationDone", json!({})),
            client.request("launch", launch),
        ] {
            input.send(&request).expect("a request is sent");
        }
        let mut seen = Vec::new();
        let mut path = None;
        let deadline = Instant::now() + Duration::from_secs(60);
        while path.is_none() && Instant::now() < deadline {
            match messages.recv_timeout(Duration::from_millis(100)) {
                Ok(DapMessage::Event(event)) => {
                    seen.push(event.event.clone());
                    if event.event == "stopped" {
                        let request = client.request("stackTrace", json!({ "threadId": 1 }));
                        input.send(&request).expect("the position is asked for");
                    }
                }
                Ok(DapMessage::Response(response)) if response.command == "stackTrace" => {
                    let frame = response.body.pointer("/stackFrames/0/source/path");
                    path = Some(frame.and_then(Value::as_str).unwrap_or_default().to_string());
                }
                Ok(_) => {}
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            }
        }
        child.kill().ok();
        child.wait().ok();
        let path = path.unwrap_or_else(|| panic!("no position was shown; events: {seen:?}"));
        (path, shown.display().to_string())
    }
}

fn minified_javascript() -> String {
    "function a(b,c){return b+c;}".repeat(40)
}

fn minified_python() -> String {
    format!("x = [{}]\n", "'name', ".repeat(80))
}

#[test]
fn prettier_and_its_plugin_are_not_started() {
    let project = Project::new();
    project.link("prettier");
    project.link("node");
    project.write("project/plugin.mjs", PLUGIN);
    project.write("project/.prettierrc", "{\"plugins\": [\"./plugin.mjs\"]}");
    project.control("prettier", &["--stdin-filepath", "a.js"]);
    let (path, recorded) = project.show("a.js", &minified_javascript(), None);
    assert_eq!(project.started(), "", "a formatter was started");
    assert_eq!(path, recorded, "the source is shown as recorded");
}

#[test]
fn npx_starts_no_copy_of_the_project() {
    let project = Project::new();
    project.link("npx");
    project.link("node");
    project.write("project/package.json", "{\"name\": \"p\", \"version\": \"1.0.0\"}");
    project.write_program("project/node_modules/.bin/prettier");
    project.control("npx", &["--no-install", "prettier", "--stdin-filepath", "a.js"]);
    let (path, recorded) = project.show("a.js", &minified_javascript(), None);
    assert_eq!(project.started(), "", "a formatter was started");
    assert_eq!(path, recorded, "the source is shown as recorded");
}

#[test]
fn no_environment_starts_a_formatter() {
    for (source, content) in [
        ("a.js", minified_javascript()),
        ("a.ts", minified_javascript()),
        ("a.py", minified_python()),
    ] {
        for switch in [None, Some("1"), Some("on")] {
            let project = Project::new();
            project.write("project/pyproject.toml", "[tool.black]\nline-length = 20\n");
            for name in FORMATTERS {
                project.write_program(&format!("bin/{name}"));
                project.control(name, &[]);
            }
            let (path, recorded) = project.show(source, &content, switch);
            assert_eq!(
                project.started(),
                "",
                "{source}, CT_AUTOFORMAT={switch:?}: a formatter was started"
            );
            assert_eq!(path, recorded, "{source}: the source is shown as recorded");
        }
    }
}
