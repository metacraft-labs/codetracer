//! A move's output events are read from the steps the move covered, not from
//! the whole event stream.
//!
//! ## The defect this pins
//!
//! Every navigation ends in `complete_move`, which sends the terminal output
//! (`Write` / `WriteStderr` events) recorded on the steps the move passed
//! over: `(previous_step_id, step_id]`. `prepare_output_events` found those by
//! walking the reader's WHOLE event list and filtering it by step. On a `.ct`
//! whose events live in the seekable `events.dat` stream, that list does not
//! exist until something builds it, so the first forward move decompressed
//! every chunk of `events.dat`, and every later move walked every event.
//!
//! A writer appends each event at the step it happens on, so `step_id` never
//! decreases in record order, and a move's events are one contiguous run of
//! the stream. `TraceReader::events_in_step_range` reads just that run: a
//! single-step move inflates at most one `events.dat` chunk (usually none),
//! and a jump finds its run with a search that inflates O(log chunks).
//!
//! ## What this pins
//!
//! 1. Launch and one `stepIn` on a container with thousands of terminal writes
//!    over a hundred `events.dat` chunks inflate at most one chunk each,
//!    counted by the stream's own decompression counter, and the `stepIn`
//!    sends exactly the writes recorded on the step it covered.
//! 2. `events_in_step_range` returns exactly what a filter over every event
//!    returns, for a walk of single steps over the whole trace (which inflates
//!    each chunk at most once), backward moves, jumps both ways, and empty,
//!    reversed and out-of-range ranges; and a jump across the trace inflates
//!    O(log chunks), not the whole stream.
//! 3. A stream whose events are NOT in step order (the writer takes an event's
//!    step from its caller and does not check it) loses no event: a scan that
//!    reads records out of order, inside one chunk or across two, gives up
//!    seeking, and that lookup and every later one filter the whole list.
//!
//! ## No skip path
//!
//! The container is written at test time by the Rust CTFS writer and opened
//! through `CTFSTraceReader::from_bytes`, the pure-Rust open that leaves the
//! events in `events.dat` (the browser's path; the native Nim open reads every
//! event into memory at open, which this suite does not measure). Nothing is
//! fetched or built outside this crate, so nothing can be absent.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::mpsc;

use codetracer_trace_types::{EventLogKind, Line, NONE_TYPE_ID, StepId, ValueRecord};
use codetracer_trace_writer::ctfs_writer::CtfsTraceWriter;
use codetracer_trace_writer::trace_writer::TraceWriter;

use db_backend::ctfs_trace_reader::CTFSTraceReader;
use db_backend::dap::{DapMessage, ProtocolMessage, Request};
use db_backend::dap_handler::Handler;
use db_backend::recreator_session::RecreatorArgs;
use db_backend::task::TraceKind;
use db_backend::trace_reader::TraceReader;

/// Steps of the traced `main`, one per loop iteration. With the writes below
/// they produce about seven thousand events.
const LOOP_STEPS: usize = 2_000;

/// Records per `events.dat` chunk — the writer's default, spelled out so the
/// chunk arithmetic below does not move if the default does.
const EVENTS_CHUNK: usize = 64;

/// The source line of loop iteration `i`. It varies, so a `stepIn` from one
/// iteration lands on the next.
fn loop_line(i: usize) -> i64 {
    10 + (i % 40) as i64
}

/// One event the fixture records: its step, kind and content.
#[derive(Debug, Clone, PartialEq)]
struct Recorded {
    step: i64,
    kind: EventLogKind,
    content: String,
}

/// The events of loop iteration `i`, which is step `i + 1` (`start` records
/// step 0). Even iterations record nothing. Odd ones write three lines — two
/// to standard output, one to standard error — then read one line, which is
/// an event but not output. Every 50th iteration (from the 25th) writes a
/// hundred lines instead, more than a chunk holds, so a step's events can
/// span chunks.
fn events_of_iteration(i: usize) -> Vec<Recorded> {
    let step = i as i64 + 1;
    if i.is_multiple_of(2) {
        return Vec::new();
    }
    let mut events = Vec::new();
    if i % 50 == 25 {
        for k in 0..100 {
            events.push(Recorded {
                step,
                kind: EventLogKind::Write,
                content: format!("step {step} write {k}\n"),
            });
        }
    } else {
        for (k, kind) in [EventLogKind::Write, EventLogKind::Write, EventLogKind::WriteStderr]
            .into_iter()
            .enumerate()
        {
            events.push(Recorded {
                step,
                kind,
                content: format!("step {step} write {k}\n"),
            });
        }
    }
    events.push(Recorded {
        step,
        kind: EventLogKind::Read,
        content: format!("step {step} read\n"),
    });
    events
}

