//! The assembler's rules at their edges (JS-Boundary-Recording.md §5.6,
//! Boundary-Ingest.md §5): which `seq` holes it explains and how, which
//! bodies it moves to `jsbound.blb`, which batches it refuses, and what the
//! summary it writes for the ingest reads from `Env`.
//!
//! No mocks: every batch is written by the real batch and frame encoders and
//! assembled by the real assembler; the recordings are read back through
//! `BoundaryRecording`, which decodes the log strictly.

mod support;

use std::collections::BTreeSet;

use sha2::{Digest, Sha256};

use jsbound::record::gap_reason;
use jsbound::{
    assemble, encode_batch, AssembleOptions, Assembled, BlobRef, BoundaryRecording, Envelope,
    Finalisation, Record,
};
use support::*;

fn options() -> AssembleOptions {
    AssembleOptions {
        recording_id: RECORDING_ID.into(),
        finalisation: Finalisation::Ended,
        refused_batches: BTreeSet::new(),
    }
}

fn bodies(batches: &[StagedBatch]) -> Vec<Vec<u8>> {
    batches.iter().map(StagedBatch::body).collect()
}

fn assembled(batches: &[StagedBatch]) -> Assembled {
    assemble(&bodies(batches), &options()).unwrap_or_else(|e| panic!("assembly refused: {e}"))
}

fn refusal(batches: &[StagedBatch]) -> &'static str {
    match assemble(&bodies(batches), &options()) {
        Ok(_) => panic!("the batches assembled"),
        Err(e) => e.name(),
    }
}

fn read(batches: &[StagedBatch]) -> BoundaryRecording {
    BoundaryRecording::read(assembled(batches).container).expect("the recording reads back")
}

fn gaps(rec: &BoundaryRecording) -> Vec<(u64, u64, u8)> {
    rec.log
        .records
        .iter()
        .filter_map(|r| match r {
            Record::Gap {
                first_seq,
                last_seq,
                reason,
            } => Some((*first_seq, *last_seq, *reason)),
            _ => None,
        })
        .collect()
}

/// The fixture session with its `Env`'s `url`, `arms` and `traceparent`
/// replaced.
fn session_with_env(url: &str, arms: &str, traceparent: &str) -> Vec<StagedBatch> {
    let mut batches = session_batches();
    let Record::Env {
        ua,
        ua_major,
        viewport_w,
        viewport_h,
        dpr,
        locale,
        tz,
        fonts_digest,
        color_scheme,
        reduced_motion,
        referrer_origin,
        ..
    } = env()
    else {
        unreachable!()
    };
    batches[0].records[1] = Record::Env {
        ua,
        ua_major,
        viewport_w,
        viewport_h,
        dpr,
        locale,
        tz,
        fonts_digest,
        color_scheme,
        reduced_motion,
        arms: arms.into(),
        url: url.into(),
        referrer_origin,
        traceparent: traceparent.into(),
    };
    batches
}

fn trace_id(traceparent: &str) -> Option<String> {
    let batches = session_with_env("https://shop.example/", "{}", traceparent);
    assembled(&batches).summary.trace_id
}

/// The summary's `trace_id` is read only from a well-formed W3C
/// `traceparent` (<https://www.w3.org/TR/trace-context/#traceparent-header>):
/// version `ff` is invalid, version `00` has exactly four fields, a later
/// version is read by the version-00 rules with further fields ignored, the
/// flags are two hex digits, and neither id may be all zeros.
#[test]
fn the_summary_reads_a_trace_id_only_from_a_valid_traceparent() {
    const TRACE: &str = "4bf92f3577b34da6a3ce929d0e0e4736";
    const PARENT: &str = "00f067aa0ba902b7";
    let zeros_32 = "0".repeat(32);
    let zeros_16 = "0".repeat(16);
    // Negative controls: the valid forms give the trace id.
    for valid in [
        format!("00-{TRACE}-{PARENT}-01"),
        format!("00-{TRACE}-{PARENT}-00"),
        format!("01-{TRACE}-{PARENT}-01-a-later-field"),
    ] {
        assert_eq!(trace_id(&valid).as_deref(), Some(TRACE), "{valid}");
    }
    for invalid in [
        format!("ff-{TRACE}-{PARENT}-01"),
        format!("00-{TRACE}-{PARENT}-01-extra"),
        format!("00-{TRACE}-{PARENT}"),
        format!("00-{TRACE}-{PARENT}-1"),
        format!("00-{TRACE}-{PARENT}-0g"),
        format!("00-{zeros_32}-{PARENT}-01"),
        format!("00-{TRACE}-{zeros_16}-01"),
        format!("00-{}-{PARENT}-01", TRACE.to_uppercase()),
    ] {
        assert_eq!(trace_id(&invalid), None, "{invalid}");
    }
}

