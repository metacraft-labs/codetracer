//! A call's recorded return value reaches the call table a natively opened
//! `.ct` serves.
//!
//! Every `calls.dat` record carries the return value of its call
//! (`trace-events.md` §"Call Stream (`calls.dat`)"; the record layout is
//! `codetracer_trace_writer::call_stream`). `CTFSTraceReader` serves a call two
//! ways:
//!
//! - `TraceReader::call` reads the call table the reader materializes when it
//!   opens the container, and rebuilds on a follow refresh. The callstack
//!   (`DbReplay::load_callstack`), a stop's return value
//!   (`DbReplay::load_return_value`) and the flow pane's return line
//!   (`flow_preloader`) read the return value from there.
//! - `TraceReader::seekable_call` decodes one record from `calls.dat` on demand
//!   (`call_stream_source`); the call-trace pane reads it.
//!
//! The two must agree on a call's return value as they already agree on its
//! structure (`seekable_call_stream_test.rs`) and its arguments
//! (`seekable_call_args_integration_test.rs`). On the native open, which builds
//! the table through the Nim reader, and on that table's follow refresh, every
//! call's return value used to be `None` while `seekable_call` decoded the
//! recorded one, so the panes that read the table showed no return value for
//! any call of a CTFS recording.
//!
//! One test per place the table is built:
//!
//! 1. [`a_python_calls_return_value_reaches_the_materialized_call_table`] —
//!    the open. A Python recording whose function returns the string `"x"`,
//!    written through `codetracer_trace_writer_nim`, the writer the Python
//!    recorder links, with the return value encoded the way that recorder
//!    encodes a `str`.
//! 2. [`a_follow_refresh_rebuilds_the_call_table_with_its_return_values`] — the
//!    follow refresh. A growing container whose only call record is written
//!    after the follow reader opened it, so the refresh, not the open, adds it
//!    to the table.
//!
//! Each test first asserts that the recorded value really is in `calls.dat`
//! (the seekable decode yields the string `"x"`), so the comparison that
//! follows can never pass as `None == None`.

#![cfg(feature = "nim-reader")]
#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::path::{Path, PathBuf};

use codetracer_trace_types::{CallKey, FunctionId, Line, PathId, TypeId, TypeKind, ValueRecord};
use codetracer_trace_writer::call_stream::CallStreamRecord;
use codetracer_trace_writer_nim::{NimTraceWriter, TraceEventsFileFormat, trace_writer::TraceWriter};
use db_backend::ctfs_trace_reader::CTFSTraceReader;
use db_backend::ctfs_trace_reader::call_stream_source::SeekableCallStream;
use db_backend::trace_reader::TraceReader;

// The follow test uses only the parts of the shared incremental writer that
// grow a step stream and a call stream.
#[allow(dead_code)]
mod stream_writer;
use stream_writer::IncrementalCtfsStreamWriter;

/// The recorded program's file name.
const PROGRAM: &str = "returns_x.py";

/// The function whose return value the tests follow.
const FUNCTION: &str = "returns_x";

/// The string `FUNCTION` returns.
const RETURNED: &str = "x";

/// True when `value` is the string [`RETURNED`].
fn is_returned_string(value: &ValueRecord) -> bool {
    matches!(value, ValueRecord::String { text, .. } if text == RETURNED)
}

/// Record the trace of
///
/// ```python
/// def returns_x():
///     return "x"
///
/// returns_x()
/// ```
///
/// through `NimTraceWriter`, as `codetracer-python-recorder` does: the
/// returned `str` is a `TypeKind::String` value of the type named `String`,
/// handed to the writer's CBOR value encoder (`register_return` encodes a
/// string with the same `StreamingValueEncoder` the recorder writes with).
///
/// Returns the path of the `.ct` container the writer produced.
fn record_returns_x(dir: &Path) -> PathBuf {
    let trace_path = dir.join("trace");
    let source = dir.join(PROGRAM);
    {
        let mut writer = NimTraceWriter::new(PROGRAM, &[], TraceEventsFileFormat::Ctfs);
        writer.set_workdir(dir);
        writer
            .begin_writing_trace_metadata(&trace_path)
            .expect("begin_writing_trace_metadata");
        writer
            .finish_writing_trace_metadata()
            .expect("finish_writing_trace_metadata");
        writer
            .begin_writing_trace_events(&trace_path)
            .expect("begin_writing_trace_events");
        writer
            .begin_writing_trace_paths(&trace_path)
            .expect("begin_writing_trace_paths");
        writer.finish_writing_trace_paths().expect("finish_writing_trace_paths");

        // Module level: `start` opens the `<toplevel>` call; line 4 is the
        // call site.
        writer.start(&source, Line(1));
        writer.register_step(&source, Line(4));

        let returns_x = writer.ensure_function_id(FUNCTION, &source, Line(1));
        writer.register_function(FUNCTION, &source, Line(1));
        TraceWriter::register_call(&mut writer, returns_x, vec![]);
        writer.register_step(&source, Line(2));
        let str_type = writer.ensure_type_id(TypeKind::String, "String");
        writer.register_return(ValueRecord::String {
            text: RETURNED.to_string(),
            type_id: str_type,
        });

        writer
            .finish_writing_trace_events()
            .expect("finish_writing_trace_events");
        writer.close().expect("close the writer");
    }

    // The writer names the container after the program; take the one `.ct`
    // it wrote rather than restating that rule here.
    let containers: Vec<PathBuf> = std::fs::read_dir(dir)
        .expect("read the trace directory")
        .map(|entry| entry.expect("trace directory entry").path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "ct"))
        .collect();
    assert_eq!(
        containers.len(),
        1,
        "the writer should produce exactly one .ct in {}, found {containers:?}",
        dir.display()
    );
    containers.into_iter().next().unwrap()
}