/// Every event the fixture records, in recording order.
fn all_recorded() -> Vec<Recorded> {
    (0..LOOP_STEPS).flat_map(events_of_iteration).collect()
}

/// The definition every lookup is held to: the recorded events with
/// `after < step <= through`, in recording order.
fn recorded_in(all: &[Recorded], after: i64, through: i64) -> Vec<Recorded> {
    all.iter()
        .filter(|event| event.step > after && event.step <= through)
        .cloned()
        .collect()
}

/// Write the fixture `.ct` into `dir`, with its source file beside it, and
/// return the container's path.
fn write_fixture(dir: &Path) -> PathBuf {
    let source = dir.join("prog.py");
    let lines: String = (1..=60).map(|n| format!("value_{n} = {n}\n")).collect();
    std::fs::write(&source, lines).unwrap();

    let trace_path = dir.join("trace");
    let mut writer = CtfsTraceWriter::new("prog.py", &[]).with_events_chunk_size(EVENTS_CHUNK);
    TraceWriter::set_workdir(&mut writer, dir);
    TraceWriter::begin_writing_trace_events(&mut writer, &trace_path).unwrap();

    // `start` records the `<toplevel>` call and its entry step, step 0.
    TraceWriter::start(&mut writer, &source, Line(1));
    let main = TraceWriter::ensure_function_id(&mut writer, "main", &source, Line(10));
    TraceWriter::register_call(&mut writer, main, vec![]);
    for i in 0..LOOP_STEPS {
        TraceWriter::register_step(&mut writer, &source, Line(loop_line(i)));
        for event in events_of_iteration(i) {
            TraceWriter::register_special_event(&mut writer, event.kind, "", &event.content);
        }
    }
    TraceWriter::register_return(&mut writer, ValueRecord::None { type_id: NONE_TYPE_ID });
    TraceWriter::register_return(&mut writer, ValueRecord::None { type_id: NONE_TYPE_ID });
    TraceWriter::finish_writing_trace_events(&mut writer).unwrap();

    let ct = trace_path.with_extension("ct");
    assert!(ct.is_file(), "the CTFS writer must produce {}", ct.display());
    ct
}

/// Open `ct` through the pure-Rust path, which keeps the events in
/// `events.dat`, and check that it did.
fn open_seekable(ct: &Path) -> Arc<CTFSTraceReader> {
    let reader = CTFSTraceReader::from_bytes(std::fs::read(ct).unwrap()).expect("open the fixture .ct");
    let events = all_recorded();
    assert_eq!(
        reader.seekable_event_count(),
        Some(events.len()),
        "the fixture's events must be served by the seekable events.dat stream"
    );
    assert_eq!(
        reader.event_stream_chunk_decompressions(),
        Some(0),
        "opening must not inflate an events.dat chunk"
    );
    Arc::new(reader)
}

fn chunk_count() -> u64 {
    all_recorded().len().div_ceil(EVENTS_CHUNK) as u64
}

fn decompressions(reader: &CTFSTraceReader) -> u64 {
    reader
        .event_stream_chunk_decompressions()
        .expect("the events.dat stream is attached")
}

fn make_request(command: &str) -> Request {
    Request {
        base: ProtocolMessage {
            seq: 1,
            type_: "request".to_string(),
        },
        command: command.to_string(),
        arguments: serde_json::Value::Null,
    }
}

/// The `(category, output, line)` of every DAP `output` event in `messages`.
fn outputs(messages: &mpsc::Receiver<DapMessage>) -> Vec<(String, String, i64)> {
    let mut found = Vec::new();
    while let Ok(message) = messages.try_recv() {
        if let DapMessage::Event(event) = message
            && event.event == "output"
        {
            found.push((
                event.body["category"].as_str().unwrap_or_default().to_string(),
                event.body["output"].as_str().unwrap_or_default().to_string(),
                event.body["line"].as_i64().unwrap_or(-1),
            ));
        }
    }
    found
}

