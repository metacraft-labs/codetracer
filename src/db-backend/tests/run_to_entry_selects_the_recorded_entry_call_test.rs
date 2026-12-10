//! Run-to-entry opens a recording on the entry call the recording itself
//! declares, and a launch refuses a malformed declaration by name.
//!
//! ## The rule this pins
//!
//! A recording may carry an optional `entry.dat` member: the identity
//! (`call_key`, `function_id`, `entry_step`) of the registered call that is
//! the program's entry, written by the trace writer's checked
//! `mark_current_call_as_entry` (`codetracer-trace-format-spec`
//! `recorded-entry-identity.md`). Its section "Checked reader and replay"
//! fixes what replay does with it:
//!
//! * a present identity is validated against the same finalized image that
//!   supplies the calls, functions and steps, and replay selects that call
//!   ("Replay selects the validated entry call and applies its existing
//!   first-executable-step semantics");
//! * an absent member keeps the legacy selection exactly (its section
//!   "Legacy entry selection");
//! * "A malformed present identity MUST NOT fall back to legacy selection":
//!   the recording is refused, naming `entry.dat`.
//!
//! ## The defect
//!
//! Replay never read the member. `MaterializedReplaySession::run_to_entry`
//! applied the legacy rule to every recording, so a recording whose
//! `<toplevel>` root runs code of its own before the marked entry call opens
//! (an EVM dispatcher, say, followed by the jump into the user's entry
//! function, recorded as a call and marked) opened on the root, not on the
//! marked call. And a damaged `entry.dat` was never refused by name: the
//! browser's `from_bytes` opened it at the legacy entry, and where the Nim
//! reader refused it on the native path, the launch swallowed that refusal,
//! tried the replay-worker path instead and failed with an unrelated error.
//!
//! ## The fixture
//!
//! One program, written by the production Nim writer:
//!
//! ```text
//! step 0   <toplevel>  line 1    the entry step `start` emits
//! step 1   <toplevel>  line 2    dispatcher code in the root
//! step 2   <toplevel>  line 3
//! call 1   compute               defined at line 10; marked as the entry
//! step 3   compute     line 11
//! step 4   compute     line 12
//! step 5   <toplevel>  line 4    after compute returns
//! ```
//!
//! The root's own step at line 2, away from its entry line, makes the legacy
//! rule treat the root as carrying the program's body, so without `entry.dat`
//! the recording opens on `<toplevel>`. That is kept as the control.
//!
//! Damaged variants rewrite one byte of the finished container's `entry.dat`
//! member in place: the reserved `u16` (a refusal of the codec) and the
//! function id (a refusal of the image check, since the record decodes but
//! names a function that is not the marked call's).
//!
//! The reader cases run through every constructor a recording is opened
//! with: `open` (what a launch uses), `open_follow`, and `from_bytes` (the
//! browser's pure-Rust path).
//!
//! ## No mocks
//!
//! The container is written by the production Nim writer and read by the
//! production CTFS reader. The launch cases drive the real `replay-server`
//! over DAP stdio.

#![cfg(feature = "nim-reader")]
#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

mod test_harness;

use std::error::Error;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use codetracer_trace_types::{Line, StepId, TypeId, ValueRecord};
use codetracer_trace_writer_nim::{NimTraceWriter, TraceEventsFileFormat, trace_writer::TraceWriter};

use db_backend::ctfs_trace_reader::CTFSTraceReader;
use db_backend::ctfs_trace_reader::ctfs_container::CtfsReader;
use db_backend::db::MaterializedReplaySession;
use db_backend::replay::ReplaySession;
use db_backend::task::Action;
use db_backend::trace_reader::TraceReader;
use test_harness::{DapStdioTestClient, LaunchOutcome};

/// The recorded program. Line numbers are the fixture's step lines.
const SOURCE: &str = "\
# The dispatcher runs in the root frame before the entry call opens.
selector = 1
route = selector
print(compute())
pass
pass
pass
pass
pass
def compute():
    a = 10
    return a + 1
";

/// `compute`'s definition line and the lines its two steps run.
const COMPUTE_DEFINITION_LINE: i64 = 10;
const COMPUTE_FIRST_LINE: i64 = 11;
const COMPUTE_SECOND_LINE: i64 = 12;

/// The `entry.dat` the writer emits for this fixture: magic `CTEI`, version 1,
/// reserved 0, then the canonical varints of call key 1 (`compute`'s call),
/// function id 1 (`compute`; `<toplevel>` is function 0) and entry step 3.
const EXPECTED_ENTRY_MEMBER: &[u8] = b"CTEI\x01\x00\x00\x00\x01\x01\x03";
/// Byte offsets inside the member that the damaged variants rewrite.
const RESERVED_OFFSET: usize = 6;
const FUNCTION_ID_OFFSET: usize = 9;

