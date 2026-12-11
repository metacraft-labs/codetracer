//! [`TraceReader`] implementation that reads from `.ct` CTFS containers.
//!
//! See the module-level documentation on [`CTFSTraceReader`] for design
//! rationale and the two-format approach.

pub mod block_overlay;
// M0/2 (BlockTracer "Browser Replay Gate") — the seekable `calls.dat` source is
// built for BOTH native and wasm32. It used to be replaced by a stub on wasm32
// (`open_from_ctfs` returned `Ok(None)`, `call()` returned `None`), which meant
// a browser-loaded `.ct` could never serve its call tree on demand and always
// fell back to the fully-materialized `db.calls`.
//
// Nothing in this module is host-specific: the whole wire format lives in
// `codetracer_trace_reader::call_stream_reader`, which already compiles to
// wasm32 (its Zstd chunk decompression selects the pure-Rust `ruzstd` decoder
// under `cfg(target_arch = "wasm32")` — see that module's `decode_zstd_chunk`).
// The only filesystem entry point, `SeekableCallStream::open(path)`, is a
// convenience used by native tests; the browser reaches the stream through
// `open_from_ctfs`, which reads through the caller's already-open
// `CtfsReader` (VFS bytes in the browser) and never touches a path.
pub mod call_stream_source;
pub mod collapse;
pub mod coverage_namespace;
pub mod cow_namespace_reader;
pub mod cow_namespace_writer;
pub mod ctfs_container;
// M0/4 — the seekable `events.dat` source. Built for both targets, like the
// call/step/value sources above.
pub mod event_stream_source;
#[cfg(not(target_arch = "wasm32"))]
pub mod follow_stream_source;
#[cfg(target_arch = "wasm32")]
#[path = "follow_stream_source_wasm.rs"]
pub mod follow_stream_source;
pub mod http_range_source;
// M0/1 — the WASM-safe, path-free reader for the binary interning tables. Like
// `meta_dat` below, it exists so a new-format container's vocabulary can be
// read from in-memory bytes without the Nim FFI reader.
pub mod interning_tables;
pub mod interval_tagged_map;
pub mod lazy_population_store;
pub mod line_position_space;
pub mod linehits_namespace;
pub mod materialization_cache;
pub mod memwrites_namespace;
pub mod meta_dat;
pub mod retired_members;
pub mod server_prep_encoding;
pub mod snapshot_payload;
pub mod span_stream;
pub mod step_map_namespace;
// M0/2 — as with `call_stream_source` above, the seekable `steps.dat` /
// `values.dat` sources are now built for BOTH native and wasm32 rather than
// being stubbed out in the browser. The format-level readers
// (`codetracer_trace_reader::{step_stream_reader, value_stream_reader}`)
// already compile to wasm32 with the `ruzstd` decoder. The ONE genuinely
// host-specific part is the parallel whole-table build, which uses
// `std::thread::scope`; that is `cfg`-gated inside the module down to the
// sequential build (which produces a byte-identical table) on wasm32.
pub mod step_value_stream_source;

use std::collections::HashMap;
use std::error::Error;
use std::io::BufRead;
use std::path::{Path, PathBuf};

use log::{info, warn};
use serde_json::Value;

use codetracer_trace_types::{
    CallKey, EventLogKind, FullValueRecord, FunctionId, FunctionRecord, Line, PathId, Place, StepId,
    TraceLowLevelEvent, TypeId, TypeRecord, ValueRecord, VariableId,
};

use crate::db::{CellChange, Db, DbCall, DbRecordEvent, DbStep, EndOfProgram};
use crate::trace_processor::TraceProcessor;
use crate::trace_reader::TraceReader;

#[cfg(feature = "nim-reader")]
use codetracer_trace_writer_nim::NimTraceReaderHandle;

use ctfs_container::CtfsReader;

/// A native recording's event log (`MCR-Event-Log-Stream.md` §2): CTFS member
/// names hold at most 12 characters.
const NATIVE_EVENT_LOG_DAT: &str = "eventlog.dat";
const NATIVE_EVENT_LOG_IDX: &str = "eventlog.idx";
/// The names recorders used before the event log was renamed to fit CTFS's
/// 12-character limit; a recording that carries them is refused by name.
const NATIVE_EVENT_LOG_RETIRED_NAMES: [&str; 2] = ["event_log.dat", "event_log.idx"];
/// The last kind of the event log stream's own table
/// (`MCR-Event-Log-Stream.md` §2.3: 0 `Write` .. 14 `Getrandom`).
const NATIVE_EVENT_LOG_MAX_KIND: u8 = 14;

/// The directory key under which a lossy CTFS writer stored a name base40
/// cannot hold: its first 12 characters, each one outside the alphabet as
/// the padding value (NUL), trailing padding dropped.
fn ctfs_lossy_stored_key(name: &str) -> String {
    let mut key: Vec<u8> = name
        .bytes()
        .take(12)
        .map(|b| match b {
            b'0'..=b'9' | b'a'..=b'z' | b'.' | b'/' | b'-' => b,
            _ => 0,
        })
        .collect();
    while key.last() == Some(&0) {
        key.pop();
    }
    String::from_utf8_lossy(&key).into_owned()
}

/// A [`TraceReader`] backed by a `.ct` CTFS container file.
///
/// A container's events live in its split streams. A container carrying
/// `events.log` or `events.fmt` — members that are not part of the trace
/// format — is refused by name ([`retired_members`]).
///
/// ## Split-stream format (pre-processed, no postprocessing needed)
///
/// Contains pre-computed data structures written by the seek-based writer.
/// The recorder (or a post-recording finalization step) builds the same
/// data structures that `postprocess` would produce and writes them as
/// separate CTFS internal files. The reader loads these directly into
/// `Db`, skipping the expensive event-by-event postprocessing entirely.
///
/// A container is read this way when it carries `steps.dat`. See `Seek-Based-CTFS-Reader.md` for the full file layout.
///
/// | File | Purpose |
/// |------|---------|
/// | `meta.dat` | Binary metadata |
/// | `steps.dat` + `steps.idx` | Pre-computed step records with variable values |
/// | `calls.dat` | Pre-computed call tree records |
/// | `events.dat` | Pre-computed I/O event records with step cross-references |
/// | `paths.dat` + `paths.off` | Interned source paths with offset index |
/// | `funcs.dat` + `funcs.off` | Interned function records with offset index |
/// | `types.dat` + `types.off` | Interned type records with offset index |
/// | `varnames.dat` + `varnames.off` | Interned variable names with offset index |
///
/// See [`crate::trace_processor`] for how a bare `TraceLowLevelEvent` stream
/// ([`CTFSTraceReader::from_events`]) is processed into the `Db` struct.
#[derive(Debug, Default, Clone, Copy)]
pub struct ColumnAwareCapabilities {
    /// Recorder advertised support for per-column breakpoints
    /// (meta.dat bit 6 — `FLAG_SUPPORTS_COLUMN_BREAKPOINTS`).
    pub supports_column_breakpoints: bool,
    /// Recorder advertised support for per-column step motions
    /// (meta.dat bit 7 — `FLAG_SUPPORTS_COLUMN_MOTIONS`).
    pub supports_column_motions: bool,
}

#[derive(Debug, Clone, Copy)]
struct CallRange {
    entry_step: u64,
    exit_step: u64,
}

#[derive(Debug)]
pub struct CTFSTraceReader {
    /// The fully-populated in-memory database, built from CTFS contents
    /// during [`CTFSTraceReader::open`].
    db: Db,
    /// M-capability-flags: capability bits decoded from the trace's
    /// `meta.dat` header.  Surfaced to the DAP layer so the GUI can
    /// disable per-column affordances when the recorder doesn't support
    /// them.  Always `Default::default()` (both false) on traces that
    /// predate the bits — back-compat with the GUI's "no UI" default.
    column_capabilities: ColumnAwareCapabilities,
    /// M17b — the SEEKABLE `calls.dat` call-tree source.
    ///
    /// `Some` only when the container advertises the `has_call_stream`
    /// capability flag (bit 8 in `meta.dat`) AND ships `calls.dat`/`calls.idx`.
    /// When present, the call tree is served ON DEMAND from `calls.dat` by
    /// `call(key)` (decompressing only the needed chunk) rather than from the
    /// fully-materialized `db.calls` — so a network-loaded `.ct` never
    /// materializes the whole call tree (Trace-Files-Overview.md §"Random-access
    /// seeking"; trace-events.md "Call tree loads independently").
    ///
    /// Shared behind an `Arc` so cheap clones / concurrent readers over the same
    /// reader don't re-open the container. Always `None` for legacy (flag-off)
    /// traces, which keep the existing fully-materialized path unchanged.
    call_stream: Option<std::sync::Arc<call_stream_source::SeekableCallStream>>,
    /// M22 — the SEEKABLE `steps.dat` execution stream.
    ///
    /// `Some` only when the container advertises `has_step_stream` (bit 9) AND
    /// ships `steps.dat`/`steps.idx`. When present, a step's source `(path_id,
    /// line)` is served ON DEMAND from `steps.dat` via `seekable_step_line`
    /// (decompressing only the needed chunk) rather than from the materialized
    /// `db.steps`. Always `None` for legacy (flag-off) traces.
    step_stream: Option<std::sync::Arc<step_value_stream_source::SeekableStepStream>>,
    /// M22 — the SEEKABLE `values.dat` parallel value stream.
    ///
    /// `Some` only when the container advertises `has_value_stream` (bit 10) AND
    /// ships `values.dat`/`values.idx`. When present, a step's variable values
    /// are served ON DEMAND from `values.dat` via `seekable_variables_at`
    /// rather than from the materialized `db.variables`. Always `None` for
    /// legacy (flag-off) traces.
    value_stream: Option<std::sync::Arc<step_value_stream_source::SeekableValueStream>>,
    /// M0/4 — the SEEKABLE `events.dat` I/O-event stream.
    ///
    /// `Some` only when the container advertises `has_io_event_stream`
    /// (bit 11) AND ships `events.dat`/`events.idx`. When present,
    /// `event_count()` is answered from the stream's index without decoding a
    /// single event, and `seekable_event_page` reads a bounded page,
    /// decompressing only the chunks that page spans.
    event_stream: Option<std::sync::Arc<event_stream_source::SeekableEventStream>>,
    /// M0/4 — memoized whole-event materialization for the BORROWING
    /// [`TraceReader::events`] accessor.
    ///
    /// `events()` hands out `&[DbRecordEvent]`, which a seekable stream cannot
    /// synthesize, so the first caller that really wants the whole vector gets
    /// it built once here. `Some` ONLY when `event_stream` is attached AND
    /// `db.events` is empty (i.e. nothing materialized the events at open);
    /// a container whose events were loaded at open (a native event log)
    /// keeps its eagerly-built `db.events` and leaves this `None`.
    lazy_events_full: Option<std::sync::OnceLock<Vec<DbRecordEvent>>>,
    /// M24c — the LAZY per-step value cache backing the borrowing
    /// `variables_at()` accessor on a PRODUCTION split bundle.
    ///
    /// `Some` ONLY when the new-format (Nim FFI) reader skipped eager value
    /// materialization at open AND a `has_value_stream` `values.dat` attached —
    /// i.e. exactly when a step's values can be served on-demand. When present,
    /// `db.variables` is EMPTY (not materialized at open) and `variables_at()`
    /// borrows through this cache, decompressing only the requested step's chunk
    /// on first access. `None` on every other path (containers without
    /// `steps.dat`, `from_*` constructors, or a corrupt value
    /// stream), where the fully-materialized `db.variables` serves the borrow —
    /// so those paths stay bit-for-bit unchanged.
    lazy_values: Option<step_value_stream_source::LazyValueCache>,
    /// M24c-steps — the RANGE-AWARE LAZY per-step `DbStep` cache backing the
    /// borrowing `step()` accessor on a PRODUCTION (non-column-aware) split
    /// bundle.
    ///
    /// `Some` ONLY when the new-format (Nim FFI) reader skipped eager step
    /// materialization at open AND a `has_step_stream` `steps.dat` attached AND
    /// the trace is NOT column-aware (so the seekable stream's `(path_id, line)`
    /// is byte-identical to the eager result and `DbStep.column` is `None`). When
    /// present, `db.steps` is EMPTY (not materialized at open) and `step()`
    /// borrows through this cache, filling only the requested step's chunk-aligned
    /// RANGE on first access. `None` on every other path (containers without
    /// `steps.dat`, column-aware traces, `from_*` constructors,
    /// or a corrupt step stream), where the fully-materialized `db.steps` serves
    /// the borrow — so those paths stay bit-for-bit unchanged.
    lazy_steps: Option<step_value_stream_source::LazyStepCache>,
    /// M24c-steps — on-demand WHOLE-TABLE views for the slice / line-map
    /// accessors (`steps_from`, `steps_on_line`, `step_map_for_path`) when on the
    /// lazy step path.
    ///
    /// `step()` is range-aware (point lookups fill one chunk). But the slice /
    /// line-map accessors return contiguous / aggregate borrows the lazy cache
    /// cannot synthesize cheaply, AND they are used by genuinely O(trace) full
    /// scans (breakpoint-resolution Continue, history). When the FIRST such
    /// accessor is invoked we materialize the full `Vec<DbStep>` + line→steps map
    /// ONCE through the lazy cache (each step's chunk inflated at most once),
    /// memoize it here, and serve every later slice/map borrow from it — so
    /// point-lookup navigation stays lazy/bounded while the inherently
    /// whole-table operations remain correct and identical to the eager path.
    /// `None` whenever `lazy_steps` is `None`.
    lazy_steps_full: Option<std::sync::OnceLock<LazyFullSteps>>,
    /// M25b — the ACCESS STRATEGY the on-first-demand whole-table build
    /// (`lazy_full_steps`) uses to populate `db.steps` / `db.step_map`. Defaults
    /// to the LOCAL parallel disjoint-range strategy (every trace is local
    /// today; the network forward strategy is the M25c placeholder). Only the
    /// whole-table build — which is already on-demand — is affected; opening the
    /// trace and point lookups stay lazy/bounded.
    step_build_strategy: step_value_stream_source::StepBuildStrategy,
    /// The resident per-step suffix-maximum line index `load_location` asks
    /// for a function's last line when the M0/3 indices cannot answer (see
    /// [`crate::trace_reader::CallRunLineIndex`]). Built on first demand, once
    /// (8 bytes per step). Never built on a reader that does not need it: one
    /// carrying `step-map.ns` answers from that.
    ///
    /// Reset by [`refresh`](Self::refresh), whose appended steps it would not
    /// describe; a query also refuses an index whose length is not the step
    /// count.
    call_run_line_index: std::sync::OnceLock<crate::trace_reader::CallRunLineIndex>,
    /// M26 — the prepopulated `step-map.ns` breakpoint index, when the `.ct`
    /// carries one. `Some` ONLY when [`open`](Self::open) found a parseable
    /// `step-map.ns` (container-internal file or sidecar). When present, the
    /// breakpoint resolver (`step_ids_on_line`) answers a line's step set with
    /// an O(unique-lines) index lookup WITHOUT triggering the whole-table build
    /// — that is the M26 short-circuit. `None` on every legacy/older bundle (the
    /// common case today, since no production writer emits the namespace yet),
    /// where the M24c lazy / M25b parallel whole-table build serves
    /// `steps_on_line` exactly as before.
    step_map: Option<step_map_namespace::StepMapNamespace>,
    /// M8 — CoW-backed `linehits.tc` omniscient source-line index.
    ///
    /// `Some` when the CTFS container carries the production `NSB1` linehits
    /// namespace emitted by `MultiStreamTraceWriter.close()`. The
    /// `TraceReader::omniscient_db()` hook exposes this object so callers can
    /// answer `source_line_hits(file_id, line)` from the already-open container
    /// without routing through the legacy whole-tree / FFI sidecar loader.
    linehits_db: Option<linehits_namespace::OwnedLinehitsNamespace>,
    /// Follow-mode CTFS source retained by [`open_follow`](Self::open_follow)
    /// so [`refresh`](Self::refresh) can observe appended split-stream chunks
    /// through the same production reader path.
    follow_ctfs: Option<CtfsReader>,
    /// Filesystem path backing the follow source and Nim FFI handle.
    follow_path: Option<PathBuf>,
    /// New-format Nim handle retained only for production follow refresh.
    #[cfg(feature = "nim-reader")]
    nim_reader: Option<std::sync::Mutex<NimTraceReaderHandle>>,
    /// New-format call entry/exit ranges used to rebuild step→call maps when a
    /// follow refresh grows the lazy step cache.
    call_ranges: Vec<CallRange>,
}

/// M24c-steps — the memoized whole-table step views the lazy step path builds on
/// first slice/line-map demand. Holds the contiguous `DbStep` array (backing
/// `steps_from`) and the path → line → `[DbStep]` map (backing `steps_on_line` /
/// `step_map_for_path`), reconstructed once from the lazy cache.
#[derive(Debug)]
struct LazyFullSteps {
    steps: Vec<DbStep>,
    step_map: Vec<HashMap<usize, Vec<DbStep>>>,
}

impl CTFSTraceReader {
    /// Borrow the in-memory `Db` populated when the trace was opened.
    ///
    /// Useful for tests that need to inspect or rebuild auxiliary state
    /// (e.g. drive `FlowPreloader` directly) using the same `Db` that the
    /// reader serves through its `TraceReader` interface.
    pub fn db(&self) -> &Db {
        &self.db
    }

    /// M24c — a FULLY-MATERIALIZED clone of the in-memory `Db`, rehydrating the
    /// per-step value table from the lazy value cache when the reader is on the
    /// production lazy path (where `self.db.variables` is intentionally empty).
    ///
    /// Most consumers should borrow values through the `TraceReader::variables_at`
    /// trait method (which already prefers the lazy/seekable path). But a few
    /// `Db`-CONSUMING callers clone the whole `Db` and then iterate
    /// `db.variables` directly (e.g. the reprobuild origin-namespace / value-change
    /// encoder, which by its nature needs the COMPLETE value table). For those,
    /// this method reconstructs `db.variables` from the seekable stream so the
    /// cloned `Db` is self-contained and matches the eager-materialization result
    /// exactly. On every non-lazy reader it is just `db().clone()`.
    pub fn materialized_db(&self) -> Db {
        let mut db = self.db.clone();

        // M24c-steps — the lazy step path left `db.steps` / `db.step_map` empty;
        // rebuild the whole-table view so a raw `db.steps` / `db.step_map`
        // consumer sees exactly what the eager path produced.
        if self.lazy_steps.is_some() {
            let full = self.lazy_full_steps();
            db.steps.clear();
            db.steps.items.extend_from_slice(&full.steps);
            db.steps.set_extent(self.step_count());
            db.step_map.clear();
            db.step_map.items.extend_from_slice(&full.step_map);
            // Re-create the per-step parallel scaffolding the eager loop pushed
            // (empty on a production split bundle), so a cloned `Db`'s parallel vectors line up
            // with `db.steps`.
            db.instructions.clear();
            db.compound.clear();
            db.cells.clear();
            db.variable_cells.clear();
            for _ in 0..self.step_count() {
                db.instructions.push(vec![]);
                db.compound.push(HashMap::new());
                db.cells.push(HashMap::new());
                db.variable_cells.push(HashMap::new());
            }
        }

        // The step count to iterate values over: the rebuilt table on the lazy
        // step path, otherwise the already-materialized `db.steps`.
        let step_total = db.steps.len();
        if let Some(lazy) = self.lazy_values.as_ref() {
            // The lazy path left `db.variables` empty; rebuild it per step so a
            // raw `db.variables.get(step)` consumer sees the same values the
            // trait accessor serves.
            debug_assert!(db.variables.is_empty());
            db.variables.clear();
            for step_idx in 0..step_total {
                let sid = StepId(step_idx as i64);
                let values = lazy.get(sid).map(|s| s.to_vec()).unwrap_or_default();
                db.variables.push(values);
            }
        }
        db
    }

    /// M24c-steps — the memoized WHOLE-TABLE step view for the lazy step path,
    /// built ONCE on first slice / line-map demand and reused thereafter.
    ///
    /// `step()` is range-aware (a point lookup fills one chunk). But the slice /
    /// line-map accessors (`steps_from`, `steps_on_line`, `step_map_for_path`)
    /// return contiguous / aggregate borrows the per-slot cache cannot synthesize,
    /// AND they back genuinely O(trace) full scans (breakpoint-resolution Continue,
    /// history). So the FIRST such accessor reconstructs the full `DbStep` array +
    /// the path → line → `[DbStep]` map through the lazy cache (each step's chunk
    /// inflated at most once), memoizes it, and serves every later slice/map borrow
    /// from it. Point-lookup navigation stays lazy/bounded; the inherently
    /// whole-table operations stay correct and identical to the eager path.
    ///
    /// Returns an empty whole-table view if called when `lazy_steps_full` is
    /// `None` (i.e. off the lazy step path) — the trait accessors guard that, so
    /// this stays internal and the fallback is never reached in practice.
    fn lazy_full_steps(&self) -> &LazyFullSteps {
        // Off the lazy step path this is unreachable (the accessors gate on
        // `lazy_steps.is_some()`), but we return a process-wide empty view rather
        // than panicking so the function is total. `OnceLock` keeps the empty view
        // a single shared allocation.
        let Some(cell) = self.lazy_steps_full.as_ref() else {
            static EMPTY: std::sync::OnceLock<LazyFullSteps> = std::sync::OnceLock::new();
            return EMPTY.get_or_init(|| LazyFullSteps {
                steps: Vec::new(),
                step_map: Vec::new(),
            });
        };
        cell.get_or_init(|| {
            let Some(lazy) = self.lazy_steps.as_ref() else {
                return LazyFullSteps {
                    steps: Vec::new(),
                    step_map: Vec::new(),
                };
            };
            // M25b — build the whole-table view through the unified M25a engine,
            // but according to the reader's ACCESS STRATEGY. The active LOCAL
            // strategy splits the FULL `[0, count)` range into DISJOINT shards
            // replayed on independent per-thread readers and merges them
            // deterministically — byte-identical to the sequential single-stream
            // build. The per-step processing (reconstruct the `DbStep`, push it,
            // index it into the line→step map) still lives once, in
            // `step_value_stream_source`, so the parallel whole-table build, the
            // sequential build, and the lazy point-lookup fill can never diverge.
            // Point lookups stay single-chunk lazy (this whole-table build runs
            // only on first slice / line-map demand, exactly as in M24c).
            let path_count = self.db.paths.len();
            let (steps, step_map) = lazy.build_whole_table(path_count, self.step_build_strategy);
            LazyFullSteps { steps, step_map }
        })
    }

    /// M24c-steps — number of step slots already filled by the lazy step cache,
    /// or `None` when the reader is not on the lazy step path. `Some(0)` right
    /// after open proves the step table was NOT materialized; a point lookup
    /// raises it by at most one chunk's worth of slots (range-aware fill).
    pub fn lazy_steps_populated(&self) -> Option<usize> {
        self.lazy_steps.as_ref().map(|c| c.populated_count())
    }

    /// M24c-steps — number of distinct `steps.dat` Zstd chunks the lazy step
    /// cache's backing stream has inflated so far, or `None` when not on the lazy
    /// step path. Counter-proof for the bounded-decompression property: a point
    /// `step()` lookup inflates at most one `steps.dat` chunk.
    pub fn lazy_steps_chunk_decompressions(&self) -> Option<u64> {
        self.lazy_steps.as_ref().map(|c| c.chunk_decompressions())
    }

    /// Number of chunk-aligned RANGE FILLS the lazy step cache has driven, or
    /// `None` when not on the lazy step path. Counter-proof that the per-slot
    /// memo is actually CONSULTED: repeated reads of a populated slot must not
    /// raise it. `lazy_steps_chunk_decompressions` cannot show this, because a
    /// re-fill of the same chunk is served from the stream's one-chunk cache —
    /// it re-decodes every record in the chunk while decompressing nothing.
    pub fn lazy_steps_range_fills(&self) -> Option<u64> {
        self.lazy_steps.as_ref().map(|c| c.range_fills())
    }

    /// M24c-steps — `true` when the whole-table step view has already been
    /// materialized (a slice / line-map accessor was invoked). Lets a test prove
    /// that pure point-lookup navigation never triggers the full materialization.
    pub fn lazy_full_steps_materialized(&self) -> Option<bool> {
        self.lazy_steps_full.as_ref().map(|c| c.get().is_some())
    }