/// `meta.dat`'s `program` (and the summary's) is `Env.url` without its query
/// and without its fragment, whichever of the two the URL has.
#[test]
fn the_program_drops_a_fragment_as_well_as_a_query() {
    let program = |url: &str| {
        let a = assembled(&session_with_env(url, "{}", ""));
        let meta = codetracer_trace_writer::meta_dat::decode_meta_dat(&a.members.meta_dat).unwrap();
        assert_eq!(meta.program, a.summary.program);
        a.summary.program
    };
    assert_eq!(
        program("https://shop.example/cart#top"),
        "https://shop.example/cart"
    );
    assert_eq!(
        program("https://shop.example/cart?a=1"),
        "https://shop.example/cart"
    );
    assert_eq!(
        program("https://shop.example/a#b?c"),
        "https://shop.example/a"
    );
    assert_eq!(
        program("https://shop.example/cart"),
        "https://shop.example/cart"
    );
}

/// The `recording_id` is a canonical, therefore lowercase, UUIDv7.
#[test]
fn an_uppercase_recording_id_is_refused() {
    let mut o = options();
    o.recording_id = RECORDING_ID.to_uppercase();
    let err = assemble(&bodies(&session_batches()), &o).unwrap_err();
    assert_eq!(err.name(), "BadRecordingId", "{err}");
    // Negative control: the lowercase form assembles.
    assert!(assemble(&bodies(&session_batches()), &options()).is_ok());
}

/// A hole the client dropped in pieces (`dropped` ranges that touch) is one
/// hole: one `Gap` with reason 1 covers all of it.
#[test]
fn touching_dropped_ranges_make_one_gap() {
    let mut batches = session_batches();
    batches[1]
        .records
        .retain(|r| !matches!(r.seq(), Some(5 | 6)));
    batches[2].dropped = vec![[5, 5], [6, 6]];
    assert_eq!(
        gaps(&read(&batches)),
        vec![(5, 6, gap_reason::CLIENT_RING_OVERFLOW)]
    );
    // The same pieces from two batches' envelopes.
    batches[2].dropped = vec![[6, 6]];
    batches[3].dropped = vec![[5, 5]];
    assert_eq!(
        gaps(&read(&batches)),
        vec![(5, 6, gap_reason::CLIENT_RING_OVERFLOW)]
    );
}

/// A seq an envelope declares dropped while a batch carries it is refused
/// (`DroppedOverlapsRecords`), even where the log would otherwise have no
/// hole at all.
#[test]
fn a_dropped_seq_that_a_batch_carries_is_refused() {
    let mut batches = session_batches();
    batches[2].dropped = vec![[5, 5]];
    assert_eq!(refusal(&batches), "DroppedOverlapsRecords");
    // Negative control: the same range for a seq nobody carries.
    batches[1].records.retain(|r| r.seq() != Some(5));
    assert_eq!(
        gaps(&read(&batches)),
        vec![(5, 5, gap_reason::CLIENT_RING_OVERFLOW)]
    );
}

/// A seq that goes backwards inside the batches is left to the strict
/// decoder, which refuses it by name (`SeqDiscontinuity`), rather than read
/// as the start of a hole.
#[test]
fn a_repeated_seq_is_refused_as_a_seq_discontinuity() {
    let mut batches = session_batches();
    batches[0].records.push(record_at(2));
    assert_eq!(refusal(&batches), "SeqDiscontinuity");
}

/// A hole between two consecutive batches is unexplained even when an
/// earlier batch is missing: only the batch numbers between the batch that
/// carried the previous seq and the one that carries the next explain it.
#[test]
fn a_hole_between_consecutive_batches_is_not_explained_by_an_earlier_missing_batch() {
    // Batch 1 never arrived (a Gap 4..6 explains it); batches 2 and 3 are
    // consecutive, but seq 10 is in neither.
    let mut batches = session_batches();
    batches.retain(|b| b.batch_seq != 1);
    let rec = read(&batches);
    assert_eq!(gaps(&rec), vec![(4, 6, gap_reason::BATCH_NEVER_ARRIVED)]);
    batches[2].records.retain(|r| r.seq() != Some(10));
    assert_eq!(refusal(&batches), "UnexplainedGap");
}