/// How the launch cases bound a launch that neither stops nor is refused.
const LAUNCH_TIMEOUT: Duration = Duration::from_secs(120);

#[derive(Clone, Copy, PartialEq, Debug)]
enum Entry {
    /// `compute` is not marked: the container carries no `entry.dat`.
    Unmarked,
    /// `compute` is marked: a valid `entry.dat`.
    Marked,
    /// `Marked`, then the member's reserved `u16` set to 1.
    ReservedNonZero,
    /// `Marked`, then the member's function id set to 0 (`<toplevel>`), which
    /// is not the function of the call it names.
    FunctionMismatch,
}

/// Write the fixture into a folder of its own under `dir` and return the
/// folder: the `trace.ct` container and the recorded source beside it.
fn write_recording(dir: &Path, entry: Entry) -> PathBuf {
    let folder = dir.join(format!("{entry:?}"));
    std::fs::create_dir_all(&folder).unwrap();
    let source = folder.join("flow.py");
    std::fs::write(&source, SOURCE).unwrap();
    let trace_path = folder.join("trace");
    let ct_path = folder.join("trace.ct");

    let mut writer = NimTraceWriter::new("trace", &[], TraceEventsFileFormat::Ctfs);
    writer.set_workdir(&folder);
    writer.begin_writing_trace_metadata(&trace_path).unwrap();
    writer.finish_writing_trace_metadata().unwrap();
    writer.begin_writing_trace_events(&trace_path).unwrap();
    writer.begin_writing_trace_paths(&trace_path).unwrap();
    writer.finish_writing_trace_paths().unwrap();

    // `start`: the `<toplevel>` function and call, and the entry step.
    writer.start(&source, Line(1));
    let compute = writer.ensure_function_id("compute", &source, Line(COMPUTE_DEFINITION_LINE));
    writer.register_function("compute", &source, Line(COMPUTE_DEFINITION_LINE));
    // Dispatcher code the root runs itself.
    writer.register_step(&source, Line(2));
    writer.register_step(&source, Line(3));
    // The jump into the entry function, recorded as a genuine call.
    TraceWriter::register_call(&mut writer, compute, vec![]);
    if entry != Entry::Unmarked {
        writer
            .mark_current_call_as_entry()
            .expect("the writer marks the active call as the entry");
    }
    writer.register_step(&source, Line(COMPUTE_FIRST_LINE));
    writer.register_step(&source, Line(COMPUTE_SECOND_LINE));
    writer.register_return(ValueRecord::None { type_id: TypeId(0) });
    writer.register_step(&source, Line(4));
    writer.register_return(ValueRecord::None { type_id: TypeId(0) });
    writer.finish_writing_trace_events().unwrap();
    writer.close().unwrap();
    assert!(ct_path.exists(), "the Nim writer must produce {}", ct_path.display());

    match entry {
        Entry::Unmarked => assert!(
            entry_member(&ct_path).is_none(),
            "a recording that marks no entry must carry no entry.dat"
        ),
        Entry::Marked => {}
        Entry::ReservedNonZero => damage_entry_member(&ct_path, RESERVED_OFFSET, 1),
        Entry::FunctionMismatch => damage_entry_member(&ct_path, FUNCTION_ID_OFFSET, 0),
    }
    folder
}

/// The container's `entry.dat` bytes, if it has the member.
fn entry_member(ct_path: &Path) -> Option<Vec<u8>> {
    let mut container = CtfsReader::open(ct_path).expect("the container opens");
    container
        .has_file("entry.dat")
        .then(|| container.read_file("entry.dat").expect("entry.dat reads"))
}

/// Overwrite byte `offset` of the `entry.dat` member with `value`, in place:
/// every other byte of the container stays as the writer produced it.
fn damage_entry_member(ct_path: &Path, offset: usize, value: u8) {
    let member = entry_member(ct_path).expect("the marked fixture carries entry.dat");
    assert_eq!(
        member, EXPECTED_ENTRY_MEMBER,
        "the writer's entry.dat for this fixture: compute's call 1, function 1, entry step 3"
    );
    assert_ne!(member[offset], value, "the damage must change the byte");
    let mut bytes = std::fs::read(ct_path).unwrap();
    let hits: Vec<usize> = bytes
        .windows(member.len())
        .enumerate()
        .filter(|(_, window)| *window == member.as_slice())
        .map(|(at, _)| at)
        .collect();
    assert_eq!(
        hits.len(),
        1,
        "the member's bytes must occur exactly once in the container, so the damage lands on it"
    );
    bytes[hits[0] + offset] = value;
    std::fs::write(ct_path, &bytes).unwrap();
    let mut damaged = member.clone();
    damaged[offset] = value;
    assert_eq!(
        entry_member(ct_path).as_deref(),
        Some(damaged.as_slice()),
        "the container must now serve the damaged member"
    );
}