/// The open: on a Python recording opened with `CTFSTraceReader::open`, the
/// call table `call(k)` serves carries the return value `seekable_call(k)`
/// decodes from the same `calls.dat` record, for every call.
#[test]
fn a_python_calls_return_value_reaches_the_materialized_call_table() {
    let dir = tempfile::tempdir().unwrap();
    let ct = record_returns_x(dir.path());
    let reader = CTFSTraceReader::open(&ct).expect("CTFSTraceReader::open");

    // Both paths are present and see the same calls; otherwise there is
    // nothing to compare.
    let call_count = reader.call_count();
    assert_eq!(
        reader.seekable_call_count(),
        Some(call_count),
        "the container's calls.dat must be attached as the seekable call stream, with the same \
         number of calls the materialized table holds"
    );

    // Exactly one call is a call of `returns_x`.
    let returns_x_keys: Vec<CallKey> = (0..call_count)
        .map(|k| CallKey(k as i64))
        .filter(|&key| {
            let call = reader.call(key).expect("materialized call within call_count");
            reader.function(call.function_id).map(|f| f.name.as_str()) == Some(FUNCTION)
        })
        .collect();
    assert_eq!(
        returns_x_keys.len(),
        1,
        "the recording makes exactly one call of {FUNCTION}, found calls {returns_x_keys:?} among {call_count}"
    );
    let key = returns_x_keys[0];

    // The recorded value is in `calls.dat`: the seekable decode yields it.
    let seekable = reader.seekable_call(key).expect("seekable call of returns_x");
    assert!(
        is_returned_string(&seekable.return_value),
        "calls.dat should record {FUNCTION}'s return value {RETURNED:?}; the seekable decode reads {:?}",
        seekable.return_value
    );

    // The materialized table carries the same value.
    let materialized = reader.call(key).expect("materialized call of returns_x");
    assert_eq!(
        materialized.return_value, seekable.return_value,
        "call {key:?} ({FUNCTION}): reader.call(k).return_value must be the value \
         reader.seekable_call(k) decodes from the same calls.dat record"
    );

    // And so does every other call, the `<toplevel>` one included.
    for k in 0..call_count {
        let key = CallKey(k as i64);
        let seekable = reader.seekable_call(key).expect("seekable call within call_count");
        let materialized = reader.call(key).expect("materialized call within call_count");
        assert_eq!(
            materialized.return_value, seekable.return_value,
            "call {key:?}: the materialized and seekable paths disagree about the return value"
        );
    }
}

/// The follow refresh: a call record written after `open_follow` reaches the
/// call table with its return value once `refresh` picks it up.
///
/// The container declares `calls.dat` but holds no call record when the reader
/// opens it, so no seekable call stream is attached and the refresh rebuilds
/// the call table through the Nim reader. That is the path under test, and the
/// test asserts it is the one taken.
#[test]
fn a_follow_refresh_rebuilds_the_call_table_with_its_return_values() {
    let dir = tempfile::tempdir().unwrap();
    let ct = dir.path().join("follow_returns_x.ct");

    const CHUNK_SIZE: usize = 2;
    const FUNCTION_ID: usize = 7;
    let mut writer = IncrementalCtfsStreamWriter::create(&ct, CHUNK_SIZE).unwrap();
    writer
        .flush_chunk(&[(PathId(0), Line(1)), (PathId(0), Line(2))])
        .unwrap();
    writer.finalize_all_streams().unwrap();

    let mut reader = CTFSTraceReader::open_follow(&ct).expect("CTFSTraceReader::open_follow");
    assert_eq!(reader.call_count(), 0, "no call is recorded yet");
    assert_eq!(
        reader.seekable_call_count(),
        None,
        "precondition: with no call record at open, no seekable call stream is attached, so the \
         refresh below rebuilds the call table through the Nim reader"
    );

    let return_value = ValueRecord::String {
        text: RETURNED.to_string(),
        type_id: TypeId(1),
    };
    let record = CallStreamRecord {
        call_key: 0,
        function_id: FUNCTION_ID as u64,
        parent_key: -1,
        first_step_id: 0,
        last_step_id: 1,
        depth: 0,
        args: Vec::new(),
        return_value: cbor4ii::serde::to_vec(Vec::new(), &return_value).expect("encode the return value as CBOR"),
        raised_exception: Vec::new(),
        children: Vec::new(),
    };
    writer.flush_call_chunk(&[record]).unwrap();

    reader.refresh().expect("follow refresh");

    assert_eq!(reader.call_count(), 1, "the refresh adds the appended call record");
    let call = reader.call(CallKey(0)).expect("the appended call");
    assert_eq!(
        call.function_id,
        FunctionId(FUNCTION_ID),
        "the refresh read the appended record"
    );

    // The recorded value is in `calls.dat`: the seekable decoder, opened over
    // the container as it now stands, yields it.
    let stream = SeekableCallStream::open(&ct)
        .expect("open calls.dat")
        .expect("the container now has a call stream");
    let seekable = stream.call(CallKey(0)).expect("seekable call 0");
    assert!(
        is_returned_string(&seekable.return_value),
        "calls.dat should record the return value {RETURNED:?}; the seekable decode reads {:?}",
        seekable.return_value
    );

    assert_eq!(
        call.return_value, seekable.return_value,
        "the call table the follow refresh rebuilt must carry the return value calls.dat records"
    );
}