/// Launch, then one `stepIn`, through the production handler: each move
/// inflates at most one `events.dat` chunk, and the `stepIn` sends exactly the
/// writes of the step it covered.
#[test]
fn launch_and_one_step_in_read_at_most_one_events_chunk_each() {
    let dir = tempfile::tempdir().unwrap();
    let ct = write_fixture(dir.path());
    let reader = open_seekable(&ct);
    let chunks = chunk_count();
    assert!(chunks >= 100, "the fixture must span many chunks, has {chunks}");

    let shared: Arc<dyn TraceReader> = reader.clone();
    let mut handler = Handler::construct_with_reader(TraceKind::Materialized, RecreatorArgs::default(), shared, false);
    assert_eq!(
        decompressions(&reader),
        0,
        "building the handler inflated events.dat chunks"
    );

    let (tx, launch_messages) = mpsc::channel::<DapMessage>();
    handler
        .run_to_entry(make_request("launch"), None, tx)
        .expect("run to entry");
    let entry = handler.step_id;
    assert_eq!(entry, StepId(1), "the launch stops on main's first step");
    let after_launch = decompressions(&reader);

    let (tx, step_messages) = mpsc::channel::<DapMessage>();
    handler.step_in_dap(make_request("stepIn"), tx).expect("stepIn");
    let landed = handler.step_id;
    assert_eq!(landed, StepId(entry.0 + 1), "stepIn moves one step");
    let step_in = decompressions(&reader) - after_launch;

    // Both counts are taken before either is judged, so a failure reports both.
    assert!(
        after_launch <= 1 && step_in <= 1,
        "events.dat chunks inflated out of {chunks}: {after_launch} by the launch move (steps 0 -> {}), \
         {step_in} by one stepIn ({} -> {}); each move's output events need at most one",
        entry.0,
        entry.0,
        landed.0
    );
    assert!(
        outputs(&launch_messages).is_empty(),
        "nothing is written on the launch's steps"
    );

    // Step `s` of the loop is iteration `s - 1`; its writes are reported at
    // that iteration's line.
    let landed_line = loop_line(landed.0 as usize - 1);
    let expected: Vec<(String, String, i64)> = recorded_in(&all_recorded(), entry.0, landed.0)
        .into_iter()
        .filter_map(|event| {
            let category = match event.kind {
                EventLogKind::Write => "stdout",
                EventLogKind::WriteStderr => "stderr",
                _ => return None,
            };
            Some((category.to_string(), event.content, landed_line))
        })
        .collect();
    assert_eq!(expected.len(), 3, "the fixture writes three lines on step {}", landed.0);
    assert_eq!(
        outputs(&step_messages),
        expected,
        "the stepIn's output events are the writes recorded on step {}",
        landed.0
    );
}

/// `events_in_step_range` agrees with a filter over every event, whatever the
/// range, and reads only what a range needs.
#[test]
fn step_range_lookups_agree_with_a_filter_over_every_event() {
    let dir = tempfile::tempdir().unwrap();
    let ct = write_fixture(dir.path());
    let reader = open_seekable(&ct);
    let all = all_recorded();
    let last_step = LOOP_STEPS as i64;
    let chunks = chunk_count();

    let check = |after: i64, through: i64| {
        let found: Vec<Recorded> = reader
            .events_in_step_range(StepId(after), StepId(through))
            .into_iter()
            .map(|event| Recorded {
                step: event.step_id.0,
                kind: event.kind,
                content: event.content,
            })
            .collect();
        assert_eq!(found, recorded_in(&all, after, through), "steps ({after}, {through}]");
    };

    // A walk forward one step at a time, as stepping does: the first lookup
    // reads one chunk rather than building the whole event list, every event
    // is found once, and each chunk is inflated at most once.
    check(0, 1);
    let first = decompressions(&reader);
    assert!(
        first <= 1,
        "the first lookup, steps (0, 1], inflated {first} of {chunks} chunks; it needs at most one"
    );
    for step in 1..=last_step {
        check(step, step + 1);
    }
    let walk = decompressions(&reader);
    assert!(
        walk <= chunks,
        "a single-step walk over the whole trace inflated {walk} chunks; the stream has {chunks}"
    );

    // A jump from the start to the end: a search, not a scan.
    check(-1, 0);
    let before_jump = decompressions(&reader);
    check(last_step - 2, last_step);
    let jump = decompressions(&reader) - before_jump;
    let log_chunks = u64::from(chunks.next_power_of_two().trailing_zeros());
    assert!(
        jump <= 2 * log_chunks + 3,
        "a jump across the trace inflated {jump} of {chunks} chunks; a search needs O(log chunks)"
    );

    // Backward moves, then forward again from there; jumps both ways; steps
    // with a hundred writes across a chunk boundary; ranges that are empty,
    // reversed, or outside the trace.
    for (after, through) in [
        (1_500, 1_520),
        (1_400, 1_401),
        (1_401, 1_402),
        (25, 27),
        (24, 26),
        (1_975, 1_976),
        (3, 1_000),
        (0, last_step),
        (-5, 3),
        (999, 999),
        (999, 998),
        (last_step, last_step + 10),
        (last_step + 10, last_step + 20),
        (-10, -1),
        (700, 703),
        (100, 101),
    ] {
        check(after, through);
    }
}

/// Records per `events.dat` chunk in the out-of-order fixture: few, so that
/// sixteen events make four chunks.
const SMALL_CHUNK: usize = 4;