fn container(folder: &Path) -> PathBuf {
    folder.join("trace.ct")
}

/// The ways a recording is opened. Every reader-level case runs through each:
/// from a path (what a launch does), from a path in follow mode, and from
/// bytes (what the browser does, through the pure-Rust reader).
#[derive(Clone, Copy, Debug)]
enum Constructor {
    Open,
    OpenFollow,
    FromBytes,
}

impl Constructor {
    const ALL: [Constructor; 3] = [Constructor::Open, Constructor::OpenFollow, Constructor::FromBytes];

    fn open(self, ct_path: &Path) -> Result<CTFSTraceReader, Box<dyn Error>> {
        match self {
            Constructor::Open => CTFSTraceReader::open(ct_path),
            Constructor::OpenFollow => CTFSTraceReader::open_follow(ct_path),
            Constructor::FromBytes => CTFSTraceReader::from_bytes(std::fs::read(ct_path).unwrap()),
        }
    }

    /// A replay session over the recording, opened this way.
    fn session(self, ct_path: &Path) -> MaterializedReplaySession {
        let reader = self
            .open(ct_path)
            .unwrap_or_else(|err| panic!("{self:?}: the recording must open: {err}"));
        MaterializedReplaySession::new(Arc::new(reader))
    }
}

/// `(function name, call depth, line)` of the step the session is at.
fn at(session: &mut MaterializedReplaySession) -> (String, usize, i64) {
    let reader = session.reader.clone();
    let step = reader.step(session.current_step_id()).expect("the step exists");
    let call = reader.call(step.call_key).expect("every step is in a call");
    let function = reader.function(call.function_id).expect("the function is interned");
    (function.name.clone(), call.depth, step.line.0)
}

fn compute_entry() -> (String, usize, i64) {
    ("compute".to_string(), 1, COMPUTE_FIRST_LINE)
}

fn launch(folder: &Path) -> LaunchOutcome {
    let mut client = DapStdioTestClient::start().expect("start replay-server");
    client
        .initialize_and_launch_trace_outcome(folder, LAUNCH_TIMEOUT)
        .unwrap_or_else(|err| panic!("launching {}: {err}", folder.display()))
}

/// The fixture is what the cases below rely on: the writer recorded
/// `compute`'s identity, and the legacy rule would NOT choose `compute`,
/// because the root runs a step of its own before `compute` opens.
#[test]
fn the_fixture_marks_compute_behind_a_root_that_runs_code_of_its_own() {
    let dir = tempfile::tempdir().unwrap();
    let folder = write_recording(dir.path(), Entry::Marked);
    let ct_path = container(&folder);
    assert_eq!(entry_member(&ct_path).as_deref(), Some(EXPECTED_ENTRY_MEMBER));

    let reader = CTFSTraceReader::open(&ct_path).expect("the marked recording opens");
    let root = reader.step(StepId(0)).unwrap().call_key;
    let body = reader.step(StepId(1)).unwrap();
    assert_eq!(
        (body.call_key, body.line.0),
        (root, 2),
        "the root's second step is its own, away from its entry line"
    );
    let entry = reader.step(StepId(3)).unwrap();
    let entry_call = reader.call(entry.call_key).unwrap();
    assert_eq!(
        (
            reader.function(entry_call.function_id).unwrap().name.as_str(),
            entry_call.depth,
            entry_call.step_id,
            entry.line.0
        ),
        ("compute", 1, StepId(3), COMPUTE_FIRST_LINE),
        "the recorded entry step 3 is compute's first step"
    );
}

/// Absent `entry.dat`, the legacy selection is kept exactly: the root that
/// runs a body of its own is the entry.
#[test]
fn without_entry_dat_run_to_entry_keeps_the_legacy_entry() {
    let dir = tempfile::tempdir().unwrap();
    let ct_path = container(&write_recording(dir.path(), Entry::Unmarked));

    for constructor in Constructor::ALL {
        let mut session = constructor.session(&ct_path);
        session.run_to_entry().expect("run to entry");
        assert_eq!(at(&mut session), ("<toplevel>".to_string(), 0, 1), "{constructor:?}");
    }
}