    /// Build the [`crate::trace_reader::CallRunLineIndex`] over every step,
    /// reading each once.
    ///
    /// On the lazy path the steps are replayed through the SAME engine the
    /// per-slot fill uses, into a sink that keeps only each step's call key and
    /// line: the slots are not filled, so this does not materialize the step
    /// table (it inflates each `steps.dat` chunk once). A step id the engine
    /// produces no step for stays a hole, exactly as `step()` answers `None`
    /// for it. On the eager path it reads `db.steps`.
    fn build_call_run_line_index(&self) -> crate::trace_reader::CallRunLineIndex {
        use crate::trace_reader::CallRunLineIndex;
        let Some(lazy) = self.lazy_steps.as_ref() else {
            let len = self.db.steps.len();
            return CallRunLineIndex::build(
                len,
                (0..len).map(|i| self.db.steps.get(StepId(i as i64)).map(|s| (s.call_key, s.line.0))),
            );
        };

        struct LineAndKeySink<'a> {
            lines: &'a mut [i64],
            keys: &'a mut [CallKey],
        }
        impl step_value_stream_source::StepReplaySink for LineAndKeySink<'_> {
            fn accept_step(&mut self, index: usize, step: &DbStep) {
                if let (Some(line), Some(key)) = (self.lines.get_mut(index), self.keys.get_mut(index)) {
                    *line = step.line.0;
                    *key = step.call_key;
                }
            }
        }

        let len = lazy.len();
        let mut lines = vec![CallRunLineIndex::HOLE; len];
        let mut keys = vec![codetracer_trace_types::NO_KEY; len];
        {
            let mut sink = LineAndKeySink {
                lines: &mut lines,
                keys: &mut keys,
            };
            lazy.replay_range(0..len, &mut [&mut sink]);
        }
        crate::trace_reader::count_function_last_step_reads(len as u64);
        CallRunLineIndex::from_lines(lines, &keys)
    }

    /// M26 — `true` when the reader attached a prepopulated `step-map.ns`
    /// breakpoint index at open. Lets a test prove that (a) a table-bearing
    /// bundle routes breakpoint resolution through the index and (b) a
    /// legacy/older bundle does not. Borrow the parsed namespace for direct
    /// inspection via [`Self::step_map`].
    pub fn has_prepopulated_step_map(&self) -> bool {
        self.step_map.is_some()
    }

    /// M26 — borrow the attached prepopulated `step-map.ns` index, if any. Used
    /// by tests to assert parity of the index's step sets against the
    /// whole-table build directly.
    pub fn step_map(&self) -> Option<&step_map_namespace::StepMapNamespace> {
        self.step_map.as_ref()
    }

    /// Refresh a reader opened with [`open_follow`](Self::open_follow).
    ///
    /// This keeps the production `CTFSTraceReader` object alive while making
    /// appended split-stream chunks visible through the same Nim FFI handle and
    /// Rust seekable caches that normal new-format opens use.
    pub fn refresh(&mut self) -> Result<(), Box<dyn Error>> {
        let Some(ctfs) = self.follow_ctfs.as_mut() else {
            return Ok(());
        };
        ctfs.refresh()?;

        #[cfg(feature = "nim-reader")]
        if let (Some(path), Some(reader)) = (self.follow_path.as_ref(), self.nim_reader.as_ref()) {
            reader
                .lock()
                .map_err(|_| std::io::Error::other("Nim trace reader mutex poisoned"))?
                .refresh(&path.to_string_lossy())?;
        }

        if let Some(stream) = self.call_stream.as_ref() {
            stream.refresh_from_ctfs(ctfs)?;
        }
        if let Some(stream) = self.step_stream.as_ref() {
            stream.refresh_from_ctfs(ctfs)?;
        }
        if let Some(stream) = self.value_stream.as_ref() {
            stream.refresh_from_ctfs(ctfs)?;
        }

        if !self.refresh_follow_calls_from_stream()? {
            #[cfg(feature = "nim-reader")]
            self.refresh_follow_calls_from_nim()?;
        }
        self.refresh_lazy_follow_caches();
        // The steps may have grown; the index describes the old ones.
        self.call_run_line_index = std::sync::OnceLock::new();
        Ok(())
    }

    fn refresh_follow_calls_from_stream(&mut self) -> Result<bool, Box<dyn Error>> {
        let Some(stream) = self.call_stream.as_ref() else {
            return Ok(false);
        };
        let calls = stream.calls_and_ranges()?;
        self.db.calls.items.clear();
        self.call_ranges.clear();
        self.db.calls.items.reserve(calls.len());
        self.call_ranges.reserve(calls.len());
        for (call, entry_step, exit_step) in calls {
            self.db.calls.items.push(call);
            self.call_ranges.push(CallRange { entry_step, exit_step });
        }
        Ok(true)
    }

    #[cfg(feature = "nim-reader")]
    fn refresh_follow_calls_from_nim(&mut self) -> Result<(), Box<dyn Error>> {
        let Some(reader) = self.nim_reader.as_ref() else {
            return Ok(());
        };
        let reader = reader
            .lock()
            .map_err(|_| std::io::Error::other("Nim trace reader mutex poisoned"))?;

        let call_count = reader.call_count();
        let mut calls = Vec::with_capacity(call_count as usize);
        let mut call_ranges = Vec::with_capacity(call_count as usize);

        for key in 0..call_count {
            let (function_id, parent_key, entry_step, exit_step, depth, children_count) =
                reader.call_fields(key).map_err(|e| format!("call {key}: {e}"))?;

            let mut children_keys = Vec::with_capacity(children_count as usize);
            for c in 0..children_count {
                let child_key = reader
                    .call_child(key, c)
                    .map_err(|e| format!("call {key} child {c}: {e}"))?;
                children_keys.push(CallKey(child_key as i64));
            }

            let arg_count = reader.call_arg_count(key);
            let mut args: Vec<FullValueRecord> = Vec::with_capacity(arg_count as usize);
            for arg_idx in 0..arg_count {
                match reader.call_arg(key, arg_idx) {
                    Ok((varname_id, data)) => {
                        let value = if data.is_empty() {
                            ValueRecord::None { type_id: TypeId(0) }
                        } else {
                            match cbor4ii::serde::from_reader::<ValueRecord, _>(data.as_slice()) {
                                Ok(v) => v,
                                Err(e) => {
                                    log::warn!("call {key} arg {arg_idx}: CBOR decode failed: {e}, using Raw fallback");
                                    ValueRecord::Raw {
                                        r: format!("<cbor decode error: {e}>"),
                                        type_id: TypeId(0),
                                    }
                                }
                            }
                        };
                        args.push(FullValueRecord {
                            variable_id: VariableId(varname_id as usize),
                            value,
                        });
                    }
                    Err(e) => {
                        log::warn!("call {key} arg {arg_idx}: read failed: {e}");
                        break;
                    }
                }
            }

            calls.push(DbCall {
                key: CallKey(key as i64),
                function_id: FunctionId(function_id as usize),
                args,
                return_value: ValueRecord::None { type_id: TypeId(0) },
                step_id: StepId(entry_step as i64),
                depth: depth as usize,
                parent_key: CallKey(parent_key),
                children_keys,
            });
            call_ranges.push(CallRange { entry_step, exit_step });
        }

        self.db.calls.items = calls;
        self.call_ranges = call_ranges;
        Ok(())
    }

    fn refresh_lazy_follow_caches(&mut self) {
        let Some(step_stream) = self.step_stream.as_ref().cloned() else {
            return;
        };
        let step_count = step_stream.step_count();
        if let Some(lazy) = self.lazy_steps.as_ref()
            && lazy.len() != step_count
        {
            let (call_keys, global_call_keys) = build_step_call_maps(&self.call_ranges, step_count);
            self.lazy_steps = Some(step_value_stream_source::LazyStepCache::new(
                step_stream.clone(),
                call_keys,
                global_call_keys,
            ));
            self.lazy_steps_full = Some(std::sync::OnceLock::new());
        }
        self.db.instructions.items.resize_with(step_count, Vec::new);
        self.db.compound.items.resize_with(step_count, HashMap::new);
        self.db.cells.items.resize_with(step_count, HashMap::new);
        self.db.variable_cells.items.resize_with(step_count, HashMap::new);

        if let (Some(value_stream), Some(lazy_values)) =
            (self.value_stream.as_ref().cloned(), self.lazy_values.as_ref())
            && lazy_values.len() != step_count
        {
            self.lazy_values = Some(step_value_stream_source::LazyValueCache::new(value_stream, step_count));
        }
    }

    /// M-capability-flags accessor — the column-aware capability bits
    /// decoded from `meta.dat`.  The DAP layer threads these into the
    /// `Capabilities` response so the GUI gates per-column
    /// breakpoint / motion affordances on them.
    pub fn column_capabilities(&self) -> ColumnAwareCapabilities {
        self.column_capabilities
    }

    /// M24c — number of per-step value slots already DECODED by the lazy value
    /// cache, or `None` when the reader is not on the lazy (production split)
    /// path. `Some(0)` right after open proves the value table was NOT
    /// materialized; the count rises by at most one per distinct step borrowed.
    /// Exposed for the M24c lazy-open / bounded-decompression tests.
    pub fn lazy_values_populated(&self) -> Option<usize> {
        self.lazy_values.as_ref().map(|c| c.populated_count())
    }

    /// M24c — number of distinct `values.dat` Zstd chunks the seekable value
    /// overlay has inflated so far, or `None` when no overlay is attached.
    /// Counter-proof for the bounded-decompression property: fetching one step's
    /// values inflates at most one chunk.
    pub fn value_stream_chunk_decompressions(&self) -> Option<u64> {
        self.value_stream.as_ref().map(|s| s.chunk_decompressions())
    }

    /// M24c — number of distinct `values.dat` Zstd chunks the LAZY value cache's
    /// own backing stream (the one the borrowing `variables_at` reads through)
    /// has inflated so far, or `None` when not on the lazy path. The counterpart
    /// of [`Self::value_stream_chunk_decompressions`] for the borrowing path.
    pub fn lazy_values_chunk_decompressions(&self) -> Option<u64> {
        self.lazy_values.as_ref().map(|c| c.chunk_decompressions())
    }

    /// Build a reader directly from a decoded `TraceLowLevelEvent` stream.
    ///
    /// CTFS is the canonical materialized-trace container, and the
    /// production recorders, `nargo trace` among them, write `.ct`.  A
    /// bare `Vec<TraceLowLevelEvent>` stream still reaches the db-backend
    /// from pre-CTFS `trace.bin` recordings, and from tests that build an
    /// event list directly; it is run through `TraceProcessor::postprocess`
    /// to build the `Db`.  A `trace.json` event
    /// stream is test-oracle output and is never handed here
    /// (`materialized_source::TEST_ORACLE_OUTPUT_ERROR`).
    pub fn from_events(events: Vec<TraceLowLevelEvent>, workdir: &Path) -> Result<Self, Box<dyn Error>> {
        let mut db = Db::new(&workdir.to_path_buf());
        let mut processor = TraceProcessor::new(&mut db);
        processor.postprocess(&events)?;
        // Legacy event-stream traces never carry meta.dat capability
        // bits — they were recorded before the M-capability-flags
        // milestone — so both flags surface as false.  Defaults give
        // the GUI the safe back-compat answer: hide per-column UI.
        Ok(CTFSTraceReader {
            db,
            column_capabilities: ColumnAwareCapabilities::default(),
            // No `.ct` path is available here (events come from an in-memory
            // stream), so there is no seekable `calls.dat` to attach. The
            // fully-materialized `db.calls` serves the call tree.
            call_stream: None,
            // The seekable `steps.dat`/`values.dat` streams (if any) are attached
            // centrally by `open()`, which has the `.ct` path. `from_*`
            // constructors that lack a path leave these `None`.
            step_stream: None,
            value_stream: None,
            event_stream: None,
            lazy_events_full: None,
            lazy_values: None,
            lazy_steps: None,
            lazy_steps_full: None,
            step_build_strategy: step_value_stream_source::StepBuildStrategy::default(),
            call_run_line_index: std::sync::OnceLock::new(),
            // No `.ct` path here (events come from an in-memory stream), so no
            // `step-map.ns` to attach. `open()` attaches it on the path-bearing
            // constructors.
            step_map: None,
            linehits_db: None,
            follow_ctfs: None,
            follow_path: None,
            #[cfg(feature = "nim-reader")]
            nim_reader: None,
            call_ranges: Vec::new(),
        })
    }
}

/// The `meta.dat` buffer handed to the format-level
/// `{Call,Step,Value}StreamReader::from_files` constructors when THIS crate has
/// already resolved stream presence STRUCTURALLY — i.e. it read the internal
/// file out of the container and is passing its bytes in.
///
/// # Why this exists (the shipping defect it fixes)
///
/// Every caller in this module resolves presence the way the trace-format spec
/// requires — "stream-presence flags are a hint, not a gate" — by asking the
/// container for `steps.dat` / `calls.dat` / `values.dat` and only calling
/// `from_files` once the bytes are in hand. Those call sites used to pass `&[]`
/// for the `meta` argument, on the documented understanding that `from_files`
/// IGNORES it (the parameter is spelled `_meta` in the trace-format revision the
/// contract was written against).
///
/// That is only true of `codetracer-trace-format` at or after
/// `9ad9454 fix(reader): resolve stream presence structurally, not by meta.dat bit`.
/// Codetracer's `flake.lock` pins `codetracer-trace-format` at `392c555`, which
/// PREDATES that commit, and there `from_files` still opens with
///
/// ```ignore
/// if !meta_dat_has_step_stream(meta) { return Ok(None); }
/// ```
///
/// `meta_dat_has_step_stream(&[])` is `false` — an eight-byte-minimum header
/// cannot be parsed out of an empty slice — so against the pinned crate EVERY
/// such call returned `Ok(None)` unconditionally. For `steps.dat` that is fatal:
/// `open_new_format_rust` reports "new-format container advertises steps.dat but
/// no seekable step stream could be opened", and every container that carries
/// split streams — which is every recording that publishes source — is
/// refused.
///
/// The container is NOT at fault and nothing about it changes: this restores the
/// reader's ability to open images that are already published and genuinely
/// well-formed. It is deliberately version-agnostic — a crate that ignores
/// `_meta` is unaffected by what is passed, and a crate that gates on it is told
/// the truth the caller has already established structurally — so it neither
/// requires nor is invalidated by a later flake-input bump.
///
/// Built from the FORMAT CRATE's own constants so it cannot drift from the
/// parser that reads it.
fn structural_presence_meta() -> [u8; 12] {
    use codetracer_trace_writer::meta_dat::{
        FLAG_HAS_CALL_STREAM, FLAG_HAS_INTERNING_TABLES, FLAG_HAS_IO_EVENT_STREAM, FLAG_HAS_STEP_STREAM,
        FLAG_HAS_VALUE_STREAM, META_DAT_MAGIC, META_DAT_VERSION,
    };

    // Only ever consumed by `from_files`, and each of those inspects exactly one
    // bit, so asserting all of the stream capabilities is safe: the caller has
    // established structural presence for the one stream it is opening, and the
    // other bits are never read from this buffer.
    let flags: u16 = FLAG_HAS_CALL_STREAM
        | FLAG_HAS_STEP_STREAM
        | FLAG_HAS_VALUE_STREAM
        | FLAG_HAS_IO_EVENT_STREAM
        | FLAG_HAS_INTERNING_TABLES;

    // Twelve bytes: the header of a current `meta.dat` ends with the u32
    // `flags_ext` word, left zero here.
    let mut buf = [0u8; 12];
    buf[0..4].copy_from_slice(&META_DAT_MAGIC);
    buf[4..6].copy_from_slice(&META_DAT_VERSION.to_le_bytes());
    buf[6..8].copy_from_slice(&flags.to_le_bytes());
    buf
}

/// Decode one interned CBOR value payload — a `values.dat` `StepValues` entry or
/// a `calls.dat` argument — back into a [`ValueRecord`].
///
/// ONE function for the two SEEKABLE consumers, because they encode a value the
/// same way and a second copy of this decision is a place for them to drift
/// (`Verification-Harness-Traps.md` §30). `stream` only names the caller in the
/// log line.
///
/// Scope, so the next reader is not misled: this unifies the seekable
/// `step_value_stream_source` and `call_stream_source` paths only. The
/// fully-materialized readers in this file — `open_new_format_rust` and
/// `open_new_format_nim`, which populate `db.calls`/`db.steps` and are what the
/// default desktop open path uses — still carry their own inline copies of this
/// same decode. Those copies are the behaviour this helper was written to MATCH,
/// not dead code, so keep the three in step: empty → `None`, undecodable →
/// `Raw`, never a dropped record.
///
/// The failure behaviour is deliberate and is the whole point of the helper: an
/// empty payload maps to `ValueRecord::None`, and a payload that does not decode
/// maps to a `ValueRecord::Raw` placeholder carrying the decoder's message.
/// Neither case DROPS the record. The caller has already recovered the value's
/// name from the interning id, and a named variable rendered as
/// `<cbor decode error: …>` is a visible defect, where a silently discarded one
/// is indistinguishable from a variable that was never captured.
fn decode_interned_cbor_value(stream: &str, blob: &[u8]) -> ValueRecord {
    if blob.is_empty() {
        return ValueRecord::None { type_id: TypeId(0) };
    }
    match cbor4ii::serde::from_reader::<ValueRecord, _>(blob) {
        Ok(v) => v,
        Err(e) => {
            log::warn!("{stream}: failed to decode value CBOR ({e}); using Raw placeholder");
            ValueRecord::Raw {
                r: format!("<cbor decode error: {e}>"),
                type_id: TypeId(0),
            }
        }
    }
}

fn build_step_call_maps(call_ranges: &[CallRange], step_count: usize) -> (Vec<CallKey>, Vec<CallKey>) {
    let mut step_to_call_key: Vec<CallKey> = vec![CallKey(-1); step_count];
    for (key_idx, range) in call_ranges.iter().enumerate() {
        let call_key = CallKey(key_idx as i64);
        let start = range.entry_step as usize;
        let end = std::cmp::min(range.exit_step as usize + 1, step_count);
        if start < end {
            step_to_call_key[start..end].fill(call_key);
        }
    }

    let mut step_to_global_call_key: Vec<CallKey> = vec![CallKey(-1); step_count];
    if !call_ranges.is_empty() {
        let mut call_idx: usize = 0;
        let mut current_global_key = CallKey(0);
        for (step_idx, slot) in step_to_global_call_key.iter_mut().enumerate() {
            while call_idx + 1 < call_ranges.len() && call_ranges[call_idx + 1].entry_step <= step_idx as u64 {
                call_idx += 1;
                current_global_key = CallKey(call_idx as i64);
            }
            if call_ranges[call_idx].entry_step <= step_idx as u64 {
                current_global_key = CallKey(call_idx as i64);
            }
            *slot = current_global_key;
        }
    }

    (step_to_call_key, step_to_global_call_key)
}

/// M26 — the `<ct>.step-map.ns` SIDECAR path for a given `.ct` file. Appending
/// the namespace suffix to the full `.ct` name (rather than replacing the
/// extension) keeps the sidecar unambiguous next to the bundle and avoids
/// colliding with any other `.ns` artefact.
fn sidecar_step_map_path(ct_path: &Path) -> PathBuf {
    let mut name = ct_path.file_name().map(|n| n.to_os_string()).unwrap_or_default();
    name.push(".");
    name.push(step_map_namespace::STEP_MAP_FILE);
    match ct_path.parent() {
        Some(dir) => dir.join(name),
        None => PathBuf::from(name),
    }
}

impl CTFSTraceReader {
    /// Open a `.ct` CTFS trace file, parse its contents, and build the
    /// in-memory database.
    ///
    /// A container carrying `steps.dat` is the split-stream format every
    /// recorder writes: its pre-processed data is loaded directly via
    /// [`open_new_format_nim`](Self::open_new_format_nim), so startup is bounded
    /// by I/O and decompression, not by trace size. A container without
    /// `steps.dat` has no execution to show; it opens with its metadata and any
    /// native terminal output it carries.
    ///
    /// # Errors
    ///
    /// Returns an error if:
    /// - The file cannot be opened or is not a valid CTFS container
    /// - The container carries a member that is not part of the trace format
    ///   (`events.log`, `events.fmt`); the refusal names it
    /// - Metadata is missing or malformed
    /// - The trace data cannot be deserialized
    pub fn open(path: &Path) -> Result<Self, Box<dyn Error>> {
        let mut ctfs = CtfsReader::open(path)?;
        Self::open_with_ctfs(path, &mut ctfs, false).map(|mut reader| {
            reader.follow_ctfs = None;
            reader.follow_path = None;
            reader
        })
    }

    /// Open a `.ct` through a follow-capable source and keep the production
    /// reader refreshable in place.
    pub fn open_follow(path: &Path) -> Result<Self, Box<dyn Error>> {
        let mut ctfs = CtfsReader::open_follow(path)?;
        let mut reader = Self::open_with_ctfs(path, &mut ctfs, true)?;
        reader.follow_ctfs = Some(ctfs);
        reader.follow_path = Some(path.to_path_buf());
        Ok(reader)
    }

    fn open_with_ctfs(path: &Path, ctfs: &mut CtfsReader, follow: bool) -> Result<Self, Box<dyn Error>> {
        // BEAM-recorder traces ship a sidecar layout (`trace_meta.json` +
        // `runtime_session.jsonl`) that the Nim seek-based reader cannot
        // parse. Detect those first so we route them through the dedicated
        // sidecar path rather than the new-format CTFS code.
        retired_members::refuse_retired_members(ctfs)?;
        if let Some(reader) = Self::open_elixir_sidecar_format(ctfs, path)? {
            return Ok(reader);
        }

        let reader = if ctfs.has_file("steps.dat") {
            Self::open_new_format(ctfs, path, follow)?
        } else {
            info!("CTFS: container carries no steps.dat — opening its metadata only");
            Self::open_without_step_stream(ctfs)?
        };

        // The native path materializes column-aware steps eagerly (via the Nim
        // FFI plus its own `GlobalPositionDecoder`), so the seekable stream it
        // attaches here is only ever consulted for line-only containers and
        // takes no decoder. This is the routing invariant the browser path
        // used to violate silently.
        Self::attach_seekable_sources(reader, ctfs, Some(path), follow, None)
    }

    /// Attach every SEEKABLE source the container advertises to an
    /// already-constructed reader.
    ///
    /// M0/1 — this used to be inlined in [`open_with_ctfs`], which is why
    /// [`from_bytes`](Self::from_bytes) — the ONLY browser-reachable
    /// constructor — hard-coded `call_stream` / `step_stream` / `value_stream`
    /// to `None`: a `.ct` opened in a browser tab could never serve anything
    /// on demand, no matter what streams it carried. Splitting it out lets both
    /// constructors share it, and makes `path` OPTIONAL: everything here reads
    /// through the caller's already-open [`CtfsReader`] (a file, an overlay, or
    /// the browser's in-memory VFS), and the path is consulted for exactly one
    /// thing — the `<ct>.step-map.ns` SIDECAR, which is a filesystem-only
    /// convenience. A path-less caller still gets the CONTAINER-INTERNAL
    /// `step-map.ns`.
    /// `position_decoder` is the container's `global_position_index` decoder,
    /// and it must be `Some` for exactly the column-aware containers. The
    /// `steps.dat` source attached below decodes a `Step` record's `u64` one of
    /// two incompatible ways depending on it, so a decoder that is dropped here
    /// gives this reader a step stream that disagrees with its own lazy step
    /// cache about where every step is. `None` — every line-only container, including the instruction-level chain traces that legitimately
    /// report `Line(pc)` — keeps the legacy decode untouched.
    fn attach_seekable_sources(
        mut reader: Self,
        ctfs: &mut CtfsReader,
        path: Option<&Path>,
        follow: bool,
        position_decoder: Option<
            std::sync::Arc<codetracer_trace_reader::global_position_decoder::GlobalPositionDecoder>,
        >,
    ) -> Result<Self, Box<dyn Error>> {
        // The LINE-ONLY half of the same question the decoder above answers: a
        // line address names a file only against the trace's own path table, so
        // it is read from this container rather than assumed. `None` for a
        // container that registers no paths, where no address can be placed.
        let line_space = line_position_space::container_line_space(ctfs).map(std::sync::Arc::new);

        // GDH-M7 / design §7.0 — the per-VERSION source digest.
        //
        // Read here, on the one path BOTH container formats go through, so
        // `Location::source_digest` is answered from the container's own
        // recorded bytes rather than from whatever the replaying filesystem
        // happens to hold at the same path. That distinction is the whole of
        // §7.2: after a reload one path string has several contents, and the
        // file on disk is only ever the last of them.
        //
        // A container with no source-view streams (`Absent`) is the expected
        // legacy case and leaves the map empty, which yields the empty digest
        // the field documents. A CORRUPT one is logged and also left empty:
        // refusing to open a trace because its optional source views do not
        // parse would be a worse answer than opening it without them.
        match crate::source_views::SourceViews::load_from_reader(ctfs) {
            Ok(views) => {
                reader.db.source_digests = views.raw_digests_by_path_id();
                info!(
                    "CTFS: {} raw source view digest(s) attached - Location::source_generation \
                     and ::source_digest are answered per PATH ID, so two versions of one path \
                     string keep separate identities",
                    reader.db.source_digests.len()
                );
            }
            Err(crate::source_views::SourceViewsError::Absent) => {}
            Err(e) => {
                warn!("CTFS: source views present but unreadable ({e:?}); source_digest stays empty");
            }
        }

        // M17b / M8 — attach the SEEKABLE `calls.dat` call-tree source when the
        // container advertises one. This is the path that lets a network-loaded
        // `.ct` serve its call tree on-demand without materializing the whole
        // trace. A flag-off (legacy) container yields `None`, preserving the
        // existing fully-materialized behaviour exactly.
        //
        // A `calls.dat` that is present-but-corrupt is logged and ignored (we
        // fall back to the materialized `db.calls`) rather than failing the open
        // — opening the trace at all is strictly more useful than refusing it,
        // and the materialized path is always available as a safe fallback.
        // Read through the already-open CtfsReader so any caller-provided
        // BlockSource/overlay is preserved; do not reopen the filesystem path.
        reader.call_stream = match call_stream_source::SeekableCallStream::open_from_ctfs(ctfs) {
            Ok(Some(stream)) => {
                info!(
                    "CTFS: seekable calls.dat attached ({} calls, chunk_size {}) — call tree served on-demand",
                    stream.call_count(),
                    stream.chunk_size(),
                );
                Some(std::sync::Arc::new(stream))
            }
            Ok(None) => None,
            Err(e) => {
                info!("CTFS: calls.dat present but unreadable ({e}); falling back to materialized call tree");
                None
            }
        };

        // M22 / M8 — attach the SEEKABLE `steps.dat` execution stream when the
        // container advertises one (`has_step_stream`). A step's source line is
        // then served on-demand from `steps.dat` (bounded decompression) rather
        // than from the materialized `db.steps`. A flag-off container yields
        // `None`, preserving the existing fully-materialized behaviour exactly.
        // A present-but-corrupt stream is logged and ignored (we keep the
        // materialized `db.steps` fallback) rather than failing the open.
        reader.step_stream = match step_value_stream_source::SeekableStepStream::open_from_ctfs(ctfs) {
            Ok(Some(stream)) => {
                let stream = stream
                    .with_position_decoder(position_decoder.clone())
                    .with_line_space(line_space.clone());
                info!(
                    "CTFS: seekable steps.dat attached ({} steps, chunk_size {}, column-aware {}) — \
                     step lines served on-demand",
                    stream.step_count(),
                    stream.chunk_size(),
                    stream.is_column_aware(),
                );
                Some(std::sync::Arc::new(stream))
            }
            Ok(None) => None,
            Err(e) => {
                info!("CTFS: steps.dat present but unreadable ({e}); falling back to materialized step table");
                None
            }
        };

        // M22 / M8 — attach the SEEKABLE `values.dat` parallel value stream when the
        // container advertises one (`has_value_stream`). A step's variable values
        // are then served on-demand from `values.dat` rather than from the
        // materialized `db.variables`. Same fall-back/back-compat discipline as
        // the step stream above.
        reader.value_stream = match step_value_stream_source::SeekableValueStream::open_from_ctfs(ctfs) {
            Ok(Some(stream)) => {
                info!(
                    "CTFS: seekable values.dat attached ({} value records, chunk_size {}) — step values served on-demand",
                    stream.value_count(),
                    stream.chunk_size(),
                );
                Some(std::sync::Arc::new(stream))
            }
            Ok(None) => None,
            Err(e) => {
                info!("CTFS: values.dat present but unreadable ({e}); falling back to materialized value table");
                None
            }
        };

        // M0/4 — attach the SEEKABLE `events.dat` I/O-event stream when the
        // container advertises one (`has_io_event_stream`). When present,
        // `event_count()` is answered from the stream's index WITHOUT decoding
        // any event, and a bounded page can be read through
        // `seekable_event_page`. `events()` — which must hand out a borrowed
        // slice — still materialises, but only on FIRST DEMAND rather than at
        // open. Same fall-back discipline as the streams above.
        reader.event_stream = match event_stream_source::SeekableEventStream::open_from_ctfs(ctfs) {
            Ok(Some(stream)) => {
                info!(
                    "CTFS: seekable events.dat attached ({} events, chunk_size {}) — events served on-demand",
                    stream.event_count(),
                    stream.chunk_size(),
                );
                Some(std::sync::Arc::new(stream))
            }
            Ok(None) => None,
            Err(e) => {
                info!("CTFS: events.dat present but unreadable ({e}); falling back to materialized events");
                None
            }
        };
        // Only take the lazy events path when the eager `db.events` is EMPTY.
        // Events loaded at open (a native event log) keep priority, so the same
        // events are never served from two sources.
        reader.lazy_events_full = if reader.event_stream.is_some() && reader.db.events.is_empty() {
            Some(std::sync::OnceLock::new())
        } else {
            None
        };

        // M26 — attach the prepopulated `step-map.ns` BREAKPOINT INDEX when the
        // bundle carries one. When present, breakpoint line→step resolution
        // (`step_ids_on_line`) is an O(unique-lines) index lookup that does NOT
        // trigger the M24c lazy / M25b whole-table build. When absent the
        // resolver falls back to the whole-table build, byte-identically.
        //
        // We look for the table in two places, in order:
        //   1. a container-internal `step-map.ns` file (the spec's layout), and
        //   2. a `<ct>.step-map.ns` SIDECAR next to the `.ct` (the path a
        //      writer-side toggle / external tool can drop the index at without
        //      rewriting the container). A PATH-LESS caller (the browser) has no
        //      sidecar to look at and uses the container-internal file only.
        // A present-but-unparseable table is logged and ignored (we keep the
        // whole-table fallback) rather than failing the open — opening the trace
        // is strictly more useful than refusing it, and the fallback always
        // yields identical breakpoints.
        reader.step_map = Self::load_step_map_namespace(ctfs, path);
        reader.linehits_db = Self::load_linehits_namespace(ctfs);
        if follow {
            reader.refresh_follow_calls_from_stream()?;
        }

        let is_js = reader
            .db
            .paths
            .iter()
            .any(|p| p.ends_with(".js") || p.ends_with(".ts") || p.ends_with(".jsx") || p.ends_with(".tsx"));
        if is_js {
            reader.value_stream = None;
            reader.step_stream = None;
        }

        Ok(reader)
    }

