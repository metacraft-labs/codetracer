//! The strict decoder's rules at their edges (JS-Boundary-Recording.md
//! §5.3): the stream prefix cut short, the 64 MiB frame limit, a `Gap` of one
//! seq and one that runs backwards, a seq that would overflow `u64`, and the
//! stream-level rules ([`StreamRules`]) used on their own after `End`.
//!
//! The shared byte vectors pin one input per refusal; these tests pin the
//! inputs either side of each limit, each with its negative control. No
//! mocks: every stream is written by the real encoder and read by the real
//! decoder.

mod support;

use jsbound::decode::StreamRules;
use jsbound::record::MAX_FRAME_LEN;
use jsbound::{decode_log, encode_log, DecodeErrorKind, Record, Termination};
use support::{env, header};

fn clock(seq: u64) -> Record {
    Record::Clock {
        seq,
        src: 1,
        bits: 0x4279_0000_0000_0000 + seq,
    }
}

fn end(last_seq: u64) -> Record {
    Record::End {
        last_seq,
        reason: 1,
    }
}

fn gap(first_seq: u64, last_seq: u64) -> Record {
    Record::Gap {
        first_seq,
        last_seq,
        reason: 2,
    }
}

/// A stream shorter than its five-byte prefix is refused as `BadMagic` as
/// soon as one of its bytes differs from `"CTBL"`, and is a truncation while
/// every byte it has agrees; the five-byte prefix alone is refused for a
/// version other than 1 and is otherwise an empty, unterminated stream.
#[test]
fn a_stream_cut_inside_its_prefix_is_checked_byte_by_byte() {
    for bad in [&b"X"[..], b"CX", b"CTX", b"CTBX"] {
        let e = decode_log(bad).unwrap_err();
        assert_eq!(e.kind, DecodeErrorKind::BadMagic, "{bad:?}: {e}");
        assert_eq!(e.offset, 0);
    }
    // Negative control: the same lengths of the real magic are truncations.
    for good in [&b""[..], b"C", b"CT", b"CTB", b"CTBL"] {
        let d = decode_log(good).unwrap_or_else(|e| panic!("{good:?} refused: {e}"));
        assert_eq!(d.termination, Termination::TruncatedMidRecord, "{good:?}");
        assert!(d.records.is_empty());
    }

    let e = decode_log(b"CTBL\x02").unwrap_err();
    assert_eq!(e.kind, DecodeErrorKind::UnsupportedVersion, "{e}");
    assert_eq!(e.offset, 4);
    // Negative control: version 1 with no frame yet.
    let d = decode_log(b"CTBL\x01").unwrap();
    assert_eq!(d.termination, Termination::TruncatedUnterminated);
    assert!(d.records.is_empty());
}

/// A frame may declare up to 64 MiB (spec §5.3 rule 2): a stream cut inside
/// a frame that declares exactly 64 MiB is a truncation, while one byte more
/// is refused as soon as the length is read, before any body arrives.
#[test]
fn a_frame_may_declare_exactly_64_mib() {
    let (mut log, _) = encode_log(&[header(), env()]);
    let len_at = log.len();
    log.extend_from_slice(&MAX_FRAME_LEN.to_le_bytes());
    log.push(0x44); // the first byte of a Clock body that never arrives
    let d = decode_log(&log).expect("a frame of exactly 64 MiB is within the limit");
    assert_eq!(d.termination, Termination::TruncatedMidRecord);
    assert_eq!(d.records, vec![header(), env()]);

    // Negative control: 64 MiB + 1 is refused at that frame.
    log[len_at..len_at + 4].copy_from_slice(&(MAX_FRAME_LEN + 1).to_le_bytes());
    let e = decode_log(&log).unwrap_err();
    assert_eq!(e.kind, DecodeErrorKind::FrameTooLarge, "{e}");
    assert_eq!(e.offset, len_at as u64);
}

/// A `Gap` may cover a single seq (`first_seq == last_seq`); one whose
/// `last_seq` is below its `first_seq` is `GapMismatch`, even when what
/// follows it would otherwise line up.
#[test]
fn a_gap_of_one_seq_is_accepted_and_a_reversed_gap_is_refused() {
    let one = vec![header(), env(), clock(1), gap(2, 2), clock(3), end(3)];
    let d = decode_log(&encode_log(&one).0).expect("a one-seq Gap decodes");
    assert_eq!(d.termination, Termination::Complete);
    assert_eq!(d.records, one);

    // `Gap{2, 1}` starts at the next seq but ends before it; `End{1}` agrees
    // with the seq before it, so only the Gap rule refuses the stream.
    let reversed = vec![header(), env(), clock(1), gap(2, 1), end(1)];
    let (bytes, offsets) = encode_log(&reversed);
    let e = decode_log(&bytes).unwrap_err();
    assert_eq!(e.kind, DecodeErrorKind::GapMismatch, "{e}");
    assert_eq!(e.offset, offsets[3]);
}

/// A `Gap` that reaches `u64::MAX` leaves no next seq: it is refused as a
/// seq discontinuity at the `Gap`, never wrapped around to seq 0.
#[test]
fn a_seq_range_that_overflows_u64_is_refused() {
    let records = vec![header(), env(), gap(1, u64::MAX), end(u64::MAX)];
    let (bytes, offsets) = encode_log(&records);
    let e = decode_log(&bytes).unwrap_err();
    assert_eq!(e.kind, DecodeErrorKind::SeqDiscontinuity, "{e}");
    assert_eq!(e.offset, offsets[2]);

    // Negative control: the same Gap one seq shorter is a complete stream.
    let records = vec![header(), env(), gap(1, u64::MAX - 1), end(u64::MAX - 1)];
    let d = decode_log(&encode_log(&records).0).unwrap();
    assert_eq!(d.termination, Termination::Complete);
}

/// [`StreamRules`], used on its own (the assembler's layers are usable one
/// by one), refuses every record after `End` as `BytesAfterEnd`, at the
/// offset it is given, whether or not the record would otherwise fit.
#[test]
fn stream_rules_refuse_every_record_after_end() {
    let mut rules = StreamRules::new();
    for (offset, r) in [header(), env(), clock(1), end(1)].iter().enumerate() {
        rules.accept(r, offset as u64).unwrap();
    }
    assert!(rules.ended());
    assert_eq!(rules.last_seq(), 1);
    for (after, offset) in [(clock(2), 40), (end(1), 41), (gap(2, 3), 42)] {
        let e = rules.accept(&after, offset).unwrap_err();
        assert_eq!(e.kind, DecodeErrorKind::BytesAfterEnd, "{after:?}: {e}");
        assert_eq!(e.offset, offset);
    }

    // Negative control: before End, the same Clock is the next seq.
    let mut rules = StreamRules::new();
    for (offset, r) in [header(), env(), clock(1), clock(2)].iter().enumerate() {
        rules.accept(r, offset as u64).unwrap();
    }
    assert!(!rules.ended());
    assert_eq!(rules.last_seq(), 2);
}
