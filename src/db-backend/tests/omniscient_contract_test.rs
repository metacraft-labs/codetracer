//! Contracts of the omniscient origin walk (`omniscient_origin`) and of the
//! omniscient-DB helpers (`omniscient_db`) that hold without the native
//! emulator.
//!
//! The origin tests run `run_omniscient_origin_chain` against an in-memory
//! [`OmniscientDb`] that follows the trait's documented contract, so the
//! walk's own decisions (the extent hint, the per-request hop limit, the
//! classifier-hit accounting, pass-through versus terminal kinds) are checked
//! without the emulator's store. The omniscient-DB tests cover the
//! recording-wide namespace probe and the Rust-side path check of
//! `write_to_path`.

#![allow(clippy::expect_used, clippy::unwrap_used, clippy::panic)]

use std::cell::RefCell;
use std::path::Path;

use db_backend::omniscient_db::{
    CTFS_GLOBAL_LINEHITS_FILE, CTFS_GLOBAL_MEMWRITES_FILE, CTFS_LINEHITS_FILE, CTFS_MEMWRITES_FILE,
    CTFS_PARTIAL_GLOBAL_MEMWRITES_FILE, FfiOmniscientDb, OmniscientDb, Tick, WriteRecord,
    ctfs_has_global_omniscient_namespaces,
};
use db_backend::omniscient_origin::{MCR_OMNISCIENT_DEFAULT_MAX_HOPS, run_omniscient_origin_chain};
use db_backend::origin_metadata_indexer::{NativeOriginIndexer, NativeWrite, OriginMetadataDecoder};
use db_backend::task::{
    CtOriginChainArguments, DEFAULT_ORIGIN_MAX_STEPS_SCANNED, OriginBudget, OriginChain, OriginKind, TerminatorKind,
};
use origin_classifier::OriginKind as ClassifierKind;

// ---------------------------------------------------------------------------
// In-memory OmniscientDb for the origin walk.
// ---------------------------------------------------------------------------

/// In-memory [`OmniscientDb`] following the trait's documented contract:
/// `last_write_before` returns the most recent write whose range overlaps
/// `[addr, addr + size)` with a tick STRICTLY below `tick`. Every lookup is
/// recorded so a test can assert how the walk reads the log.
struct FakeOmniscientDb {
    writes: Vec<WriteRecord>,
    lookups: RefCell<Vec<(u64, u32, Tick)>>,
}

impl FakeOmniscientDb {
    fn new(writes: Vec<WriteRecord>) -> Self {
        FakeOmniscientDb {
            writes,
            lookups: RefCell::new(Vec::new()),
        }
    }

    /// The `(addr, size, tick)` of every `last_write_before` call, in call order.
    fn lookups(&self) -> Vec<(u64, u32, Tick)> {
        self.lookups.borrow().clone()
    }
}

/// True when `[a, a + a_len)` and `[b, b + b_len)` share at least one byte.
/// An empty range shares no byte with anything.
fn ranges_overlap(a: u64, a_len: u32, b: u64, b_len: u32) -> bool {
    a_len > 0 && b_len > 0 && a < b.saturating_add(u64::from(b_len)) && b < a.saturating_add(u64::from(a_len))
}

impl OmniscientDb for FakeOmniscientDb {
    fn last_write_before(&self, addr: u64, size: u32, tick: Tick) -> Option<WriteRecord> {
        self.lookups.borrow_mut().push((addr, size, tick));
        self.writes
            .iter()
            .filter(|w| w.tick < tick && ranges_overlap(addr, size, w.address, w.size))
            .max_by_key(|w| w.tick)
            .copied()
    }

    // The origin walk only calls `last_write_before`; the rest of the query
    // surface is inert here.
    fn value_at(&self, _addr: u64, _size: u32, _tick: Tick) -> Option<Vec<u8>> {
        None
    }