    /// M26 — locate and parse the prepopulated `step-map.ns` breakpoint index
    /// for the `.ct` at `path`, preferring the container-internal file and
    /// falling back to a `<ct>.step-map.ns` sidecar. Returns `None` (the
    /// whole-table fallback) when neither is present or the bytes are
    /// unparseable.
    fn load_step_map_namespace(
        ctfs: &mut CtfsReader,
        path: Option<&Path>,
    ) -> Option<step_map_namespace::StepMapNamespace> {
        // 1. Container-internal `step-map.ns`.
        // The container's member stores its chunks in the container's form;
        // a sidecar is a standalone member, framed.
        let internal = if ctfs.has_file(step_map_namespace::STEP_MAP_FILE) {
            match ctfs.read_file(step_map_namespace::STEP_MAP_FILE) {
                Ok(bytes) => Some((bytes, ctfs.chunk_form())),
                Err(e) => {
                    info!(
                        "CTFS: step-map.ns present but unreadable ({e}); falling back to whole-table breakpoint build"
                    );
                    None
                }
            }
        } else {
            None
        };

        // 2. Sidecar `<ct>.step-map.ns` — filesystem-backed callers only. A
        //    path-less caller (the browser, via `from_bytes`) has no filesystem
        //    to look in, so it keeps whatever the container itself carried.
        let bytes = internal.or_else(|| {
            // A missing sidecar is the normal case — not an error — so any read
            // failure (absent file, permission, etc.) collapses to `None` and we
            // stay on the whole-table fallback.
            let sidecar = sidecar_step_map_path(path?);
            std::fs::read(&sidecar)
                .ok()
                .map(|bytes| (bytes, codetracer_trace_reader::ChunkForm::Framed))
        });

        let (bytes, form) = bytes?;
        match step_map_namespace::StepMapNamespace::parse_as(&bytes, form) {
            Ok(ns) => {
                info!(
                    "CTFS: prepopulated step-map.ns attached ({} (path,line) entries) — breakpoint resolution served from the index",
                    ns.entry_count()
                );
                Some(ns)
            }
            Err(e) => {
                warn!("CTFS: {e}; falling back to the whole-table breakpoint build");
                None
            }
        }
    }

    /// M8 — locate and validate the production CoW `linehits.tc` omniscient
    /// source-line index. Returns `None` when the trace does not carry the
    /// namespace or carries an older/foreign image; callers then keep the
    /// existing non-omniscient fallback rather than failing trace open.
    fn load_linehits_namespace(ctfs: &mut CtfsReader) -> Option<linehits_namespace::OwnedLinehitsNamespace> {
        if !ctfs.has_file(linehits_namespace::CTFS_LINEHITS_COW_FILE) {
            return None;
        }
        match linehits_namespace::OwnedLinehitsNamespace::open_from_ctfs(ctfs) {
            Ok(ns) => {
                info!("CTFS: CoW linehits.tc attached — source_line_hits served from the namespace");
                Some(ns)
            }
            Err(e) => {
                info!("CTFS: linehits.tc present but unreadable ({e}); source_line_hits falls back to empty");
                None
            }
        }
    }

    /// Construct a [`CTFSTraceReader`] from raw bytes already in memory.
    ///
    /// This is the VFS-friendly counterpart of [`open`](Self::open): the
    /// caller supplies the complete `.ct` file contents (e.g. read from the
    /// in-memory VFS in WASM builds) and the reader parses them without
    /// touching the filesystem. It is the ONLY browser-reachable constructor.
    ///
    /// # M0/1 — new-format seekable containers
    ///
    /// A split-stream container is served on demand here:
    ///
    /// * it is opened by
    ///   [`open_new_format_rust`](Self::open_new_format_rust), a pure-Rust path
    ///   that needs neither the Nim FFI nor a filesystem path, and
    /// * every container then runs through
    ///   [`attach_seekable_sources`](Self::attach_seekable_sources), exactly as
    ///   [`open`](Self::open) does, so the `calls.dat` / `steps.dat` /
    ///   `values.dat` / `events.dat` streams and the container-internal
    ///   `step-map.ns` attach here too.
    pub fn from_bytes(data: Vec<u8>) -> Result<Self, Box<dyn Error>> {
        let mut ctfs = CtfsReader::from_bytes(data)?;

        retired_members::refuse_retired_members(&ctfs)?;
        let (reader, position_decoder) = if ctfs.has_file("steps.dat") {
            Self::open_new_format_rust(&mut ctfs)?
        } else {
            // No step stream, so no `global_position_index` address space to
            // decode either.
            info!("CTFS from_bytes: container carries no steps.dat — opening its metadata only");
            (Self::open_without_step_stream(&mut ctfs)?, None)
        };

        Self::attach_seekable_sources(reader, &mut ctfs, None, false, position_decoder)
    }

    /// Open a new-format (split-stream) CTFS container **in pure Rust**, with
    /// no Nim FFI and no filesystem path.
    ///
    /// M0/1. [`open_new_format_nim`](Self::open_new_format_nim) is the native
    /// production path, but it is unreachable in the browser twice over: the
    /// `nim-reader` feature is not in the wasm feature set, and
    /// `NimTraceReaderHandle::open` takes a path to a real file. This
    /// constructor reads the same container through pieces that are already
    /// wasm32-clean:
    ///
    /// | data | source |
    /// | --- | --- |
    /// | program / args / workdir / paths | [`meta_dat::parse_meta_dat`] |
    /// | paths, functions, types, varnames | [`interning_tables::InterningTables`] |
    /// | call tree + entry/exit step ranges | [`call_stream_source::SeekableCallStream`] |
    /// | steps | [`step_value_stream_source::LazyStepCache`] over `steps.dat` |
    /// | per-step values | [`step_value_stream_source::LazyValueCache`] over `values.dat` |
    /// | I/O events | the seekable `events.dat` stream, attached by the caller |
    ///
    /// # What is materialized at open, and what is not
    ///
    /// NOT materialized: steps, per-step values, and I/O events — the three
    /// quantities that scale with trace LENGTH. Those stay behind their lazy
    /// caches, so opening a container is bounded by its vocabulary and its call
    /// tree rather than by how long the program ran. That is the property M0
    /// exists to establish.
    ///
    /// Materialized: the interning tables (proportional to the program's
    /// SOURCE, not its execution) and the call tree. The call tree is the one
    /// remaining O(trace) build on this path; the seekable `calls.dat` source
    /// attached afterwards already serves `seekable_call`, so retiring the
    /// eager build is a follow-up rather than a blocker (see M0 deliverable 4).
    ///
    /// # Differences from the Nim path, and why they are improvements
    ///
    /// The Nim FFI exposes only a function's NAME, so `open_new_format_nim`
    /// stubs every `FunctionRecord`'s `path_id`/`line` to zero. The `funcs.dat`
    /// record carries a packed `global_line_index`, so this path recovers the
    /// real definition site.
    ///
    /// # Errors
    ///
    /// Fails when `meta.dat` is missing or malformed, or when the container
    /// advertises `has_step_stream` but the stream cannot be read — a container
    /// that claims to be new-format and then cannot produce its steps is a
    /// corrupt container, and reporting that is better than opening an empty
    /// trace that looks like a program which did nothing.
    #[allow(clippy::type_complexity)]
    fn open_new_format_rust(
        ctfs: &mut CtfsReader,
    ) -> Result<
        (
            Self,
            Option<std::sync::Arc<codetracer_trace_reader::global_position_decoder::GlobalPositionDecoder>>,
        ),
        Box<dyn Error>,
    > {
        let meta_bytes = ctfs
            .read_file("meta.dat")
            .map_err(|e| format!("new-format container has no readable meta.dat: {e}"))?;
        let meta = meta_dat::parse_meta_dat(&meta_bytes).map_err(|e| format!("meta.dat is malformed: {e}"))?;

        // Refuse ONLY a container that carries NO materialized execution stream
        // at all — no `steps.dat`. Such a container is
        // a pure-MCR checkpoint bundle: it carries per-thread checkpoint streams
        // the emulator replays, and this materialized reader would produce a trace
        // with zero steps (which reads to a user as "the program did nothing").
        //
        // The refusal MUST be driven by STRUCTURAL ABSENCE of the materialized
        // streams, NOT by `FLAG_HAS_MCR_FIELDS`: a COMBINED container ships BOTH
        // MCR checkpoint streams AND a materialized `steps.dat`/`values.dat`/
        // `calls.dat`, and it is fully readable here. This reader's job is the
        // MATERIALIZED altitude — it reads steps/values/calls/spans/interning by
        // structural presence below and simply ignores the native tNNN/cp0
        // checkpoint streams (those are the emulator's altitude). See the
        // trace-format spec, "Stream presence is structural, not flag-gated".
        let has_materialized_execution = ctfs.has_file("steps.dat");
        if !has_materialized_execution && meta.flags & meta_dat::FLAG_HAS_MCR_FIELDS != 0 {
            return Err(
                "this is an MCR (live-recording) container; it needs the emulator replay session, \
                        not the materialized CTFS reader"
                    .into(),
            );
        }

        let workdir = if meta.workdir.is_empty() {
            PathBuf::from(".")
        } else {
            PathBuf::from(&meta.workdir)
        };
        let mut db = Db::new(&workdir);

        // ── Vocabulary ─────────────────────────────────────────────────
        //
        // Source paths come from `paths.dat` alone: it is the table the step /
        // function records index into, and `meta.dat` carries no copy of it.
        let tables = interning_tables::InterningTables::open_from_ctfs(ctfs)
            .map_err(|e| format!("interning tables unreadable: {e}"))?;

        // The `global_position_index` decoder for a COLUMN-AWARE container.
        //
        // This is the fix for the browser's wrong-position defect. A `Step`
        // record in `steps.dat` carries a single `u64`, and the container
        // decides what it means: a line-only container packs
        // `path_id << 32 | line` (M23a), a column-aware one stores a cumulative
        // BYTE address across all files. This path used to read every container
        // the first way, so a column-aware one — which is what `nargo trace`
        // writes today — reported `paths[0]` at a four-digit "line" for every
        // step, while the call tree (read from `calls.dat`, a different
        // encoding) stayed correct. That split is what made it look like a
        // frontend or DAP problem rather than a decode one.
        //
        // The NATIVE reader had already been fixed for this exact bug (see
        // `tests/cairo_fixture_gli_decode.rs`), but it fixed it inside the
        // column-aware branch of `open_new_format_nim`, which the browser never
        // reaches: that path needs the Nim FFI to harvest per-file line lengths,
        // and there is no FFI in wasm. So the tables are read from the container's
        // own Layout A `paths.dat` records instead, which
        // `InterningTables::line_lengths` now carries.
        //
        // Built from PRESENCE of Layout A data, not from the meta bit alone —
        // the same judgement the cairo fix records, because a known recorder bug
        // leaves `has_column_aware_steps` clear on traces that do carry the
        // tables. An empty set of tables leaves this `None` and the legacy
        // line-only decode entirely untouched, which is what keeps OLD-FORMAT
        // containers (the Aztec chain traces, which report `Line(pc)` in a
        // `.avm` path by design) reading exactly as they do today.
        let mut position_decoder: Option<
            std::sync::Arc<codetracer_trace_reader::global_position_decoder::GlobalPositionDecoder>,
        > = None;

        match tables {
            Some(tables) => {
                info!(
                    "CTFS pure-Rust reader: interning tables loaded — {} paths, {} functions, {} types, {} varnames",
                    tables.paths.len(),
                    tables.functions.len(),
                    tables.types.len(),
                    tables.variable_names.len(),
                );
                if tables.file_tables.iter().any(Option::is_some) {
                    let files_with_tables = tables.file_tables.iter().filter(|t| t.is_some()).count();
                    // A path whose record states no table occupies no
                    // positions, which an empty per-line table expresses.
                    let decoder =
                        codetracer_trace_reader::global_position_decoder::GlobalPositionDecoder::from_file_tables(
                            tables
                                .file_tables
                                .iter()
                                .map(|t| {
                                    t.clone().unwrap_or(
                                        codetracer_trace_reader::global_position_decoder::FileTable::Lines(Vec::new()),
                                    )
                                })
                                .collect(),
                        );
                    info!(
                        "CTFS pure-Rust reader: column-aware container — global_position_index decoder built \
                         from {} of {} paths' Layout A line tables ({} addressable positions); steps decode to \
                         (file, line, column)",
                        files_with_tables,
                        tables.file_tables.len(),
                        decoder.total_positions(),
                    );
                    position_decoder = Some(std::sync::Arc::new(decoder));
                } else {
                    info!(
                        "CTFS pure-Rust reader: line-only container — steps decode via the packed \
                         global_line_index, columns stay None"
                    );
                }
                for path in tables.paths {
                    db.paths.push(path.clone());
                    // GDH-M7: a container may intern one path string more than
                    // once (a hot reload mints a second entry, GDH-M1). This
                    // was `path_map.insert`, which is LAST-WINS and made the
                    // earlier version unreachable by name.
                    let path_id = PathId(db.paths.len() - 1);
                    db.register_path_version(path, path_id);
                    db.step_map.push(HashMap::new());
                }
                for function in tables.functions {
                    db.functions.push(function);
                }
                for type_record in tables.types {
                    db.types.push(type_record);
                }
                for name in tables.variable_names {
                    db.variable_names.push(name);
                }
            }
            None => {
                // `paths.dat` is the only list of source paths
                // (`internal-files.md` §"`meta.dat` carries no path list"), so
                // a container without it names none.
                info!("CTFS pure-Rust reader: no binary interning tables — the trace names no source paths");
            }
        }

        // ── Calls ──────────────────────────────────────────────────────
        //
        // The call records' entry/exit step ranges are what turn a step index
        // into a call key, so the lazy step cache needs them before it can hand
        // out a `DbStep`.
        let call_source = call_stream_source::SeekableCallStream::open_from_ctfs(ctfs)
            .map_err(|e| format!("calls.dat unreadable: {e}"))?;
        let mut call_ranges: Vec<CallRange> = Vec::new();
        if let Some(source) = call_source.as_ref() {
            let calls = source
                .calls_and_ranges()
                .map_err(|e| format!("calls.dat could not be decoded: {e}"))?;
            call_ranges.reserve(calls.len());
            for (call, entry_step, exit_step) in calls {
                db.calls.push(call);
                call_ranges.push(CallRange { entry_step, exit_step });
            }
            info!("CTFS pure-Rust reader: {} calls loaded", db.calls.len());
        } else {
            info!("CTFS pure-Rust reader: container carries no calls.dat — call tree is empty");
        }

        // ── Steps (LAZY) ───────────────────────────────────────────────
        let step_source = step_value_stream_source::SeekableStepStream::open_from_ctfs(ctfs)
            .map_err(|e| format!("steps.dat unreadable: {e}"))?;
        let Some(step_source) = step_source else {
            // This path is taken only when `steps.dat` is present, so a
            // container that reaches here without a readable step stream is
            // internally inconsistent.
            return Err(
                "new-format container advertises steps.dat but no seekable step stream could be opened; \
                        the container is inconsistent"
                    .into(),
            );
        };
        // Tell the stream which encoding its records are in, and — for a
        // line-only container — which address space they were written in,
        // BEFORE anything reads a step through it.
        let line_space = line_position_space::container_line_space(ctfs).map(std::sync::Arc::new);
        let step_source = step_source
            .with_position_decoder(position_decoder.clone())
            .with_line_space(line_space);
        let step_count = step_source.step_count();
        let (step_to_call_key, step_to_global_call_key) = build_step_call_maps(&call_ranges, step_count);
        info!(
            "CTFS pure-Rust reader: steps served LAZILY from seekable steps.dat ({step_count} records, \
             chunk_size {}) — step table NOT materialized at open",
            step_source.chunk_size(),
        );
        let lazy_steps = step_value_stream_source::LazyStepCache::new(
            std::sync::Arc::new(step_source),
            step_to_call_key,
            step_to_global_call_key,
        );

        // The per-step parallel scaffolding the eager path pushes. These are
        // EMPTY maps — no decode, no decompression — so they keep the borrowing
        // `compound_at` / `cells_at` / `variable_cells_at` accessors returning
        // `Some(empty)` rather than `None` per step, which the split-bundle
        // full-DB contract asserts (a production split bundle carries inline
        // full values, never `Cell`/`Assign` references).
        for _ in 0..step_count {
            db.instructions.push(vec![]);
            db.compound.push(HashMap::new());
            db.cells.push(HashMap::new());
            db.variable_cells.push(HashMap::new());
        }

        // ── Values (LAZY) ──────────────────────────────────────────────
        //
        // JS/TS traces are excluded from the seekable value path for the same
        // reason `open_with_ctfs` excludes them: their recorder's value stream
        // is not equivalent to the materialized table. A value stream that
        // cannot be opened is logged, not fatal — the trace still steps, it
        // just shows no locals, which beats refusing to open it.
        let is_js = db.paths.iter().any(|p| {
            p.ends_with(".js")
                || p.ends_with(".ts")
                || p.ends_with(".jsx")
                || p.ends_with(".tsx")
                || p.ends_with(".mjs")
                || p.ends_with(".cjs")
        });
        let lazy_values = if is_js {
            None
        } else {
            match step_value_stream_source::SeekableValueStream::open_from_ctfs(ctfs) {
                Ok(Some(stream)) => {
                    let stream = std::sync::Arc::new(stream);
                    info!(
                        "CTFS pure-Rust reader: values served LAZILY from seekable values.dat ({} records) — \
                         value table NOT materialized at open",
                        stream.value_count(),
                    );
                    Some(step_value_stream_source::LazyValueCache::new(stream, step_count))
                }
                Ok(None) => None,
                Err(e) => {
                    info!("CTFS pure-Rust reader: values.dat present but unreadable ({e}); locals will be empty");
                    None
                }
            }
        };

        // Events are attached by `attach_seekable_sources` from `events.dat`
        // and stay behind the seekable stream, so `end_of_program` cannot be
        // derived from the last event here without materializing them all. The
        // eager paths only ever promote it to `Error` when the LAST event is an
        // error on the LAST step, so reading a single event — the last one —
        // answers it exactly, without decoding the rest.
        db.end_of_program = Self::end_of_program_from_last_event(ctfs, step_count);

        Ok((
            CTFSTraceReader {
                db,
                // The column-aware capability bits come from `meta.dat`'s flags.
                column_capabilities: ColumnAwareCapabilities {
                    supports_column_breakpoints: meta.flags & meta_dat::FLAG_SUPPORTS_COLUMN_BREAKPOINTS != 0,
                    supports_column_motions: meta.flags & meta_dat::FLAG_SUPPORTS_COLUMN_MOTIONS != 0,
                },
                // Every seekable source is attached by `attach_seekable_sources`
                // immediately after this returns, so they are left unset here
                // exactly as the other constructors leave them.
                call_stream: None,
                step_stream: None,
                value_stream: None,
                event_stream: None,
                lazy_events_full: None,
                lazy_values,
                lazy_steps_full: Some(std::sync::OnceLock::new()),
                lazy_steps: Some(lazy_steps),
                // There are no threads in the browser, and this reader's whole
                // point is that it may be running there; the strategy's own
                // wasm32 arm resolves to a single-threaded (sequential) build.
                step_build_strategy: step_value_stream_source::StepBuildStrategy::default(),
                call_run_line_index: std::sync::OnceLock::new(),
                step_map: None,
                linehits_db: None,
                follow_ctfs: None,
                follow_path: None,
                #[cfg(feature = "nim-reader")]
                nim_reader: None,
                call_ranges,
            },
            position_decoder,
        ))
    }

    /// Decide `end_of_program` by reading ONLY the last I/O event.
    ///
    /// The eager paths scan nothing either — they just happen to already hold
    /// every event — and their rule is: the program terminated with an error
    /// iff the LAST event is an `Error` recorded on the LAST step. Reading one
    /// event from the seekable stream answers that with a single chunk
    /// decompression instead of a whole-stream decode.
    fn end_of_program_from_last_event(ctfs: &mut CtfsReader, step_count: usize) -> EndOfProgram {
        if step_count == 0 {
            return EndOfProgram::Normal;
        }
        let stream = match event_stream_source::SeekableEventStream::open_from_ctfs(ctfs) {
            Ok(Some(stream)) => stream,
            _ => return EndOfProgram::Normal,
        };
        let count = stream.event_count();
        if count == 0 {
            return EndOfProgram::Normal;
        }
        match stream.event(count - 1) {
            Some(last) if last.kind == EventLogKind::Error && last.step_id.0 as usize == step_count - 1 => {
                EndOfProgram::Error {
                    reason: format!("error: {}", last.content),
                }
            }
            _ => EndOfProgram::Normal,
        }
    }

    /// Detect and load Elixir/Erlang sidecar-format CTFS bundles produced
    /// by `codetracer-beam-recorder` (and the legacy `codetracer-elixir-
    /// recorder` brand).
    ///
    /// The BEAM recorder writes a `trace_meta.json` describing the run plus
    /// a `runtime_session.jsonl` event log alongside the `.ct` container,
    /// rather than encoding the full trace into the Nim seek-based binary
    /// format. This helper streams that log into a `Db` so the rest of
    /// db-backend can serve it through the normal `TraceReader` interface.
    ///
    /// Returns `Ok(None)` when the bundle does not look like a BEAM-recorder
    /// trace, so the caller can fall through to the regular CTFS readers.
    fn open_elixir_sidecar_format(ctfs: &mut CtfsReader, ct_path: &Path) -> Result<Option<Self>, Box<dyn Error>> {
        use codetracer_trace_types::{TypeKind, TypeSpecificInfo};

        let Some(trace_dir) = ct_path.parent() else {
            return Ok(None);
        };
        let trace_meta_path = trace_dir.join("trace_meta.json");
        let runtime_path = trace_dir.join("runtime_session.jsonl");
        if !trace_meta_path.is_file() || !runtime_path.is_file() {
            return Ok(None);
        }

        let trace_meta_raw = std::fs::read_to_string(&trace_meta_path)?;
        let trace_meta: Value = serde_json::from_str(&trace_meta_raw)?;
        // Accept both the current `codetracer-beam-recorder` brand and the
        // legacy `codetracer-elixir-recorder` brand for one release cycle, so
        // bundles produced before the BEAM-recorder rename keep loading.
        match trace_meta.get("recorder").and_then(Value::as_str) {
            Some("codetracer-beam-recorder") | Some("codetracer-elixir-recorder") => {}
            _ => return Ok(None),
        }

        let workdir = trace_meta
            .pointer("/runtime_session/source_root")
            .and_then(Value::as_str)
            .map(PathBuf::from)
            .unwrap_or_default();
        let mut db = Db::new(&workdir);

        db.types.push(TypeRecord {
            kind: TypeKind::Int,
            lang_type: "integer".to_string(),
            specific_info: TypeSpecificInfo::None,
        });

        let mut location_index: HashMap<u64, (PathBuf, i64)> = HashMap::new();
        if let Some(manifests) = trace_meta.get("manifests").and_then(Value::as_array) {
            for manifest in manifests {
                let Some(copy_path) = manifest.get("trace_copy_path").and_then(Value::as_str) else {
                    continue;
                };
                let Ok(bytes) = ctfs.read_file(copy_path) else {
                    continue;
                };
                let manifest_json: Value = serde_json::from_slice(&bytes)?;
                let Some(locations) = manifest_json.get("locations").and_then(Value::as_array) else {
                    continue;
                };
                for location in locations {
                    let Some(id) = location.get("id").and_then(Value::as_u64) else {
                        continue;
                    };
                    let Some(path) = location.get("build_path").and_then(Value::as_str) else {
                        continue;
                    };
                    let Some(line) = location.get("line").and_then(Value::as_i64) else {
                        continue;
                    };
                    location_index.insert(id, (PathBuf::from(path), line));
                }
            }
        }

        if let Some(sources) = trace_meta.get("sources").and_then(Value::as_array) {
            for source in sources {
                if let Some(path) = source.get("source_path").and_then(Value::as_str) {
                    Self::ensure_db_path(&mut db, &PathBuf::from(path));
                }
            }
        }
        for (path, _) in location_index.values() {
            Self::ensure_db_path(&mut db, path);
        }

        let file = std::fs::File::open(&runtime_path)?;
        let reader = std::io::BufReader::new(file);
        let mut function_ids: HashMap<String, FunctionId> = HashMap::new();
        let mut variable_ids: HashMap<String, VariableId> = HashMap::new();
        let mut frame_calls: HashMap<u64, CallKey> = HashMap::new();
        let mut call_next_lines: HashMap<i64, (PathBuf, i64)> = HashMap::new();
        let mut call_stack: Vec<CallKey> = Vec::new();
        let mut active_values: HashMap<VariableId, FullValueRecord> = HashMap::new();

        for line in reader.lines() {
            let line = line?;
            if line.trim().is_empty() {
                continue;
            }
            let event: Value = serde_json::from_str(&line)?;
            match event.get("event").and_then(Value::as_str) {
                Some("call") => {
                    let function_key = event
                        .get("function_key")
                        .and_then(Value::as_str)
                        .map(ToString::to_string)
                        .unwrap_or_else(|| {
                            let module = event.get("module").and_then(Value::as_str).unwrap_or("<module>");
                            let function = event.get("function").and_then(Value::as_str).unwrap_or("<function>");
                            let arity = event.get("arity").and_then(Value::as_u64).unwrap_or(0);
                            format!("{module}.{function}/{arity}")
                        });
                    let location = event
                        .get("source_location")
                        .and_then(|source| {
                            let path = source.get("build_path")?.as_str()?;
                            let line = source.get("line")?.as_i64()?;
                            Some((PathBuf::from(path), line))
                        })
                        .or_else(|| {
                            event
                                .get("location_id")
                                .and_then(Value::as_u64)
                                .and_then(|id| location_index.get(&id).cloned())
                        })
                        .unwrap_or_else(|| (workdir.clone(), 0));
                    let path_id = Self::ensure_db_path(&mut db, &location.0);
                    let next_function_id = FunctionId(db.functions.len());
                    let function_id = *function_ids.entry(function_key.clone()).or_insert_with(|| {
                        db.functions.push(FunctionRecord {
                            name: function_key.clone(),
                            path_id,
                            line: Line(location.1),
                        });
                        next_function_id
                    });
                    let parent_key = call_stack.last().copied().unwrap_or(CallKey(-1));
                    let call_key = CallKey(db.calls.len() as i64);
                    if parent_key.0 >= 0 {
                        db.calls[parent_key].children_keys.push(call_key);
                    }
                    let step_id = StepId(db.steps.len() as i64);
                    db.calls.push(DbCall {
                        key: call_key,
                        function_id,
                        args: vec![],
                        return_value: ValueRecord::None { type_id: TypeId(0) },
                        step_id,
                        depth: call_stack.len(),
                        parent_key,
                        children_keys: vec![],
                    });
                    if let Some(frame_id) = event.get("frame_id").and_then(Value::as_u64) {
                        frame_calls.insert(frame_id, call_key);
                    }
                    call_next_lines.insert(call_key.0, (location.0, location.1 + 1));
                    call_stack.push(call_key);
                }
                Some("step") => {
                    let indexed_location = event
                        .get("location_id")
                        .and_then(Value::as_u64)
                        .and_then(|location_id| location_index.get(&location_id).cloned());
                    let inferred_location = call_stack.last().and_then(|call_key| {
                        let (path, next_line) = call_next_lines.get_mut(&call_key.0)?;
                        let line = *next_line;
                        *next_line += 1;
                        Some((path.clone(), line))
                    });
                    let Some((path, line)) = indexed_location.or(inferred_location) else {
                        continue;
                    };
                    let path_id = Self::ensure_db_path(&mut db, &path);
                    let step_id = StepId(db.steps.len() as i64);
                    let call_key = call_stack.last().copied().unwrap_or(CallKey(-1));
                    let db_step = DbStep {
                        step_id,
                        path_id,
                        line: Line(line),
                        // BEAM sidecar `runtime_session.jsonl` records
                        // only `(file, line)` per step — see
                        // codetracer-beam-recorder.  Column data is
                        // not part of the sidecar contract, so we
                        // surface `None` here.
                        column: None,
                        call_key,
                        global_call_key: call_key,
                    };
                    db.steps.push(db_step);
                    db.variables.push(active_values.values().cloned().collect());
                    db.instructions.push(vec![]);
                    db.compound.push(HashMap::new());
                    db.cells.push(HashMap::new());
                    db.variable_cells.push(HashMap::new());
                    db.local_variable_cells.push(HashMap::new());
                    db.step_map[path_id].entry(line as usize).or_default().push(db_step);
                }
                Some("variable_bind") => {
                    let raw_name = event.get("name").and_then(Value::as_str).unwrap_or("<var>");
                    let name = Self::normalize_elixir_variable_name(raw_name);
                    let target_call_key = event
                        .get("frame_id")
                        .and_then(Value::as_u64)
                        .and_then(|frame_id| frame_calls.get(&frame_id).copied());
                    let next_variable_id = VariableId(db.variable_names.len());
                    let variable_id = *variable_ids.entry(name.clone()).or_insert_with(|| {
                        db.variable_names.push(name);
                        next_variable_id
                    });
                    let value = event
                        .get("value")
                        .and_then(Self::elixir_sidecar_value_record)
                        .unwrap_or(ValueRecord::None { type_id: TypeId(0) });
                    let full = FullValueRecord { variable_id, value };
                    active_values.insert(variable_id, full.clone());
                    if db
                        .steps
                        .items
                        .last()
                        .is_some_and(|step| target_call_key.is_none_or(|call_key| step.call_key == call_key))
                        && let Some(step_values) = db.variables.items.last_mut()
                    {
                        step_values.retain(|existing| existing.variable_id != variable_id);
                        step_values.push(full);
                    }
                }
                Some("drop_variables") => {
                    if let Some(variables) = event.get("variables").and_then(Value::as_array) {
                        for variable in variables {
                            if let Some(raw_name) = variable.get("name").and_then(Value::as_str) {
                                let name = Self::normalize_elixir_variable_name(raw_name);
                                if let Some(variable_id) = variable_ids.get(&name) {
                                    active_values.remove(variable_id);
                                }
                            }
                        }
                    }
                }
                Some("return_from") => {
                    if let Some(frame_id) = event.get("frame_id").and_then(Value::as_u64)
                        && let Some(call_key) = frame_calls.remove(&frame_id)
                    {
                        if let Some(value) = event.get("return_value").and_then(Self::elixir_sidecar_value_record) {
                            db.calls[call_key].return_value = value;
                        }
                        while let Some(top) = call_stack.pop() {
                            if top == call_key {
                                break;
                            }
                        }
                    }
                }
                Some("message_send" | "message_receive") => {
                    let content = event
                        .get("message_repr")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    // A message between processes is a logged trace event, as
                    // the recorder writes it into the container: it is not
                    // program output, even when it is the io request that
                    // carries output to the group leader. Labelling it
                    // `Write` made every message a terminal line.
                    db.events.push(DbRecordEvent {
                        kind: EventLogKind::TraceLogEvent,
                        content,
                        step_id: StepId(db.steps.len().saturating_sub(1) as i64),
                        metadata: event.to_string(),
                    });
                }
                _ => {}
            }
        }

        Self::load_beam_terminal_output(ctfs, &mut db)?;

        db.end_of_program = EndOfProgram::Normal;
        // Elixir sidecar traces don't carry meta.dat capability bits
        // (they're a fundamentally different recorder pipeline that
        // never opted into CTFS) — surface both bits as false so the
        // GUI hides per-column UI on those traces.
        Ok(Some(CTFSTraceReader {
            db,
            column_capabilities: ColumnAwareCapabilities::default(),
            // BEAM sidecar bundles ship a JSONL session log, not a `calls.dat`
            // call stream, so there is no seekable stream to attach.
            call_stream: None,
            // The seekable `steps.dat`/`values.dat` streams (if any) are attached
            // centrally by `open()`, which has the `.ct` path. `from_*`
            // constructors that lack a path leave these `None`.
            step_stream: None,
            value_stream: None,
            event_stream: None,
            lazy_events_full: None,
            lazy_values: None,
            lazy_steps: None,
            lazy_steps_full: None,
            step_build_strategy: step_value_stream_source::StepBuildStrategy::default(),
            call_run_line_index: std::sync::OnceLock::new(),
            // BEAM sidecar bundles do not carry a `step-map.ns`; `open()` would
            // attach one if present, but these traces are fully materialized so
            // the whole-table path serves breakpoints.
            step_map: None,
            linehits_db: None,
            follow_ctfs: None,
            follow_path: None,
            #[cfg(feature = "nim-reader")]
            nim_reader: None,
            call_ranges: Vec::new(),
        }))
    }

