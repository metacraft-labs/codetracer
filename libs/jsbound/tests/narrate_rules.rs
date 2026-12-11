//! The narrative's documented words and rules, one record value at a time
//! (`src/narrate.rs`, module and field documentation): how each enumerated
//! value is named, which clock readings give an entry its time, when an
//! input entry shows a key or a value, how many named keys a `typed` step
//! lists, which facts the document states, where its sections are cut, and
//! how `events` positions and shows records.
//!
//! No mocks: each log is written by the real encoder and read by the strict
//! decoder; `events` reads recordings made by the real assembler.

mod support;

use std::collections::BTreeSet;

use jsbound::narrate::{
    full_entries, step_entries, Entry, What, MAX_EVENT_BODY, MAX_FULL_ENTRIES, MAX_STEP_ENTRIES,
    MAX_TEXT,
};
use jsbound::{
    assemble, decode_log, encode_batch, encode_log, events, narrate_log, AssembleOptions, BlobRef,
    BoundaryRecording, DecodedLog, Envelope, EventQuery, Finalisation, Record, Termination,
};
use serde_json::{json, Value};
use support::*;

/// `body` between the fixture's `Header` and `Env` and an `End` (`pagehide`)
/// at its last seq.
fn session(body: Vec<Record>) -> Vec<Record> {
    let last_seq = body
        .iter()
        .rev()
        .find_map(|r| match r {
            Record::Gap { last_seq, .. } => Some(*last_seq),
            other => other.seq(),
        })
        .unwrap_or(0);
    let mut records = vec![header(), env()];
    records.extend(body);
    records.push(Record::End {
        last_seq,
        reason: 1,
    });
    records
}

/// The strictly decoded log of `session(body)`.
fn log_of(body: Vec<Record>) -> DecodedLog {
    let log = decode_log(&encode_log(&session(body)).0).expect("the log decodes");
    assert_eq!(log.termination, Termination::Complete);
    log
}

fn full(body: Vec<Record>) -> Vec<Entry> {
    full_entries(&log_of(body))
}

fn narrative(body: Vec<Record>) -> Value {
    narrate_log(&log_of(body), RECORDING_ID)
}

/// `session(body)` as one batch through the real assembler, read back by
/// the verifying reader.
fn recording(body: Vec<Record>) -> BoundaryRecording {
    let records = session(body);
    let seqs: Vec<u64> = records.iter().filter_map(Record::seq).collect();
    let envelope = Envelope {
        session_id: SESSION_ID.into(),
        batch_seq: 0,
        first_seq: seqs[0],
        last_seq: *seqs.last().unwrap(),
        dropped: Vec::new(),
        build_hash: BUILD_HASH.into(),
        is_final: true,
    };
    let options = AssembleOptions {
        recording_id: RECORDING_ID.into(),
        finalisation: Finalisation::Ended,
        refused_batches: BTreeSet::new(),
    };
    let assembled = assemble(&[encode_batch(&envelope, &records)], &options).unwrap();
    BoundaryRecording::read(assembled.container).unwrap()
}

fn input(seq: u64, ty: &str, target: &str, props: &str, label: &str) -> Record {
    Record::Input {
        seq,
        task_id: seq,
        r#type: ty.into(),
        target: target.into(),
        props: props.into(),
        label: label.into(),
    }
}

fn clock(seq: u64, src: u8, value: f64) -> Record {
    Record::Clock {
        seq,
        src,
        bits: value.to_bits(),
    }
}

fn mark(seq: u64, name: &str) -> Record {
    Record::Mark {
        seq,
        name: name.into(),
        data: "null".into(),
    }
}

fn effect(seq: u64, target: &str, effect: u8, value: &str) -> Record {
    Record::DomEffect {
        seq,
        target: target.into(),
        effect,
        value: value.into(),
    }
}

fn request(seq: u64, req_id: u64, api: u8) -> Record {
    Record::NetRequest {
        seq,
        req_id,
        api,
        method: "GET".into(),
        url: "https://shop.example/r".into(),
        body_digest: String::new(),
    }
}

fn response(seq: u64, req_id: u64, outcome: u8, body: Vec<u8>) -> Record {
    Record::NetResponse {
        seq,
        req_id,
        outcome,
        status: 200,
        status_text: "OK".into(),
        url: String::new(),
        redirected: 0,
        response_type: 0,
        headers: "[]".into(),
        body: BlobRef::Inline(body),
    }
}

