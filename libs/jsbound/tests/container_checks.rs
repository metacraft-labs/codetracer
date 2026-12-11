//! The boundary recording container read back (CTFS-Binary-Format.md §4.8,
//! JS-Boundary-Recording.md §5.1, §5.4, §5.5): what makes a container a
//! boundary recording, and each thing the verifying reader
//! (`BoundaryRecording`) refuses: a member it does not know, a `meta.dat`
//! for another vocabulary, a log that does not end, a `jsbound.blb` that
//! stores a body twice or under a hash that is not its own, a reference at
//! the wrong length, and a `jsbound.chk` that is not a whole number of rows.
//!
//! No mocks: the members come from the real assembler, the containers are
//! written by the real CTFS writer, and every check is the real reader's.

mod support;

use std::collections::BTreeSet;

use sha2::{Digest, Sha256};

use codetracer_ctfs::{CompressionMethod, CtfsReader, CtfsWriter};
use codetracer_trace_writer::meta_dat::encode_meta_dat;
use jsbound::container::{
    check_blob_refs, decode_checkpoint_index, encode_checkpoint_index, is_boundary_recording,
    is_boundary_recording_file, write_container, BlobStore, CheckpointRow, BLOCK_SIZE, MEMBERS,
};
use jsbound::{
    assemble, encode_log, AssembleOptions, BlobRef, BoundaryRecording, ContainerError,
    Finalisation, Members, Record, Termination,
};
use support::*;

/// The members of the fixture session, as the assembler writes them.
fn members() -> Members {
    let bodies: Vec<Vec<u8>> = session_batches().iter().map(StagedBatch::body).collect();
    let options = AssembleOptions {
        recording_id: RECORDING_ID.into(),
        finalisation: Finalisation::Ended,
        refused_batches: BTreeSet::new(),
    };
    assemble(&bodies, &options).unwrap().members
}

/// A closed CTFS container holding `files` (name, bytes), in that order.
fn container(files: &[(&str, &[u8])]) -> Vec<u8> {
    let mut w =
        CtfsWriter::create_in_memory(BLOCK_SIZE, files.len() as u32, CompressionMethod::None)
            .unwrap();
    for (name, bytes) in files {
        let handle = w.add_file(name).unwrap();
        if !bytes.is_empty() {
            w.write(handle, bytes).unwrap();
        }
    }
    w.finish_to_bytes().unwrap()
}

fn read_error(bytes: Vec<u8>) -> ContainerError {
    BoundaryRecording::read(bytes).expect_err("the reader refuses the container")
}

/// A boundary recording is recognised by its `jsbound.log` member together
/// with a `meta.dat` whose `recorder_id` is `codetracer-js-boundary/…`
/// (§5.1): a container lacking either is not one, so a reader that does not
/// replay boundary logs does not mistake another recording for one.
#[test]
fn a_boundary_recording_needs_its_log_and_its_recorder_id() {
    let m = members();
    let is_one =
        |bytes: Vec<u8>| is_boundary_recording(&mut CtfsReader::from_bytes(bytes).unwrap());
    // Negative control: the assembled recording is one.
    assert!(is_one(write_container(&m).unwrap()));

    let other_meta = encode_meta_dat(RECORDING_ID, "p", &[], "", "codetracer-python/1", 0);
    assert!(!is_one(container(&[
        ("meta.dat", &other_meta[..]),
        ("jsbound.log", &m.log[..]),
    ])));
    assert!(!is_one(container(&[
        ("meta.dat", &m.meta_dat[..]),
        ("other.log", &m.log[..])
    ])));

    // The same through a file.
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("r.ct");
    std::fs::write(&path, write_container(&m).unwrap()).unwrap();
    assert!(is_boundary_recording_file(&path));
    std::fs::write(
        &path,
        container(&[("meta.dat", &other_meta[..]), ("jsbound.log", &m.log[..])]),
    )
    .unwrap();
    assert!(!is_boundary_recording_file(&path));
}

/// The reader accepts exactly the four members of §4.8: a fifth member is
/// `UnexpectedMember`, named.
#[test]
fn the_reader_refuses_a_member_a_boundary_recording_does_not_have() {
    let m = members();
    let mut files: Vec<(&str, &[u8])> = MEMBERS
        .iter()
        .copied()
        .zip([&m.meta_dat[..], &m.log[..], &m.blb[..], &m.chk[..]])
        .collect();
    // Negative control: the four members alone read back.
    assert!(BoundaryRecording::read(container(&files)).is_ok());
    files.push(("extra.dat", &b"x"[..]));
    assert_eq!(
        read_error(container(&files)),
        ContainerError::UnexpectedMember("extra.dat".into())
    );
}