    /// Add the program's terminal output to a BEAM sidecar `Db`.
    ///
    /// `runtime_session.jsonl` carries the run's steps, bindings and
    /// messages, but not what the program printed: the recorder captures the
    /// BEAM's stdout and stderr itself and writes each line into the
    /// container's `events.dat` as `Write` / `WriteStderr`
    /// (trace-events.md §"EventLogKind (u8 enum)"). Only those two kinds are
    /// taken from it; the container's other events restate the sidecar,
    /// which the caller has already read.
    ///
    /// A line's step is the recorder's; one past the sidecar's last step is
    /// pinned to the last step, so a jump to the line lands inside the
    /// recording. The events are then ordered by step, keeping the order
    /// within a step.
    fn load_beam_terminal_output(ctfs: &mut CtfsReader, db: &mut Db) -> Result<(), Box<dyn Error>> {
        let Some(stream) = event_stream_source::SeekableEventStream::open_from_ctfs(ctfs)? else {
            return Ok(());
        };
        let last_step = db.steps.len().saturating_sub(1) as i64;
        for mut event in stream.all_events() {
            if matches!(event.kind, EventLogKind::Write | EventLogKind::WriteStderr) {
                event.step_id = StepId(event.step_id.0.clamp(0, last_step));
                db.events.push(event);
            }
        }
        db.events.sort_by_key(|event| event.step_id.0);
        Ok(())
    }

    fn ensure_db_path(db: &mut Db, path: &Path) -> PathId {
        let path_string = path.display().to_string();
        // FIRST-wins here, deliberately and unlike the bulk loaders: this is
        // the Elixir sidecar's incremental intern, where one path string names
        // one file and re-seeing it is a repeat mention rather than a new
        // version. A reload mints its version through the container's own
        // `paths.dat`, which the bulk loaders above read.
        if let Some(path_id) = db.path_ids_for(&path_string).first() {
            return *path_id;
        }
        let path_id = PathId(db.paths.len());
        db.paths.push(path_string.clone());
        db.register_path_version(path_string, path_id);
        db.step_map.push(HashMap::new());
        path_id
    }

    fn normalize_elixir_variable_name(name: &str) -> String {
        name.trim_start_matches('_')
            .split('@')
            .next()
            .unwrap_or(name)
            .to_string()
    }

    fn elixir_sidecar_value_record(value: &Value) -> Option<ValueRecord> {
        if let Some(int) = value.get("value").and_then(Value::as_i64) {
            return Some(ValueRecord::Int {
                i: int,
                type_id: TypeId(0),
            });
        }
        if let Some(text) = value.get("value").and_then(Value::as_str) {
            return Some(ValueRecord::Raw {
                r: text.to_string(),
                type_id: TypeId(0),
            });
        }
        None
    }

    /// Open a new-format CTFS container by loading pre-processed data
    /// directly into the `Db`, bypassing `TraceProcessor::postprocess`.
    ///
    /// The new format stores the same data structures that `postprocess`
    /// would build, but written at recording time (or during a finalization
    /// step). This eliminates the O(n) startup cost where n is the number
    /// of trace events.
    ///
    /// When the `nim-reader` feature is enabled, this uses
    /// [`NimTraceReaderHandle`] to open the `.ct` file via the Nim
    /// seek-based reader FFI. Currently it reads metadata and interning
    /// tables to build a minimal `Db`; full step/call/event population
    /// will follow.
    ///
    /// Without `nim-reader`, returns an error indicating the format is
    /// recognized but the reader is not available.
    #[allow(unused_variables, clippy::needless_return)]
    fn open_new_format(ctfs: &mut CtfsReader, ct_path: &Path, follow: bool) -> Result<Self, Box<dyn Error>> {
        #[cfg(feature = "nim-reader")]
        {
            return Self::open_new_format_nim(ctfs, ct_path, follow);
        }

        #[cfg(not(feature = "nim-reader"))]
        {
            Err(format!(
                "CTFS new format detected (steps.dat present) but the nim-reader \
                 feature is not enabled. Container: {}. \
                 Rebuild with --features nim-reader to use the Nim seek-based reader.",
                ctfs.file_names().join(", ")
            )
            .into())
        }
    }

    /// Nim-backed new-format reader implementation.
    ///
    /// Opens the `.ct` file via the Nim `NewTraceReader` FFI, reads metadata
    /// and interning tables, and builds a minimal `Db`. Step, call, and
    /// event data is read on-demand via JSON queries to the Nim reader.
    ///
    /// # Current status
    ///
    /// This is the first integration point: it proves the FFI bridge works
    /// end-to-end and populates metadata + interning tables. Full Db
    /// population (steps, calls, events, step_map) comes next.
    #[cfg(feature = "nim-reader")]
    fn open_new_format_nim(ctfs: &mut CtfsReader, ct_file_path: &Path, follow: bool) -> Result<Self, Box<dyn Error>> {
        // A `meta.dat` of another schema version is refused here, with this
        // crate's diagnostic, so both entry points (this one and the
        // pure-Rust `from_bytes`) say the same thing about it -- including,
        // for a version before the global line index correction, what
        // reading it anyway would do.
        if let Ok(meta_bytes) = ctfs.read_file("meta.dat")
            && !meta_bytes.is_empty()
            && let Err(e @ meta_dat::MetaDatError::UnsupportedVersion(_)) = meta_dat::parse_meta_dat(&meta_bytes)
        {
            return Err(format!("meta.dat is not readable: {e}").into());
        }
        use codetracer_trace_types::{FunctionRecord, Line, PathId, TypeKind, TypeRecord, TypeSpecificInfo};
        use std::path::PathBuf;

        let ct_path = ct_file_path.to_string_lossy().to_string();

        let reader =
            NimTraceReaderHandle::open(&ct_path).map_err(|e| format!("failed to open .ct via Nim reader: {e}"))?;

        let step_count = reader.step_count();
        let call_count = reader.call_count();
        let event_count = reader.event_count();

        info!(
            "Nim reader opened: {} steps, {} calls, {} events, {} paths, {} functions, {} types, {} varnames",
            step_count,
            call_count,
            event_count,
            reader.path_count(),
            reader.function_count(),
            reader.type_count(),
            reader.varname_count(),
        );

        let workdir_str = reader.workdir();
        let workdir = if workdir_str.is_empty() {
            PathBuf::from(".")
        } else {
            PathBuf::from(&workdir_str)
        };

        let mut db = Db::new(&workdir);

        // ── Interning tables ───────────────────────────────────────────
        //
        // Paths — also populate the reverse path_map for lookups by
        // string and ensure step_map has a slot per path.
        for i in 0..reader.path_count() {
            let p = reader.path(i).map_err(|e| format!("path {i}: {e}"))?;
            db.paths.push(p.clone());
            let path_id = PathId(db.paths.len() - 1);
            db.register_path_version(p, path_id);
            db.step_map.push(HashMap::new());
        }

        // Functions. The Nim FFI exposes a function's NAME only, but a
        // structured `funcs.dat` record (`global_line_index, name_len, name`,
        // `internal-files.md`) also carries its declaration site. That site is
        // decoded from the same container by the pure-Rust interning reader,
        // which resolves it against this container's own position space.
        //
        // A container that is still being written (the follow path) can carry
        // `paths.dat` before the other tables exist; the writer emits those at
        // close. With no `funcs.dat` there is no site to read, and the Nim
        // reader has no function to report either, so such a container opens
        // exactly as it did before sites were read.
        let has_all_interning_tables = ["paths.dat", "funcs.dat", "types.dat", "varnames.dat"]
            .iter()
            .all(|name| ctfs.has_file(name));
        let structured_tables = if has_all_interning_tables {
            interning_tables::InterningTables::open_from_ctfs(ctfs).map_err(|e| format!("interning tables: {e}"))?
        } else {
            None
        };
        let (declared_sites, declared_types) = match structured_tables {
            Some(tables) => (Some(tables.functions), Some(tables.types)),
            None => (None, None),
        };
        for i in 0..reader.function_count() {
            let name = reader.function(i).map_err(|e| format!("function {i}: {e}"))?;
            let (path_id, line) = match declared_sites.as_ref().map(|sites| sites.get(i as usize)) {
                Some(Some(site)) if site.name == name => (site.path_id, site.line),
                Some(Some(site)) => {
                    return Err(format!(
                        "function {i}: the Nim reader names it {name:?} but funcs.dat decodes as {:?}",
                        site.name
                    )
                    .into());
                }
                Some(None) => {
                    return Err(
                        format!("function {i}: the Nim reader reports it but funcs.dat has no such record").into(),
                    );
                }
                None => (PathId(0), Line(0)),
            };
            db.functions.push(FunctionRecord { name, path_id, line });
        }

        // Types. The Nim FFI exposes a type's NAME only, but the `types.dat`
        // record (`kind, lang_type, specific_info`) also carries its kind and,
        // for a struct, its field names. Those come from the same pure-Rust
        // decode the function sites do. Without them every type read as
        // `Raw` with no fields, so a struct's members reached the front-ends
        // unnamed (`[0]` where the recording says `a`). The two readers must
        // agree on the count, and on every name, or the container is refused:
        // a kind is never inferred from a name or a payload.
        if let Some(types) = declared_types.as_ref()
            && types.len() as u64 != reader.type_count()
        {
            return Err(format!(
                "types: the Nim reader reports {} type(s) but types.dat decodes {}",
                reader.type_count(),
                types.len()
            )
            .into());
        }
        for i in 0..reader.type_count() {
            let name = reader.type_name(i).map_err(|e| format!("type {i}: {e}"))?;
            match declared_types.as_ref().map(|types| types.get(i as usize)) {
                Some(Some(record)) if record.lang_type == name => db.types.push(record.clone()),
                Some(Some(record)) => {
                    return Err(format!(
                        "type {i}: the Nim reader names it {name:?} but types.dat decodes as {:?}",
                        record.lang_type
                    )
                    .into());
                }
                Some(None) => {
                    return Err(format!("type {i}: the Nim reader reports it but types.dat has no such record").into());
                }
                None => db.types.push(TypeRecord {
                    kind: TypeKind::Raw,
                    lang_type: name,
                    specific_info: TypeSpecificInfo::None,
                }),
            }
        }

        // Variable names
        for i in 0..reader.varname_count() {
            let name = reader.varname(i).map_err(|e| format!("varname {i}: {e}"))?;
            db.variable_names.push(name);
        }

        info!(
            "Nim reader: interning tables loaded — {} paths, {} functions, {} types, {} varnames",
            db.paths.len(),
            db.functions.len(),
            db.types.len(),
            db.variable_names.len(),
        );

        // ── Calls ──────────────────────────────────────────────────────
        //
        // Load call records first. We need call entry/exit step ranges to
        // compute the step→call_key mapping for DbStep.
        //
        // call_fields returns:
        //   (function_id, parent_key, entry_step, exit_step, depth, children_count)
        //
        // We also store entry_step/exit_step per call so we can later
        // assign call_key to each step.
        let mut call_ranges: Vec<CallRange> = Vec::with_capacity(call_count as usize);

        for key in 0..call_count {
            let (function_id, parent_key, entry_step, exit_step, depth, children_count) =
                reader.call_fields(key).map_err(|e| format!("call {key}: {e}"))?;

            let mut children_keys = Vec::with_capacity(children_count as usize);
            for c in 0..children_count {
                let child_key = reader
                    .call_child(key, c)
                    .map_err(|e| format!("call {key} child {c}: {e}"))?;
                children_keys.push(CallKey(child_key as i64));
            }

            // Pull the captured call arguments via the structured FFI so
            // the frontend can render `format_board(board=...)` instead of
            // an empty `format_board()`.  The recorder stages each
            // argument's (name, CBOR-encoded value) pair on the call
            // record at write time; here we decode them back into
            // `FullValueRecord`s sharing the same varname interning
            // table that step variables use.
            let arg_count = reader.call_arg_count(key);
            let mut args: Vec<FullValueRecord> = Vec::with_capacity(arg_count as usize);
            for arg_idx in 0..arg_count {
                match reader.call_arg(key, arg_idx) {
                    Ok((varname_id, data)) => {
                        let value = if data.is_empty() {
                            ValueRecord::None { type_id: TypeId(0) }
                        } else {
                            match cbor4ii::serde::from_reader::<ValueRecord, _>(data.as_slice()) {
                                Ok(v) => v,
                                Err(e) => {
                                    log::warn!("call {key} arg {arg_idx}: CBOR decode failed: {e}, using Raw fallback");
                                    ValueRecord::Raw {
                                        r: format!("<cbor decode error: {e}>"),
                                        type_id: TypeId(0),
                                    }
                                }
                            }
                        };
                        args.push(FullValueRecord {
                            variable_id: VariableId(varname_id as usize),
                            value,
                        });
                    }
                    Err(e) => {
                        log::warn!("call {key} arg {arg_idx}: read failed: {e}");
                        break;
                    }
                }
            }

            db.calls.push(DbCall {
                key: CallKey(key as i64),
                function_id: FunctionId(function_id as usize),
                args,
                return_value: ValueRecord::None { type_id: TypeId(0) }, // TODO: return values
                step_id: StepId(entry_step as i64),
                depth: depth as usize,
                parent_key: CallKey(parent_key),
                children_keys,
            });

            call_ranges.push(CallRange { entry_step, exit_step });
        }

        info!("Nim reader: {} calls loaded", db.calls.len());

        let (mut step_to_call_key, mut step_to_global_call_key) =
            build_step_call_maps(&call_ranges, step_count as usize);

        // ── Steps ──────────────────────────────────────────────────────
        //
        // Populate db.steps, db.step_map, and per-step scaffolding
        // (variables, instructions, compound, cells, variable_cells).
        //
        // The (path_id, line) pair for every step is drained via the
        // bulk `ct_reader_step_locations` FFI in chunked batches.  The
        // per-step accessor would issue one Rust→Nim FFI hop per step
        // AND re-scan from the exec-stream chunk boundary on every
        // call, giving O(steps × chunk_size) decode cost end-to-end.
        // The bulk accessor streams each chunk exactly once and pays
        // a single FFI hop per BULK_STEP_LOCATIONS_CHUNK steps.  See
        // codetracer §5.2(o) / §1.97 for the motivation and the
        // before / after benchmark numbers.
        const BULK_STEP_LOCATIONS_CHUNK: u64 = 1024;

        // M1 — call the column-aware bulk FFI when the trace declared
        // `has_column_aware_steps` so DbStep.column carries the real
        // recorded column.  Legacy line-only traces stay on the
        // cheaper line-only path; their column slot would be 0 on the
        // column-aware FFI anyway (the spec keeps columns 1-indexed),
        // and skipping the column buffer avoids an extra allocation
        // per chunk.
        let column_aware = reader.has_column_aware_steps();
        // M-capability-flags — capture the capability bits before we
        // drop the reader handle at function exit so the DAP layer
        // can decide whether to expose per-column UI affordances.
        let column_capabilities = ColumnAwareCapabilities {
            supports_column_breakpoints: reader.supports_column_breakpoints(),
            supports_column_motions: reader.supports_column_motions(),
        };

        // Build a pure-Rust `GlobalPositionDecoder` for the column-aware
        // path, decoding each step's raw `global_position_index` against
        // the per-file line-length tables rather than asking the Nim FFI
        // for an already-interpreted `(path_id, line)`.  Decoding here
        // keeps the interpretation in one place: `decode_many` and this
        // loop share the table, so a `stackTrace` frame and a breakpoint
        // resolution cannot disagree about where a position is.
        //
        // `meta.dat` bit 4 decides whether a trace has those tables at
        // all, and it is the only thing that does.  `line_count_raw` /
        // `line_length_raw` report the tables the Nim reader actually
        // parsed, so on a trace that declares line-only steps they are
        // empty and this gate and that one agree.  They are NOT a way
        // around the flag: the `paths.dat` line-only and Layout A record
        // spaces overlap — an ordinary 97-byte ASCII path satisfies the
        // Layout A grammar and consumes its record exactly — so a
        // successful parse is not evidence of a layout, and a reader that
        // promoted on one answered with a truncated path, a fabricated
        // per-file line table and the wrong step line, silently.
        //
        // The condition that motivated reaching around the flag is real:
        // a recorder predating the writer fix emitted Layout A records
        // under a clear bit 4.  Such a trace is now something to REPORT,
        // not something to reinterpret here.  The Nim reader names it —
        // `ct_reader_column_aware_paths_suspected` on an ordinarily
        // opened handle, with `ct_reader_open_assume_column_aware_paths`
        // as the caller's explicit opt-in, which parses authoritatively
        // and fails with a named `paths.dat[N]: …` error rather than
        // falling back.  Neither is reachable from Rust yet: they have no
        // declaration in `codetracer_trace_writer_nim`'s `extern "C"`
        // block, and `NimTraceReaderHandle::handle` is private, so the
        // wrapper is the only place they can be added.  Until then an
        // affected trace reads as the line-only trace it declares itself
        // to be, which is correct-by-declaration and never silently wrong.
        //
        // The decoder is `None` for a line-only trace — in that case we
        // use the `step_locations` path, whose line numbers stay
        // bit-for-bit identical to pre-extension behaviour.
        let position_decoder: Option<codetracer_trace_reader::global_position_decoder::GlobalPositionDecoder> =
            if column_aware {
                use codetracer_trace_reader::global_position_decoder::FileTable;
                use codetracer_trace_writer_nim::PathTableKind;
                let path_total = reader.path_count();
                let mut per_file: Vec<FileTable> = Vec::with_capacity(path_total as usize);
                let mut any_with_lines = false;
                for fid in 0..path_total {
                    let table = match reader.path_table_kind(fid) {
                        // The conventional table is held as its rule; the
                        // reader's per-line answers for it are never read.
                        Some(PathTableKind::Conventional) => FileTable::Conventional,
                        Some(PathTableKind::Lines) => {
                            let line_count = reader.line_count_raw(fid);
                            let mut lls: Vec<u32> = Vec::with_capacity(line_count as usize);
                            for li in 0..line_count {
                                // `line_count_raw` is the exact populated
                                // length, so a missing entry is not expected;
                                // a zero-length line is the decoder's no-op
                                // slot if it happens.
                                lls.push(reader.line_length_raw(fid, li as u32).unwrap_or(0));
                            }
                            FileTable::Lines(lls)
                        }
                        // No column-aware table: the file occupies no
                        // positions.
                        Some(PathTableKind::Bare) | Some(PathTableKind::LineCount) | None => {
                            FileTable::Lines(Vec::new())
                        }
                    };
                    if table != FileTable::Lines(Vec::new()) {
                        any_with_lines = true;
                    }
                    per_file.push(table);
                }
                if any_with_lines {
                    Some(
                        codetracer_trace_reader::global_position_decoder::GlobalPositionDecoder::from_file_tables(
                            per_file,
                        ),
                    )
                } else {
                    None
                }
            } else {
                None
            };

        // ── M24c-steps: RANGE-AWARE LAZY step path ─────────────────────
        //
        // The PRODUCTION split bundle ships a SPEC-canonical `has_step_stream`
        // `steps.dat` that the Rust `StepStreamReader` reads directly (M24a-1).
        // When that stream is available AND the trace is NOT column-aware, we DO
        // NOT decode the whole step table here — that eager loop was the
        // O(trace size) materialization M24 set out to remove. Instead we attach a
        // `LazyStepCache` over the seekable stream (plus the cheap, already-computed
        // call-key arrays) and leave `db.steps` / `db.step_map` EMPTY. A step is
        // then reconstructed on first borrow, decompressing only that step's
        // chunk-aligned RANGE.
        //
        // The reconstructed `DbStep` agrees with what this loop pushes because
        // the two are told the same thing about the container, not because they
        // are the same code: the eager loop asks the Nim reader to resolve each
        // step through the bulk FFI, and the lazy path resolves the `steps.dat`
        // address in Rust. Both resolutions are the spec's prefix sum over the
        // registered files, so the lazy stream is HANDED the space to invert
        // through (`with_line_space`), built from this container's own path
        // table, rather than left to assume one. Because the Nim writer always
        // stamps `has_step_stream`, the lazy path is the one a production open
        // takes.
        //
        // Column-aware traces are EXCLUDED: their eager path overrides
        // `(path_id, line)` via the pure-Rust `GlobalPositionDecoder` and sets
        // `DbStep.column`, which the line-only `steps.dat` GLI cannot reproduce.
        // For those, and for any bundle lacking a seekable step stream (value-less
        // / pre-M24a / legacy / corrupt-stream), we fall back to the eager loop —
        // correctness first.
        let lazy_steps = if column_aware {
            None
        } else {
            match step_value_stream_source::SeekableStepStream::open_from_ctfs(ctfs) {
                Ok(Some(stream)) => {
                    if follow && stream.step_count() != step_to_call_key.len() {
                        (step_to_call_key, step_to_global_call_key) =
                            build_step_call_maps(&call_ranges, stream.step_count());
                    }
                    // A line-only container, so the space is a space of lines:
                    // each file's own recorded `line_count` when the container
                    // carries the table (`meta.dat` bit 14), and the writer's
                    // default slot when it states no sizes. The space comes
                    // from the container itself, so the eager and the lazy
                    // paths are told the same thing.
                    let stream = stream
                        .with_line_space(line_position_space::container_line_space(ctfs).map(std::sync::Arc::new));
                    let stream = std::sync::Arc::new(stream);
                    info!(
                        "Nim reader: steps served LAZILY (range-aware) from seekable steps.dat \
                         ({} records, chunk_size {}) — step table not materialized at open",
                        stream.step_count(),
                        stream.chunk_size(),
                    );
                    Some(step_value_stream_source::LazyStepCache::new(
                        stream,
                        step_to_call_key.clone(),
                        step_to_global_call_key.clone(),
                    ))
                }
                Ok(None) => None,
                Err(e) => {
                    info!("Nim reader: steps.dat present but unreadable ({e}); materializing step table eagerly");
                    None
                }
            }
        };

        if lazy_steps.is_some() {
            info!("Nim reader: step table NOT materialized at open (lazy range-aware path)");

            // Even on the lazy step path we still allocate the EMPTY per-step
            // parallel scaffolding (`instructions`/`compound`/`cells`/
            // `variable_cells`) the eager loop pushes. These are empty
            // HashMaps/Vecs — NO step decode, NO decompression, NO scan — so the
            // O(trace size) cost the lazy path removes (the step-record decode and
            // the line→step map build) is untouched. But they keep the borrowing
            // accessors returning `Some(empty)` (not `None`) per step, which the
            // split-bundle full-DB contract asserts (the per-step maps EXIST but
            // are empty because a production split bundle carries no Cell/Assign
            // events). See `tests/ctfs_split_only_full_db_test.rs`.
            let lazy_step_count = lazy_steps
                .as_ref()
                .map(|cache| cache.len())
                .unwrap_or(step_count as usize);
            for _ in 0..lazy_step_count {
                db.instructions.push(vec![]);
                db.compound.push(HashMap::new());
                db.cells.push(HashMap::new());
                db.variable_cells.push(HashMap::new());
            }
        }

        // Eager step materialization. Skipped entirely on the lazy path above; the
        // per-step scaffolding for that path is allocated (empty) just above.
        let mut path_id_buf: Vec<u64> = vec![0; BULK_STEP_LOCATIONS_CHUNK as usize];
        let mut line_buf: Vec<u64> = vec![0; BULK_STEP_LOCATIONS_CHUNK as usize];
        let mut column_buf: Vec<u64> = if column_aware {
            vec![0; BULK_STEP_LOCATIONS_CHUNK as usize]
        } else {
            Vec::new()
        };
        // Raw `global_position_index` buffer — only allocated when we
        // have a pure-Rust decoder ready to consume them.
        let mut gli_buf: Vec<u64> = if position_decoder.is_some() {
            vec![0; BULK_STEP_LOCATIONS_CHUNK as usize]
        } else {
            Vec::new()
        };
        let eager_records = if lazy_steps.is_none() {
            step_value_stream_source::SeekableStepStream::open_from_ctfs(ctfs)
                .map_err(|e| format!("steps.dat record classification: {e}"))?
        } else {
            None
        };
        db.steps.set_extent(step_count as usize);
        let mut step_idx: u64 = 0;
        while lazy_steps.is_none() && step_idx < step_count {
            let want = std::cmp::min(BULK_STEP_LOCATIONS_CHUNK, step_count - step_idx);
            let written = if column_aware {
                reader
                    .step_locations_with_columns(
                        step_idx,
                        want,
                        &mut path_id_buf[..want as usize],
                        &mut line_buf[..want as usize],
                        &mut column_buf[..want as usize],
                    )
                    .map_err(|e| format!("step_locations_with_columns(start={step_idx}, count={want}): {e}"))?
            } else {
                reader
                    .step_locations(
                        step_idx,
                        want,
                        &mut path_id_buf[..want as usize],
                        &mut line_buf[..want as usize],
                    )
                    .map_err(|e| format!("step_locations(start={step_idx}, count={want}): {e}"))?
            };
            if written == 0 {
                // Defensive: should never happen since `want > 0` and
                // the bulk FFI guarantees min(count, remaining) on
                // success.  Falling back here would just spin.
                return Err(format!("step_locations returned 0 entries at step {step_idx}; trace truncated?").into());
            }

            // When we have a pure-Rust decoder, fetch raw GLIs for the
            // same step range and decode them here, so every position in
            // this DB comes from one table rather than from two decoders
            // that could drift.
            if let Some(decoder) = position_decoder.as_ref() {
                let glis_written = reader
                    .step_global_line_indices(step_idx, want, &mut gli_buf[..want as usize])
                    .map_err(|e| format!("step_global_line_indices(start={step_idx}, count={want}): {e}"))?;
                let common = std::cmp::min(glis_written, written) as usize;
                for offset in 0..common {
                    match decoder.decode_global_position_index(gli_buf[offset]) {
                        Ok(pos) => {
                            path_id_buf[offset] = pos.file;
                            line_buf[offset] = u64::from(pos.line);
                            column_buf[offset] = u64::from(pos.column);
                        }
                        Err(_) => {
                            // Keep whatever the FFI put in the buffers.
                            //
                            // This is the weakest point in the path and it
                            // is worth being precise about why. The decoder
                            // refuses a position when the file it lands in
                            // has no per-line table — the mixed case, where
                            // a recorder supplied line lengths for some
                            // files and not others. The writer gives such a
                            // file a fixed-size slot in the position space;
                            // the reader's table gives it size zero, so the
                            // two disagree from that file onward. What the
                            // FFI leaves in the buffers for those steps is
                            // its line-only reading of a column-aware
                            // address — a different address space, not a
                            // degraded reading of this one — so the
                            // `(path_id, line)` kept here is a guess. It is
                            // retained rather than made fatal because a
                            // single unresolvable step must not take down a
                            // whole trace, but a mixed-table trace is a
                            // reader bug to fix in the Nim position tables,
                            // not an edge case to live with.
                        }
                    }
                }
            }

            for offset in 0..written {
                let i = step_idx + offset;
                let path_id = PathId(path_id_buf[offset as usize] as usize);
                let line = Line(line_buf[offset as usize] as i64);
                let step_id = StepId(i as i64);
                let call_key = step_to_call_key[i as usize];
                let global_call_key = step_to_global_call_key[i as usize];

                // M1 — populate `DbStep.column` when the trace is
                // column-aware.  The column-aware FFI returns
                // 1-indexed columns; a 0 sentinel (which the FFI
                // emits on per-line-table absent fallback) maps to
                // `None` so the stop check defaults to line-only
                // matching.  Legacy traces stay on `None`.
                let column = if column_aware {
                    let raw = column_buf[offset as usize];
                    if raw == 0 { None } else { Some(Line(raw as i64)) }
                } else {
                    None
                };
                // Values, calls and events keep execution IDs, including
                // annotation slots. Only the SOURCE-step table is sparse.
                db.instructions.push(vec![]);
                db.compound.push(HashMap::new());
                db.cells.push(HashMap::new());
                db.variable_cells.push(HashMap::new());
                if eager_records
                    .as_ref()
                    .is_some_and(|records| records.is_source_reload(step_id))
                {
                    continue;
                }
                let db_step = DbStep {
                    step_id,
                    path_id,
                    line,
                    column,
                    call_key,
                    global_call_key,
                };
                db.steps.push(db_step);

                // step_map: (path_id) → { line → [DbStep, ...] }
                // Ensure enough entries in step_map for this path_id.
                while db.step_map.len() <= path_id.0 {
                    db.step_map.push(HashMap::new());
                }
                if line.0 >= 0 {
                    let line_usize = line.0 as usize;
                    db.step_map[path_id].entry(line_usize).or_default().push(db_step);
                }
            }

            step_idx += written;
        }

        if lazy_steps.is_none() {
            info!("Nim reader: {} steps loaded", db.steps.len());
        }

        // ── Variables ──────────────────────────────────────────────────
        //
        // M24c — LAZY value path. The PRODUCTION split bundle (M24a-2) ships a
        // SPEC-canonical `has_value_stream` `values.dat` that the Rust
        // `ValueStreamReader` reads directly (verified: the seekable overlay
        // engages on production). When that stream is available we DO NOT decode
        // the whole value table here — doing so was the O(trace size)
        // materialization M24 set out to remove. Instead we attach a
        // `LazyValueCache` over the seekable stream and leave `db.variables`
        // EMPTY. A step's values are then decoded on first borrow, decompressing
        // only that step's chunk (`variables_at`/`variables_at_owned` both prefer
        // the stream). The decoded records are byte-identical to what this loop
        // used to push, because both decode the same `StepValues` CBOR.
        //
        // We open the seekable stream HERE (atomically with the skip decision) so
        // the open never ends up with neither a materialized table nor a stream:
        //   - stream opens  → skip eager decode, attach the lazy cache.
        //   - stream absent → a value-less or pre-M24a-2 (flag-off) bundle; fall
        //     back to eager FFI materialization exactly as before, so older
        //     bundles and the corrupt-stream case stay correct.
        let is_js = db.paths.iter().any(|p| {
            p.ends_with(".js")
                || p.ends_with(".ts")
                || p.ends_with(".jsx")
                || p.ends_with(".tsx")
                || p.ends_with(".mjs")
                || p.ends_with(".cjs")
        });

        let lazy_values = if is_js {
            None
        } else {
            match step_value_stream_source::SeekableValueStream::open_from_ctfs(ctfs) {
                Ok(Some(stream)) => {
                    let stream = std::sync::Arc::new(stream);
                    info!(
                        "Nim reader: values served LAZILY from seekable values.dat ({} records) — \
                         value table not materialized at open",
                        stream.value_count(),
                    );
                    let cache_step_count = if follow && stream.value_count() != step_count as usize {
                        stream.value_count()
                    } else {
                        step_count as usize
                    };
                    Some(step_value_stream_source::LazyValueCache::new(stream, cache_step_count))
                }
                Ok(None) => None,
                Err(e) => {
                    info!("Nim reader: values.dat present but unreadable ({e}); materializing value table eagerly");
                    None
                }
            }
        };

        if lazy_values.is_none() {
            // Eager fallback: no seekable value stream is available (a value-less
            // or pre-M24a-2 flag-off bundle, or an unreadable stream). Decode the
            // full value table via the FFI so the borrowing `variables_at` keeps
            // returning the same data it always did.
            //
            // For each step, read variable values via the structured FFI.
            // step_value returns (varname_id, type_id, cbor_data) where
            // cbor_data is a CBOR-encoded ValueRecord (tagged with "kind").
            let mut active_variables_per_call: HashMap<i64, HashMap<VariableId, FullValueRecord>> = HashMap::new();

            for step_idx in 0..step_count {
                let val_count = reader.step_value_count(step_idx);
                let mut step_values: Vec<FullValueRecord> = Vec::with_capacity(val_count as usize);

                for v in 0..val_count {
                    match reader.step_value(step_idx, v) {
                        Ok((varname_id, _type_id, data)) => {
                            // Decode the CBOR-encoded ValueRecord. The Nim
                            // writer produces CBOR maps with a "kind" tag
                            // matching the serde(tag = "kind") layout of
                            // ValueRecord.
                            let value = if data.is_empty() {
                                ValueRecord::None { type_id: TypeId(0) }
                            } else {
                                match cbor4ii::serde::from_reader::<ValueRecord, _>(data.as_slice()) {
                                    Ok(v) => v,
                                    Err(e) => {
                                        log::warn!(
                                            "step {step_idx} value {v}: CBOR decode failed: {e}, using Raw fallback"
                                        );
                                        ValueRecord::Raw {
                                            r: format!("<cbor decode error: {e}>"),
                                            type_id: TypeId(0),
                                        }
                                    }
                                }
                            };
                            step_values.push(FullValueRecord {
                                variable_id: VariableId(varname_id as usize),
                                value,
                            });
                        }
                        Err(e) => {
                            log::warn!("step {step_idx} value {v}: read failed: {e}");
                            break;
                        }
                    }
                }

                if is_js {
                    let step_call_key = step_to_call_key.get(step_idx as usize).copied().unwrap_or(CallKey(-1));
                    let active_vars = active_variables_per_call.entry(step_call_key.0).or_default();
                    for v in step_values {
                        active_vars.insert(v.variable_id, v);
                    }
                    let cloned_vars: Vec<FullValueRecord> = active_vars.values().cloned().collect();
                    db.variables.push(cloned_vars);
                } else {
                    db.variables.push(step_values);
                }
            }

            info!("Nim reader: variables materialized for {} steps", db.variables.len());
        }

        // ── Events ─────────────────────────────────────────────────────
        //
        // event_fields returns (kind: u8, step_id: u64, data: Vec<u8>), where
        // `kind` is the recorder's exact `EventLogKind` ordinal
        // (`trace-events.md` §"EventLogKind (u8 enum)").
        for idx in 0..event_count {
            match reader.event_fields(idx) {
                Ok((kind_byte, step_id_raw, data)) => {
                    let kind = match event_stream_source::event_log_kind_from_ordinal(kind_byte) {
                        Ok(kind) => kind,
                        Err(e) => {
                            log::error!("event {idx} refused: {e}");
                            break;
                        }
                    };

                    let step_id = StepId(step_id_raw as i64);
                    let content = String::from_utf8_lossy(&data).to_string();
                    // The metadata slot carries correlation markers. It
                    // used to be dropped here, which meant a recording
                    // could contain a perfectly good marker that nothing
                    // downstream could see: cross-process origin chains
                    // stopped at the boundary and the recording looked
                    // like it simply had no markers at all.
                    let metadata = reader
                        .event_metadata(idx)
                        .map(|bytes| String::from_utf8_lossy(&bytes).to_string())
                        .unwrap_or_default();

                    db.events.push(DbRecordEvent {
                        kind,
                        content,
                        step_id,
                        metadata,
                    });
                }
                Err(e) => {
                    log::warn!("event {idx}: read failed: {e}");
                    break;
                }
            }
        }

        if !db.events.iter().any(|event| event.kind == EventLogKind::Write) {
            match Self::load_native_terminal_events(ctfs) {
                Ok(native_events) if !native_events.is_empty() => {
                    info!(
                        "Nim reader: loaded {} terminal events from native event log fallback",
                        native_events.len()
                    );
                    db.events.extend(native_events);
                }
                Ok(_) => {}
                Err(e) => return Err(format!("native event log: {e}").into()),
            }
        }

        info!("Nim reader: {} events loaded", db.events.len());

        // ── end_of_program ─────────────────────────────────────────────
        //
        // Match the same logic as TraceProcessor::postprocess: if the
        // last event is an Error on the last step, mark it as an error
        // termination.
        // Use the FFI `step_count` (the real recorded step total) rather than
        // `db.steps.len()` so this stays correct on the M24c-steps LAZY path,
        // where `db.steps` is intentionally empty (the step table is reconstructed
        // on demand). On the eager path `db.steps.len() == step_count`, so the
        // result is unchanged.
        db.end_of_program = if !db.events.is_empty() && step_count > 0 {
            let last_event = &db.events[db.events.len() - 1];
            let on_last_step = (last_event.step_id.0 as usize) == (step_count as usize) - 1;
            if last_event.kind == EventLogKind::Error && on_last_step {
                let reason = format!("error: {}", last_event.content);
                EndOfProgram::Error { reason }
            } else {
                EndOfProgram::Normal
            }
        } else {
            EndOfProgram::Normal
        };

        info!(
            "Nim reader: Db fully populated — {} steps, {} calls, {} events, {} variables",
            db.steps.len(),
            db.calls.len(),
            db.events.len(),
            db.variables.len(),
        );

        Ok(CTFSTraceReader {
            db,
            column_capabilities,
            // The seekable `calls.dat` stream (if any) is attached centrally by
            // `open()`, which has the `.ct` path. `from_*` constructors that
            // lack a path leave this `None`.
            call_stream: None,
            // The seekable `steps.dat`/`values.dat` streams (if any) are attached
            // centrally by `open()`, which has the `.ct` path. `from_*`
            // constructors that lack a path leave these `None`.
            step_stream: None,
            value_stream: None,
            event_stream: None,
            lazy_events_full: None,
            // M24c — when set, `db.variables` is empty and step values are served
            // LAZILY from the seekable `values.dat` stream (built above). The
            // `value_stream` overlay itself is attached centrally by `open()`.
            lazy_values,
            // M24c-steps — when set, `db.steps` / `db.step_map` are empty and
            // steps are served LAZILY (range-aware) from the seekable `steps.dat`
            // stream (built above). The slice / line-map accessors memoize a
            // whole-table view through `lazy_steps_full` on first demand.
            lazy_steps_full: if lazy_steps.is_some() {
                Some(std::sync::OnceLock::new())
            } else {
                None
            },
            lazy_steps,
            // M25b — the LOCAL parallel disjoint-range whole-table build is the
            // active strategy for the (filesystem-backed) production split bundle
            // this path opens.
            step_build_strategy: step_value_stream_source::StepBuildStrategy::default(),
            call_run_line_index: std::sync::OnceLock::new(),
            // M26 — the prepopulated `step-map.ns` (if any) is attached centrally
            // by `open()`, which has the `.ct` path. Left `None` here so a
            // path-less reconstruction of this struct stays on the whole-table
            // fallback.
            step_map: None,
            linehits_db: None,
            follow_ctfs: None,
            follow_path: None,
            #[cfg(feature = "nim-reader")]
            nim_reader: if follow {
                Some(std::sync::Mutex::new(reader))
            } else {
                None
            },
            call_ranges,
        })
    }