/// A `Navigation` entry names how the URL changed: `kind` 1 to 5 are
/// `pushState`, `replaceState`, `popstate`, `hashchange` and `unload`.
#[test]
fn navigation_entries_name_how_the_url_changed() {
    let body = (1..=5u8)
        .map(|kind| Record::Navigation {
            seq: u64::from(kind),
            kind,
            url: format!("https://shop.example/{kind}"),
        })
        .collect();
    let hows: Vec<&str> = full(body)
        .iter()
        .map(|e| match &e.what {
            What::Navigation { how, .. } => *how,
            other => panic!("{other:?}"),
        })
        .collect();
    assert_eq!(
        hows,
        [
            "pushState",
            "replaceState",
            "popstate",
            "hashchange",
            "unload"
        ]
    );
}

/// A `Network` entry names its API (`api` 1 to 5: `fetch`, `xhr`, `beacon`,
/// `websocket`, `eventsource`) and its response's outcome (`outcome` 2 to 4:
/// `network-error`, `abort`, `timeout`, with no status); outcomes 1 and 5
/// are responses, and only a response shows its status.
#[test]
fn network_entries_name_the_api_and_the_outcome() {
    let mut body = Vec::new();
    for i in 1..=5u8 {
        let seq = u64::from(i) * 2 - 1;
        body.push(request(seq, u64::from(i), i));
        body.push(response(seq + 1, u64::from(i), i, Vec::new()));
    }
    let seen: Vec<(&str, &str, Option<u16>)> = full(body)
        .iter()
        .map(|e| match &e.what {
            What::Network {
                api,
                outcome,
                status,
                ..
            } => (*api, *outcome, *status),
            other => panic!("{other:?}"),
        })
        .collect();
    assert_eq!(
        seen,
        [
            ("fetch", "response", Some(200)),
            ("xhr", "network-error", None),
            ("beacon", "abort", None),
            ("websocket", "timeout", None),
            ("eventsource", "response", Some(200)),
        ]
    );
}

/// A `Gap` entry names its reason: 1 `client-ring-overflow`, 2
/// `batch-never-arrived`, 3 `batch-refused`.
#[test]
fn gap_entries_name_their_reason() {
    let body = vec![
        Record::Gap {
            first_seq: 1,
            last_seq: 1,
            reason: 1,
        },
        Record::Gap {
            first_seq: 2,
            last_seq: 3,
            reason: 2,
        },
        Record::Gap {
            first_seq: 4,
            last_seq: 4,
            reason: 3,
        },
    ];
    let reasons: Vec<&str> = full(body)
        .iter()
        .map(|e| match &e.what {
            What::Gap { reason, .. } => *reason,
            other => panic!("{other:?}"),
        })
        .collect();
    assert_eq!(
        reasons,
        [
            "client-ring-overflow",
            "batch-never-arrived",
            "batch-refused"
        ]
    );
}

/// A text is cut only when it is longer than `MAX_TEXT` (512) characters:
/// one of exactly 512 is shown whole, one of 513 as 511 and `…`.
#[test]
fn a_text_of_exactly_max_text_characters_is_shown_whole() {
    let name_of = |len: usize| {
        let e = &full(vec![mark(1, &"m".repeat(len))])[0];
        match &e.what {
            What::Mark { name, .. } => name.clone(),
            other => panic!("{other:?}"),
        }
    };
    assert_eq!(name_of(MAX_TEXT), "m".repeat(MAX_TEXT));
    assert_eq!(
        name_of(MAX_TEXT + 1),
        format!("{}\u{2026}", "m".repeat(MAX_TEXT - 1))
    );
}