/// `meta.dat`'s `recorder_id` must be the one of the log's `vocab`
/// (`codetracer-js-boundary/1`): a recording that claims another vocabulary
/// is refused as `MetaDat`.
#[test]
fn the_reader_refuses_a_recorder_id_for_another_vocab() {
    let mut m = members();
    m.meta_dat = encode_meta_dat(
        RECORDING_ID,
        "https://shop.example/cart",
        &[],
        "",
        "codetracer-js-boundary/2",
        0,
    );
    assert!(matches!(
        read_error(write_container(&m).unwrap()),
        ContainerError::MetaDat(_)
    ));
}

/// A stored log must be complete: one that stops at a frame boundary with
/// no `End` is refused as `LogIncomplete(TruncatedUnterminated)`, although
/// every record it holds decodes.
#[test]
fn the_reader_refuses_a_log_without_end() {
    let mut m = members();
    let complete = BoundaryRecording::read(write_container(&m).unwrap()).unwrap();
    let mut records = complete.log.records.clone();
    assert!(matches!(records.pop(), Some(Record::End { .. })));
    m.log = encode_log(&records).0;
    assert_eq!(
        read_error(write_container(&m).unwrap()),
        ContainerError::LogIncomplete(Termination::TruncatedUnterminated)
    );
}

/// `jsbound.blb` is decoded strictly: a body stored twice, or under a key
/// that is not its SHA-256, is a `Blob` error; a body of zero bytes is a
/// body like any other.
#[test]
fn blob_store_decoding_is_strict() {
    let mut store = BlobStore::new();
    let hash = store.insert(b"body".to_vec());
    let encoded = store.encode();
    assert_eq!(BlobStore::decode(&encoded).unwrap(), store);

    let mut twice = encoded.clone();
    twice.extend_from_slice(&encoded);
    assert!(matches!(
        BlobStore::decode(&twice),
        Err(ContainerError::Blob(_))
    ));

    let mut tampered = encoded.clone();
    *tampered.last_mut().unwrap() ^= 1;
    assert!(matches!(
        BlobStore::decode(&tampered),
        Err(ContainerError::Blob(_))
    ));

    let mut empty = BlobStore::new();
    let empty_hash = empty.insert(Vec::new());
    assert_eq!(empty_hash, <[u8; 32]>::from(Sha256::digest(b"")));
    let decoded = BlobStore::decode(&empty.encode()).expect("an empty body decodes");
    assert_eq!(decoded.get(&empty_hash), Some(&b""[..]));
    assert_eq!(decoded.get(&hash), None);
}

/// A `blobref` must name its body at the body's length (spec §5.3 rule 5):
/// the right hash at another length is `MissingBlob`.
#[test]
fn a_reference_at_the_wrong_length_is_missing() {
    let mut store = BlobStore::new();
    let sha256 = store.insert(vec![7u8; 2000]);
    let response = |len: u64| Record::NetResponse {
        seq: 1,
        req_id: 1,
        outcome: 1,
        status: 200,
        status_text: String::new(),
        url: String::new(),
        redirected: 0,
        response_type: 0,
        headers: "[]".into(),
        body: BlobRef::Ref { sha256, len },
    };
    assert_eq!(check_blob_refs(&[response(2000)], &store), Ok(()));
    assert!(matches!(
        check_blob_refs(&[response(1999)], &store),
        Err(ContainerError::MissingBlob(_))
    ));
}

/// `jsbound.chk` is a whole number of 20-byte rows: anything else decodes to
/// no rows at all rather than to the whole rows it starts with.
#[test]
fn a_checkpoint_index_of_partial_rows_does_not_decode() {
    let row = CheckpointRow {
        ordinal: 3,
        seq: 9,
        log_offset: 120,
    };
    let bytes = encode_checkpoint_index(&[row, row]);
    assert_eq!(decode_checkpoint_index(&bytes), Some(vec![row, row]));
    assert_eq!(decode_checkpoint_index(&[]), Some(Vec::new()));
    for cut in [1, 19, 21, 39] {
        assert_eq!(decode_checkpoint_index(&bytes[..cut]), None, "{cut} bytes");
    }
}