/// A body of exactly 1024 bytes stays inline in `jsbound.log` (§5.2: inline
/// bodies are at most 1024 bytes); 1025 bytes move to `jsbound.blb`.
#[test]
fn a_body_of_exactly_1024_bytes_stays_inline() {
    let with_body = |len: usize| {
        let mut batches = session_batches();
        batches[1].records[1] = Record::NetResponse {
            seq: 5,
            req_id: 1,
            outcome: 1,
            status: 200,
            status_text: String::new(),
            url: String::new(),
            redirected: 0,
            response_type: 0,
            headers: "[]".into(),
            body: BlobRef::Inline(vec![b'x'; len]),
        };
        let rec = read(&batches);
        let body = rec
            .log
            .records
            .iter()
            .find(|r| r.seq() == Some(5))
            .and_then(Record::blob)
            .cloned()
            .unwrap();
        (body, rec)
    };
    let (body, _) = with_body(1024);
    assert_eq!(body, BlobRef::Inline(vec![b'x'; 1024]));
    let (body, rec) = with_body(1025);
    let sha256: [u8; 32] = Sha256::digest(vec![b'x'; 1025]).into();
    assert_eq!(body, BlobRef::Ref { sha256, len: 1025 });
    assert_eq!(rec.blobs.get(&sha256), Some(&vec![b'x'; 1025][..]));
}

/// A recorder's reference to a body (`blobref` kind 1) resolves only against
/// bodies earlier records carried: a reference to a body that only a later
/// record carries is `MissingBlob`.
#[test]
fn a_reference_resolves_only_against_earlier_bodies() {
    let large = large_body();
    let reference = |seq: u64| Record::NetResponse {
        seq,
        req_id: 3,
        outcome: 1,
        status: 200,
        status_text: String::new(),
        url: String::new(),
        redirected: 0,
        response_type: 0,
        headers: "[]".into(),
        body: BlobRef::Ref {
            sha256: Sha256::digest(&large).into(),
            len: large.len() as u64,
        },
    };
    // Seq 5 carries the body inline. Negative control: seq 7 refers to it.
    let mut batches = session_batches();
    batches[2].records[0] = reference(7);
    let rec = read(&batches);
    assert_eq!(rec.blobs.len(), 1);
    // Seq 2 refers to it before any record carried it.
    let mut batches = session_batches();
    batches[0].records[3] = reference(2);
    assert_eq!(refusal(&batches), "MissingBlob");
}

/// Every batch names one session and one build, and the `Header` names the
/// same ones: a batch with another `build_hash`, or a `Header` whose
/// `session_id` or `build_hash` differs from the envelopes', is refused as
/// `SessionMismatch`.
#[test]
fn batches_and_header_must_name_one_session_and_build() {
    let other_build = "bb".repeat(32);
    let other_session = "ff".repeat(16);

    let staged = session_batches();
    let mut bodies_ = bodies(&staged);
    let b2 = &staged[2];
    bodies_[2] = encode_batch(
        &Envelope {
            session_id: SESSION_ID.into(),
            batch_seq: 2,
            first_seq: 7,
            last_seq: 9,
            dropped: Vec::new(),
            build_hash: other_build.clone(),
            is_final: false,
        },
        &b2.records,
    );
    let err = assemble(&bodies_, &options()).unwrap_err();
    assert_eq!(err.name(), "SessionMismatch", "{err}");

    for (session_id, build_hash) in [
        (other_session.as_str(), BUILD_HASH),
        (SESSION_ID, other_build.as_str()),
    ] {
        let mut batches = session_batches();
        let Record::Header {
            vocab,
            protocol_level,
            recorder_id,
            framework,
            prev_session,
            capabilities,
            ..
        } = header()
        else {
            unreachable!()
        };
        batches[0].records[0] = Record::Header {
            vocab,
            protocol_level,
            recorder_id,
            framework,
            build_hash: build_hash.into(),
            session_id: session_id.into(),
            prev_session,
            capabilities,
        };
        assert_eq!(
            refusal(&batches),
            "SessionMismatch",
            "{session_id} {build_hash}"
        );
    }
    // Negative control: the fixture session agrees with itself.
    assert!(assemble(&bodies(&session_batches()), &options()).is_ok());
}