/// An entry's time is the first clock reading at or after its record in
/// the same task, else the last reading before it. A reading is a
/// `Date.now()` (src 1) or `new Date()` (src 3), or a monotonic reading
/// (src 2, 4 or 5) added to `performance.timeOrigin` (src 7); a reading
/// that is not a finite number is none. A `Task` or a `DocTask` record
/// ends a task.
#[test]
fn entry_times_follow_the_documented_clock_rules() {
    let time = |body: Vec<Record>| full(body)[0].time;
    // `new Date()` is a wall-clock reading.
    assert_eq!(time(vec![mark(1, "a"), clock(2, 3, 1000.0)]), Some(1000.0));
    // An event's `timeStamp` is monotonic, from the time origin.
    assert_eq!(
        time(vec![clock(1, 7, 1.0e12), mark(2, "a"), clock(3, 5, 12.5)]),
        Some(1.0e12 + 12.5)
    );
    // The first reading after the record, in its task, wins over the last
    // one before it.
    assert_eq!(
        time(vec![clock(1, 1, 1000.0), mark(2, "a"), clock(3, 1, 2000.0)]),
        Some(2000.0)
    );
    // A reading that is not finite is no reading.
    for bad in [f64::NAN, f64::INFINITY] {
        assert_eq!(
            time(vec![clock(1, 1, 1000.0), mark(2, "a"), clock(3, 1, bad)]),
            Some(1000.0)
        );
    }
    // A `DocTask` ends the task: the reading after it is another task's.
    let doc_task = Record::DocTask {
        seq: 3,
        kind: 2,
        src: String::new(),
        target: String::new(),
        event: String::new(),
    };
    assert_eq!(
        time(vec![
            clock(1, 1, 1000.0),
            mark(2, "a"),
            doc_task,
            clock(4, 1, 2000.0)
        ]),
        Some(1000.0)
    );
}

/// The document's `start_time` is the first clock reading of the session,
/// which can precede the time of its first entry.
#[test]
fn the_start_time_is_the_first_reading() {
    let task = Record::Task {
        seq: 2,
        task_id: 2,
        kind: 1,
    };
    let body = vec![clock(1, 1, 1000.0), task, mark(3, "a"), clock(4, 1, 2000.0)];
    assert_eq!(full(body.clone())[0].time, Some(2000.0));
    let n = narrative(body);
    assert_eq!(n["start_time"], 1000.0);
    assert_eq!(n["end_time"], 2000.0);
}