    fn writes_in_range(&self, _addr: u64, _size: u32, _tick_min: Tick, _tick_max: Tick) -> Vec<WriteRecord> {
        Vec::new()
    }

    fn source_line_hits(&self, _file_id: u32, _line: u32) -> Vec<Tick> {
        Vec::new()
    }

    fn is_present(&self) -> bool {
        !self.writes.is_empty()
    }
}

/// Address of the watched variable in most tests.
const ADDR: u64 = 0x4000;
/// Extent hint for a 4-byte variable at [`ADDR`].
const TOTAL: &str = "total@addr=0x4000,size=4";

/// A write of `size` bytes to `address` at `tick`; pc and values derive from
/// the tick so every record is distinct.
fn write_at(tick: u64, address: u64, size: u32) -> WriteRecord {
    WriteRecord {
        tick,
        pc: 0x1000 + tick,
        address,
        size,
        old_value: tick,
        new_value: tick + 1,
    }
}

fn origin_args(variable_name: &str, step_id: i64, max_hops: u32) -> CtOriginChainArguments {
    CtOriginChainArguments {
        variable_name: variable_name.to_string(),
        variable_path: Vec::new(),
        frame_id: -1,
        step_id,
        thread_id: 0,
        max_hops,
        lazy: false,
        continuation_token: None,
        session_id: String::new(),
        classify_source: true,
    }
}

/// `wall_clock_ms: 0` turns the deadline off, so no assertion depends on
/// timing.
fn budget(max_hops: u32) -> OriginBudget {
    OriginBudget {
        max_hops,
        wall_clock_ms: 0,
        max_steps_scanned: DEFAULT_ORIGIN_MAX_STEPS_SCANNED,
    }
}

/// Metadata decoder holding one native record per `(tick, kind, source text)`
/// at `address`, built the way the recorder-side indexer builds it.
fn decoder_for(address: u64, records: &[(u64, ClassifierKind, &str)]) -> OriginMetadataDecoder {
    let writes: Vec<NativeWrite> = records
        .iter()
        .map(|&(tick, kind, text)| NativeWrite {
            address,
            tick,
            target_var_id: 11,
            function_idx: 7,
            source_expr_text: text.to_string(),
            kind,
            source_var_id: Some(12),
            confidence: 1.0,
        })
        .collect();
    let indexed = NativeOriginIndexer::new().run(&writes);
    OriginMetadataDecoder::from_stream(indexed.originmeta, indexed.source_exprs)
}

/// Run the origin walk against `db`; the request itself must be valid.
fn walk(
    db: &FakeOmniscientDb,
    decoder: Option<&OriginMetadataDecoder>,
    args: &CtOriginChainArguments,
    limits: &OriginBudget,
) -> OriginChain {
    run_omniscient_origin_chain(db, decoder, args, limits).expect("origin chain must succeed")
}

fn hop_kinds(chain: &OriginChain) -> Vec<OriginKind> {
    chain.hops.iter().map(|hop| hop.kind).collect()
}

/// With the omniscient log and no `originmeta.tc`, every hop comes from the
/// classifier fallback, so `classifier_hits == hops.len()`, and the walk
/// looks up strictly earlier ticks until the log is exhausted
/// (`RecordingStart`).
#[test]
fn log_only_walk_counts_a_classifier_hit_per_hop_and_reaches_recording_start() {
    let db = FakeOmniscientDb::new(vec![
        write_at(10, ADDR, 4),
        write_at(20, ADDR, 4),
        write_at(30, ADDR, 4),
    ]);
    let chain = walk(
        &db,
        None,
        &origin_args(TOTAL, 100, 0),
        &budget(MCR_OMNISCIENT_DEFAULT_MAX_HOPS),
    );

    assert_eq!(
        hop_kinds(&chain),
        vec![OriginKind::TrivialCopy; 3],
        "one fallback hop per earlier write"
    );
    assert_eq!(
        chain.metrics.tier_one_hops, 3,
        "every hop is served by the omniscient log"
    );
    assert_eq!(
        chain.metrics.classifier_hits, 3,
        "no metadata: classifier_hits == hops.len()"
    );
    assert_eq!(chain.terminator.kind, TerminatorKind::RecordingStart);
    assert!(!chain.truncated);
    assert_eq!(
        db.lookups(),
        vec![(ADDR, 4, 100), (ADDR, 4, 30), (ADDR, 4, 20), (ADDR, 4, 10)],
        "each lookup is strictly before the previous hop's tick"
    );
}