    /// Open a container that carries no `steps.dat`: there is no execution to
    /// show, so the reader holds the trace's metadata and the terminal output
    /// of a native event log (`eventlog.dat`) when the container has one.
    ///
    /// Trace metadata is read from `meta.dat` — the canonical binary
    /// format defined in `codetracer-specs/Trace-Files/CTFS-Binary-Format.md`
    /// §8; a container without it is refused.
    fn open_without_step_stream(ctfs: &mut CtfsReader) -> Result<Self, Box<dyn Error>> {
        // 1. Read and parse trace metadata from the canonical `meta.dat`
        //    payload.  M-REC-1.5 retired the legacy `meta.json` fallback.
        let meta_bytes = ctfs
            .read_file("meta.dat")
            .map_err(|e| format!("missing or unreadable meta.dat: {e}"))?;
        let parsed = meta_dat::parse_meta_dat(&meta_bytes).map_err(|e| format!("failed to parse meta.dat: {e}"))?;
        let meta = codetracer_trace_types::TraceMetadata {
            recording_id: parsed.recording_id,
            program: parsed.program,
            args: parsed.args,
            workdir: PathBuf::from(parsed.workdir),
        };

        let workdir = if meta.workdir.as_os_str().is_empty() {
            // Fall back to the parent directory of the program path.
            // Also handles the case where `meta.dat` carried an empty
            // workdir string (which `PathBuf::from("")` turns into an
            // empty `OsStr`).
            Path::new(&meta.program)
                .parent()
                .unwrap_or(Path::new("."))
                .to_path_buf()
        } else {
            meta.workdir.clone()
        };

        let mut db = Db::new(&workdir);
        match Self::load_native_terminal_events(ctfs) {
            Ok(native_events) if !native_events.is_empty() => {
                info!(
                    "CTFS: loaded {} terminal events from the native event log",
                    native_events.len()
                );
                db.events.extend(native_events);
            }
            Ok(_) => {}
            Err(e) => return Err(format!("native event log: {e}").into()),
        }

        // The capability bits are read out of the Rust meta_dat parser the
        // same way the Nim path reads them via the FFI. A clear bit surfaces
        // as `false`, the safe "no per-column UI" default for the GUI.
        let column_capabilities = ColumnAwareCapabilities {
            supports_column_breakpoints: (parsed.flags & meta_dat::FLAG_SUPPORTS_COLUMN_BREAKPOINTS) != 0,
            supports_column_motions: (parsed.flags & meta_dat::FLAG_SUPPORTS_COLUMN_MOTIONS) != 0,
        };

        Ok(CTFSTraceReader {
            db,
            column_capabilities,
            // Attached centrally by `open()` (which has the `.ct` path).
            call_stream: None,
            // The seekable `steps.dat`/`values.dat` streams (if any) are attached
            // centrally by `open()`, which has the `.ct` path. `from_*`
            // constructors that lack a path leave these `None`.
            step_stream: None,
            value_stream: None,
            event_stream: None,
            lazy_events_full: None,
            lazy_values: None,
            lazy_steps: None,
            lazy_steps_full: None,
            step_build_strategy: step_value_stream_source::StepBuildStrategy::default(),
            call_run_line_index: std::sync::OnceLock::new(),
            // M26 — attached centrally by `open()` (which has the `.ct` path).
            step_map: None,
            linehits_db: None,
            follow_ctfs: None,
            follow_path: None,
            #[cfg(feature = "nim-reader")]
            nim_reader: None,
            call_ranges: Vec::new(),
        })
    }

    /// The terminal output of a native (MCR) event log: its writes to
    /// standard output and standard error, in log order.
    ///
    /// `codetracer-specs` `spec/Trace-Files/MCR-Event-Log-Stream.md` §2.2 and
    /// §2.3: kind 0 (`Write`) is a `write()` to stdout or stderr, and the
    /// entry's `fd` says which; `fd` is -1 where the entry carries no
    /// descriptor.  The recorder also logs a generic system call
    /// (`prlimit64`, `fstat`, ...) under kind 0 with `fd` -1 and the call's
    /// output bytes as content; recordings made before recorder `dbadc9b7`
    /// carry the raw field there instead of -1, and `metadata` "stdout" on
    /// every kind-0 entry.  Only descriptors 1 and 2 are terminal output, so
    /// a system call's bytes never reach the terminal (they used to be glued
    /// in front of the program's first line).
    fn load_native_terminal_events(ctfs: &mut CtfsReader) -> Result<Vec<DbRecordEvent>, Box<dyn Error>> {
        for retired in NATIVE_EVENT_LOG_RETIRED_NAMES {
            if ctfs.has_file(&ctfs_lossy_stored_key(retired)) {
                return Err(format!(
                    "the recording stores its native event log as `{retired}`, a name CTFS cannot \
                     address (more than 12 characters, and `_`); the event log is read as \
                     `{NATIVE_EVENT_LOG_DAT}` / `{NATIVE_EVENT_LOG_IDX}` only: re-record the trace"
                )
                .into());
            }
        }
        let (dat, idx) = match (ctfs.has_file(NATIVE_EVENT_LOG_DAT), ctfs.has_file(NATIVE_EVENT_LOG_IDX)) {
            (false, false) => return Ok(Vec::new()),
            (true, true) => (
                ctfs.read_file(NATIVE_EVENT_LOG_DAT)?,
                ctfs.read_file(NATIVE_EVENT_LOG_IDX)?,
            ),
            (true, false) => {
                return Err(
                    format!("the recording carries `{NATIVE_EVENT_LOG_DAT}` without `{NATIVE_EVENT_LOG_IDX}`").into(),
                );
            }
            (false, true) => {
                return Err(
                    format!("the recording carries `{NATIVE_EVENT_LOG_IDX}` without `{NATIVE_EVENT_LOG_DAT}`").into(),
                );
            }
        };

        if idx.len() < 18 {
            return Err(format!("eventlog.idx truncated: {} bytes", idx.len()).into());
        }
        if &idx[0..4] != b"EIDX" {
            return Err("eventlog.idx has invalid magic".into());
        }

        let entry_count = Self::read_u32_le(&idx, 6)? as usize;
        let chunk_count = Self::read_u32_le(&idx, 14)? as usize;
        let offsets_start = 18usize;
        let offsets_end = offsets_start
            .checked_add(chunk_count.checked_mul(8).ok_or("eventlog.idx chunk count overflow")?)
            .ok_or("eventlog.idx offsets overflow")?;
        if idx.len() < offsets_end {
            return Err(format!(
                "eventlog.idx truncated: expected at least {offsets_end} bytes, got {}",
                idx.len()
            )
            .into());
        }

        let mut events = Vec::new();
        let mut decoded_entries = 0usize;
        for chunk in 0..chunk_count {
            let chunk_offset = Self::read_u64_le(&idx, offsets_start + chunk * 8)? as usize;
            let chunk_raw_size = Self::read_u32_le(&dat, chunk_offset)? as usize;
            let body_start = chunk_offset
                .checked_add(4)
                .ok_or("eventlog.dat chunk offset overflow")?;
            let body_end = body_start
                .checked_add(chunk_raw_size)
                .ok_or("eventlog.dat chunk size overflow")?;
            if body_end > dat.len() {
                return Err(format!("eventlog.dat chunk {chunk} extends past end").into());
            }
            if chunk_raw_size < 4 {
                return Err(format!("eventlog.dat chunk {chunk} too small").into());
            }

            let chunk_entries = Self::read_u32_le(&dat, body_start)? as usize;
            let mut pos = body_start + 4;
            for entry in 0..chunk_entries {
                if pos + 35 > body_end {
                    return Err(format!("eventlog.dat chunk {chunk} entry {entry} truncated").into());
                }
                let _geid = Self::read_u64_le(&dat, pos)?;
                pos += 8;
                let _tick = Self::read_u64_le(&dat, pos)?;
                pos += 8;
                let _tid = Self::read_u32_le(&dat, pos)?;
                pos += 4;
                let native_kind = dat[pos];
                if native_kind > NATIVE_EVENT_LOG_MAX_KIND {
                    return Err(format!(
                        "eventlog.dat chunk {chunk} entry {entry} carries unassigned event log kind \
                         {native_kind} (assigned: 0-{NATIVE_EVENT_LOG_MAX_KIND})"
                    )
                    .into());
                }
                pos += 1;
                let fd = Self::read_u32_le(&dat, pos)? as i32;
                pos += 4;
                let _return_value = Self::read_u64_le(&dat, pos)?;
                pos += 8;

                let metadata_len = Self::read_u16_le(&dat, pos)? as usize;
                pos += 2;
                if pos + metadata_len + 4 > body_end {
                    return Err(format!("eventlog.dat chunk {chunk} entry {entry} metadata truncated").into());
                }
                let metadata = String::from_utf8_lossy(&dat[pos..pos + metadata_len]).to_string();
                pos += metadata_len;

                let content_len = Self::read_u32_le(&dat, pos)? as usize;
                pos += 4;
                if pos + content_len > body_end {
                    return Err(format!("eventlog.dat chunk {chunk} entry {entry} content truncated").into());
                }
                let content = String::from_utf8_lossy(&dat[pos..pos + content_len]).to_string();
                pos += content_len;

                decoded_entries += 1;
                let terminal_kind = match (native_kind, fd) {
                    (0, 1) => Some(EventLogKind::Write),
                    (0, 2) => Some(EventLogKind::WriteStderr),
                    _ => None,
                };
                if let Some(kind) = terminal_kind
                    && !content.is_empty()
                {
                    events.push(DbRecordEvent {
                        kind,
                        content,
                        step_id: StepId(crate::task::NO_INDEX),
                        metadata,
                    });
                }
            }
        }

        if decoded_entries != entry_count {
            return Err(format!("eventlog.idx says {entry_count} entries, decoded {decoded_entries}").into());
        }

        Ok(events)
    }

    pub(crate) fn load_native_terminal_events_from_path(path: &Path) -> Result<Vec<DbRecordEvent>, Box<dyn Error>> {
        let mut ctfs = CtfsReader::open(path)?;
        Self::load_native_terminal_events(&mut ctfs)
    }

    fn read_u16_le(bytes: &[u8], offset: usize) -> Result<u16, Box<dyn Error>> {
        let end = offset.checked_add(2).ok_or("u16 offset overflow")?;
        let slice = bytes
            .get(offset..end)
            .ok_or_else(|| format!("u16 read at {offset} is out of bounds for {} bytes", bytes.len()))?;
        Ok(u16::from_le_bytes(slice.try_into()?))
    }

    fn read_u32_le(bytes: &[u8], offset: usize) -> Result<u32, Box<dyn Error>> {
        let end = offset.checked_add(4).ok_or("u32 offset overflow")?;
        let slice = bytes
            .get(offset..end)
            .ok_or_else(|| format!("u32 read at {offset} is out of bounds for {} bytes", bytes.len()))?;
        Ok(u32::from_le_bytes(slice.try_into()?))
    }

    fn read_u64_le(bytes: &[u8], offset: usize) -> Result<u64, Box<dyn Error>> {
        let end = offset.checked_add(8).ok_or("u64 offset overflow")?;
        let slice = bytes
            .get(offset..end)
            .ok_or_else(|| format!("u64 read at {offset} is out of bounds for {} bytes", bytes.len()))?;
        Ok(u64::from_le_bytes(slice.try_into()?))
    }
}

// ── TraceReader implementation ─────────────────────────────────────────
//
// All methods delegate to the inner `Db`, exactly like
// `InMemoryTraceReader`, or to the lazy caches over the split streams
// (steps.dat + calls.dat + ...) where those are attached.

impl TraceReader for CTFSTraceReader {
    // ── Interning tables ────────────────────────────────────────────

    fn path(&self, id: PathId) -> Option<&str> {
        self.db.paths.get(id).map(|s| s.as_str())
    }

    fn function(&self, id: FunctionId) -> Option<&FunctionRecord> {
        self.db.functions.get(id)
    }

    fn type_record(&self, id: TypeId) -> Option<&TypeRecord> {
        self.db.types.get(id)
    }

    fn variable_name(&self, id: VariableId) -> Option<&str> {
        self.db.variable_names.get(id).map(|s| s.as_str())
    }

    fn path_count(&self) -> usize {
        self.db.paths.len()
    }

    fn function_count(&self) -> usize {
        self.db.functions.len()
    }

    fn type_count(&self) -> usize {
        self.db.types.len()
    }

    // ── Per-step data ───────────────────────────────────────────────

    fn step(&self, id: StepId) -> Option<&DbStep> {
        // M24c-steps — on a PRODUCTION (non-column-aware) split bundle the step
        // table is NOT materialized at open; a step is reconstructed LAZILY from
        // the seekable `steps.dat` stream (filling only its chunk-aligned RANGE on
        // first access, then memoized). `db.steps` is empty on this path, so we
        // serve the borrow from the lazy cache. Every other path (containers
        // without `steps.dat`, column-aware traces, value-less / pre-M24a
        // bundles) leaves `lazy_steps` `None` and serves the
        // fully-materialized `db.steps` — bit-for-bit unchanged.
        if let Some(lazy) = self.lazy_steps.as_ref() {
            return lazy.get(id);
        }
        self.db.steps.get(id)
    }

    fn step_count(&self) -> usize {
        // On the lazy step path `db.steps` is empty; the real count is the lazy
        // cache's span (== the recorded step total).
        if let Some(lazy) = self.lazy_steps.as_ref() {
            return lazy.len();
        }
        self.db.steps.len()
    }

    fn variables_at(&self, step_id: StepId) -> Option<&[FullValueRecord]> {
        // M24c — on a PRODUCTION split bundle the value table is NOT materialized
        // at open; a step's values are borrowed LAZILY from the seekable
        // `values.dat` stream (decompressing only that step's chunk on first
        // access, then memoized). `db.variables` is empty on this path, so we
        // serve the borrow from the lazy cache. Every other path (containers
        // without `steps.dat`, value-less / pre-M24a-2 bundles) leaves `lazy_values` `None` and serves the fully-materialized
        // `db.variables` — bit-for-bit unchanged.
        if let Some(lazy) = self.lazy_values.as_ref() {
            return lazy.get(step_id);
        }
        self.db.variables.get(step_id).map(|v| v.as_slice())
    }