/// An input entry shows a `key` only for a keyboard event, and a `value`
/// only after an `input` or `change` event; a checkbox's value is `checked`
/// or `unchecked` (`DomEffect` effect 2).
#[test]
fn input_entries_show_a_key_only_for_keyboard_events_and_a_value_only_after_a_change() {
    let entries = full(vec![
        effect(1, "path:#q", 1, "\"ab\""),
        input(2, "keydown", "path:#q", r#"{"key":"b"}"#, "Search"),
        input(3, "click", "path:#q", r#"{"key":"b"}"#, "Search"),
        input(4, "input", "path:#q", "{}", "Search"),
        effect(5, "path:#c", 2, "true"),
        input(6, "change", "path:#c", "{}", "Remember me"),
        effect(7, "path:#c", 2, "false"),
        input(8, "change", "path:#c", "{}", "Remember me"),
    ]);
    let shown: Vec<(&str, Option<&str>, Option<&str>)> = entries
        .iter()
        .map(|e| match &e.what {
            What::Input {
                event, key, value, ..
            } => (event.as_str(), key.as_deref(), value.as_deref()),
            other => panic!("{other:?}"),
        })
        .collect();
    assert_eq!(
        shown,
        [
            ("keydown", Some("b"), None),
            ("click", None, None),
            ("input", None, Some("ab")),
            ("change", None, Some("checked")),
            ("change", None, Some("unchecked")),
        ]
    );
}

/// A `typed` step lists at most 32 of the named keys pressed (`Tab`,
/// `Enter`, …), the first ones.
#[test]
fn a_typed_step_lists_at_most_32_named_keys() {
    let tabs: Vec<Record> = (1..=33)
        .map(|seq| input(seq, "keydown", "path:#q", r#"{"key":"Tab"}"#, "Search"))
        .collect();
    let steps = step_entries(&full(tabs));
    assert_eq!(steps.len(), 1);
    match &steps[0].what {
        What::Typed {
            characters,
            named_keys,
            ..
        } => {
            assert_eq!(*characters, 0);
            assert_eq!(named_keys, &vec!["Tab".to_string(); 32]);
        }
        other => panic!("{other:?}"),
    }
}

/// The document's facts: a session with a `Gap` is not replayable even with
/// no `Refusal`, and `arms` lists the experiment arms only when every value
/// is a string.
#[test]
fn the_documents_facts_read_the_log() {
    let n = narrative(vec![
        mark(1, "a"),
        Record::Gap {
            first_seq: 2,
            last_seq: 2,
            reason: 2,
        },
        mark(3, "b"),
    ]);
    assert_eq!(n["replayable"], false);
    // Negative control: the same session with no Gap is replayable.
    assert_eq!(narrative(vec![mark(1, "a")])["replayable"], true);

    let mut records = session(vec![mark(1, "a")]);
    let arms = |records: &mut Vec<Record>, value: &str| {
        if let Record::Env { arms, .. } = &mut records[1] {
            *arms = value.to_string();
        }
        let log = decode_log(&encode_log(records).0).unwrap();
        narrate_log(&log, RECORDING_ID)["arms"].clone()
    };
    assert_eq!(
        arms(&mut records, r#"{"checkout":"b"}"#),
        json!({"checkout": "b"})
    );
    assert_eq!(arms(&mut records, r#"{"checkout":"b","n":1}"#), json!({}));
}

/// An `Error` entry's source is its first frame's `url:line`, and there is
/// none when that frame has no URL.
#[test]
fn an_error_without_a_url_has_no_source() {
    let error = |frames: &str| Record::Error {
        seq: 1,
        kind: 2,
        message: "boom".into(),
        frames: frames.into(),
    };
    let e = &full(vec![error(r#"[{"line":3,"col":1,"fn":"f"}]"#)])[0];
    assert_eq!(e.text, "unhandledrejection: boom");
    let e = &full(vec![error(
        r#"[{"url":"https://shop.example/a.js","line":3}]"#,
    )])[0];
    assert_eq!(
        e.text,
        "unhandledrejection: boom at https://shop.example/a.js:3"
    );
}

/// `summary` and `steps` keep up to 5000 entries and `full` up to 20000;
/// a section at its limit is whole, so it is not reported truncated.
#[test]
fn sections_at_their_limit_are_not_truncated() {
    let marks = |n: usize| -> Vec<Record> { (1..=n as u64).map(|s| mark(s, "m")).collect() };
    let n = narrative(marks(MAX_STEP_ENTRIES));
    assert_eq!(n["summary"].as_array().unwrap().len(), MAX_STEP_ENTRIES);
    assert_eq!(n["summary_truncated"], false);
    assert_eq!(n["steps_truncated"], false);
    let n = narrative(marks(MAX_STEP_ENTRIES + 1));
    assert_eq!(n["summary"].as_array().unwrap().len(), MAX_STEP_ENTRIES);
    assert_eq!(n["summary_truncated"], true);

    let n = narrative(marks(MAX_FULL_ENTRIES));
    assert_eq!(n["full"].as_array().unwrap().len(), MAX_FULL_ENTRIES);
    assert_eq!(n["full_truncated"], false);
    let n = narrative(marks(MAX_FULL_ENTRIES + 1));
    assert_eq!(n["full"].as_array().unwrap().len(), MAX_FULL_ENTRIES);
    assert_eq!(n["full_truncated"], true);
}

/// `events` positions `End` at its `last_seq` (so a range ending at the
/// last seq serves it), and shows a body of up to `MAX_EVENT_BODY` (4096)
/// bytes as text and a longer one as its length only.
#[test]
fn events_position_end_at_its_last_seq_and_show_bodies_up_to_4_kib() {
    let rec = recording(vec![
        request(1, 1, 1),
        response(2, 1, 1, vec![b'a'; MAX_EVENT_BODY]),
        request(3, 2, 1),
        response(4, 2, 1, vec![b'b'; MAX_EVENT_BODY + 1]),
    ]);
    let query = |seq_from: u64, seq_to: u64| EventQuery {
        seq_from,
        seq_to,
        kinds: Vec::new(),
        limit: 10,
    };
    let at = events(&rec, &query(4, 4));
    let kinds: Vec<&str> = at["events"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["record"].as_str().unwrap())
        .collect();
    assert_eq!(kinds, ["NetResponse", "End"]);
    assert_eq!(
        at["events"][0]["body"],
        json!({"len": MAX_EVENT_BODY + 1, "omitted": true})
    );
    let at = events(&rec, &query(2, 2));
    assert_eq!(
        at["events"][0]["body"],
        json!({"len": MAX_EVENT_BODY, "text": "a".repeat(MAX_EVENT_BODY)})
    );
}