/// The steps of the out-of-order fixture's events, in record order, four to a
/// chunk. Chunk 1 is out of order inside itself (step 6 before step 5), and
/// chunk 3 goes back to step 2 after chunk 2 reached step 12.
const OUT_OF_ORDER_STEPS: [u64; 16] = [1, 2, 3, 4, 6, 5, 7, 8, 9, 10, 11, 12, 2, 13, 14, 15];

/// Write a `.ct` whose events are out of step order, by naming each event's
/// step (`register_io_event_at` takes it from the caller), and return it with
/// its events in record order.
fn write_out_of_order_fixture(dir: &Path) -> (PathBuf, Vec<Recorded>) {
    let source = dir.join("prog.py");
    let lines: String = (1..=20).map(|n| format!("value_{n} = {n}\n")).collect();
    std::fs::write(&source, lines).unwrap();

    let trace_path = dir.join("trace");
    let mut writer = CtfsTraceWriter::new("prog.py", &[]).with_events_chunk_size(SMALL_CHUNK);
    TraceWriter::set_workdir(&mut writer, dir);
    TraceWriter::begin_writing_trace_events(&mut writer, &trace_path).unwrap();
    TraceWriter::start(&mut writer, &source, Line(1));
    // Every step an event names exists: steps 1 to 15 follow `start`'s step 0.
    let last_step = OUT_OF_ORDER_STEPS.into_iter().max().unwrap();
    for step in 1..=last_step {
        TraceWriter::register_step(&mut writer, &source, Line(step as i64 + 1));
    }
    let mut recorded = Vec::new();
    for (i, step) in OUT_OF_ORDER_STEPS.into_iter().enumerate() {
        let content = format!("event {i} at step {step}\n");
        writer
            .register_io_event_at(EventLogKind::Write as u8, b"", content.as_bytes(), step)
            .unwrap();
        recorded.push(Recorded {
            step: step as i64,
            kind: EventLogKind::Write,
            content,
        });
    }
    TraceWriter::register_return(&mut writer, ValueRecord::None { type_id: NONE_TYPE_ID });
    TraceWriter::finish_writing_trace_events(&mut writer).unwrap();

    let ct = trace_path.with_extension("ct");
    assert!(ct.is_file(), "the CTFS writer must produce {}", ct.display());
    (ct, recorded)
}

/// A stream out of step order is caught by the scan that reads the disorder —
/// inside the chunk a search lands in, or between two chunks a scan crosses —
/// and that lookup and every later one are answered from the whole event list,
/// which is built once.
#[test]
fn a_stream_out_of_step_order_falls_back_to_the_whole_event_list() {
    let dir = tempfile::tempdir().unwrap();
    let (ct, all) = write_out_of_order_fixture(dir.path());
    let bytes = std::fs::read(&ct).unwrap();
    let chunks = OUT_OF_ORDER_STEPS.len().div_ceil(SMALL_CHUNK) as u64;

    let lookup = |reader: &CTFSTraceReader, after: i64, through: i64| -> Vec<Recorded> {
        reader
            .events_in_step_range(StepId(after), StepId(through))
            .into_iter()
            .map(|event| Recorded {
                step: event.step_id.0,
                kind: event.kind,
                content: event.content,
            })
            .collect()
    };

    // The first lookup is the one that finds the disorder: (5, 7] searches
    // into chunk 1, which is out of order inside; (8, 14] scans from chunk 2
    // into chunk 3, which goes back to step 2.
    for (after, through) in [(5, 7), (8, 14)] {
        let reader = CTFSTraceReader::from_bytes(bytes.clone()).expect("open the out-of-order fixture");
        assert_eq!(reader.seekable_event_count(), Some(all.len()));
        assert_eq!(
            lookup(&reader, after, through),
            recorded_in(&all, after, through),
            "steps ({after}, {through}], the lookup that reads the disorder"
        );
        // That lookup's search and scan read each chunk at most twice between
        // them, and building the list reads each once more.
        let built = decompressions(&reader);
        assert!(
            built <= 3 * chunks,
            "the lookup that found the disorder inflated {built} chunks of {chunks}; it should search, scan, \
             then build the list once"
        );

        // Every later lookup filters that list, including ranges whose events
        // a seek would have missed (step 2 is in chunks 0 and 3), and inflates
        // nothing more.
        for (after, through) in [(1, 2), (0, 15), (4, 6), (11, 13), (-1, 1), (15, 20), (3, 3)] {
            assert_eq!(
                lookup(&reader, after, through),
                recorded_in(&all, after, through),
                "steps ({after}, {through}], after the disorder was found"
            );
        }
        assert_eq!(
            decompressions(&reader),
            built,
            "a lookup after the fallback must filter the list built once, not read the stream again"
        );
    }
}