    fn compound_at(&self, step_id: StepId) -> Option<&HashMap<Place, ValueRecord>> {
        self.db.compound.get(step_id)
    }

    fn cells_at(&self, step_id: StepId) -> Option<&HashMap<Place, ValueRecord>> {
        self.db.cells.get(step_id)
    }

    fn cell_changes_for(&self, place: &Place) -> Option<&Vec<CellChange>> {
        self.db.cell_changes.get(place)
    }

    fn variable_cells_at(&self, step_id: StepId) -> Option<&HashMap<VariableId, Place>> {
        self.db.variable_cells.get(step_id)
    }

    // ── Call tree ───────────────────────────────────────────────────

    fn call(&self, key: CallKey) -> Option<&DbCall> {
        self.db.calls.get(key)
    }

    fn call_count(&self) -> usize {
        self.db.calls.len()
    }

    // ── Seekable call tree (M17b) ────────────────────────────────────
    //
    // When the container ships a `has_call_stream` `calls.dat`, the call tree is
    // served on-demand from it (see `call_stream_source`). The materialized
    // `db.calls` remains populated for the borrowing `call`/`call_count` above
    // (so other consumers and the legacy path keep working), but the seekable
    // hooks let `Calltrace::new` read the tree WITHOUT scanning the whole
    // materialized stream.

    fn seekable_call_count(&self) -> Option<usize> {
        self.call_stream.as_ref().map(|s| s.call_count())
    }

    fn seekable_call(&self, key: CallKey) -> Option<DbCall> {
        self.call_stream.as_ref().and_then(|s| s.call(key))
    }

    // ── Seekable step + value streams (M22) ──────────────────────────
    //
    // When the container ships `has_step_stream` / `has_value_stream` streams,
    // a step's source line and a step's variable values are served on-demand
    // from `steps.dat` / `values.dat` (decompressing only the needed chunk).
    // The materialized `db.steps` / `db.variables` remain populated for the
    // borrowing `step` / `variables_at` above (so other consumers and the
    // legacy path keep working), but the seekable hooks let the production DAP
    // variable path read values WITHOUT scanning the whole materialized stream.

    fn seekable_step_count(&self) -> Option<usize> {
        self.step_stream.as_ref().map(|s| s.step_count())
    }

    fn seekable_step_line(&self, step_id: StepId) -> Option<(PathId, Line)> {
        self.step_stream.as_ref().and_then(|s| s.step_line(step_id))
    }

    fn seekable_value_count(&self) -> Option<usize> {
        self.value_stream.as_ref().map(|s| s.value_count())
    }

    fn seekable_variables_at(&self, step_id: StepId) -> Option<Vec<FullValueRecord>> {
        self.value_stream.as_ref().and_then(|s| s.variables_at(step_id))
    }

    // ── Events ──────────────────────────────────────────────────────

    fn events(&self) -> &[DbRecordEvent] {
        // M0/4 — on a split bundle whose events live in the seekable
        // `events.dat` stream, `db.events` is EMPTY at open. This borrowing
        // accessor cannot hand out a slice of something that has not been
        // decoded, so the first caller that genuinely wants the whole vector
        // materializes it ONCE here and every later borrow is served from the
        // memo. Callers that only need a count or a page should use
        // `event_count` / `seekable_event_page`, which never reach this.
        if let Some(memo) = self.lazy_events_full.as_ref() {
            return memo.get_or_init(|| match self.event_stream.as_ref() {
                Some(stream) => {
                    info!(
                        "CTFS: materializing all {} events from seekable events.dat on first events() borrow",
                        stream.event_count()
                    );
                    stream.all_events()
                }
                None => Vec::new(),
            });
        }
        &self.db.events
    }

    fn event_count(&self) -> usize {
        // Answered from the stream's INDEX when one is attached: the count is
        // derived from the chunk table and the last chunk alone, so asking how
        // many events a trace has never decodes the events.
        if let Some(stream) = self.event_stream.as_ref()
            && self.db.events.is_empty()
        {
            return stream.event_count();
        }
        self.db.events.len()
    }

    // ── Seekable I/O events (M0/4) ───────────────────────────────────

    fn seekable_event_count(&self) -> Option<usize> {
        self.event_stream.as_ref().map(|s| s.event_count())
    }

    fn seekable_event_page(&self, start: usize, len: usize) -> Option<Vec<DbRecordEvent>> {
        self.event_stream.as_ref().map(|s| s.page(start, len))
    }

    // ── Secondary indices ───────────────────────────────────────────

    fn path_ids_for(&self, path: &str) -> Vec<PathId> {
        self.db.path_ids_for(path).to_vec()
    }

    fn path_version_ordinal(&self, path_id: PathId) -> i64 {
        self.db.path_version_ordinal(path_id)
    }

    fn source_digest_for_path(&self, path_id: PathId) -> String {
        self.db.source_digest_for_path(path_id)
    }

    fn steps_on_line(&self, path_id: PathId, line: usize) -> Option<&Vec<DbStep>> {
        // M24c-steps — the line-map accessors back breakpoint resolution. On the
        // lazy step path the line→steps map is materialized ONCE on first demand
        // (see `lazy_full_steps`) and served from there; identical to the eager
        // `db.step_map`. Off the lazy path, serve the materialized map directly.
        if self.lazy_steps.is_some() {
            return self
                .lazy_full_steps()
                .step_map
                .get(path_id.0)
                .and_then(|by_line| by_line.get(&line));
        }
        self.db.step_map.get(path_id).and_then(|by_line| by_line.get(&line))
    }

    fn step_map_for_path(&self, path_id: PathId) -> Option<&HashMap<usize, Vec<DbStep>>> {
        if self.lazy_steps.is_some() {
            return self.lazy_full_steps().step_map.get(path_id.0);
        }
        self.db.step_map.get(path_id)
    }

    fn step_ids_on_line(&self, path_id: PathId, line: usize) -> Option<Vec<StepId>> {
        // M26 — PREFER the prepopulated `step-map.ns` breakpoint index when the
        // `.ct` carries one: a line's step ids are an O(unique-lines) HashMap
        // lookup that does NOT touch `steps.dat` and does NOT trigger the M24c
        // lazy / M25b whole-table build. The index stores the SAME ascending
        // step-id set the whole-table build would produce (it is computed from
        // the same steps), so the result is identical.
        if let Some(step_map) = self.step_map.as_ref() {
            return step_map.step_ids_on_line(path_id, line).cloned();
        }
        // No prepopulated index (legacy/older bundle): fall back to the
        // whole-table derivation. On the lazy step path this materializes the
        // whole-table view once on first demand (`lazy_full_steps`), exactly as
        // `steps_on_line` does; off it, it reads the eager `db.step_map`.
        self.steps_on_line(path_id, line)
            .map(|records| records.iter().map(|s| s.step_id).collect())
    }

    // ── M0/3 line-map accessors ──────────────────────────────────────
    //
    // `load_location` needs a function's LAST line, and used to get it by
    // walking the current call's step run one step at a time. The two accessors
    // below answer the same question from indices the reader already holds: the
    // per-step call-key array the lazy step cache builds at open, and the
    // prepopulated `step-map.ns` line index. Neither touches `steps.dat`.
    //
    // Each returns `None` when its index is absent, and the caller then walks
    // the step stream exactly as before — a bundle without these indices is
    // bit-for-bit unchanged.

    fn call_run_end(&self, start: StepId, call_key: CallKey) -> Option<StepId> {
        // The resident call-key array lives in the lazy step cache. Without it
        // (eager `db.steps` bundles) there is no index to serve from.
        let lazy = self.lazy_steps.as_ref()?;
        if start.0 < 0 {
            return None;
        }
        Some(StepId(lazy.call_run_end(start.0 as usize, call_key) as i64))
    }

    fn max_line_over_steps(&self, start: StepId, end: StepId) -> Option<i64> {
        let step_map = self.step_map.as_ref()?;
        // Only a COMPLETE index can answer a range maximum. A partial table
        // would silently drop the steps it omits out of the maximum, which is a
        // WRONG answer rather than a slow one — so refuse and let the caller
        // walk the stream.
        if !step_map.covers_all_steps(self.step_count()) {
            return None;
        }
        Some(step_map.max_line_in_step_range(start, end) as i64)
    }

    fn max_line_over_call_run(&self, start: StepId, call_key: CallKey) -> Option<Option<i64>> {
        // The M0/3 pair first: a lazy reader over a container that carries
        // `step-map.ns` answers without reading a single step.
        if let Some(answer) = crate::trace_reader::max_line_over_call_run_from_line_map(self, start, call_key) {
            return Some(answer);
        }
        // Otherwise — a column-aware trace has no `step-map.ns`, and the
        // native reader keeps a column-aware trace's steps eager, so it has no
        // call-key array either — the resident suffix-maximum index, built once.
        self.call_run_line_index
            .get_or_init(|| self.build_call_run_line_index())
            .max_line_over_call_run(self, start, call_key)
    }

    // ── Iteration helpers ────────────────────────────────────────────