/// With metadata covering every write, hops come from the metadata records:
/// `classifier_hits` stays 0, and each hop carries the indexer's source text
/// and source variable.
#[test]
fn metadata_hops_are_not_classifier_hits() {
    let db = FakeOmniscientDb::new(vec![
        write_at(10, ADDR, 4),
        write_at(20, ADDR, 4),
        write_at(30, ADDR, 4),
    ]);
    let decoder = decoder_for(
        ADDR,
        &[
            (10, ClassifierKind::TrivialCopy, "total = a"),
            (20, ClassifierKind::TrivialCopy, "total = b"),
            (30, ClassifierKind::TrivialCopy, "total = c"),
        ],
    );
    let chain = walk(
        &db,
        Some(&decoder),
        &origin_args(TOTAL, 100, 0),
        &budget(MCR_OMNISCIENT_DEFAULT_MAX_HOPS),
    );

    assert_eq!(chain.hops.len(), 3);
    assert_eq!(chain.metrics.tier_one_hops, 3);
    assert_eq!(
        chain.metrics.classifier_hits, 0,
        "metadata hops are not classifier hits"
    );
    let texts: Vec<&str> = chain.hops.iter().map(|hop| hop.source_expr.as_str()).collect();
    assert_eq!(
        texts,
        vec!["total = c", "total = b", "total = a"],
        "hops reuse the indexer's text, newest first"
    );
    assert!(
        chain
            .hops
            .iter()
            .all(|hop| hop.source_variable.as_deref() == Some("VariableId(12)")),
        "hops carry the record's source variable: {:?}",
        chain.hops
    );
}

/// Only pass-through kinds (TrivialCopy, ParameterPass, ReturnCapture)
/// continue the walk; the first other kind closes the chain with its own
/// terminator, with no further log lookup.
#[test]
fn pass_through_kinds_continue_and_the_first_terminal_kind_closes_the_chain() {
    let db = FakeOmniscientDb::new((1..=4).map(|i| write_at(i * 10, ADDR, 4)).collect());
    let decoder = decoder_for(
        ADDR,
        &[
            (10, ClassifierKind::TrivialCopy, "total = seed"),
            (20, ClassifierKind::Computational, "total = a + b"),
            (30, ClassifierKind::ReturnCapture, "total = fetch().await"),
            (40, ClassifierKind::ParameterPass, "fn report(total: u32)"),
        ],
    );
    let chain = walk(
        &db,
        Some(&decoder),
        &origin_args(TOTAL, 100, 0),
        &budget(MCR_OMNISCIENT_DEFAULT_MAX_HOPS),
    );

    assert_eq!(
        hop_kinds(&chain),
        vec![
            OriginKind::ParameterPass,
            OriginKind::ReturnCapture,
            OriginKind::Computational
        ],
        "ParameterPass and ReturnCapture continue the walk; Computational ends it"
    );
    assert_eq!(chain.terminator.kind, TerminatorKind::Computational);
    assert!(!chain.truncated);
    assert_eq!(
        db.lookups(),
        vec![(ADDR, 4, 100), (ADDR, 4, 40), (ADDR, 4, 30)],
        "no lookup after the hop that closed the chain"
    );
}

