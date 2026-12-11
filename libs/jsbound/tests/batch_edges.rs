//! The uploaded batch (Boundary-Ingest.md §4) at the edges of its rules: a
//! body cut inside its prefix, an envelope at the 4 KiB limit, a batch that
//! carries no frame, and the envelope's hex identifiers and `dropped`
//! ranges either side of what they admit.
//!
//! The shared batch vectors pin one input per refusal; these tests pin the
//! inputs on both sides of each limit. No mocks: every body is written by
//! the real batch encoder (or by hand where the envelope must be malformed)
//! and read by the real parser.

mod support;

use jsbound::batch::{BATCH_MAGIC, BATCH_VERSION, MAX_ENVELOPE_LEN};
use jsbound::{encode_batch, parse_batch, BatchError, Envelope, Record};
use support::{BUILD_HASH, SESSION_ID};

fn envelope() -> Envelope {
    Envelope {
        session_id: SESSION_ID.into(),
        batch_seq: 1,
        first_seq: 4,
        last_seq: 4,
        dropped: Vec::new(),
        build_hash: BUILD_HASH.into(),
        is_final: false,
    }
}

fn clock(seq: u64) -> Record {
    Record::Clock {
        seq,
        src: 1,
        bits: 0x4279_0000_0000_0000 + seq,
    }
}

/// A batch body with `json` as its envelope, byte for byte, and `records`.
fn body_with_json(json: &[u8], records: &[Record]) -> Vec<u8> {
    let mut out = BATCH_MAGIC.to_vec();
    out.push(BATCH_VERSION);
    out.extend_from_slice(&(json.len() as u32).to_le_bytes());
    out.extend_from_slice(json);
    out.extend_from_slice(&jsbound::encode_frames(records));
    out
}

fn refusal(body: &[u8]) -> BatchError {
    parse_batch(body).expect_err("the batch is refused")
}

/// Every cut of a body inside its five-byte prefix or its envelope length is
/// refused as `Truncated`, never read past its end; the magic alone (four
/// bytes) is such a cut.
#[test]
fn a_body_cut_inside_its_prefix_is_truncated() {
    let whole = encode_batch(&envelope(), &[clock(4)]);
    for cut in 0..9 {
        let e = refusal(&whole[..cut]);
        assert_eq!(e.name(), "Truncated", "cut at {cut}: {e}");
    }
    // Negative control: the whole body parses.
    assert_eq!(parse_batch(&whole).unwrap().records.len(), 1);
}

/// An envelope may be exactly 4 KiB (Boundary-Ingest.md §4); one byte more
/// is `EnvelopeTooLarge`. JSON admits trailing whitespace, so the same
/// envelope padded to the limit is the same envelope.
#[test]
fn an_envelope_of_exactly_4_kib_is_accepted() {
    let mut json = serde_json::to_vec(&envelope()).unwrap();
    json.resize(MAX_ENVELOPE_LEN as usize, b' ');
    let batch = parse_batch(&body_with_json(&json, &[clock(4)]))
        .expect("a 4096-byte envelope is within the limit");
    assert_eq!(batch.envelope, envelope());
    assert_eq!(batch.records.len(), 1);

    json.push(b' ');
    assert_eq!(
        refusal(&body_with_json(&json, &[clock(4)])),
        BatchError::EnvelopeTooLarge(MAX_ENVELOPE_LEN + 1)
    );
}

/// A body that ends right after its envelope is a batch with no records:
/// an envelope with nothing cut off is not a truncation.
#[test]
fn a_batch_with_no_frames_parses_to_no_records() {
    let e = Envelope {
        first_seq: 0,
        last_seq: 0,
        dropped: vec![[4, 6]],
        ..envelope()
    };
    let batch = parse_batch(&encode_batch(&e, &[])).expect("an envelope-only batch parses");
    assert_eq!(batch.envelope, e);
    assert!(batch.records.is_empty());

    // Negative control: one byte of a frame after the envelope is a cut.
    let mut cut = encode_batch(&e, &[]);
    cut.push(1);
    assert_eq!(refusal(&cut).name(), "Truncated");
}

/// `session_id` is exactly 32 and `build_hash` exactly 64 lowercase hex
/// digits: a letter past `f`, or one digit too many, is `BadEnvelope` like
/// an uppercase digit or a digit too few.
#[test]
fn envelope_identifiers_are_exactly_lowercase_hex_of_their_length() {
    let bad = |e: Envelope| {
        let err = refusal(&encode_batch(&e, &[clock(4)]));
        assert!(matches!(err, BatchError::BadEnvelope(_)), "{e:?}: {err}");
    };
    let g_digit = format!("g{}", &SESSION_ID[1..]);
    bad(Envelope {
        session_id: g_digit,
        ..envelope()
    });
    bad(Envelope {
        session_id: format!("{SESSION_ID}0"),
        ..envelope()
    });
    bad(Envelope {
        build_hash: format!("z{}", &BUILD_HASH[1..]),
        ..envelope()
    });
    bad(Envelope {
        build_hash: format!("{BUILD_HASH}0"),
        ..envelope()
    });
    // Negative control: every lowercase hex digit is accepted.
    let ok = Envelope {
        session_id: "0123456789abcdef0123456789abcdef".into(),
        build_hash: "fedcba9876543210".repeat(4),
        ..envelope()
    };
    assert_eq!(
        parse_batch(&encode_batch(&ok, &[clock(4)]))
            .unwrap()
            .envelope,
        ok
    );
}

/// A `dropped` range is an inclusive seq range: one seq (`[a, a]`) is a
/// range, a range that starts at seq 0 (before the first seq) or runs
/// backwards is `BadEnvelope`.
#[test]
fn a_dropped_range_of_one_seq_is_a_range() {
    let with = |dropped: Vec<[u64; 2]>| {
        parse_batch(&encode_batch(
            &Envelope {
                dropped,
                ..envelope()
            },
            &[clock(4)],
        ))
    };
    assert_eq!(with(vec![[2, 2]]).unwrap().envelope.dropped, vec![[2, 2]]);
    for bad in [vec![[0, 2]], vec![[3, 2]]] {
        let err = with(bad.clone()).unwrap_err();
        assert!(matches!(err, BatchError::BadEnvelope(_)), "{bad:?}: {err}");
    }
}