    fn functions_iter(&self) -> Box<dyn Iterator<Item = (FunctionId, &FunctionRecord)> + '_> {
        Box::new(self.db.functions.iter().enumerate().map(|(i, f)| (FunctionId(i), f)))
    }

    fn calls_iter(&self) -> Box<dyn Iterator<Item = &DbCall> + '_> {
        Box::new(self.db.calls.iter())
    }

    fn steps_from(&self, start_id: StepId) -> &[DbStep] {
        // M24c-steps — `steps_from` backs genuinely O(trace) full scans
        // (breakpoint-resolution Continue, step-over depth walks, history). On the
        // lazy step path the contiguous `DbStep` array is materialized ONCE on
        // first demand and served from there; identical to the eager `db.steps`.
        let items: &[DbStep] = if self.lazy_steps.is_some() {
            &self.lazy_full_steps().steps
        } else {
            &self.db.steps.items
        };
        if start_id.0 < 0 {
            return &[];
        }
        &items[items.partition_point(|step| step.step_id < start_id)..]
    }

    /// M0/3 — the BOUNDED walk that replaces `steps_from` for navigation.
    ///
    /// On the lazy step path each visited step is served by
    /// `LazyStepCache::get`, which fills only that step's chunk-aligned range
    /// and memoizes it. A walk of `k` steps therefore touches
    /// `ceil(k / chunk_size) + 1` chunks at most, rather than building the
    /// whole `Vec<DbStep>` plus the per-path line→steps map that
    /// `lazy_full_steps` builds. That difference is the M0 gate: a step-over on
    /// a trace larger than a tab's memory budget now costs one chunk, not the
    /// trace.
    ///
    /// Off the lazy path (containers without `steps.dat`, column-aware
    /// traces) `db.steps` is already fully materialized,
    /// so this walks it directly — identical to the inherited default, without
    /// its redundant re-slicing.
    fn scan_steps_from(&self, start_id: StepId, forward: bool, visit: &mut dyn FnMut(&DbStep) -> bool) {
        if start_id.0 < 0 {
            return;
        }
        let start = start_id.0 as usize;

        if let Some(lazy) = self.lazy_steps.as_ref() {
            let count = lazy.len();
            if forward {
                for index in (start + 1)..count {
                    // Reload annotations are holes in the execution-ID space,
                    // not the end of the source-step sequence.
                    let Some(step) = lazy.get(StepId(index as i64)) else {
                        continue;
                    };
                    if !visit(step) {
                        return;
                    }
                }
            } else {
                for index in (0..std::cmp::min(start, count)).rev() {
                    let Some(step) = lazy.get(StepId(index as i64)) else {
                        continue;
                    };
                    if !visit(step) {
                        return;
                    }
                }
            }
            return;
        }

        let items: &[DbStep] = &self.db.steps.items;
        if forward {
            for step in items.iter().filter(|step| step.step_id > start_id) {
                if !visit(step) {
                    return;
                }
            }
        } else {
            let end = items.partition_point(|step| step.step_id < start_id);
            for step in items[..end].iter().rev() {
                if !visit(step) {
                    return;
                }
            }
        }
    }

    fn path_entries_iter(&self) -> Box<dyn Iterator<Item = (&str, PathId)> + '_> {
        // GDH-M7: one item per (string, id) PAIR, not per map key. The map
        // holds every version's id now, and the fuzzy ladder's stages walk
        // this iterator — a version missing from it would be invisible to
        // suffix, canonicalize and filename matching alike.
        Box::new(
            self.db
                .path_map
                .iter()
                .flat_map(|(s, ids)| ids.iter().map(move |&id| (s.as_str(), id))),
        )
    }

    // ── Instructions ────────────────────────────────────────────────

    fn instructions_at(&self, step_id: StepId) -> Option<&Vec<String>> {
        self.db.instructions.get(step_id)
    }

    // ── Derived queries ─────────────────────────────────────────────

    fn load_step_events(&self, step_id: StepId, exact: bool) -> Vec<DbRecordEvent> {
        self.db.load_step_events(step_id, exact)
    }

    // ── Metadata ────────────────────────────────────────────────────

    fn workdir(&self) -> &Path {
        &self.db.workdir
    }

    fn end_of_program(&self) -> &EndOfProgram {
        &self.db.end_of_program
    }

    fn omniscient_db(&self) -> Option<&dyn crate::omniscient_db::OmniscientDb> {
        self.linehits_db
            .as_ref()
            .map(|db| db as &dyn crate::omniscient_db::OmniscientDb)
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests {
    use super::*;
    use crate::ctfs_trace_reader::cow_namespace_reader::CowLeafType;
    use crate::ctfs_trace_reader::cow_namespace_writer::CowNamespaceWriter;
    use crate::db::MaterializedReplaySession;
    use crate::replay::ReplaySession;

    /// Canonical pinned test UUIDv7 (M-REC-1).  The embedded timestamp is
    /// fictional; the byte layout passes `is_canonical_uuid_v7`.
    const TEST_RECORDING_ID: &str = "01949fcc-7d92-7e9c-aaaa-bbbbbbbbbbbb";

    /// Helper: build a syntactically valid current-version `meta.dat` payload with the
    /// given program / args / workdir fields and no MCR/replay-launch
    /// blocks.  Tests previously hand-wrote `meta.json` here — M-REC-1.5
    /// dropped that fallback so the binary form is now the only option.
    fn meta_dat_bytes(program: &str, args: &[&str], workdir: &str) -> Vec<u8> {
        meta_dat::serialize_meta_dat(&meta_dat::MetaDat {
            version: meta_dat::META_DAT_VERSION,
            flags: 0,
            recording_id: TEST_RECORDING_ID.to_owned(),
            program: program.to_owned(),
            args: args.iter().map(|s| (*s).to_owned()).collect(),
            workdir: workdir.to_owned(),
            recorder_id: "test".to_owned(),
            ext_flags: 0,
            mcr: None,
            replay_launch: None,
            layout_snapshot: None,
            filter_provenance: vec![],
            has_filter_provenance: false,
        })
    }

    /// Write `events` as a split-stream `.ct` with the Rust `CtfsTraceWriter`
    /// and return its path: `<stem>.ct`.
    fn write_split_bundle(
        stem: &std::path::Path,
        program: &str,
        workdir: &str,
        events: Vec<codetracer_trace_types::TraceLowLevelEvent>,
    ) -> std::path::PathBuf {
        use codetracer_trace_writer::ctfs_writer::CtfsTraceWriter;
        use codetracer_trace_writer::trace_writer::TraceWriter;

        let mut writer = CtfsTraceWriter::new(program, &[]);
        TraceWriter::set_workdir(&mut writer, std::path::Path::new(workdir));
        TraceWriter::begin_writing_trace_events(&mut writer, stem).unwrap();
        let mut events = events;
        TraceWriter::append_events(&mut writer, &mut events);
        TraceWriter::finish_writing_trace_events(&mut writer).unwrap();
        stem.with_extension("ct")
    }

    fn put_varint(mut value: u64, out: &mut Vec<u8>) {
        loop {
            let mut byte = (value & 0x7F) as u8;
            value >>= 7;
            if value != 0 {
                byte |= 0x80;
            }
            out.push(byte);
            if value == 0 {
                break;
            }
        }
    }

    fn linehits_descriptor(offset: usize, len: usize) -> [u8; 16] {
        let mut d = [0u8; 16];
        d[0..8].copy_from_slice(&(offset as u64).to_le_bytes());
        d[8..16].copy_from_slice(&(len as u64).to_le_bytes());
        d
    }

    /// The `paths.dat` / `paths.off` a container registering `n` synthetic
    /// source files carries. A `linehits.tc` is keyed by addresses in the space
    /// that table defines, so a fixture that omits the table has no space to key
    /// into — exactly as a real container would not.
    fn synthetic_path_table(n: usize) -> (Vec<u8>, Vec<u8>) {
        let mut dat = Vec::new();
        let mut off = Vec::new();
        off.extend_from_slice(&0u64.to_le_bytes());
        for id in 0..n {
            dat.extend_from_slice(format!("/tmp/src{id}.rs").as_bytes());
            off.extend_from_slice(&(dat.len() as u64).to_le_bytes());
        }
        (dat, off)
    }

    /// The `linehits.tc` key for a location in a container registering
    /// `path_count` files — the line's address, built through the shared space
    /// rather than restated.
    fn linehits_key(path_count: usize, file_id: usize, line: i64) -> u64 {
        codetracer_trace_writer::line_position::LinePositionSpace::uniform(path_count)
            .global_index_of(file_id, line)
            .expect("the file is registered by construction")
    }

    fn cow_linehits_image(entries: &[(u64, Vec<u64>)]) -> Vec<u8> {
        let mut sizing = CowNamespaceWriter::new(CowLeafType::TypeB, true);
        for (key, _) in entries {
            sizing.insert_and_commit(*key, &[0u8; 16]).unwrap();
        }
        let payload_base = sizing.serialize().len();
        let mut payload = Vec::new();
        let mut writer = CowNamespaceWriter::new(CowLeafType::TypeB, true);
        for (key, ticks) in entries {
            let offset = payload_base + payload.len();
            let before = payload.len();
            for tick in ticks {
                put_varint(*tick, &mut payload);
            }
            writer
                .insert_and_commit(*key, &linehits_descriptor(offset, payload.len() - before))
                .unwrap();
        }
        let mut image = writer.serialize();
        image.extend_from_slice(&payload);
        while !image.len().is_multiple_of(cow_namespace_reader::PAGE_SIZE) {
            image.push(0);
        }
        image
    }

    /// Verify that a minimal .ct file with `meta.dat` can be opened and
    /// produces an empty trace (zero steps, zero calls, etc.).
    #[test]
    fn test_ctfs_trace_reader_opens_minimal_ct_file() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("test.ct");

        let dat = meta_dat_bytes("/tmp/test", &[], "/tmp");
        ctfs_container::write_minimal_ctfs(&ct_path, &[("meta.dat", &dat)]).unwrap();

        let reader = CTFSTraceReader::open(&ct_path).unwrap();
        assert_eq!(reader.step_count(), 0);
        assert_eq!(reader.call_count(), 0);
        assert_eq!(reader.event_count(), 0);
        assert_eq!(reader.workdir().to_str().unwrap(), "/tmp");
    }

    /// A .ct file without `steps.dat` opens as a metadata-only trace.
    #[test]
    fn test_ctfs_trace_reader_metadata_only() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("no-events.ct");

        let dat = meta_dat_bytes("/home/user/app", &["--flag"], "/home/user");
        ctfs_container::write_minimal_ctfs(&ct_path, &[("meta.dat", &dat)]).unwrap();

        let reader = CTFSTraceReader::open(&ct_path).unwrap();
        assert_eq!(reader.step_count(), 0);
        assert_eq!(reader.workdir().to_str().unwrap(), "/home/user");
    }

    #[test]
    fn ctfs_reader_source_line_hits_use_cow_linehits_namespace() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("linehits.ct");
        let dat = meta_dat_bytes("/tmp/test", &[], "/tmp");
        let (paths_dat, paths_off) = synthetic_path_table(4);
        let key = linehits_key(4, 3, 42);
        let linehits = cow_linehits_image(&[(key, vec![2, 5, 9])]);
        ctfs_container::write_minimal_ctfs(
            &ct_path,
            &[
                ("meta.dat", dat.as_slice()),
                ("paths.dat", paths_dat.as_slice()),
                ("paths.off", paths_off.as_slice()),
                (linehits_namespace::CTFS_LINEHITS_COW_FILE, linehits.as_slice()),
            ],
        )
        .unwrap();

        let reader = CTFSTraceReader::open(&ct_path).unwrap();
        let db = reader.omniscient_db().expect("CoW linehits.tc attaches omniscient DB");
        assert_eq!(db.source_line_hits(3, 42), vec![2, 5, 9]);
        assert_eq!(db.source_line_hits(3, 43), Vec::<u64>::new());
        assert_eq!(db.writes_in_range(0x1000, 8, 0, 100), Vec::new());
    }

    #[test]
    fn materialized_session_delegates_source_line_hits_to_ctfs_reader() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("session-linehits.ct");
        let dat = meta_dat_bytes("/tmp/test", &[], "/tmp");
        let (paths_dat, paths_off) = synthetic_path_table(2);
        let key = linehits_key(2, 1, 7);
        let linehits = cow_linehits_image(&[(key, vec![4, 8])]);
        ctfs_container::write_minimal_ctfs(
            &ct_path,
            &[
                ("meta.dat", dat.as_slice()),
                ("paths.dat", paths_dat.as_slice()),
                ("paths.off", paths_off.as_slice()),
                (linehits_namespace::CTFS_LINEHITS_COW_FILE, linehits.as_slice()),
            ],
        )
        .unwrap();

        let reader: std::sync::Arc<dyn TraceReader> = std::sync::Arc::new(CTFSTraceReader::open(&ct_path).unwrap());
        let session = MaterializedReplaySession::new(reader);
        let db = session
            .omniscient_db()
            .expect("materialized session delegates CTFS omniscient DB");
        assert_eq!(db.source_line_hits(1, 7), vec![4, 8]);
    }

    #[test]
    fn ctfs_reader_attaches_empty_cow_linehits_namespace() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("empty-linehits.ct");
        let dat = meta_dat_bytes("/tmp/test", &[], "/tmp");
        let linehits = cow_linehits_image(&[]);
        ctfs_container::write_minimal_ctfs(
            &ct_path,
            &[
                ("meta.dat", dat.as_slice()),
                (linehits_namespace::CTFS_LINEHITS_COW_FILE, linehits.as_slice()),
            ],
        )
        .unwrap();

        let reader = CTFSTraceReader::open(&ct_path).unwrap();
        let db = reader
            .omniscient_db()
            .expect("empty CoW linehits.tc is still a valid namespace");
        assert_eq!(db.source_line_hits(0, 1), Vec::<u64>::new());
        assert!(db.is_present());
    }

    #[test]
    fn ctfs_reader_ignores_legacy_linehits_blob_for_omniscient_queries() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("legacy-linehits.ct");
        let dat = meta_dat_bytes("/tmp/test", &[], "/tmp");
        ctfs_container::write_minimal_ctfs(
            &ct_path,
            &[
                ("meta.dat", dat.as_slice()),
                (
                    linehits_namespace::CTFS_LINEHITS_COW_FILE,
                    b"LHTS\x01\x00legacy whole-tree bytes".as_slice(),
                ),
            ],
        )
        .unwrap();

        let reader = CTFSTraceReader::open(&ct_path).unwrap();
        assert!(
            reader.omniscient_db().is_none(),
            "legacy/non-CoW linehits.tc must not be accepted as the production CoW query path"
        );
    }

    /// Verify that workdir falls back to the program's parent directory
    /// when the metadata workdir field is empty.
    #[test]
    fn test_ctfs_trace_reader_workdir_fallback() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("fallback.ct");

        let dat = meta_dat_bytes("/opt/bin/my_program", &[], "");
        ctfs_container::write_minimal_ctfs(&ct_path, &[("meta.dat", &dat)]).unwrap();

        let reader = CTFSTraceReader::open(&ct_path).unwrap();
        assert_eq!(reader.workdir().to_str().unwrap(), "/opt/bin");
    }

    /// Verify that opening a non-existent file returns an error.
    #[test]
    fn test_ctfs_trace_reader_nonexistent_file() {
        let result = CTFSTraceReader::open(Path::new("/nonexistent/path/trace.ct"));
        assert!(result.is_err());
    }

    /// Verify that opening a file with invalid magic bytes returns an error.
    #[test]
    fn test_ctfs_trace_reader_invalid_magic() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("bad.ct");
        std::fs::write(&ct_path, b"this is not a CTFS file at all!").unwrap();

        let result = CTFSTraceReader::open(&ct_path);
        assert!(result.is_err());
    }

    /// Verify that new-format detection works: a container with `steps.dat`
    /// is recognized as new-format. Since the new-format reader is not yet
    /// implemented, this should return an error indicating the format is
    /// recognized but unsupported.
    #[test]
    fn test_ctfs_new_format_detected_with_steps_dat() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("new-format.ct");

        // Create a container with steps.dat to trigger new-format detection.
        // The content doesn't matter — we just need the file to exist.
        let dat = meta_dat_bytes("/tmp/test", &[], "/tmp");
        ctfs_container::write_minimal_ctfs(&ct_path, &[("meta.dat", &dat), ("steps.dat", b"placeholder")]).unwrap();

        let result = CTFSTraceReader::open(&ct_path);
        // Without the nim-reader feature, new-format should error; with it,
        // it may succeed or fail depending on the container contents.
        #[cfg(not(feature = "nim-reader"))]
        {
            assert!(result.is_err());
            let err_msg = result.unwrap_err().to_string();
            assert!(
                err_msg.contains("nim-reader feature is not enabled"),
                "expected 'nim-reader feature is not enabled' error, got: {err_msg}"
            );
        }
        #[cfg(feature = "nim-reader")]
        {
            // With nim-reader, the Nim FFI will attempt to open the container.
            // A placeholder steps.dat may or may not parse depending on the
            // Nim reader's tolerance for minimal/invalid data. Either outcome
            // is acceptable — the important thing is that it doesn't panic and
            // the "not enabled" error is NOT returned.
            if let Err(e) = &result {
                let msg = e.to_string();
                assert!(
                    !msg.contains("nim-reader feature is not enabled"),
                    "nim-reader is enabled but got the 'not enabled' error: {msg}"
                );
            }
        }
    }

    /// M38 — GUI integration test: full trace pipeline through CTFSTraceReader.
    ///
    /// Creates a .ct container with CBOR-encoded TraceLowLevelEvent values
    /// exercising the full pipeline: path registration, function/type interning,
    /// call entry, step recording with variables, I/O event, and return.
    /// Then opens it with CTFSTraceReader and verifies:
    ///   - Step count, step navigation (path/line), step_map lookup
    ///   - Variable inspection at each step
    ///   - Call tree structure (function, depth, parent/child)
    ///   - Event count and content
    ///   - Interning tables (paths, functions, types, variable names)
    #[test]
    fn test_gui_pipeline_with_ctfs_trace() {
        use codetracer_trace_types::{
            CallRecord, EventLogKind, FullValueRecord, FunctionId, FunctionRecord, Line, PathId, RecordEvent,
            ReturnRecord, StepRecord, TraceLowLevelEvent, TypeId, TypeKind, TypeRecord, TypeSpecificInfo, ValueRecord,
            VariableId,
        };
        use std::path::PathBuf;

        // -- Build a realistic event stream --
        //
        // Simulates a Python program "hello.py" with:
        //   path 0: /tmp/hello.py
        //   type 0: int
        //   type 1: str
        //   function 0: main (line 1)
        //   function 1: greet (line 5)
        //   variable 0: x
        //   variable 1: name
        //
        //   call main → step line 2 (x = 42) → call greet → step line 6 (name = "world")
        //     → event Write("Hello world") → return from greet → step line 3 → return from main
        let events: Vec<TraceLowLevelEvent> = vec![
            // Intern path
            TraceLowLevelEvent::Path(PathBuf::from("/tmp/hello.py")),
            // Intern types
            TraceLowLevelEvent::Type(TypeRecord {
                kind: TypeKind::Int,
                lang_type: "int".to_string(),
                specific_info: TypeSpecificInfo::None,
            }),
            TraceLowLevelEvent::Type(TypeRecord {
                kind: TypeKind::String,
                lang_type: "str".to_string(),
                specific_info: TypeSpecificInfo::None,
            }),
            // Intern functions
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "main".to_string(),
            }),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(5),
                name: "greet".to_string(),
            }),
            // Intern variable names
            TraceLowLevelEvent::VariableName("x".to_string()),
            TraceLowLevelEvent::VariableName("name".to_string()),
            // Call main (function_id=0)
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
            // Step at line 2 of hello.py (x = 42)
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(2),
            }),
            TraceLowLevelEvent::Value(FullValueRecord {
                variable_id: VariableId(0),
                value: ValueRecord::Int {
                    i: 42,
                    type_id: TypeId(0),
                },
            }),
            // Call greet (function_id=1)
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(1),
                args: vec![FullValueRecord {
                    variable_id: VariableId(1),
                    value: ValueRecord::String {
                        text: "world".to_string(),
                        type_id: TypeId(1),
                    },
                }],
            }),
            // Step at line 6 of hello.py (inside greet)
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(6),
            }),
            TraceLowLevelEvent::Value(FullValueRecord {
                variable_id: VariableId(1),
                value: ValueRecord::String {
                    text: "world".to_string(),
                    type_id: TypeId(1),
                },
            }),
            // I/O event: stdout write
            TraceLowLevelEvent::Event(RecordEvent {
                kind: EventLogKind::Write,
                metadata: "stdout".to_string(),
                content: "Hello world".to_string(),
            }),
            // Return from greet
            TraceLowLevelEvent::Return(ReturnRecord {
                return_value: ValueRecord::None { type_id: TypeId(0) },
            }),
            // Step at line 3 (back in main, after greet returns)
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(3),
            }),
            // Return from main
            TraceLowLevelEvent::Return(ReturnRecord {
                return_value: ValueRecord::Int {
                    i: 0,
                    type_id: TypeId(0),
                },
            }),
        ];

        let dir = tempfile::tempdir().unwrap();
        let ct_path = write_split_bundle(&dir.path().join("pipeline"), "/tmp/hello.py", "/tmp", events);

        let reader = CTFSTraceReader::open(&ct_path).unwrap();

        // --- Verify step count and navigation ---
        assert_eq!(reader.step_count(), 3, "expected 3 steps (line 2, 6, 3)");

        let step0 = reader.step(StepId(0)).expect("step 0 should exist");
        assert_eq!(step0.path_id, PathId(0));
        assert_eq!(step0.line, Line(2));

        let step1 = reader.step(StepId(1)).expect("step 1 should exist");
        assert_eq!(step1.path_id, PathId(0));
        assert_eq!(step1.line, Line(6));

        let step2 = reader.step(StepId(2)).expect("step 2 should exist");
        assert_eq!(step2.path_id, PathId(0));
        assert_eq!(step2.line, Line(3));

        // --- Verify step_map lookup (path + line → steps) ---
        let steps_on_line2 = reader.steps_on_line(PathId(0), 2).expect("should have steps on line 2");
        assert_eq!(steps_on_line2.len(), 1);
        assert_eq!(steps_on_line2[0].step_id, StepId(0));

        let steps_on_line6 = reader.steps_on_line(PathId(0), 6).expect("should have steps on line 6");
        assert_eq!(steps_on_line6.len(), 1);
        assert_eq!(steps_on_line6[0].step_id, StepId(1));

        // --- Verify variable inspection ---
        // Step 0 has x=42 from the Value event. greet's argument belongs to
        // greet's call record, not to the caller's step.
        let vars0 = reader.variables_at(StepId(0)).expect("step 0 should have variables");
        assert_eq!(vars0.len(), 1, "step 0 should have exactly x");
        assert_eq!(vars0[0].variable_id, VariableId(0));
        match &vars0[0].value {
            ValueRecord::Int { i, .. } => assert_eq!(*i, 42),
            other => panic!("expected Int value for x, got {other:?}"),
        }

        let vars1 = reader.variables_at(StepId(1)).expect("step 1 should have variables");
        // Step 1 (inside greet) has the explicit Value event for name="world"
        assert!(
            !vars1.is_empty(),
            "step 1 should have at least 1 variable (name=\"world\")"
        );
        let has_world = vars1
            .iter()
            .any(|v| matches!(&v.value, ValueRecord::String { text, .. } if text == "world"));
        assert!(has_world, "step 1 should contain name=\"world\"");

        // --- Verify call tree ---
        assert_eq!(reader.call_count(), 2, "expected 2 calls (main, greet)");

        let call0 = reader.call(CallKey(0)).expect("call 0 (main) should exist");
        assert_eq!(call0.function_id, FunctionId(0));
        assert_eq!(call0.depth, 0, "main should be at depth 0");

        let call1 = reader.call(CallKey(1)).expect("call 1 (greet) should exist");
        assert_eq!(call1.function_id, FunctionId(1));
        assert_eq!(call1.depth, 1, "greet should be at depth 1");
        assert_eq!(call1.parent_key, CallKey(0), "greet's parent should be main");
        assert!(
            call1.args.iter().any(|a| a.variable_id == VariableId(1)
                && matches!(&a.value, ValueRecord::String { text, .. } if text == "world")),
            "greet's call record should carry its argument name=\"world\", got {:?}",
            call1.args
        );

        // Verify main has greet as a child
        assert!(
            call0.children_keys.contains(&CallKey(1)),
            "main should list greet as child"
        );

        // --- Verify events ---
        assert_eq!(reader.event_count(), 1, "expected 1 I/O event");
        let io_event = &reader.events()[0];
        assert_eq!(io_event.kind, EventLogKind::Write);
        assert_eq!(io_event.content, "Hello world");

        // --- Verify interning tables ---
        assert_eq!(reader.path_count(), 1);
        assert_eq!(reader.path(PathId(0)).unwrap(), "/tmp/hello.py");
        assert_eq!(reader.path_ids_for("/tmp/hello.py"), vec![PathId(0)]);

        assert_eq!(reader.function_count(), 2);
        assert_eq!(reader.function(FunctionId(0)).unwrap().name, "main");
        assert_eq!(reader.function(FunctionId(1)).unwrap().name, "greet");

        assert_eq!(reader.type_count(), 2);
        assert_eq!(reader.type_record(TypeId(0)).unwrap().lang_type, "int");
        assert_eq!(reader.type_record(TypeId(1)).unwrap().lang_type, "str");

        assert_eq!(reader.variable_name(VariableId(0)).unwrap(), "x");
        assert_eq!(reader.variable_name(VariableId(1)).unwrap(), "name");

        // --- Verify metadata ---
        assert_eq!(reader.workdir().to_str().unwrap(), "/tmp");
        assert!(
            matches!(reader.end_of_program(), EndOfProgram::Normal),
            "expected Normal end of program"
        );
    }

    /// M0 — end-to-end: the db-backend opens a real materialized `.ct`
    /// fixture (whose internal files are stored as CTFS blocks resolved through
    /// the M0 [`BlockSource`] seam) and serves a known step + variable
    /// identically to the pre-refactor behaviour.
    ///
    /// The fixture is a split-stream trace written by the Rust writer and
    /// opened from bytes: every stream is read through `CtfsReader::read_file`
    /// (routed through an `InMemoryBlockSource`). A block misrouted by the seam
    /// would corrupt a stream and break the step/variable assertions below, so
    /// this test genuinely exercises the seam end-to-end rather than asserting
    /// a trivial fact.
    #[test]
    fn e2e_db_backend_open_materialized_unchanged() {
        use codetracer_trace_types::{
            CallRecord, FullValueRecord, FunctionId, FunctionRecord, Line, PathId, StepRecord, TraceLowLevelEvent,
            TypeId, TypeKind, TypeRecord, TypeSpecificInfo, ValueRecord, VariableId,
        };
        use std::path::PathBuf;

        // A small but real trace: main() steps line 2 with x = 1234567.
        let events: Vec<TraceLowLevelEvent> = vec![
            TraceLowLevelEvent::Path(PathBuf::from("/tmp/prog.py")),
            TraceLowLevelEvent::Type(TypeRecord {
                kind: TypeKind::Int,
                lang_type: "int".to_string(),
                specific_info: TypeSpecificInfo::None,
            }),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "main".to_string(),
            }),
            TraceLowLevelEvent::VariableName("x".to_string()),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(2),
            }),
            TraceLowLevelEvent::Value(FullValueRecord {
                variable_id: VariableId(0),
                value: ValueRecord::Int {
                    i: 1_234_567,
                    type_id: TypeId(0),
                },
            }),
        ];

        let dir = tempfile::tempdir().unwrap();
        let ct_path = write_split_bundle(&dir.path().join("materialized"), "/tmp/prog.py", "/tmp", events);

        // Open through the db-backend reader (default InMemoryBlockSource seam).
        let reader = CTFSTraceReader::from_bytes(std::fs::read(&ct_path).unwrap()).unwrap();

        // Known step served identically: step 0 is line 2 of prog.py.
        assert_eq!(reader.step_count(), 1, "expected exactly 1 step");
        let step0 = reader.step(StepId(0)).expect("step 0 should exist");
        assert_eq!(step0.path_id, PathId(0));
        assert_eq!(step0.line, Line(2));

        // Known variable served identically: x = 1234567 at step 0.
        let vars0 = reader.variables_at(StepId(0)).expect("step 0 should have variables");
        let x = vars0
            .iter()
            .find(|v| v.variable_id == VariableId(0))
            .expect("variable x should be present at step 0");
        match &x.value {
            ValueRecord::Int { i, .. } => assert_eq!(*i, 1_234_567, "x must round-trip exactly through the seam"),
            other => panic!("expected Int value for x, got {other:?}"),
        }

        // Interning + metadata served identically.
        assert_eq!(reader.path(PathId(0)).unwrap(), "/tmp/prog.py");
        assert_eq!(reader.function(FunctionId(0)).unwrap().name, "main");
        assert_eq!(reader.variable_name(VariableId(0)).unwrap(), "x");
        assert_eq!(reader.workdir().to_str().unwrap(), "/tmp");
    }

    // ── M43: GUI latency benchmarks ────────────────────────────────────

    /// Build a .ct container with the given number of steps, each with one
    /// variable value. Returns the path to the temporary .ct file. The
    /// caller should keep the `TempDir` alive until done.
    fn build_trace_with_steps(dir: &std::path::Path, step_count: usize) -> std::path::PathBuf {
        use codetracer_trace_types::{
            CallRecord, FullValueRecord, FunctionId, FunctionRecord, Line, PathId, StepRecord, TraceLowLevelEvent,
            TypeId, TypeKind, TypeRecord, TypeSpecificInfo, ValueRecord, VariableId,
        };
        use std::path::PathBuf;

        // Build a realistic event stream with `step_count` steps.
        let mut events: Vec<TraceLowLevelEvent> = Vec::new();

        // Intern 10 paths so path_id varies
        for i in 0..10 {
            events.push(TraceLowLevelEvent::Path(PathBuf::from(format!("/src/file_{i}.py"))));
        }

        // Intern types
        events.push(TraceLowLevelEvent::Type(TypeRecord {
            kind: TypeKind::Int,
            lang_type: "int".to_string(),
            specific_info: TypeSpecificInfo::None,
        }));

        // Intern a function
        events.push(TraceLowLevelEvent::Function(FunctionRecord {
            path_id: PathId(0),
            line: Line(1),
            name: "main".to_string(),
        }));

        // Intern variable name
        events.push(TraceLowLevelEvent::VariableName("x".to_string()));

        // Call main
        events.push(TraceLowLevelEvent::Call(CallRecord {
            function_id: FunctionId(0),
            args: vec![],
        }));

        // N steps with alternating path_id and incrementing lines
        for i in 0..step_count {
            events.push(TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(i % 10),
                line: Line((i + 1) as i64),
            }));
            events.push(TraceLowLevelEvent::Value(FullValueRecord {
                variable_id: VariableId(0),
                value: ValueRecord::Int {
                    i: i as i64,
                    type_id: TypeId(0),
                },
            }));
        }

        // Return from main
        events.push(TraceLowLevelEvent::Return(codetracer_trace_types::ReturnRecord {
            return_value: ValueRecord::None { type_id: TypeId(0) },
        }));

        write_split_bundle(&dir.join("bench_trace"), "/tmp/bench.py", "/tmp", events)
    }

    /// Compute the median of a sorted duration slice.
    fn median_duration(durations: &mut [std::time::Duration]) -> std::time::Duration {
        durations.sort();
        let mid = durations.len() / 2;
        if durations.len().is_multiple_of(2) {
            (durations[mid - 1] + durations[mid]) / 2
        } else {
            durations[mid]
        }
    }

    /// M43 — GUI step navigation latency benchmark.
    ///
    /// Creates a trace with 10K steps, measures the time for 100 random
    /// step navigations via `reader.step()`, and asserts the median latency
    /// is below a reasonable threshold.
    ///
    /// This validates that the GUI can navigate steps interactively without
    /// perceptible lag. The postprocessed `Db` stores steps in a contiguous
    /// `DistinctVec`, so random access should be O(1).
    #[test]
    fn bench_gui_step_navigation_latency() {
        use std::time::Instant;

        let dir = tempfile::tempdir().unwrap();
        let ct_path = build_trace_with_steps(dir.path(), 10_000);

        let reader = CTFSTraceReader::open(&ct_path).unwrap();
        assert_eq!(reader.step_count(), 10_000);

        // Deterministic pseudo-random step indices (avoid rand dependency).
        // LCG: seed=42, a=1103515245, c=12345, m=2^31
        let mut rng_state: u64 = 42;
        let mut step_indices: Vec<usize> = Vec::with_capacity(100);
        for _ in 0..100 {
            rng_state = (rng_state.wrapping_mul(1103515245).wrapping_add(12345)) & 0x7FFFFFFF;
            step_indices.push((rng_state as usize) % 10_000);
        }

        // Warm up: access a few steps to ensure any lazy initialization is done
        for i in 0i64..10 {
            let _ = reader.step(StepId(i));
        }

        // Measure 100 random step navigations
        let mut durations = Vec::with_capacity(100);
        for &idx in &step_indices {
            let start = Instant::now();
            let step = reader.step(StepId(idx as i64));
            let elapsed = start.elapsed();

            assert!(step.is_some(), "step {idx} should exist");
            durations.push(elapsed);
        }

        let median = median_duration(&mut durations);

        // Print results as JSON for CI consumption
        println!(
            "{{\"benchmark\":\"gui_step_navigation\",\"step_count\":10000,\
             \"samples\":100,\"median_us\":{},\"max_us\":{}}}",
            median.as_micros(),
            durations.iter().max().unwrap().as_micros()
        );

        // Assert median < 100us. On modern hardware, indexed Vec access
        // should be well under 1us. We use 100us as a generous upper bound
        // to avoid flaky failures on slow CI machines.
        assert!(
            median.as_micros() < 100,
            "step navigation median latency too high: {}us (threshold: 100us)",
            median.as_micros()
        );
    }

    /// M43 — GUI variable load latency benchmark.
    ///
    /// Creates a trace with 10K steps (each with one variable), measures
    /// the time for 100 random `variables_at()` lookups, and asserts the
    /// median latency is below a reasonable threshold.
    ///
    /// This validates that the GUI can load variable panels without lag.
    /// Variable data is stored in a `DistinctVec<Vec<FullValueRecord>>`,
    /// so random access should be O(1) with the cost dominated by the
    /// slice creation.
    #[test]
    fn bench_gui_variable_load_latency() {
        use std::time::Instant;

        let dir = tempfile::tempdir().unwrap();
        let ct_path = build_trace_with_steps(dir.path(), 10_000);

        let reader = CTFSTraceReader::open(&ct_path).unwrap();
        assert_eq!(reader.step_count(), 10_000);

        // Deterministic pseudo-random step indices (different seed from above)
        let mut rng_state: u64 = 137;
        let mut step_indices: Vec<usize> = Vec::with_capacity(100);
        for _ in 0..100 {
            rng_state = (rng_state.wrapping_mul(1103515245).wrapping_add(12345)) & 0x7FFFFFFF;
            step_indices.push((rng_state as usize) % 10_000);
        }

        // Warm up
        for i in 0i64..10 {
            let _ = reader.variables_at(StepId(i));
        }

        // Measure 100 random variable loads
        let mut durations = Vec::with_capacity(100);
        for &idx in &step_indices {
            let start = Instant::now();
            let vars = reader.variables_at(StepId(idx as i64));
            let elapsed = start.elapsed();

            assert!(vars.is_some(), "variables at step {idx} should exist");
            // Each step should have exactly 1 variable (x = step_index)
            assert_eq!(vars.unwrap().len(), 1, "step {idx} should have 1 variable");
            durations.push(elapsed);
        }

        let median = median_duration(&mut durations);

        // Print results as JSON for CI consumption
        println!(
            "{{\"benchmark\":\"gui_variable_load\",\"step_count\":10000,\
             \"samples\":100,\"median_us\":{},\"max_us\":{}}}",
            median.as_micros(),
            durations.iter().max().unwrap().as_micros()
        );

        // Assert median < 500us. Variable lookup is a Vec index + slice
        // creation, should be under 1us on modern hardware. Use 500us as
        // a generous bound for slow CI.
        assert!(
            median.as_micros() < 500,
            "variable load median latency too high: {}us (threshold: 500us)",
            median.as_micros()
        );
    }

    /// M43 — GUI call tree viewport latency benchmark.
    ///
    /// Creates a trace with 10K steps and a call tree, measures the time for
    /// 100 random `call()` lookups plus children enumeration, and asserts the
    /// median latency is below 500us.
    ///
    /// This validates that the GUI can render call tree viewports without lag.
    /// Call data is stored in a contiguous `DistinctVec<DbCall>`, so random
    /// access should be O(1) plus the cost of iterating `children_keys`.
    #[test]
    fn bench_gui_call_tree_viewport_latency() {
        use std::time::Instant;

        let dir = tempfile::tempdir().unwrap();
        let ct_path = build_trace_with_steps(dir.path(), 10_000);

        let reader = CTFSTraceReader::open(&ct_path).unwrap();
        // The trace has 1 call (main) with all 10K steps inside it.
        assert!(reader.call_count() >= 1, "expected at least 1 call");

        // Warm up
        for i in 0i64..reader.call_count().min(10) as i64 {
            let _ = reader.call(CallKey(i));
        }

        // Measure 100 call lookups (cycling through available calls)
        let call_count = reader.call_count();
        let mut durations = Vec::with_capacity(100);
        for sample in 0..100usize {
            let key = CallKey((sample % call_count) as i64);
            let start = Instant::now();
            let call = reader.call(key);
            // Also access children_keys to simulate viewport rendering
            if let Some(c) = call {
                let _ = c.children_keys.len();
                let _ = c.function_id;
                let _ = c.depth;
            }
            let elapsed = start.elapsed();
            durations.push(elapsed);
        }

        let median = median_duration(&mut durations);

        println!(
            "{{\"benchmark\":\"gui_call_tree_viewport\",\"call_count\":{},\
             \"samples\":100,\"median_us\":{},\"max_us\":{}}}",
            call_count,
            median.as_micros(),
            durations.iter().max().unwrap().as_micros()
        );

        assert!(
            median.as_micros() < 500,
            "call tree viewport median latency too high: {}us (threshold: 500us)",
            median.as_micros()
        );
    }

    /// M43 — GUI event log page load latency benchmark.
    ///
    /// Creates a trace with events, measures the time to load a page of 50
    /// events via `reader.events()` slice access, and asserts median < 1ms.
    ///
    /// This validates that the GUI event log panel can paginate without lag.
    #[test]
    fn bench_gui_event_log_page_load_latency() {
        use codetracer_trace_types::{
            CallRecord, EventLogKind, FullValueRecord, FunctionId, FunctionRecord, Line, PathId, RecordEvent,
            StepRecord, TraceLowLevelEvent, TypeId, TypeKind, TypeRecord, TypeSpecificInfo, ValueRecord, VariableId,
        };
        use std::path::PathBuf;
        use std::time::Instant;

        // Build a trace with 200 I/O events across 200 steps
        let dir = tempfile::tempdir().unwrap();
        let mut events: Vec<TraceLowLevelEvent> = vec![
            TraceLowLevelEvent::Path(PathBuf::from("/src/main.py")),
            TraceLowLevelEvent::Type(TypeRecord {
                kind: TypeKind::Int,
                lang_type: "int".to_string(),
                specific_info: TypeSpecificInfo::None,
            }),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "main".to_string(),
            }),
            TraceLowLevelEvent::VariableName("i".to_string()),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
        ];

        for i in 0..200usize {
            events.push(TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line((i + 1) as i64),
            }));
            events.push(TraceLowLevelEvent::Value(FullValueRecord {
                variable_id: VariableId(0),
                value: ValueRecord::Int {
                    i: i as i64,
                    type_id: TypeId(0),
                },
            }));
            events.push(TraceLowLevelEvent::Event(RecordEvent {
                kind: EventLogKind::Write,
                metadata: "stdout".to_string(),
                content: format!("output line {i}"),
            }));
        }

        events.push(TraceLowLevelEvent::Return(codetracer_trace_types::ReturnRecord {
            return_value: ValueRecord::None { type_id: TypeId(0) },
        }));

        let ct_path = write_split_bundle(&dir.path().join("event_bench"), "/tmp/main.py", "/tmp", events);

        let reader = CTFSTraceReader::open(&ct_path).unwrap();
        assert_eq!(reader.event_count(), 200);

        // Warm up
        let _ = reader.events();

        // Measure 100 page loads of 50 events each (simulating pagination)
        let total_events = reader.event_count();
        let page_size = 50usize;
        let mut durations = Vec::with_capacity(100);

        // Deterministic page offsets
        let mut rng_state: u64 = 99;
        for _ in 0..100 {
            rng_state = (rng_state.wrapping_mul(1103515245).wrapping_add(12345)) & 0x7FFFFFFF;
            let offset = (rng_state as usize) % (total_events.saturating_sub(page_size) + 1);

            let start = Instant::now();
            let all_events = reader.events();
            let end = (offset + page_size).min(all_events.len());
            let page = &all_events[offset..end];
            // Simulate reading event fields for rendering
            for ev in page {
                let _ = &ev.content;
                let _ = ev.kind;
                let _ = ev.step_id;
            }
            let elapsed = start.elapsed();
            durations.push(elapsed);
        }

        let median = median_duration(&mut durations);

        println!(
            "{{\"benchmark\":\"gui_event_log_page_load\",\"event_count\":{},\
             \"page_size\":{},\"samples\":100,\"median_us\":{},\"max_us\":{}}}",
            total_events,
            page_size,
            median.as_micros(),
            durations.iter().max().unwrap().as_micros()
        );

        // Assert median < 1ms (1000us) for loading 50 events
        assert!(
            median.as_micros() < 1000,
            "event log page load median latency too high: {}us (threshold: 1000us)",
            median.as_micros()
        );
    }

    /// M37 — Verify new-format startup time is within the configured SLA.
    ///
    /// This test requires the `nim-reader` feature because `open_new_format`
    /// delegates to the Nim seek-based reader. When `nim-reader` is enabled,
    /// a properly formatted new-format `.ct` file should open quickly because
    /// no O(n) postprocessing occurs — data is loaded on demand from
    /// pre-computed data structures. Local runs keep the 200ms target; CI uses
    /// a slightly wider default to avoid shared-runner timing noise.
    ///
    /// Without `nim-reader`, the test verifies that format detection correctly
    /// identifies the new format and returns an appropriate error.
    #[test]
    fn bench_new_format_startup_time() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("new-format-bench.ct");

        // Create a minimal new-format container with steps.dat to trigger
        // format detection. The actual content depends on the Nim writer's
        // output format.
        let dat = meta_dat_bytes("/tmp/bench.py", &[], "/tmp");
        ctfs_container::write_minimal_ctfs(&ct_path, &[("meta.dat", &dat), ("steps.dat", b"placeholder")]).unwrap();

        #[cfg(not(feature = "nim-reader"))]
        {
            // Without nim-reader, verify format detection works but open fails
            // with the expected error (not a postprocessing error).
            let result = CTFSTraceReader::open(&ct_path);
            assert!(result.is_err());
            let err = result.unwrap_err().to_string();
            assert!(
                err.contains("nim-reader"),
                "expected nim-reader feature error, got: {err}"
            );
        }

        #[cfg(feature = "nim-reader")]
        {
            use std::time::Instant;

            // With nim-reader, the open should succeed (assuming the Nim reader
            // can handle the container) and complete under 200ms.
            let start = Instant::now();
            let result = CTFSTraceReader::open(&ct_path);
            let elapsed = start.elapsed();

            // NOTE: This test uses a placeholder steps.dat which the Nim reader
            // may not accept. If it errors, that's expected — the startup time
            // is still measured up to the point of error detection. A real
            // integration test with a properly recorded trace is needed for
            // full M37 verification (see M38).
            match result {
                Ok(_) => {
                    println!(
                        "{{\"benchmark\":\"new_format_startup\",\"startup_ms\":{}}}",
                        elapsed.as_millis()
                    );
                    let default_threshold_ms =
                        if std::env::var_os("CI").is_some() || std::env::var_os("GITHUB_ACTIONS").is_some() {
                            300
                        } else {
                            200
                        };

                    // Default dev-machine SLA is 200ms. Shared CI runners can
                    // have enough timing noise to miss that by a few
                    // milliseconds, so CI gets a wider default while still
                    // allowing explicit overrides for stricter environments.
                    let threshold_ms: u128 = std::env::var("CT_BENCH_STARTUP_MS_THRESHOLD")
                        .ok()
                        .and_then(|raw| raw.parse().ok())
                        .filter(|&v: &u128| v > 0)
                        .unwrap_or(default_threshold_ms);
                    assert!(
                        elapsed.as_millis() < threshold_ms,
                        "new-format startup took too long: {}ms (threshold: {}ms)",
                        elapsed.as_millis(),
                        threshold_ms
                    );
                }
                Err(e) => {
                    // Expected for placeholder data. The key verification is that
                    // the startup path reached the Nim reader (not postprocess).
                    let err = e.to_string();
                    assert!(
                        !err.contains("postprocess"),
                        "new-format path should not involve postprocessing, but got: {err}"
                    );
                    println!(
                        "{{\"benchmark\":\"new_format_startup\",\"status\":\"error\",\
                         \"startup_ms\":{},\"error\":\"{}\"}}",
                        elapsed.as_millis(),
                        err.replace('"', "'")
                    );
                }
            }
        }
    }

    // ── meta.dat metadata-loading tests ───────────────────────────────
    //
    // These tests pin the canonical metadata-loading behavior:
    // `open_without_step_stream` loads from the binary `meta.dat` file inside the
    // CTFS container.  M-REC-1.5 (pre-1.0) removed the legacy `meta.json`
    // fallback, so any trace that lacks `meta.dat` is rejected outright.

    /// Helper: build a syntactically valid current-version [`meta_dat::MetaDat`] for
    /// tests with the canonical pinned UUIDv7 recording_id.
    fn test_meta_dat_v3(program: &str, args: Vec<String>, workdir: &str) -> meta_dat::MetaDat {
        meta_dat::MetaDat {
            version: meta_dat::META_DAT_VERSION,
            flags: 0,
            recording_id: "01949fcc-7d92-7e9c-aaaa-bbbbbbbbbbbb".to_owned(),
            program: program.to_owned(),
            args,
            workdir: workdir.to_owned(),
            recorder_id: "test".to_owned(),
            ext_flags: 0,
            mcr: None,
            replay_launch: None,
            layout_snapshot: None,
            filter_provenance: vec![],
            has_filter_provenance: false,
        }
    }

    /// A trace with `meta.dat` loads using the canonical binary metadata.
    #[test]
    fn open_without_step_stream_reads_meta_dat_when_present() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("meta-dat-only.ct");

        let dat = meta_dat::serialize_meta_dat(&test_meta_dat_v3(
            "/usr/bin/myprog",
            vec!["--verbose".to_owned(), "input.txt".to_owned()],
            "/srv/work",
        ));

        ctfs_container::write_minimal_ctfs(&ct_path, &[("meta.dat", &dat)]).unwrap();

        let reader = CTFSTraceReader::open(&ct_path).unwrap();
        assert_eq!(reader.workdir().to_str().unwrap(), "/srv/work");
    }

    /// M-REC-1.5: a trace that lacks `meta.dat` is rejected.  Previously
    /// such traces fell back to a JSON sidecar; that path is gone.
    #[test]
    fn open_without_step_stream_rejects_trace_without_meta_dat() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("no-meta-dat.ct");

        // Container with no meta.dat; used to fall back to `meta.json`, now an
        // error.
        let placeholder: &[u8] = b"";
        ctfs_container::write_minimal_ctfs(&ct_path, &[("paths.dat", placeholder)]).unwrap();

        let err = CTFSTraceReader::open(&ct_path)
            .expect_err("open must fail when meta.dat is missing")
            .to_string();
        assert!(
            err.contains("meta.dat"),
            "expected error to mention meta.dat, got: {err}",
        );
    }

    /// If `meta.dat` is present but corrupted, the open must error rather
    /// than producing nonsense metadata.
    #[test]
    fn open_without_step_stream_propagates_meta_dat_parse_errors() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("bad-meta-dat.ct");

        // Bytes too short to even contain the 8-byte header — guarantees
        // a `MetaDatError::TooShort` from the parser.
        let bad_dat = [0x00u8; 4];
        ctfs_container::write_minimal_ctfs(&ct_path, &[("meta.dat", &bad_dat)]).unwrap();

        let result = CTFSTraceReader::open(&ct_path);
        let err = result.expect_err("open must fail on malformed meta.dat").to_string();
        assert!(
            err.contains("failed to parse meta.dat"),
            "expected meta.dat parse error, got: {err}",
        );
    }

    #[test]
    fn native_eventlog_fallback_reads_terminal_writes() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("native-eventlog.ct");
        let dat = native_eventlog_dat(b"TRACE:x=5\n");
        let idx = native_eventlog_idx(1);

        ctfs_container::write_minimal_ctfs(&ct_path, &[("eventlog.dat", &dat), ("eventlog.idx", &idx)]).unwrap();

        let mut ctfs = CtfsReader::open(&ct_path).unwrap();
        let events = CTFSTraceReader::load_native_terminal_events(&mut ctfs).unwrap();

        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, EventLogKind::Write);
        assert_eq!(events[0].content, "TRACE:x=5\n");
        assert_eq!(events[0].metadata, "stdout");
    }

    #[test]
    fn open_without_step_stream_reads_native_eventlog_terminal_writes() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("no-steps-native-eventlog.ct");
        let meta = meta_dat::serialize_meta_dat(&test_meta_dat_v3("/tmp/program", vec![], "/tmp"));
        let dat = native_eventlog_dat(b"TRACE:x=5\n");
        let idx = native_eventlog_idx(1);

        ctfs_container::write_minimal_ctfs(
            &ct_path,
            &[("meta.dat", &meta), ("eventlog.dat", &dat), ("eventlog.idx", &idx)],
        )
        .unwrap();

        let reader = CTFSTraceReader::open(&ct_path).unwrap();
        let writes: Vec<_> = reader
            .events()
            .iter()
            .filter(|event| event.kind == EventLogKind::Write)
            .collect();

        assert_eq!(writes.len(), 1);
        assert_eq!(writes[0].content, "TRACE:x=5\n");
    }

    /// A recording made before the recorder renamed its event log to fit
    /// CTFS's 12-character names carries it under the lossy words of
    /// `event_log.dat` / `event_log.idx`.  It is refused naming the member,
    /// both by the terminal loader and by opening the trace.
    #[test]
    fn a_native_event_log_under_its_retired_names_is_refused_by_name() {
        let dat = native_eventlog_dat(b"TRACE:x=5\n");
        let idx = native_eventlog_idx(1);
        let meta = meta_dat::serialize_meta_dat(&test_meta_dat_v3("/tmp/program", vec![], "/tmp"));
        let dat_key = ctfs_lossy_stored_key("event_log.dat");
        let idx_key = ctfs_lossy_stored_key("event_log.idx");
        for members in [
            vec![(dat_key.as_str(), &dat[..]), (idx_key.as_str(), &idx[..])],
            vec![(idx_key.as_str(), &idx[..])],
        ] {
            let dir = tempfile::tempdir().unwrap();
            let ct_path = dir.path().join("retired-event-log.ct");
            ctfs_container::write_minimal_ctfs(&ct_path, &members).unwrap();
            let mut ctfs = CtfsReader::open(&ct_path).unwrap();
            let err = CTFSTraceReader::load_native_terminal_events(&mut ctfs)
                .expect_err("a retired event-log member refuses the recording")
                .to_string();
            assert!(err.contains("`event_log."), "the refusal names the member: {err}");

            let mut with_meta = vec![("meta.dat", &meta[..])];
            with_meta.extend(members);
            ctfs_container::write_minimal_ctfs(&ct_path, &with_meta).unwrap();
            let err = match CTFSTraceReader::open(&ct_path) {
                Ok(_) => panic!("opening a recording with a retired event-log member must fail"),
                Err(e) => e.to_string(),
            };
            assert!(err.contains("`event_log."), "the refusal names the member: {err}");
        }
    }

    /// A native event log entry whose kind byte is outside the stream's
    /// table (`MCR-Event-Log-Stream.md` §2.3, 0-14) is refused by value.
    #[test]
    fn a_native_event_log_kind_outside_the_table_is_refused_by_value() {
        for kind in [15u8, 24, 255] {
            let dir = tempfile::tempdir().unwrap();
            let ct_path = dir.path().join("unassigned-kind.ct");
            let dat = native_eventlog_chunk(&[native_eventlog_entry(kind, 1, "stdout", b"x\n")]);
            let idx = native_eventlog_idx(1);
            ctfs_container::write_minimal_ctfs(&ct_path, &[("eventlog.dat", &dat), ("eventlog.idx", &idx)]).unwrap();
            let mut ctfs = CtfsReader::open(&ct_path).unwrap();
            let err = CTFSTraceReader::load_native_terminal_events(&mut ctfs)
                .expect_err("an unassigned kind refuses the event log")
                .to_string();
            assert!(err.contains(&format!("unassigned event log kind {kind}")), "{err}");
        }
    }

    fn native_eventlog_dat(content: &[u8]) -> Vec<u8> {
        native_eventlog_chunk(&[native_eventlog_entry(0, 1, "stdout", content)])
    }

    /// One `eventlog.dat` entry in the recorder's layout
    /// (`MCR-Event-Log-Stream.md` §2.2, `serializeEntry` in the recorder's
    /// `event_log_writer.nim`).
    fn native_eventlog_entry(kind: u8, fd: i32, metadata: &str, content: &[u8]) -> Vec<u8> {
        let mut entry = Vec::new();
        entry.extend_from_slice(&1u64.to_le_bytes()); // geid
        entry.extend_from_slice(&1u64.to_le_bytes()); // tick
        entry.extend_from_slice(&0u32.to_le_bytes()); // tid
        entry.push(kind);
        entry.extend_from_slice(&fd.to_le_bytes());
        entry.extend_from_slice(&(content.len() as u64).to_le_bytes()); // returnValue
        entry.extend_from_slice(&(metadata.len() as u16).to_le_bytes());
        entry.extend_from_slice(metadata.as_bytes());
        entry.extend_from_slice(&(content.len() as u32).to_le_bytes());
        entry.extend_from_slice(content);
        entry
    }

    /// One uncompressed chunk holding `entries`.
    fn native_eventlog_chunk(entries: &[Vec<u8>]) -> Vec<u8> {
        let body: usize = entries.iter().map(Vec::len).sum();
        let mut dat = Vec::new();
        dat.extend_from_slice(&((4 + body) as u32).to_le_bytes());
        dat.extend_from_slice(&(entries.len() as u32).to_le_bytes()); // entries in chunk
        for entry in entries {
            dat.extend_from_slice(entry);
        }
        dat
    }

    /// The rows a native recording's event log holds around the program's
    /// first line (measured on an MCR recording of native-backend's
    /// `tracepoint_output` C program, recorder `84a2b23b`): a generic system
    /// call logged under kind 0 with `fd` -1 and its output bytes (a
    /// `prlimit64`'s `struct rlimit`), the same row as a recording made before
    /// recorder `dbadc9b7` stored it (the raw field, `prlimit64` = 302 packed
    /// as `302 << 16`, and "stdout"), a write to a file (kind 1), and writes
    /// to descriptors 2 and 1.  Only the last two are terminal output.
    #[test]
    fn native_eventlog_terminal_output_is_the_writes_to_descriptors_1_and_2() {
        let dir = tempfile::tempdir().unwrap();
        let ct_path = dir.path().join("native-eventlog-syscall-rows.ct");
        let rlimit = b"\x00\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff\xff\xff\xff\xff\xff";
        let dat = native_eventlog_chunk(&[
            native_eventlog_entry(0, -1, "", rlimit),
            native_eventlog_entry(0, 302 << 16, "stdout", rlimit),
            native_eventlog_entry(1, 7, "", b"to a file\n"),
            native_eventlog_entry(0, 2, "stderr", b"warn\n"),
            native_eventlog_entry(0, 1, "stdout", b"TRACE:x=5\n"),
        ]);
        let idx = native_eventlog_idx(5);

        ctfs_container::write_minimal_ctfs(&ct_path, &[("eventlog.dat", &dat), ("eventlog.idx", &idx)]).unwrap();

        let mut ctfs = CtfsReader::open(&ct_path).unwrap();
        let events = CTFSTraceReader::load_native_terminal_events(&mut ctfs).unwrap();
        let got: Vec<(EventLogKind, &str, &str)> = events
            .iter()
            .map(|e| (e.kind, e.content.as_str(), e.metadata.as_str()))
            .collect();
        assert_eq!(
            got,
            vec![
                (EventLogKind::WriteStderr, "warn\n", "stderr"),
                (EventLogKind::Write, "TRACE:x=5\n", "stdout"),
            ],
            "only writes to descriptors 1 and 2 are terminal output"
        );
    }

    fn native_eventlog_idx(entry_count: u32) -> Vec<u8> {
        let mut idx = Vec::new();
        idx.extend_from_slice(b"EIDX");
        idx.extend_from_slice(&1u16.to_le_bytes()); // version
        idx.extend_from_slice(&entry_count.to_le_bytes());
        idx.extend_from_slice(&256u32.to_le_bytes()); // chunk size
        idx.extend_from_slice(&1u32.to_le_bytes()); // chunk count
        idx.extend_from_slice(&0u64.to_le_bytes()); // first chunk offset
        idx.extend_from_slice(&1u64.to_le_bytes()); // first chunk geid
        idx
    }

    // ── Stream-presence flags are a hint, not a gate ────────────────────────
    //
    // Spec: codetracer-trace-format-spec/internal-files.md, "Stream-presence
    // flags are a hint, not a gate" + ctfs-container.md §6 "Stream presence is
    // structural, not flag-gated". A stream's EXISTENCE is answered by the
    // structural presence of its `<stream>.dat` file entry, never by the
    // `meta.dat` stream-presence bit (which a writer may stamp only at close).

    /// The canonical MCR extended block used by the MCR-refusal tests below.
    fn test_mcr_fields() -> meta_dat::McrFields {
        meta_dat::McrFields {
            tick_source: 1,
            total_threads: 1,
            atomic_mode: 0,
            total_events: 0,
            total_checkpoints: 0,
            start_time_unix_us: 0,
            platform: "linux-x86_64".to_owned(),
            tick_granularity: "instruction".to_owned(),
            tick_source_str: "rdtsc".to_owned(),
            atomic_mode_str: "seq_cst".to_owned(),
            start_time_str: "1970-01-01T00:00:00Z".to_owned(),
            hook_profile: String::new(),
            hook_strategies: Vec::new(),
        }
    }

    /// Build a REAL split-stream bundle with the production Rust `CtfsTraceWriter`
    /// (steps / values / calls + binary interning), then read every internal file
    /// back out.
    ///
    /// Returns `(meta_bytes, other_files)` where `other_files` EXCLUDES
    /// `meta.dat`. Callers re-stamp their own `meta.dat` to control the
    /// stream-presence bits / MCR bit. Nothing is mocked: these are the exact
    /// bytes the writer produced.
    fn real_split_bundle_files() -> (Vec<u8>, Vec<(String, Vec<u8>)>) {
        use codetracer_trace_types::{
            CallRecord, FullValueRecord, FunctionId, FunctionRecord, Line, PathId, ReturnRecord, StepRecord,
            TraceLowLevelEvent, TypeId, TypeKind, TypeRecord, TypeSpecificInfo, ValueRecord, VariableId,
        };
        use codetracer_trace_writer::ctfs_writer::CtfsTraceWriter;
        use codetracer_trace_writer::trace_writer::TraceWriter;

        let dir = tempfile::tempdir().unwrap();
        let path_buf = dir.path().join("bundle");
        let mut writer = CtfsTraceWriter::new("test_program", &[])
            .with_steps_chunk_size(2)
            .with_values_chunk_size(2);
        TraceWriter::begin_writing_trace_events(&mut writer, &path_buf).unwrap();

        let src = "/test/prog.rs";
        let int_type = TypeId(1);
        let mut events: Vec<TraceLowLevelEvent> = vec![
            TraceLowLevelEvent::Path(std::path::PathBuf::from(src)),
            TraceLowLevelEvent::Type(TypeRecord {
                kind: TypeKind::None,
                lang_type: "None".to_string(),
                specific_info: TypeSpecificInfo::None,
            }),
            TraceLowLevelEvent::Type(TypeRecord {
                kind: TypeKind::Int,
                lang_type: "Int".to_string(),
                specific_info: TypeSpecificInfo::None,
            }),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "<toplevel>".to_string(),
            }),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "main".to_string(),
            }),
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(1),
            }),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(1),
                args: vec![],
            }),
        ];
        for i in 0..4usize {
            events.push(TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(10 + i as i64),
            }));
            events.push(TraceLowLevelEvent::VariableName(format!("var_{i}")));
            events.push(TraceLowLevelEvent::Value(FullValueRecord {
                variable_id: VariableId(i),
                value: ValueRecord::Int {
                    i: (i * 100) as i64,
                    type_id: int_type,
                },
            }));
        }
        events.push(TraceLowLevelEvent::Return(ReturnRecord {
            return_value: ValueRecord::None { type_id: TypeId(0) },
        }));
        TraceWriter::append_events(&mut writer, &mut events);
        TraceWriter::finish_writing_trace_events(&mut writer).unwrap();

        let ct = path_buf.with_extension("ct");
        let mut reader = CtfsReader::open(&ct).unwrap();
        let names: Vec<String> = reader.file_names().iter().map(|s| s.to_string()).collect();
        let mut meta_bytes = Vec::new();
        let mut others: Vec<(String, Vec<u8>)> = Vec::new();
        for name in names {
            let bytes = reader.read_file(&name).unwrap();
            if name == "meta.dat" {
                meta_bytes = bytes;
            } else {
                others.push((name, bytes));
            }
        }
        assert!(!meta_bytes.is_empty(), "real bundle must carry meta.dat");
        assert!(
            others.iter().any(|(n, _)| n == "steps.dat"),
            "real bundle must carry steps.dat"
        );
        (meta_bytes, others)
    }

    /// Repackage a set of internal files into a fresh `.ct` image and return its
    /// bytes (via the test container writer, which lays out the same block
    /// mapping the production writers use).
    fn repackage_ct(meta: &[u8], others: &[(String, Vec<u8>)]) -> Vec<u8> {
        let dir = tempfile::tempdir().unwrap();
        let ct = dir.path().join("repacked.ct");
        let mut files: Vec<(&str, &[u8])> = vec![("meta.dat", meta)];
        for (n, b) in others {
            files.push((n.as_str(), b.as_slice()));
        }
        ctfs_container::write_minimal_ctfs(&ct, &files).unwrap();
        std::fs::read(&ct).unwrap()
    }

    /// A container carrying a member that is not part of the trace format is
    /// refused by name when it is opened from a path, as it is from bytes: one
    /// with a step stream, and one without, which the reader would otherwise
    /// open for its metadata alone. The same container without that member
    /// opens.
    #[test]
    fn a_container_carrying_a_retired_member_is_refused_when_opened_from_a_path() {
        let (meta, others) = real_split_bundle_files();
        let dir = tempfile::tempdir().unwrap();
        let clean = dir.path().join("clean.ct");
        std::fs::write(&clean, repackage_ct(&meta, &others)).unwrap();
        CTFSTraceReader::open(&clean).expect("the container without a retired member opens");

        for retired in ["events.log", "events.fmt"] {
            let member = (retired.to_string(), b"retired".to_vec());
            let mut with_streams = others.clone();
            with_streams.push(member.clone());
            for (shape, members) in [("with-streams", with_streams), ("metadata-only", vec![member])] {
                let path = dir.path().join(format!("{shape}-{}.ct", retired.replace('.', "-")));
                std::fs::write(&path, repackage_ct(&meta, &members)).unwrap();
                let err = match CTFSTraceReader::open(&path) {
                    Ok(_) => panic!("a {shape} container carrying `{retired}` was opened"),
                    Err(err) => err.to_string(),
                };
                assert!(
                    err.contains(retired),
                    "the refusal of the {shape} container does not name `{retired}`: {err}"
                );
            }
        }
    }

    /// A call's range covers its entry step through its exit step, both
    /// inclusive: each step maps to its innermost enclosing call, and its
    /// global key is the last call entered at or before it.
    #[test]
    fn step_call_maps_cover_each_call_through_its_exit_step() {
        let ranges = [
            CallRange {
                entry_step: 0,
                exit_step: 5,
            },
            CallRange {
                entry_step: 1,
                exit_step: 2,
            },
            CallRange {
                entry_step: 4,
                exit_step: 4,
            },
        ];
        let (innermost, global) = build_step_call_maps(&ranges, 7);
        let keys = |v: &[CallKey]| v.iter().map(|k| k.0).collect::<Vec<_>>();
        assert_eq!(keys(&innermost), vec![0, 1, 1, 0, 2, 0, -1]);
        assert_eq!(keys(&global), vec![0, 1, 1, 1, 2, 2, 2]);
    }

    /// On the lazy step path: each step carries the call it runs in (here the
    /// top level, then `main`), a backward scan visits the steps before
    /// `start` from the nearest down to step 0 and stops when the visitor
    /// says so, and `call_run_end` ends every run — one that begins at
    /// `start` too — at the first later step of another call.
    #[test]
    fn lazy_steps_carry_call_keys_scan_backward_and_end_call_runs() {
        let (meta, others) = real_split_bundle_files();
        let reader = CTFSTraceReader::from_bytes(repackage_ct(&meta, &others)).expect("open");
        assert!(
            reader.lazy_steps_populated().is_some(),
            "the bundle is read through the lazy step path"
        );
        let count = reader.step_count();
        let keys: Vec<CallKey> = (0..count)
            .map(|i| reader.step(StepId(i as i64)).expect("step").call_key)
            .collect();
        assert_eq!(
            keys,
            vec![CallKey(0), CallKey(1), CallKey(1), CallKey(1), CallKey(1)],
            "step 0 runs at the top level, steps 1 to 4 in `main`"
        );

        let last = count as i64 - 1;
        let mut seen = Vec::new();
        reader.scan_steps_from(StepId(last), false, &mut |step| {
            seen.push(step.step_id.0);
            true
        });
        assert_eq!(seen, (0..last).rev().collect::<Vec<_>>());
        let mut nearest_two = Vec::new();
        reader.scan_steps_from(StepId(last), false, &mut |step| {
            nearest_two.push(step.step_id.0);
            nearest_two.len() < 2
        });
        assert_eq!(nearest_two, vec![last - 1, last - 2]);

        for start in 0..count {
            let end = (start + 1..count).find(|&j| keys[j] != keys[start]).unwrap_or(count);
            assert_eq!(
                reader.call_run_end(StepId(start as i64), keys[start]),
                Some(StepId(end as i64)),
                "the run of {:?} that holds step {start}",
                keys[start]
            );
        }
    }

    /// `find_next_line_hit` finds the first step at or after `from_step` that
    /// lands on the line, and `None` past the line's last hit.
    #[test]
    fn find_next_line_hit_lands_on_the_requested_line() {
        use super::step_value_stream_source::{SeekableStepStream, StepBuildStrategy, find_next_line_hit};

        let (meta, others) = real_split_bundle_files();
        let mut ctfs = CtfsReader::from_bytes(repackage_ct(&meta, &others)).expect("container");
        let stream = SeekableStepStream::open_from_ctfs(&mut ctfs)
            .expect("steps.dat")
            .expect("the bundle has a seekable steps.dat");
        let keys = vec![CallKey(-1); stream.step_count()];
        let next = |line: i64, from: usize| {
            find_next_line_hit(
                &stream,
                &keys,
                &keys,
                PathId(0),
                Line(line),
                from,
                StepBuildStrategy::NetworkForward,
            )
        };
        assert_eq!(next(1, 0), Some(StepId(0)));
        assert_eq!(next(11, 0), Some(StepId(2)));
        assert_eq!(next(11, 2), Some(StepId(2)), "from_step itself is searched");
        assert_eq!(next(10, 2), None, "line 10 has no hit after step 1");
        assert_eq!(next(99, 0), None);
    }

    /// The program ended in an error exactly when the trace's last event is an
    /// `Error` recorded on its last step; an error on an earlier step is an
    /// ordinary event.
    #[test]
    fn an_error_event_on_the_last_step_ends_the_program_with_it() {
        use codetracer_trace_types::{CallRecord, FunctionRecord, RecordEvent, StepRecord, TraceLowLevelEvent};

        let events = |error_on_last_step: bool| {
            let mut events = vec![
                TraceLowLevelEvent::Path(std::path::PathBuf::from("/tmp/err.py")),
                TraceLowLevelEvent::Function(FunctionRecord {
                    path_id: PathId(0),
                    line: Line(1),
                    name: "main".to_string(),
                }),
                TraceLowLevelEvent::Call(CallRecord {
                    function_id: FunctionId(0),
                    args: vec![],
                }),
            ];
            for line in 1..=3 {
                if line == 3 && !error_on_last_step {
                    events.push(TraceLowLevelEvent::Event(RecordEvent {
                        kind: EventLogKind::Error,
                        metadata: String::new(),
                        content: "boom".to_string(),
                    }));
                }
                events.push(TraceLowLevelEvent::Step(StepRecord {
                    path_id: PathId(0),
                    line: Line(line),
                }));
            }
            if error_on_last_step {
                events.push(TraceLowLevelEvent::Event(RecordEvent {
                    kind: EventLogKind::Error,
                    metadata: String::new(),
                    content: "boom".to_string(),
                }));
            }
            events
        };
        let dir = tempfile::tempdir().unwrap();
        let ends_in_error = |error_on_last_step: bool, stem: &str| -> bool {
            let ct = write_split_bundle(
                &dir.path().join(stem),
                "/tmp/err.py",
                "/tmp",
                events(error_on_last_step),
            );
            let reader = CTFSTraceReader::from_bytes(std::fs::read(&ct).unwrap()).expect("open");
            assert!(
                reader.lazy_steps_populated().is_some(),
                "the trace is read through the lazy step path"
            );
            matches!(&reader.db.end_of_program, EndOfProgram::Error { reason } if reason.contains("boom"))
        };
        assert!(
            ends_in_error(true, "last"),
            "an error on the last step ends the program"
        );
        assert!(!ends_in_error(false, "earlier"), "an error on an earlier step does not");
    }

    /// STRUCTURAL PRESENCE WINS: a container whose `steps.dat` is present but
    /// whose `has_step_stream` (bit 9) hint is CLEAR must still read its steps.
    ///
    /// Re-stamping the real bundle's meta with the step bit cleared leaves
    /// `steps.dat` structurally present under a clear hint — exactly the shape
    /// the spec forbids a reader from gating on.
    #[test]
    fn step_stream_read_by_structural_presence_when_step_bit_clear() {
        let (meta, others) = real_split_bundle_files();

        let mut md = meta_dat::parse_meta_dat(&meta).unwrap();
        md.mcr = None;
        md.flags &= !meta_dat::FLAG_HAS_STEP_STREAM;
        let cleared = meta_dat::serialize_meta_dat(&md);
        assert_eq!(
            meta_dat::parse_meta_dat(&cleared).unwrap().flags & meta_dat::FLAG_HAS_STEP_STREAM,
            0,
            "test precondition: the has_step_stream hint bit must be CLEAR",
        );
        let bytes = repackage_ct(&cleared, &others);

        // The seekable step source resolves existence by structure, not the bit.
        let mut ctfs = CtfsReader::from_bytes(bytes.clone()).unwrap();
        assert!(ctfs.has_file("steps.dat"), "steps.dat is structurally present");
        let stream = crate::ctfs_trace_reader::step_value_stream_source::SeekableStepStream::open_from_ctfs(&mut ctfs)
            .unwrap()
            .expect("steps.dat present ⇒ seekable step stream opens despite a clear has_step_stream bit");
        assert!(
            stream.step_count() > 0,
            "steps must be read by structural presence, not gated on the clear hint bit",
        );

        // And the full materialized reader (new-format path) opens it too.
        let reader = CTFSTraceReader::from_bytes(bytes).unwrap();
        assert!(reader.step_count() > 0, "materialized reader serves steps by structure");
    }

    /// COMBINED CONTAINER: a container carrying BOTH `FLAG_HAS_MCR_FIELDS` AND a
    /// materialized `steps.dat` must open via the materialized reader — it is no
    /// longer refused as "an MCR container". The reader serves the materialized
    /// altitude and ignores the (absent here) native checkpoint streams.
    #[test]
    fn combined_mcr_and_steps_opens_via_materialized_reader() {
        let (meta, others) = real_split_bundle_files();

        let mut md = meta_dat::parse_meta_dat(&meta).unwrap();
        md.mcr = Some(test_mcr_fields());
        let combined = meta_dat::serialize_meta_dat(&md);
        assert_ne!(
            meta_dat::parse_meta_dat(&combined).unwrap().flags & meta_dat::FLAG_HAS_MCR_FIELDS,
            0,
            "combined meta carries the MCR bit",
        );
        let bytes = repackage_ct(&combined, &others);

        // Before the spec amendment this returned the "needs the emulator" error.
        let reader = CTFSTraceReader::from_bytes(bytes)
            .expect("a combined MCR+steps container must open via the materialized reader");
        assert!(
            reader.step_count() > 0,
            "combined container serves its materialized steps",
        );
    }

    /// PURE-MCR: a container with `FLAG_HAS_MCR_FIELDS` and NO materialized
    /// execution stream (no `steps.dat`) must STILL be
    /// refused with the emulator message — the refusal is driven by structural
    /// absence of a materialized stream, not by the MCR bit. Exercised through
    /// the (crate-private) `open_new_format_rust`, the only site that produces
    /// this refusal.
    #[test]
    fn pure_mcr_without_materialized_streams_still_refused() {
        let md = meta_dat::MetaDat {
            version: meta_dat::META_DAT_VERSION,
            flags: 0,
            recording_id: TEST_RECORDING_ID.to_owned(),
            program: "/usr/bin/example".to_owned(),
            args: vec![],
            workdir: "/tmp".to_owned(),
            recorder_id: "mcr".to_owned(),
            ext_flags: 0,
            mcr: Some(test_mcr_fields()),
            replay_launch: None,
            layout_snapshot: None,
            filter_provenance: vec![],
            has_filter_provenance: false,
        };
        let dat = meta_dat::serialize_meta_dat(&md);
        let dir = tempfile::tempdir().unwrap();
        let ct = dir.path().join("pure_mcr.ct");
        // A placeholder native thread stream, but NO steps.dat.
        ctfs_container::write_minimal_ctfs(&ct, &[("meta.dat", &dat), ("t00000000000", b"")]).unwrap();

        let mut ctfs = CtfsReader::open(&ct).unwrap();
        let err = CTFSTraceReader::open_new_format_rust(&mut ctfs)
            .expect_err("a pure-MCR container with no materialized stream must be refused");
        assert!(
            err.to_string().contains("needs the emulator"),
            "the pure-MCR refusal message must be preserved, got: {err}",
        );
    }
}