/// The marked recording, in replay: run-to-entry stops on the call
/// `entry.dat` names, however the recording was opened.
#[test]
fn run_to_entry_selects_the_recorded_entry_call() {
    let dir = tempfile::tempdir().unwrap();
    let ct_path = container(&write_recording(dir.path(), Entry::Marked));

    for constructor in Constructor::ALL {
        let mut session = constructor.session(&ct_path);
        session.run_to_entry().expect("run to entry");
        assert_eq!(
            at(&mut session),
            compute_entry(),
            "{constructor:?}: run-to-entry must open on the call entry.dat names, at its first \
             executable step, not where the legacy rule lands"
        );
    }
}

/// The initial stop is inside the entry call's executable source, so a step
/// over traverses its body rather than the whole program.
#[test]
fn a_step_over_from_the_recorded_entry_traverses_its_body() {
    let dir = tempfile::tempdir().unwrap();
    let ct_path = container(&write_recording(dir.path(), Entry::Marked));

    let mut session = Constructor::Open.session(&ct_path);
    session.run_to_entry().expect("run to entry");
    session.step(Action::Next, true).expect("step over");
    assert_eq!(at(&mut session), ("compute".to_string(), 1, COMPUTE_SECOND_LINE));
}

/// The damaged recordings, in the reader: a malformed `entry.dat` is refused
/// however the recording is opened, naming the member and why, and is never
/// opened at the legacy entry.
#[test]
fn a_malformed_entry_dat_is_refused_by_name_when_the_recording_is_opened() {
    let dir = tempfile::tempdir().unwrap();
    for (entry, reason) in [
        (Entry::ReservedNonZero, "reserved"),
        (Entry::FunctionMismatch, "inconsistent"),
    ] {
        let ct_path = container(&write_recording(dir.path(), entry));
        for constructor in Constructor::ALL {
            match constructor.open(&ct_path) {
                Ok(_) => panic!("{entry:?}: {constructor:?} opened a recording whose entry.dat is malformed"),
                Err(err) => {
                    let text = err.to_string();
                    assert!(
                        text.contains("entry.dat") && text.contains(reason),
                        "{entry:?}: {constructor:?} must refuse naming entry.dat and the reason \
                         ({reason}); it said: {text}"
                    );
                }
            }
        }
    }
}

/// The marked recording, as a client sees it: the launch's first stop is on
/// the recorded entry call.
#[test]
fn a_launch_opens_on_the_recorded_entry_call() {
    let dir = tempfile::tempdir().unwrap();
    let folder = write_recording(dir.path(), Entry::Marked);

    match launch(&folder) {
        LaunchOutcome::Opened(location) => assert_eq!(
            (location.function_name.as_str(), location.line),
            ("compute", COMPUTE_FIRST_LINE),
            "the launch must stop on the call entry.dat names, not where the legacy rule lands \
             (stopped at {location:?})"
        ),
        LaunchOutcome::Refused(message) => panic!("the launch of a valid recording was refused: {message}"),
    }
}

/// The control for the launch: absent `entry.dat`, the launch still stops
/// where the legacy rule lands.
#[test]
fn a_launch_without_entry_dat_keeps_the_legacy_entry() {
    let dir = tempfile::tempdir().unwrap();
    let folder = write_recording(dir.path(), Entry::Unmarked);

    match launch(&folder) {
        LaunchOutcome::Opened(location) => assert_eq!(
            (location.function_name.as_str(), location.line),
            ("<toplevel>", 1),
            "stopped at {location:?}"
        ),
        LaunchOutcome::Refused(message) => panic!("the launch of a valid recording was refused: {message}"),
    }
}

/// The damaged recording, as a client sees it: a present but malformed
/// `entry.dat` refuses the launch, naming the member, instead of opening at
/// the legacy entry.
#[test]
fn a_launch_refuses_a_malformed_entry_dat_by_name() {
    let dir = tempfile::tempdir().unwrap();
    let folder = write_recording(dir.path(), Entry::ReservedNonZero);

    match launch(&folder) {
        LaunchOutcome::Refused(message) => assert!(
            message.contains("entry.dat") && message.contains("reserved"),
            "the refusal must name entry.dat and why; it said: {message}"
        ),
        LaunchOutcome::Opened(location) => panic!(
            "a recording whose entry.dat is malformed must be refused, naming entry.dat; \
             the launch opened it at {location:?}"
        ),
    }
}