/// A request's `max_hops` narrows the server budget, and the server budget
/// caps an over-large request: the chain stops at the smaller of the two, is
/// marked truncated, and reads no further than the cap.
#[test]
fn chain_is_capped_by_the_smaller_of_request_and_budget_max_hops() {
    let writes: Vec<WriteRecord> = (1..=5).map(|i| write_at(i * 10, ADDR, 4)).collect();

    let narrow_request = FakeOmniscientDb::new(writes.clone());
    let chain = walk(
        &narrow_request,
        None,
        &origin_args(TOTAL, 100, 2),
        &budget(MCR_OMNISCIENT_DEFAULT_MAX_HOPS),
    );
    assert_eq!(
        chain.hops.len(),
        2,
        "a request for 2 hops gets 2 although the budget allows more"
    );
    assert!(chain.truncated, "a capped chain is marked truncated");
    assert_eq!(narrow_request.lookups().len(), 2, "no lookup past the cap");

    let narrow_budget = FakeOmniscientDb::new(writes);
    let chain = walk(&narrow_budget, None, &origin_args(TOTAL, 100, 10), &budget(3));
    assert_eq!(chain.hops.len(), 3, "a server budget of 3 caps a request for 10");
    assert!(chain.truncated, "a capped chain is marked truncated");
    assert_eq!(narrow_budget.lookups().len(), 3, "no lookup past the cap");
}

/// A `size=0` extent hint still watches the byte at `addr`: the size is
/// clamped to 1. An unclamped `[addr, addr + 0)` overlaps no write, so the
/// one-byte write below could never be found.
#[test]
fn zero_size_hint_is_watched_as_one_byte() {
    const FLAG: &str = "flag@addr=0x6000,size=0";
    let db = FakeOmniscientDb::new(vec![write_at(10, 0x6000, 1)]);
    let chain = walk(
        &db,
        None,
        &origin_args(FLAG, 100, 0),
        &budget(MCR_OMNISCIENT_DEFAULT_MAX_HOPS),
    );

    let lookups = db.lookups();
    assert_eq!(
        lookups.first(),
        Some(&(0x6000, 1, 100)),
        "a size=0 hint is watched as one byte: {lookups:?}"
    );
    assert_eq!(chain.hops.len(), 1, "the one-byte write at 0x6000 must be found");
}

// ---------------------------------------------------------------------------
// omniscient_db: the recording-wide namespace probe and path validation.
// ---------------------------------------------------------------------------

/// The recording-wide probe needs only ONE of the three recording-wide
/// artefacts; the per-slice namespaces alone do not make a recording sharded.
#[test]
fn global_namespace_probe_detects_each_recording_wide_artefact_on_its_own() {
    for present in [
        CTFS_GLOBAL_MEMWRITES_FILE,
        CTFS_GLOBAL_LINEHITS_FILE,
        CTFS_PARTIAL_GLOBAL_MEMWRITES_FILE,
    ] {
        assert!(
            ctfs_has_global_omniscient_namespaces(|name: &str| name == present),
            "a container holding only {present} is a sharded recording"
        );
    }
    assert!(!ctfs_has_global_omniscient_namespaces(|_: &str| false));
    assert!(
        !ctfs_has_global_omniscient_namespaces(|name: &str| name == CTFS_MEMWRITES_FILE || name == CTFS_LINEHITS_FILE),
        "per-slice namespaces alone are not recording-wide artefacts"
    );
}

/// `write_to_path` returns `true` only on success. A path the C side cannot
/// receive (an interior NUL byte) can never succeed, so it is refused on the
/// Rust side, before any call into the store, for either artefact.
#[test]
fn write_to_path_refuses_a_path_with_an_interior_nul() {
    let db = FfiOmniscientDb::new();
    let unrepresentable = Path::new("memwrites\0.tc");

    assert!(
        !db.write_to_path(Some(unrepresentable), None),
        "a memwrites path with a NUL byte must fail"
    );
    assert!(
        !db.write_to_path(None, Some(unrepresentable)),
        "a linehits path with a NUL byte must fail"
    );
}
