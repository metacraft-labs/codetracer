use indexmap::IndexMap;
use log::{debug, error, info, warn};
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::error::Error;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::mpsc::Sender;

use codetracer_trace_types::{CallKey, EventLogKind, Line, NO_KEY, PathId, StepId, TypeKind, VariableId};

use crate::calltrace::{Calltrace, CalltraceShape};
use crate::ctfs_trace_reader::ctfs_container::CtfsReader;
use crate::ctfs_trace_reader::span_stream::{SpanRecord, SpanStreamReader};
use crate::dap::{self, DapClient, DapMessage};
use crate::db::{Db, DbCall, MaterializedReplaySession, program_event_of_record};
use crate::event_db::EventDb;
use crate::expr_loader::ExprLoader;
use crate::flow_preloader::FlowPreloader;
use crate::in_memory_trace_reader::InMemoryTraceReader;
use crate::lang::{Lang, lang_from_context};
use crate::macro_sourcemap::{self, MacroSourceMapCollection, UpdateExpansionArgs};
use crate::mixed_altitude::{Altitude, AltitudeState, active_altitude, is_vm_crossing_span};
use crate::program_search_tool::ProgramSearchTool;
use crate::recreator_session::{RecreatorArgs, RecreatorReplaySession};
use crate::replay::ReplaySession;
use crate::source_access::{SourceAccess, SourceAccessHandle};
use crate::sourcemap_cache::{SourcemapCache, TranslatedLocation, translation_enabled};
use crate::trace_reader::TraceReader;
// use crate::response::{};
use crate::dap_types;
// use crate::dap_types::Source;
use crate::step_lines_loader::StepLinesLoader;

/// The `Location.sourceGeneration` every materialized recording reports.
///
/// A `.ct` container holds exactly one revision of each recorded path, and the
/// three places this engine builds a `Location` (`db.rs`, `event_db.rs`,
/// `task.rs`) all set `source_generation: 0`. Naming that here, once, is what
/// lets [`Handler::source`] tell a client WHICH revision it just served
/// instead of leaving the client to assume it got the one it asked for.
///
/// When the engine grows per-generation source storage — the live-HCR case,
/// where a patched generation's text is not in the container at all — this is
/// the constant that stops being one.
pub const RECORDED_SOURCE_GENERATION: i64 = 0;
use crate::task::{self, Breakpoint, GlobalCallLineIndex, HistoryResult, StringAndValueTuple, TraceKind};
use crate::task::{
    Action, Call, CallArgsUpdateResults, CallLine, CallLineContentKind, CallSearchArg, CallSearchResponseBody,
    CalltraceLoadArgs, CalltraceNonExpandedKind, CollapseCallsArgs, CoreTrace, CtLoadFlowArguments, DapTracepoint,
    DbEventKind, FlowMode, FlowUpdate, FrameInfo, FunctionLocation, GoToTicksArguments, HistoryUpdate, Instruction,
    Instructions, JumpBehaviour, LoadHistoryArg, LoadStepLinesArg, LoadStepLinesUpdate, LocalStepJump, Location,
    MoveState, NO_ADDRESS, NO_PATH, NO_POSITION, NO_STEP_ID, Notification, NotificationKind, ProgramEvent,
    RRGDBStopSignal, RRTicks, RegisterEventsArg, RunTracepointsArg, SourceCallJumpTarget, SourceLocation, StepArg,
    Stop, StopType, Task, TraceUpdate, TracepointId, TracepointResults, TracepointResultsAggregate, UpdateTableArgs,
    Variable,
};
use crate::terminal_lines::CachedTerminalLines;
use crate::tracepoint_interpreter::TracepointInterpreter;
use crate::value::{Type, Value, to_ct_value};
use crate::value_budget;

const TRACEPOINT_RESULTS_LIMIT_BEFORE_UPDATE: usize = 5;

/// How many flows' uncut values `ct/load-flow-value-elements` can still
/// answer from: one per open editor, roughly, before the oldest is dropped.
const MAX_FLOWS_HELD_BACK: usize = 4;

/// The geid a launched session opens at, when set: the environment variable
/// `ct host` exports from a manifest's `replay_start.geid` and the replay
/// agent sets on the hosted replay (codetracer-pm `spec/CLI/ct/host.md`, "The
/// start position"). Read by [`Handler::run_to_launch_position`].
pub const START_GEID_ENV: &str = "CODETRACER_START_GEID";

/// The start geid an environment value names: `Ok(None)` when it is unset or
/// blank, the geid when it is an unsigned integer, and an error naming the
/// variable and the value otherwise. Whether the geid is a position the
/// replay can reach is the replay's to answer (a native replay refuses geid 0
/// as it refuses any other geid it cannot stop after), not the parser's: a
/// correlation coordinate for a materialized trace may be 0, and such a
/// replay does not seek to it at all.
pub fn start_geid_from(value: Option<&str>) -> Result<Option<u64>, String> {
    let Some(text) = value.map(str::trim).filter(|text| !text.is_empty()) else {
        return Ok(None);
    };
    match text.parse::<u64>() {
        Ok(geid) => Ok(Some(geid)),
        Err(_) => Err(format!(
            "the session's start position {START_GEID_ENV}={text:?} is not an unsigned integer geid; \
             the session is at the recording's entry instead"
        )),
    }
}

/// Resolve the personal-overrides path for origin patterns per spec §7.4.
///
/// Honours `$XDG_CONFIG_HOME` when set; otherwise falls back to
/// `$HOME/.config/codetracer/origin-patterns.toml`. Returns `None` only
/// when neither variable is set (an unusual hermetic environment) — in
/// every other case we return a path, and the caller is responsible for
/// gating on `.exists()`.
fn personal_origin_patterns_path() -> Option<std::path::PathBuf> {
    // `$CODETRACER_HOME/config`, else `$XDG_CONFIG_HOME/codetracer`, else
    // `$HOME/.config/codetracer` (`ct_home::config_dir`).
    if let Some(dir) = ct_home::config_dir() {
        return Some(dir.join("origin-patterns.toml"));
    }
    None
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McrLiveStepArguments {
    pub action: String,
    #[serde(default)]
    pub thread_id: Option<u64>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McrRestoreAtArguments {
    #[serde(alias = "rr_ticks")]
    pub rr_ticks: u64,
    #[serde(default)]
    pub jump_to_live: bool,
}

#[derive(Debug, Deserialize)]
pub struct SeekToGeidArguments {
    pub geid: u64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct RecordingHeadResponse {
    rr_ticks: u64,
    recording_head: u64,
    head: u64,
}

/// Adapts whichever replay engine is in play to the two questions the
/// shared data-breakpoint admission rules ask of a backend.
///
/// The rules live in `ct-data-breakpoints`, a leaf crate the daemon's
/// mock DAP backend links against too.  Keeping the backend-dependent
/// surface down to these two questions is what makes "the mock and the
/// real backend agree" a checkable property rather than a hope.
pub struct ReplayVocabulary<'a>(pub &'a dyn crate::replay::ReplaySession);

impl ct_data_breakpoints::TraceVocabulary for ReplayVocabulary<'_> {
    fn has_per_step_values(&self) -> bool {
        self.0.has_per_step_values()
    }
    fn knows_variable(&self, name: &str) -> bool {
        self.0.knows_variable(name)
    }
}

#[derive(Debug)]
pub struct Handler {
    /// Abstracted read-only access to trace data.
    ///
    /// Shared via `Arc` so that `MaterializedReplaySession` (and other consumers) can hold
    /// a reference to the same reader without cloning the underlying data.
    pub reader: Arc<dyn TraceReader>,
    pub step_id: StepId,
    pub last_location: Location,
    // pub sender_tx: mpsc::Sender<Response>,
    pub indirect_send: bool,
    // pub sender: sender::Sender,
    pub event_db: EventDb,
    pub flow_preloader: FlowPreloader,
    pub expr_loader: ExprLoader,
    pub calltrace: Calltrace,
    pub step_lines_loader: StepLinesLoader,
    pub trace: CoreTrace,
    pub dap_client: DapClient,
    pub resulting_dap_messages: Vec<DapMessage>,
    pub raw_diff_index: Option<String>,
    pub previous_step_id: StepId,
    /// Per-source breakpoint registry keyed by `(path, line, column)`.
    ///
    /// M1 extends the legacy `(path, line)` key with an optional
    /// column so multiple statements that share a line (the headline
    /// minified-JS case) can each carry their own breakpoint.  A
    /// `column = None` entry preserves the legacy line-only behaviour
    /// — DAP clients that omit `column` continue to stop at the start
    /// of the line.
    pub breakpoints: HashMap<(String, i64, Option<i64>), Vec<Breakpoint>>,

    /// M10 — Per-source DAP-pipeline tracepoint (logpoint) registry
    /// keyed by `(path, line, column)`.  Mirrors `breakpoints` so the
    /// per-source clear path on `setBreakpoints` follows the same
    /// pattern.  Each entry holds the `DapTracepoint` records the
    /// replay engine returned from `add_tracepoint`.
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M10.
    pub tracepoints: HashMap<(String, i64, Option<i64>), Vec<DapTracepoint>>,

    pub trace_kind: TraceKind,
    pub replay: Box<dyn ReplaySession>,
    pub ct_rr_args: RecreatorArgs,

    pub initialized: bool,

    /// Cached list of all program events loaded from the trace.
    ///
    /// Populated on the first `ct/event-load` request and reused for
    /// subsequent paginated requests so that `replay.load_events()` is
    /// only called once.  This avoids the >30s timeout that occurs when
    /// every `ct/py-events` request re-reads all events from disk.
    cached_events: Option<Vec<ProgramEvent>>,
    /// `cached_events` ordered by tick, each with the largest recorded index
    /// at or before it — what answers "the last event at or before this tick"
    /// (`ct/event-load`'s `indexAtTick`) by binary search instead of a scan of
    /// the whole log on every move. Built on first use, dropped with the
    /// cache it indexes.
    event_tick_index: Option<Vec<(i64, usize)>>,
    /// The last `ct/load-locals` answer before the budget cut it, and the tick
    /// it is about: `ct/load-value-elements` slices from it, so "Load More"
    /// re-reads nothing from the trace.
    full_locals: Option<(i64, Vec<Variable>)>,
    /// The uncut values behind the previews of the last few flows sent, by
    /// the flow's `location.rrTicks`, newest last:
    /// `ct/load-flow-value-elements` slices from them. A few, not one,
    /// because each editor loads its own flow.
    flow_held_back: std::collections::VecDeque<(i64, crate::value_budget::HeldBackValues)>,

    /// Cached list of terminal-output (Write) events, populated lazily by
    /// `load_terminal()`.
    ///
    /// Recreator sessions obtain events from the replay worker; their reader
    /// does not contain the recorded event log. Materialized sessions can scan
    /// `reader.events()` directly without loading other event types.
    /// When `cached_events` is already populated, Write events are extracted
    /// from it instead. Both routes build the rows with
    /// `program_event_of_record`, so they agree. Every (re)load of
    /// `cached_events` drops this cache.
    cached_terminal_events: Option<Vec<ProgramEvent>>,

    /// Cached thread descriptors returned by `collect_thread_descriptors()` for
    /// non-live recordings so repeated `ct/listProcesses` and `threads` queries
    /// across multi-trace sessions do not repeat worker IPC round-trips.
    cached_thread_descriptors: Option<Vec<(u32, String)>>,

    /// The terminal output split into lines (`ct/load-terminal-lines`), with
    /// each write's text and tick; built from `cached_terminal_events` and
    /// dropped with it.
    cached_terminal_lines: Option<CachedTerminalLines>,
    /// A native (rr) recording's whole call tree, as rows in pre-order, and
    /// the number of calls the search counted: built once, on the first
    /// `ct/load-calltrace-section` that asks for it (`wholeTree`).
    native_call_tree: Option<(Vec<CallLine>, usize)>,

    /// Macro sourcemaps loaded from the trace directory.
    /// Used for resolving macro expansion locations (ALT+E shortcut).
    pub macro_sourcemaps: MacroSourceMapCollection,

    /// Per-trace Source Map V3 cache.
    ///
    /// Populated lazily at trace-open time by [`Handler::load_sourcemaps`]:
    /// for every recorded source path that has either a sibling
    /// `<path>.map` file or a `//# sourceMappingURL=` comment, the
    /// parsed [`sourcemap_translate::SourcemapIndex`] is cached here
    /// keyed by `PathId`. The DAP `stackTrace` handler consults this
    /// cache to translate recorded minified `(file, line, column)`
    /// coordinates back to the original source.
    ///
    /// Spec: `codetracer-specs/Planned-Features/Column-Aware-Tracing-And-Deminification.milestones.org` §P3.
    pub sourcemap_cache: SourcemapCache,

    /// Optional cache directory the sourcemap translator writes
    /// materialised inline `sourcesContent` to.  Populated by
    /// [`Handler::load_sourcemaps`] with the trace directory path so
    /// the original (unminified) source files land alongside the
    /// trace data.  `None` when the trace was opened without a
    /// filesystem path (e.g. WASM/VFS replay).
    pub sourcemap_cache_dir: Option<std::path::PathBuf>,

    /// Per-session cache of computed `OriginSummary` values keyed by
    /// `(variable_id, step_id)` per spec §3.2.3 / M2 deliverable
    /// "Backend caches summaries per `(variable_id, step_id)` within a
    /// session to avoid recomputing on every navigation". The cache
    /// lives on the `Handler` (rather than on `MaterializedReplaySession`)
    /// because the handler is the natural session-scope owner —
    /// `MaterializedReplaySession` is also instantiated inside
    /// `load_flow` as a side replay (`Handler::load_flow`), and we
    /// explicitly want the cache to be shared across both the primary
    /// replay and any side replays that compute origins for the same
    /// `(variable, step)` pair.
    pub(crate) origin_summary_cache: HashMap<(usize, i64), task::OriginSummary>,

    /// Counter — increments once per *actual* origin-chain build
    /// (cache miss) inside `build_origin_summary_for_local_at`. Used
    /// by the M2 cache-hit verification test
    /// (`test_load_locals_origin_summary_populated`) to prove the
    /// `(variable_id, step_id)` cache is consulted. Stays on the
    /// public type because it is a real signal — internal benchmarks
    /// and future telemetry can read it too.
    pub origin_summary_chain_builds: std::sync::atomic::AtomicUsize,

    /// The cancellation token of the `ct/load-flow` this handler is serving,
    /// set by the `flow` task thread for the duration of one request
    /// (`flow_supersession`). A newer request of the same `flowMode`
    /// supersedes the flow: its replay stops at once and [`Handler::load_flow`]
    /// delivers nothing. `None` outside a flow and on the browser path.
    pub flow_cancel: Option<crate::flow_supersession::FlowCancel>,

    /// M21 — optional in-handler [`OriginMetadataDecoder`] used by
    /// materialized traces that ship the M19 metadata namespace.
    /// The browser-replay (Emulator) backend exposes its decoder
    /// through `EmulatorReplaySession::origin_metadata_decoder`; for
    /// materialized traces (where there's no session to hang the
    /// decoder off) the handler holds the slot directly. Test
    /// fixtures call [`Handler::install_materialized_origin_metadata_decoder`]
    /// to seed it. The recorder-driven boot path lands with the
    /// materialized recorder follow-on noted in M19's status block.
    pub(crate) materialized_origin_metadata_decoder: Option<crate::origin_metadata_indexer::OriginMetadataDecoder>,

    /// M21 — lazily computed pattern-fingerprint cache used by the
    /// placeholder fast-path. The fingerprint is invariant for the
    /// session (patterns don't reload), so we cache it once and reuse
    /// it across every `ct/load-history` / `ct/load-flow` per-entry
    /// placeholder. Without this cache, a 10 000-entry history pays
    /// 10 000 TOML reads + classifier-pattern walks — the M21
    /// performance budget (≤ 700 ms) is unreachable.
    pub(crate) cached_patterns_fingerprint: Option<String>,

    /// M25b — instrumentation counter incremented each time the
    /// marker decoder runs against an event's `metadata` slot inside
    /// `event_load`. The DAP test
    /// `test_dap_event_log_marker_response_serves_from_cache_post_load`
    /// asserts this counter does **not** advance on repeat
    /// `ct/event-load` calls — proving the marker rows are served
    /// from the same in-memory `cached_events` slice without re-
    /// decoding the metadata blob a second time.
    pub marker_decode_calls: std::sync::atomic::AtomicUsize,

    /// M25b — cached marker-row projection over `cached_events`.
    /// Built once on the first `event_load` call after `cached_events`
    /// is populated; subsequent `ct/event-load` requests serve from
    /// this slice verbatim, satisfying the §3.2.1 one-time-evaluation
    /// contract at the DAP layer.
    pub(crate) cached_marker_rows: Option<Vec<MarkerEventRow>>,

    /// M3 — Column-Aware-Replay-Navigation §M3.  Absolute path of the
    /// recorder-baked formatted ``srcview`` the user is currently
    /// looking at, or ``None`` when the GUI is showing the recorded
    /// minified coordinates directly.
    ///
    /// When ``Some(path)`` the [`Handler::next_dap`] runner reroutes
    /// step-over: instead of advancing one recorded /minified/ line
    /// per press (which for a 100KB one-liner bundle means "step
    /// through the entire program"), it advances until the next
    /// recorded step's projection through the sourcemap_cache lands
    /// at a different /formatted/ ``(line, column)`` tuple — i.e.
    /// one formatted line (or, under ``granularity:"statement"``,
    /// one formatted statement) per press.  This is the whole point
    /// of M3: users debugging a minified bundle in formatted view get
    /// a step granularity that matches what they see on screen.
    ///
    /// Toggling between minified and formatted view is GUI state, so
    /// the field is updated via the
    /// ``ct/set-active-source-view`` DAP request rather than baked into
    /// every individual step request — the runner consults
    /// the active path at dispatch time.
    pub active_source_view_path: Option<String>,

    /// RS-M2 — the recording's directory, recorded at trace-open time by
    /// [`Handler::set_trace_folder`] so `ct/load-request-spans` can find the
    /// `.ct` container (and, for a pre-cutover session, the legacy sidecar next
    /// to it).
    ///
    /// A path and nothing more: opening a trace deliberately does NOT touch the
    /// span stream. See `set_trace_folder` for why. `None` when the session was
    /// opened without a filesystem path (WASM / VFS replay), in which case
    /// `ct/load-request-spans` reports the absence rather than guessing.
    pub trace_folder: Option<std::path::PathBuf>,
    /// The recording's async continuation links and fork-join groups
    /// (`async_continuation::AsyncLinkIndex`), built on the first async query
    /// and reused until the step count or the trace folder changes. Keyed by
    /// `(step_count, trace_folder)` it was built for.
    async_link_index: Option<(
        usize,
        Option<std::path::PathBuf>,
        Arc<crate::async_continuation::AsyncLinkIndex>,
    )>,

    /// Explicit replay request-follow policy. Kept separate from debugger
    /// live mode: following a container grants no live process controls.
    pub follow_request_spans: bool,

    /// RS-M3 — the live Request-panel tail, held across `ct/load-request-spans-since`
    /// calls so a poll decodes only the span chunks sealed since the last one.
    ///
    /// `None` until the first delta poll (opening a trace must not touch the
    /// span stream — see `set_trace_folder`), and re-created whenever
    /// [`Handler::trace_folder`] names a different recording, because a cursor
    /// is meaningless against a different container. Everything else the tail
    /// invalidates itself; see [`crate::request_spans::RequestSpanTail`].
    pub request_span_tail: Option<crate::request_spans::RequestSpanTail>,

    /// §5.2 — filesystem root of the `.gd` (and any other) sources the `.ct`
    /// container BUNDLED, once extracted at trace open by
    /// [`Handler::load_bundled_sources`]. Populated only when the container
    /// ships raw source views (Godot GDScript traces bundle `res://` sources
    /// so they resolve without the original project checkout —
    /// Mixed-Native-GDScript-Debugging §3.2 / §5.2).
    ///
    /// When set, [`Handler::meta_dat_sources_root`] returns this directory so
    /// the value-origin classifier's bundled-source probe (spec §6.1) reads the
    /// self-contained copy. `None` for traces that carry no bundled sources, in
    /// which case the resolver falls back to the recorded-workdir probe /
    /// on-disk source files exactly as before.
    pub bundled_sources_root: Option<std::path::PathBuf>,

    /// Where this session may read source text from (see
    /// [`crate::source_access`]): the host-read setting from the `launch`
    /// argument `hostSourceReads`, and the roots of the recording's own
    /// copies. Shared with every source loader of the session: the handler's,
    /// the flow preloader's and the replay session's own.
    pub source_access: SourceAccessHandle,

    /// IS-M2 — the container's **VM crossing spans**, cached once at trace open.
    ///
    /// Loaded by [`Handler::load_crossing_spans`] (filtered to
    /// [`crate::mixed_altitude::is_vm_crossing_span`]) from the CTFS span stream
    /// so the per-move active-altitude computation in [`Handler::complete_move`]
    /// is a pure, allocation-free scan over an already-settled `Vec` rather than
    /// a fresh reader open on every step. A container with **no** span stream
    /// (every standalone materialized trace) leaves this empty, so
    /// [`crate::mixed_altitude::active_altitude`] reports `Native` for every
    /// step and standalone behaviour is unchanged.
    ///
    /// Spec: `codetracer-specs/Planned-Features/Mixed-Trace-Implicit-Switch.md` §2.
    pub crossing_spans: Vec<SpanRecord>,
    /// Unified chronology spans (HTTP requests, on-chain tx, P2P, process descriptors)
    /// settled from the container's span stream at trace open.
    pub chronology_spans: Vec<SpanRecord>,
    /// Single-trace cached streaming sequence diagram model (used when
    /// `ct/sequence-diagram-load` is served directly by a single `Handler`).
    pub cached_sequence_diagram: Option<crate::sequence_diagram::StreamingSequenceModel>,

    /// IS-M2 — the deliberate-descent override carried across moves (spec §2, P3).
    ///
    /// Default (no override) for now: the deliberate-descent gesture is the
    /// deferred IS-M2 frontend half. Kept on the session so the P1 rule in
    /// [`Handler::complete_move`] already consults it and the P3 wiring lands
    /// additively later.
    pub altitude_state: AltitudeState,

    /// Last `(requested_ticks, landed_step_id)` completed by `goto_ticks`.
    /// Lets repeat cross-process correlation jumps skip redundant `SeekToTicks`
    /// when this recording's worker is still parked at the same landing stop.
    pub(crate) last_goto_ticks: Option<(i64, StepId)>,
}

/// M25b — Event-Log marker row returned by `ct/event-load`. The
/// frontend decodes the `MarkerPayload` from this struct rather than
/// re-decoding the raw `ProgramEvent.metadata` JSON. Carries the
/// originating row's `event_index` so the consumer can correlate the
/// marker metadata back to the standard event row.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarkerEventRow {
    /// Index into the `events: [...]` array on the same response — the
    /// frontend joins marker metadata to standard event rows via this
    /// field rather than the more brittle `(path, line, rrTicks)`
    /// triple.
    pub event_index: usize,
    pub marker_id: usize,
    pub boundary_id: String,
    pub direction: String,
    pub key_text: String,
    pub key_value: String,
    pub show_text: Option<String>,
    pub show_value: Option<String>,
    pub description: Option<String>,
    pub format: Option<String>,
    pub source_path: String,
    pub source_line: usize,
    pub step_id: i64,
}

/// M25b — `ct/pairIndexLookup` request arguments. The frontend
/// supplies the `(boundary_id, direction, key_value)` triple and gets
/// back the list of counterparts (Recv firings when querying from a
/// Send marker, and vice versa) per spec §5.3.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairIndexLookupArguments {
    pub boundary_id: String,
    pub direction: String,
    pub key_value: String,
}

/// M25b — One counterpart entry returned by `ct/pairIndexLookup`.
/// Shape kept symmetric with `MarkerEventRow` so a single frontend
/// row-mapper can populate the Event Log columns regardless of
/// whether the row originated from `ct/event-load` or the lookup.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairIndexCounterpart {
    pub recording_id: String,
    /// Optional manifest role of the counterpart trace (e.g.
    /// `"lighthouse-cl"`, `"prysm-cl"`). Populated on session-wide
    /// lookups so 1:N multicast pickers can label peer targets directly.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    pub step_id: i64,
    pub source_path: String,
    pub source_line: usize,
    pub marker_id: usize,
    pub boundary_id: String,
    pub direction: String,
    pub key_text: String,
    pub key_value: String,
    pub show_text: Option<String>,
    pub show_value: Option<String>,
    pub format: Option<String>,
}

// two choices:
//   return results and potentially
//   generate multiple events as a generator
//
// or just use Sender and directly
//   call its methods when needed
//
// e.g.
//
//
// ->
// 1 variant:
//   return type -> Message
//
// 2 variant:
//   receives sender as arg
//   sender.

/// What `ct/event-load`'s `search` matches of a marker row, lower-cased: its
/// boundary, correlation key name/value, shown value, and description.
/// Each is separated by `\n`, so a query cannot accidentally match across fields.
fn marker_search_text(row: &MarkerEventRow) -> String {
    let mut text = format!("{}\n{}\n{}", row.boundary_id, row.key_text, row.key_value);
    if let Some(show_text) = &row.show_text {
        text.push('\n');
        text.push_str(show_text);
    }
    if let Some(show) = &row.show_value {
        text.push('\n');
        text.push_str(show);
    }
    if let Some(desc) = &row.description {
        text.push('\n');
        text.push_str(desc);
    }
    text.to_lowercase()
}

/// Case-insensitive live-search predicate for `ct/event-load`.
///
/// Matches across message (`content`), source path, category, semantic kind,
/// process name, schema id, status label, correlation marker text (boundary,
/// key, value, show), structured `fields` (both key and value), and metadata.
pub(crate) fn event_matches_search(event: &ProgramEvent, marker_text: Option<&str>, query_lower: &str) -> bool {
    if query_lower.is_empty() {
        return true;
    }
    if event.content.to_lowercase().contains(query_lower)
        || event.high_level_path.to_lowercase().contains(query_lower)
        || event.category.as_str().contains(query_lower)
        || (!event.semantic_kind.is_empty() && event.semantic_kind.to_lowercase().contains(query_lower))
        || (!event.process_name.is_empty() && event.process_name.to_lowercase().contains(query_lower))
        || (!event.schema_id.is_empty() && event.schema_id.to_lowercase().contains(query_lower))
        || (!event.status_label.is_empty() && event.status_label.to_lowercase().contains(query_lower))
        || (!event.metadata.is_empty() && event.metadata.to_lowercase().contains(query_lower))
    {
        return true;
    }
    if event
        .fields
        .iter()
        .any(|(k, v)| k.to_lowercase().contains(query_lower) || v.to_lowercase().contains(query_lower))
    {
        return true;
    }
    marker_text.is_some_and(|text| text.contains(query_lower))
}

fn decode_event_log_marker_payload(
    event: &ProgramEvent,
    marker_id: usize,
) -> Option<crate::correlation_markers::MarkerPayload> {
    if let Some(payload) = crate::correlation_markers::MarkerPayload::decode(&event.metadata) {
        return Some(payload);
    }

    let metadata: serde_json::Value = serde_json::from_str(&event.metadata).ok()?;
    let direction = metadata
        .get("direction")
        .or_else(|| metadata.get("kind"))
        .and_then(serde_json::Value::as_str)
        .and_then(crate::correlation_markers::MarkerDirection::parse)?;
    let boundary_id = metadata
        .get("boundary")
        .or_else(|| metadata.get("boundary_id"))
        .and_then(serde_json::Value::as_str)?
        .to_string();

    let content: serde_json::Value = serde_json::from_str(&event.content).ok()?;
    let key_value = match content.get("key").map(|value| match value {
        serde_json::Value::String(text) => text.clone(),
        other => other.to_string(),
    }) {
        Some(k) => k,
        None if direction.allows_empty_key() => String::new(),
        None => return None,
    };
    let show_value = content
        .get("payload")
        .or_else(|| content.get("show"))
        .map(|value| match value {
            serde_json::Value::String(text) => text.clone(),
            other => other.to_string(),
        });

    Some(crate::correlation_markers::MarkerPayload {
        marker_id,
        boundary_id,
        direction,
        key_text: "key".to_string(),
        key_value,
        show_text: show_value.as_ref().map(|_| "payload".to_string()),
        show_value,
        description: None,
        format: Some("text".to_string()),
    })
}

#[allow(clippy::expect_used)]
impl Handler {
    fn is_live_recreator_session(&self) -> bool {
        self.trace_kind == TraceKind::Recreator
            && (self.ct_rr_args.live_program.is_some() || self.ct_rr_args.live_recording_dir.is_some())
    }

    pub fn new(trace_kind: TraceKind, ct_rr_args: RecreatorArgs, db: Box<Db>) -> Handler {
        Self::construct(trace_kind, ct_rr_args, db, false)
    }

    pub fn construct(trace_kind: TraceKind, ct_rr_args: RecreatorArgs, db: Box<Db>, indirect_send: bool) -> Handler {
        // Wrap the Db in an InMemoryTraceReader so that all code goes through
        // the TraceReader abstraction. Direct Db access is available via
        // All trace data access goes through the TraceReader trait.
        let reader: Arc<dyn TraceReader> = Arc::new(InMemoryTraceReader::new(*db));
        Self::construct_with_reader(trace_kind, ct_rr_args, reader, indirect_send)
    }

    /// Build a `Handler` from a pre-constructed [`TraceReader`].
    ///
    /// This is the common path that both `construct` (in-memory Db) and the
    /// CTFS-backed reader use.  The caller is responsible for building the
    /// appropriate `Arc<dyn TraceReader>` (e.g. `InMemoryTraceReader` for
    /// legacy traces, `CTFSTraceReader` for `.ct` containers).
    pub fn construct_with_reader(
        trace_kind: TraceKind,
        ct_rr_args: RecreatorArgs,
        reader: Arc<dyn TraceReader>,
        indirect_send: bool,
    ) -> Handler {
        Self::construct_with_reader_and_source_access(
            trace_kind,
            ct_rr_args,
            reader,
            indirect_send,
            SourceAccess::default(),
        )
    }

    /// [`Self::construct_with_reader`] for a session with a source-reading
    /// rule (see [`crate::source_access`]). The rule is in force before the
    /// handler reads any source, construction included.
    pub fn construct_with_reader_and_source_access(
        trace_kind: TraceKind,
        ct_rr_args: RecreatorArgs,
        reader: Arc<dyn TraceReader>,
        indirect_send: bool,
        source_access: SourceAccess,
    ) -> Handler {
        let replay: Box<dyn ReplaySession> = if trace_kind == TraceKind::Materialized {
            Box::new(MaterializedReplaySession::new(Arc::clone(&reader)))
        } else {
            // Recreator (RR) — drives an out-of-process replay worker.
            // Emulator-kind handlers must go through
            // `construct_with_replay`, where the caller supplies the
            // pre-built `EmulatorReplaySession`.
            Box::new(RecreatorReplaySession::with_reserved_index(
                &ct_rr_args.name,
                ct_rr_args.clone(),
            ))
        };
        Self::construct_with_replay_and_source_access(
            trace_kind,
            ct_rr_args,
            reader,
            replay,
            indirect_send,
            source_access,
        )
    }

    /// Build a `Handler` from a pre-constructed [`TraceReader`] AND a
    /// pre-constructed [`ReplaySession`].
    ///
    /// This is the entry point used by the F5c-4 WASM browser-replay
    /// pathway: the MCR-aware [`crate::emulator_session::
    /// EmulatorReplaySession`] is built directly from CTFS bytes by
    /// `setup_from_vfs` and handed in here together with a placeholder
    /// `InMemoryTraceReader` for the empty-DB code paths
    /// (`Calltrace::new`, `initialize_breakpoint_cache`, etc.) that the
    /// rest of the handler still touches.
    ///
    /// Callers should pair `trace_kind == TraceKind::Emulator` with an
    /// [`crate::emulator_session::EmulatorReplaySession`]; the DAP
    /// handlers (`stack_trace`, `scopes`, `variables`) branch on
    /// `TraceKind::Emulator` to surface the trait-derived state rather
    /// than reading from the materialised DB-backed `reader`.
    pub fn construct_with_replay(
        trace_kind: TraceKind,
        ct_rr_args: RecreatorArgs,
        reader: Arc<dyn TraceReader>,
        replay: Box<dyn ReplaySession>,
        indirect_send: bool,
    ) -> Handler {
        Self::construct_with_replay_and_source_access(
            trace_kind,
            ct_rr_args,
            reader,
            replay,
            indirect_send,
            SourceAccess::default(),
        )
    }

    /// [`Self::construct_with_replay`] for a session with a source-reading
    /// rule. Every source loader the handler holds, and the ones `replay`
    /// makes for itself, share one [`SourceAccessHandle`] holding it, made
    /// here before the first source read (`StepLinesLoader::new` reads every
    /// stepped file).
    pub fn construct_with_replay_and_source_access(
        trace_kind: TraceKind,
        ct_rr_args: RecreatorArgs,
        reader: Arc<dyn TraceReader>,
        mut replay: Box<dyn ReplaySession>,
        indirect_send: bool,
        source_access: SourceAccess,
    ) -> Handler {
        let source_access = SourceAccessHandle::new(source_access);
        replay.set_source_access(source_access.clone());
        let mut flow_preloader = FlowPreloader::new();
        flow_preloader.set_source_access(source_access.clone());
        let mut sourcemap_cache = SourcemapCache::new();
        sourcemap_cache.set_host_reads(source_access.get().host_reads);
        let calltrace = Calltrace::new(&*reader);
        let trace = CoreTrace::default();
        let mut expr_loader = ExprLoader::with_source_access(trace.clone(), source_access.clone());
        let step_lines_loader = StepLinesLoader::new(&*reader, &mut expr_loader);
        // A materialized trace can begin with reload annotations.
        let initial_step_id = reader.first_step_id().unwrap_or(StepId(0));
        let mut handler = Handler {
            trace_kind,
            reader,
            step_id: initial_step_id,
            last_location: Location {
                key: format!("{}", NO_KEY.0),
                ..Location::default()
            },
            indirect_send,
            // sender,
            event_db: EventDb::new(),
            flow_preloader,
            expr_loader,
            trace,
            calltrace,
            step_lines_loader,
            dap_client: DapClient::default(),
            previous_step_id: initial_step_id,
            breakpoints: HashMap::new(),
            tracepoints: HashMap::new(),
            replay,
            ct_rr_args,
            resulting_dap_messages: vec![],
            raw_diff_index: None,
            initialized: false,
            cached_events: None,
            event_tick_index: None,
            full_locals: None,
            flow_held_back: std::collections::VecDeque::new(),
            cached_terminal_events: None,
            cached_thread_descriptors: None,
            cached_terminal_lines: None,
            native_call_tree: None,
            macro_sourcemaps: MacroSourceMapCollection::default(),
            sourcemap_cache,
            sourcemap_cache_dir: None,
            origin_summary_cache: HashMap::new(),
            origin_summary_chain_builds: std::sync::atomic::AtomicUsize::new(0),
            flow_cancel: None,
            materialized_origin_metadata_decoder: None,
            cached_patterns_fingerprint: None,
            marker_decode_calls: std::sync::atomic::AtomicUsize::new(0),
            cached_marker_rows: None,
            active_source_view_path: None,
            trace_folder: None,
            async_link_index: None,
            follow_request_spans: std::env::var("CT_FOLLOW_REQUEST_SPANS").as_deref() == Ok("1"),
            request_span_tail: None,
            bundled_sources_root: None,
            source_access,
            crossing_spans: Vec::new(),
            chronology_spans: Vec::new(),
            cached_sequence_diagram: None,
            altitude_state: AltitudeState::default(),
            last_goto_ticks: None,
        };
        handler.initialize_breakpoint_cache();
        handler
    }
    // TODO

    // load-calltrace parameters
    // <- calltrace-update 1
    // <- ..

    // normal workflow
    //
    // -> from local db/trace: trace source folders
    // start-0
    // run-to-entry-0 -> CompleteMove event
    //   load-locals-0 ->
    //   load-callstack-0 ->
    //   load-flow-0 ->
    // step-0 <parameters> -> CompleteMove event
    //  ..

    // TaskId, EventId c-style-enums
    // rust-style enums

    //TaskKind::LoadLocals
    //TaskResult::LoadLocals(HashMap<..>) -> load-locals

    fn load_location(&self, step_id: StepId) -> Location {
        let step_id_int = step_id.0;
        let Some(step_record) = self.reader.step(step_id) else {
            return Location {
                rr_ticks: RRTicks(step_id_int),
                ..Location::default()
            };
        };
        let path = format!(
            "{}",
            self.reader
                .workdir()
                .join(self.reader.path(step_record.path_id).unwrap_or(""))
                .display()
        );
        let line = step_record.line.0;
        let call_key = step_record.call_key;
        let call_key_int = call_key.0;

        assert!(call_key_int >= 0);

        let function_name = if step_record.call_key != NO_KEY {
            let call = self.reader.call(call_key).expect("load_location: invalid call_key");
            let function = self
                .reader
                .function(call.function_id)
                .expect("load_location: invalid function_id");
            function.name.clone()
        } else {
            "<unknown>".to_string()
        };
        let call_key_text = format!("{call_key_int}");
        let global_call_key_text = format!("{}", step_record.global_call_key.0);
        let callstack_depth = 0; // TODO
        Location::new(
            &path,
            line,
            RRTicks(step_id_int),
            &function_name,
            &call_key_text,
            &global_call_key_text,
            callstack_depth,
        )
    }

    pub fn reset_dap(&mut self) {
        self.resulting_dap_messages = vec![];
    }

    // fn send_dap(&mut self, dap_message: &DapMessage) -> Result<(), Box<dyn Error>> {
    //     self.resulting_dap_messages.push(dap_message.clone());
    //     Ok(())
    // }

    pub fn respond_dap<T: Serialize>(
        &mut self,
        request: dap::Request,
        value: T,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let response = DapMessage::Response(dap::Response {
            base: dap::ProtocolMessage {
                seq: self.dap_client.seq, // actually patched by `patch_message_seq` in the sending thread in `src/dap_server.rs`!
                type_: "response".to_string(),
            },
            request_seq: request.base.seq,
            success: true,
            command: request.command.clone(),
            message: None,
            body: serde_json::to_value(value)?,
        });
        self.dap_client.seq += 1;
        Ok(sender.send(response)?)
    }

    /// Send a FAILED response that still carries a body.
    ///
    /// Returning an `Err` from a handler also reaches the client as
    /// `success: false`, but with `body: {}` and a human-readable `message` and
    /// nothing else — so a client can only distinguish one refusal from another
    /// by matching on prose. When the refusal is a typed outcome the client has
    /// to act on differently (`source`'s "there is no source anywhere for this
    /// path", which is a different row in the client's degraded-state axis from
    /// "this engine cannot answer `source` at all"), the discriminator belongs
    /// in the body as a machine-readable field.
    ///
    /// DAP allows this: an error response's body is `{ error?: Message }`, and
    /// members a client does not know are ignored by every conforming
    /// implementation, exactly as with the `Source` extensions this engine
    /// already sends.
    pub fn respond_dap_failure<T: Serialize>(
        &mut self,
        request: dap::Request,
        message: String,
        value: T,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let response = DapMessage::Response(dap::Response {
            base: dap::ProtocolMessage {
                seq: self.dap_client.seq, // patched by `patch_message_seq` in `src/dap_server.rs`
                type_: "response".to_string(),
            },
            request_seq: request.base.seq,
            success: false,
            command: request.command.clone(),
            message: Some(message),
            body: serde_json::to_value(value)?,
        });
        self.dap_client.seq += 1;
        Ok(sender.send(response)?)
    }

    // will be sent after completion of query
    fn prepare_stopped_event(&mut self, is_main: bool) -> Result<DapMessage, Box<dyn Error>> {
        let reason = if is_main { "entry" } else { "step" };
        // info!("generate stopped event");
        let raw_event = self.dap_client.stopped_event(reason)?;
        info!("raw stopped event: {:?}", raw_event);
        Ok(raw_event)
    }

    fn prepare_complete_move_event(&mut self, move_state: &MoveState) -> Result<DapMessage, Box<dyn Error>> {
        let raw_complete_move_event = self.dap_client.complete_move_event(move_state)?;
        Ok(raw_complete_move_event)
    }

    fn prepare_output_events(&mut self) -> Result<Vec<DapMessage>, Box<dyn Error>> {
        if self.trace_kind == TraceKind::Recreator {
            warn!("prepare_output_events not implemented for rr");
            return Ok(vec![]); // TODO
        }

        if self.step_id.0 > self.previous_step_id.0 {
            let mut raw_output_events: Vec<dap::DapMessage> = vec![];
            for event in self.reader.events().iter() {
                if event.step_id.0 > self.previous_step_id.0 && event.step_id.0 <= self.step_id.0 {
                    // different kind of if-s:
                    //   upper if the event is in the range of the move
                    //   this internal one: for which kinds do we produce dap events
                    #[allow(clippy::collapsible_if)]
                    if let Some(category) = terminal_output_category(event.kind) {
                        let step = *self
                            .reader
                            .step(event.step_id)
                            .expect("prepare_output_events: invalid step_id");
                        info!("generate output event");
                        let raw_output_event = self.dap_client.output_event(
                            category,
                            self.reader.path(step.path_id).unwrap_or(""),
                            step.line.0 as usize,
                            &event.content,
                        )?;
                        info!("raw output event: {:?}", raw_output_event);
                        raw_output_events.push(raw_output_event);
                    }
                }
            }
            Ok(raw_output_events)
        } else {
            Ok(vec![])
        }
    }

    fn prepare_eventual_error_event_message(&mut self) -> Option<String> {
        if self.trace_kind == TraceKind::Recreator {
            warn!("prepare_eventual_error_event_message not implemented for rr");
            return None; // TODO
        }

        let exact = false; // or for now try as flow // true just for this exact step
        let step_events = self.reader.load_step_events(self.step_id, exact);
        // info!("step events for {:?} {:?}", self.step_id, step_events);
        if !step_events.is_empty() && step_events[0].kind == EventLogKind::Error {
            let error_text = &step_events[0].content;
            let error_step_id = step_events[0].step_id;
            Some(format!("recorded error on step #{}: {}", error_step_id.0, error_text))
        } else {
            None
        }
    }

    fn should_reset_flow(&mut self, is_main: bool, location: &Location) -> bool {
        let result = if self.trace_kind == TraceKind::Materialized {
            is_main || location.key != self.last_location.key
        } else {
            is_main
                || (location.function_name != self.last_location.function_name
                    || location.callstack_depth != self.last_location.callstack_depth
                    || location.key != self.last_location.key)
        };
        self.last_location = location.clone();
        result
    }

    /// Tell the client when a step, next or continue ended at a boundary of
    /// the recording: "End of record reached" when it arrived at the end,
    /// "Beginning of record reached" at the start, and "Limit of record at
    /// the end/beginning already reached!" when it started there and could
    /// not move.  The daemon reports the end ones as `endOfTrace` on
    /// `ct/py-navigate`, where the Python API raises `StopIteration`
    /// (codetracer-pm `spec/Planned-Features/CodeTracer-MCP-Server.md`,
    /// "Navigation at the end of a recording").
    ///
    /// A materialized trace knows its first and last steps.  A recreated
    /// (rr) replay knows only whether the position it reports is the end:
    /// [`Location::end_of_trace`], read by `complete_move` into
    /// `last_location`.  `was_at_end` is that flag from before the move, and
    /// `location_reloaded` says whether the move reloaded the position;
    /// without it `last_location` is the one from before the move.
    fn notify_record_limits(
        &mut self,
        original_step_id: StepId,
        was_at_end: bool,
        location_reloaded: bool,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        if self.trace_kind == TraceKind::Materialized {
            if original_step_id == self.step_id {
                let location = if Some(self.step_id) == self.reader.first_step_id() {
                    "beginning"
                } else {
                    "end"
                };
                self.send_notification(
                    NotificationKind::Warning,
                    &format!("Limit of record at the {location} already reached!"),
                    false,
                    sender,
                )?;
            } else if Some(self.step_id) == self.reader.first_step_id() {
                self.send_notification(NotificationKind::Info, "Beginning of record reached", false, sender)?;
            } else if Some(self.step_id) == self.reader.last_step_id() {
                self.send_notification(NotificationKind::Info, "End of record reached", false, sender)?;
            }
        } else if location_reloaded && self.last_location.end_of_trace {
            if was_at_end {
                self.send_notification(
                    NotificationKind::Warning,
                    "Limit of record at the end already reached!",
                    false,
                    sender,
                )?;
            } else {
                self.send_notification(NotificationKind::Info, "End of record reached", false, sender)?;
            }
        }
        Ok(())
    }

    fn complete_move(&mut self, is_main: bool, sender: Sender<DapMessage>) -> Result<(), Box<dyn Error>> {
        info!("complete_move");

        // self.db.load_location(self.step_id, call_key, &mut self.expr_loader),
        let mut location = self.replay.load_location(&mut self.expr_loader)?;
        self.step_id = self.replay.current_step_id();
        self.apply_macro_expansion_level(&mut location);
        // M3 — when the user has toggled into a formatted srcview, the
        // GUI cursor must follow the formatted coordinates the runner
        // is stepping through.  Project the recorded
        // ``(path, line, column)`` through the active view's sourcemap
        // BEFORE the find_function_location pass and downstream flow
        // wiring see it — otherwise the UI cursor would track the
        // minified position while the runner advanced by formatted line.
        //
        // Without an active source view the location flows through
        // unchanged so legacy minified-mode behaviour is preserved
        // (the existing per-stackTrace `apply_sourcemap_translation`
        // path keeps the stack frame view consistent for that mode).
        //
        // Spec:
        //   codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M3.
        if self.active_source_view_path.is_some() {
            let recorded_column = location.column.unwrap_or(1);
            let (translated_path, translated_line, translated_col) =
                self.apply_sourcemap_translation(&location.path, location.line, recorded_column);
            // The stop's source is the formatted view's, at its line: the GUI
            // opens a stop's editor by its high-level path, so that path
            // moves with it (left as the recorded path, the editor showed the
            // minified text under the formatted file's name).
            if location.high_level_path.is_empty() || location.high_level_path == location.path {
                location.high_level_path = translated_path.clone();
                location.high_level_line = translated_line;
            }
            location.path = translated_path;
            location.line = translated_line;
            // Surface the translated column on the existing slot so the
            // ViewModel's ``getCurrentColumn`` accessor (M1) sees the
            // formatted column.  ``apply_sourcemap_translation`` always
            // returns a positive column on a successful projection.
            location.column = Some(translated_col);
        }
        // Preserve the Db-derived function boundaries before find_function_location
        // potentially overwrites them with (0,0) when tree-sitter can't parse the file.
        let db_function_first = location.function_first;
        let db_function_last = location.function_last;
        location = self
            .flow_preloader
            .expr_loader
            .find_function_location(&location, &Line(location.line));
        // When find_function_location returns (0,0) (no tree-sitter data for this
        // language/file), restore the Db-derived boundaries so the downstream
        // load_flow can iterate over all steps in the function.
        if location.function_first == 0 && location.function_last == 0 && db_function_first != 0 {
            location.function_first = db_function_first;
            location.function_last = db_function_last;
        }
        // TODO: change if we need to support non-int keys
        let reset_flow = self.should_reset_flow(is_main, &location);
        info!("  location: {location:?}");

        // Build c_location for sourcemapped languages (e.g. Nim compiled to C).
        // The frontend uses c_location to open the generated-C view (View 1) and
        // the assembly view (View 2) via c_location.asmName (= path:functionName).
        //
        // First, try to use the c_location from the replay session (populated by
        // LoadLocationWithSourcemap for rr-based Nim traces). If not available,
        // derive it from the location's low_level fields (populated when the
        // sourcemap has been applied: low_level_path = generated C, path = Nim).
        let c_location = if let Some(replay_c_loc) = self.replay.last_c_location() {
            replay_c_loc
        } else if !location.low_level_path.is_empty() && location.low_level_path != location.path {
            Location {
                path: location.low_level_path.clone(),
                line: location.low_level_line,
                high_level_path: location.high_level_path.clone(),
                high_level_line: location.high_level_line,
                low_level_path: location.low_level_path.clone(),
                low_level_line: location.low_level_line,
                function_name: location.function_name.clone(),
                function_first: location.function_first,
                function_last: location.function_last,
                source_generation: location.source_generation,
                source_digest: location.source_digest.clone(),
                rr_ticks: location.rr_ticks.clone(),
                ..Location::default()
            }
        } else {
            Location::default()
        };

        let event_log_index = {
            let target_ticks = StepId(location.rr_ticks.0);
            let mut visible_indices = vec![];
            for (i, (_, table_id, event_index)) in self.event_db.global_table.iter().enumerate() {
                let event = self.event_db.get_program_event(table_id, event_index);
                if self.event_db.selected_kinds[event.kind as usize] {
                    visible_indices.push(i);
                }
            }
            if visible_indices.is_empty() {
                0
            } else {
                let idx = visible_indices.binary_search_by(|&i| {
                    let step_id = self.event_db.global_table[i].0;
                    step_id.cmp(&target_ticks)
                });
                match idx {
                    Ok(found_idx) => found_idx as i64,
                    Err(insert_idx) => {
                        if insert_idx == 0 {
                            0
                        } else if insert_idx >= visible_indices.len() {
                            (visible_indices.len() - 1) as i64
                        } else {
                            let idx_left = visible_indices[insert_idx - 1];
                            let idx_right = visible_indices[insert_idx];
                            let diff_left = target_ticks.0 - self.event_db.global_table[idx_left].0.0;
                            let diff_right = self.event_db.global_table[idx_right].0.0 - target_ticks.0;
                            if diff_left <= diff_right {
                                (insert_idx - 1) as i64
                            } else {
                                insert_idx as i64
                            }
                        }
                    }
                }
            }
        };

        // IS-M2 — surface the ACTIVE ALTITUDE for the landing step so the
        // frontend can auto-switch between the VM (GDScript) and native views
        // (spec `Mixed-Trace-Implicit-Switch.md` §2, P1). This is the real-move
        // application of the pure IS-M1 resolver: a scan over the container's
        // cached VM crossing spans ([`Handler::crossing_spans`]), honouring any
        // deliberate-descent override ([`Handler::altitude_state`], P3 — no
        // override yet; that gesture is the deferred frontend half).
        //
        // Additive and self-effacing: a trace with no crossing spans (every
        // standalone materialized trace leaves `crossing_spans` empty) yields
        // `Native` here, and the optional wire fields serialize as absent, so no
        // existing `MoveState` consumer is affected.
        let step = self.step_id.0.max(0) as u64;
        let (active_altitude_field, active_crossing_span_id) = if self.crossing_spans.is_empty() {
            // Fast path for the overwhelmingly common standalone trace: no VM
            // altitude exists, so the fields stay absent on the wire.
            (None, None)
        } else {
            let altitude = active_altitude(&self.altitude_state, &self.crossing_spans, step);
            let span_id = crate::mixed_altitude::innermost_crossing_span(&self.crossing_spans, step).map(|s| s.span_id);
            let label = match altitude {
                Altitude::Vm => "vm",
                Altitude::Native => "native",
            };
            // The innermost covering span is meaningful only while attention is
            // at the VM altitude; a deliberate descent (native inside a span)
            // reports `native` and no span id, matching the frontend's "which
            // frame did we auto-switch into?" question.
            let span_id = match altitude {
                Altitude::Vm => span_id,
                Altitude::Native => None,
            };
            (Some(label.to_string()), span_id)
        };

        let move_state = MoveState {
            status: "".to_string(),
            location,
            c_location,
            main: is_main,
            reset_flow,
            stop_signal: RRGDBStopSignal::OtherStopSignal,
            frame_info: FrameInfo::default(),
            event_log_index,
            active_altitude: active_altitude_field,
            active_crossing_span_id,
        };

        // `initialize` precedes trace selection. Refresh at the stop so
        // launches at an explicit position and switches between recordings
        // expose the capability of the engine currently being shown.
        let instruction_stepping = self.replay.supports_instruction_stepping();
        sender.send(
            self.dap_client
                .instruction_stepping_capabilities_event(instruction_stepping),
        )?;
        let stopped_event = self.prepare_stopped_event(is_main)?;
        let complete_move_event = self.prepare_complete_move_event(&move_state)?;
        let output_events = self.prepare_output_events()?;
        info!("send stopped_event {:?}", stopped_event);
        sender.send(stopped_event)?;
        info!("send complete move event {:?}", complete_move_event);
        sender.send(complete_move_event)?;
        for output_event in output_events {
            sender.send(output_event)?;
        }

        self.previous_step_id = self.step_id;

        // self.send_notification(NotificationKind::Success, "Complete move!", true)?;

        if let Some(error_message) = self.prepare_eventual_error_event_message() {
            self.send_notification(NotificationKind::Error, &error_message, false, sender)?;
        }

        info!("ready complete move");
        Ok(())
    }

    fn is_internal_jit_registration_stop(&mut self) -> Result<bool, Box<dyn Error>> {
        const JIT_DEBUG_REGISTER_CODE: &str = "__jit_debug_register_code";
        let location = self.replay.load_location(&mut self.expr_loader)?;
        if location.function_name == JIT_DEBUG_REGISTER_CODE
            || location.high_level_function_name == JIT_DEBUG_REGISTER_CODE
        {
            return Ok(true);
        }

        let callstack = self.replay.load_callstack()?;
        Ok(callstack
            .last()
            .map(|line| {
                let call = &line.content.call;
                call.raw_name == JIT_DEBUG_REGISTER_CODE
                    || call.location.function_name == JIT_DEBUG_REGISTER_CODE
                    || call.location.high_level_function_name == JIT_DEBUG_REGISTER_CODE
            })
            .unwrap_or(false))
    }

    /// On a live session, continue past the internal JIT debug-symbol
    /// registration stops a step can land on (at most eight).
    ///
    /// The step before this has already moved the replay, and so has every
    /// `Continue` here that succeeded. When one of these calls fails, the
    /// stop the replay was left at is reported before the failure is
    /// returned (see [`Self::report_stop_after_failed_move`]).
    fn skip_internal_jit_registration_stops(&mut self, sender: &Sender<DapMessage>) -> Result<(), Box<dyn Error>> {
        if !self.is_live_recreator_session() {
            return Ok(());
        }
        self.continue_past_internal_jit_registration_stops()
            .map_err(|failure| self.report_stop_after_failed_move(failure, sender.clone()))
    }

    fn continue_past_internal_jit_registration_stops(&mut self) -> Result<(), Box<dyn Error>> {
        for _ in 0..8 {
            if !self.is_internal_jit_registration_stop()? {
                return Ok(());
            }
            info!("continuing internal JIT debug-symbol registration stop");
            if !self.replay.step(Action::Continue, true)? {
                return Ok(());
            }
            self.step_id = self.replay.current_step_id();
        }

        warn!("leaving repeated internal JIT debug-symbol registration stop visible after retry limit");
        Ok(())
    }

    pub fn run_to_entry(
        &mut self,
        _req: dap::Request,
        restore_location: Option<Location>,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        if let Some(location) = restore_location {
            if location.path != NO_PATH && location.line != NO_POSITION {
                self.replay.location_jump(&location)?;
            } else {
                self.replay.run_to_entry()?;
            }
        } else {
            self.replay.run_to_entry()?;
        }
        self.step_id = self.replay.current_step_id();
        self.complete_move(true, sender)?;
        Ok(())
    }

    /// `restart` and `ct/run-to-entry`: go back to the entry and answer.
    ///
    /// [`Handler::run_to_entry`] itself does not answer, because the launch
    /// paths position a session with it too and they have no request of
    /// their own to answer. A request does: the DAP answers every request,
    /// and for `restart` it defines the answer, a `RestartResponse` with no
    /// body (<https://microsoft.github.io/debug-adapter-protocol/specification#Requests_Restart>).
    /// The answer follows the move's `stopped` / `ct/complete-move`, as the
    /// other moves' answers do.
    pub fn run_to_entry_request(
        &mut self,
        req: dap::Request,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        self.run_to_entry(req.clone(), None, sender.clone())?;
        self.respond_dap(req, serde_json::json!({}), sender)
    }

    /// Position a freshly launched session: where a launch opens.
    ///
    /// * A launch carrying a `restoreLocation` (a subsystem restart) goes back
    ///   to that location, exactly as [`Handler::run_to_entry`] always did.
    /// * Otherwise, when the process was started with a start geid
    ///   ([`START_GEID_ENV`], which `ct host` exports from a manifest's
    ///   `replay_start` and the replay agent sets for the queued replay), the
    ///   session opens at that geid: the replay runs to its entry, then seeks
    ///   through the same path as `ct/seek-to-geid`, and the one stop the
    ///   client sees is the one at the geid.
    /// * A start geid the replay cannot reach, or a malformed value, leaves
    ///   the session at the entry and says so in an error notification naming
    ///   the variable, its value and the replay's reason. The recording stays
    ///   usable; only the start position is lost.
    /// * A replay with no geid positions (a materialized trace's,
    ///   [`ReplaySession::serves_geid_positions`]) opens at the entry and
    ///   does not seek: the geid a dive-in carries for such a recording is a
    ///   correlation coordinate, not a position of its replay, so there is
    ///   nothing to refuse and no notification.
    ///
    /// Only the launch reads the start geid. `restart` and `ct/run-to-entry`
    /// keep meaning "the entry".
    ///
    /// Spec: codetracer-pm `spec/CLI/ct/host.md`, "The start position".
    pub fn run_to_launch_position(
        &mut self,
        restore_location: Option<Location>,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let restoring = restore_location
            .as_ref()
            .is_some_and(|location| location.path != NO_PATH && location.line != NO_POSITION);
        let start = if restoring {
            Ok(None)
        } else {
            start_geid_from(std::env::var(START_GEID_ENV).ok().as_deref())
        };
        let geid = match start {
            Ok(Some(geid)) if self.replay.serves_geid_positions() => geid,
            Ok(Some(geid)) => {
                info!(
                    "launch: {START_GEID_ENV}={geid} is not a position of this replay (it serves no geid \
                     positions); opening at the entry"
                );
                return self.run_to_entry(dap::Request::default(), restore_location, sender);
            }
            Ok(None) => return self.run_to_entry(dap::Request::default(), restore_location, sender),
            Err(message) => {
                self.run_to_entry(dap::Request::default(), None, sender.clone())?;
                error!("{message}");
                return self.send_notification(NotificationKind::Error, &message, false, sender);
            }
        };
        info!("launch: opening the session at its start geid {geid} ({START_GEID_ENV})");
        self.replay.run_to_entry()?;
        self.step_id = self.replay.current_step_id();
        let refusal = match self.replay.seek_to_geid(geid) {
            Ok(true) => None,
            Ok(false) => Some("the replay did not reach it".to_string()),
            Err(e) => Some(e.to_string()),
        };
        self.complete_move(true, sender.clone())?;
        if let Some(reason) = refusal {
            let message = format!(
                "the session's start position {START_GEID_ENV}={geid} could not be reached: {reason}; \
                 the session is at the recording's entry instead"
            );
            error!("{message}");
            self.send_notification(NotificationKind::Error, &message, false, sender)?;
        }
        Ok(())
    }

    pub fn load_locals(
        &mut self,
        req: dap::Request,
        args: task::CtLoadLocalsArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        // if self.trace_kind == TraceKind::Recreator {
        // let locals: Vec<Variable> = vec![];
        // warn!("load_locals not implemented for rr yet");
        let rr_ticks = args.rr_ticks;
        let count_budget = args.count_budget;
        let min_count_limit = args.min_count_limit;
        let locals_with_records = self.replay.load_locals(args)?;
        // Per spec §3.2.3, locals on the active frame use *Eager*
        // origin summaries on the materialized backend. The cache
        // inside `build_origin_summary_for_local` keeps repeated
        // `ct/load-locals` requests on the same step ~O(1).
        //
        // §P6.4 — derive the surrounding step's `(file, line, col)`
        // once and reuse it for every variable on the frame.  Doing
        // it per-call would re-resolve the path/line/column inside
        // `resolve_variable_name`'s wrapper, which is wasted work
        // when every local on the frame shares the same position.
        let (file, line, col) = self.current_step_location();
        let mut locals: Vec<Variable> = Vec::with_capacity(locals_with_records.len());
        for l in locals_with_records.iter() {
            // NOT FOR A WATCH. Origin tracking is keyed on a recorded
            // variable id, and a watch expression (`p.x`, or a refused
            // `x + y`) is not a binding — asking for its origin summary
            // spends the eager-summary budget on a name that cannot resolve.
            let origin_summary = if self.trace_kind == TraceKind::Materialized && !l.is_watch {
                Some(self.build_origin_summary_for_local(&l.expression))
            } else {
                None
            };
            // §P5/P6.4 — apply the user rename list + per-position
            // sourcemap segment lookup at render time so the UI sees
            // the user-facing binding name.  Origin summaries continue
            // to look up by the recorded (minified) name — origin
            // tracking is keyed on the recorded variable id, not the
            // rendered name.
            // A WATCH KEEPS THE TEXT THE USER TYPED. `resolve_variable_name_at`
            // maps a recorded (possibly minified) binding to its user-facing
            // name; applying it to a watch would rename the row out from under
            // the person who typed it — and, for a refused watch, would look up
            // a rename for an expression that is not a binding at all.
            let (display, _original) = if l.is_watch {
                (l.expression.clone(), l.expression.clone())
            } else {
                self.resolve_variable_name_at(&l.expression, &file, line, col)
            };
            let mut value = to_ct_value(&l.value);
            value.is_watch = l.is_watch;
            locals.push(Variable {
                expression: display,
                value,
                address: l.address,
                origin_summary,
            });
        }
        // THE BUDGET, APPLIED (`value_budget`): the full answer is kept for
        // `ct/load-value-elements`, the client gets each collection's share.
        self.full_locals = Some((rr_ticks, locals.clone()));
        {
            let mut values: Vec<&mut Value> = locals.iter_mut().map(|l| &mut l.value).collect();
            value_budget::apply_count_budget(&mut values, count_budget, min_count_limit);
        }
        self.respond_dap(req, task::CtLoadLocalsResponseBody { locals }, sender)?;
        Ok(())
        // }

        // self.respond_dap(req, task::CtLoadLocalsResponseBody { locals })?;
        // Ok(())
    }

    // pub fn load_callstack(&mut self, task: Task) -> Result<(), Box<dyn Error>> {
    //     let callstack: Vec<Call> = self
    //         .calltrace
    //         .load_callstack(self.step_id, &self.db)
    //         .iter()
    //         .map(|call_record| {
    //             // expanded children count not relevant in raw callstack
    //             self.db.to_call(call_record, &mut self.expr_loader)
    //         })
    //         .collect();

    //     // info!("callstack {:#?}", callstack);
    //     Ok(())
    // }

    /// The call key a `ct/collapse-calls` / `ct/expand-calls` request names,
    /// checked against the call trace before anything changes.
    ///
    /// The key is the client's and every expansion indexes by it, so a key
    /// that is not an integer, or that no call has, is refused by name
    /// (`command` prefixes the message) rather than logged or indexed with.
    fn expansion_call_key(&self, command: &str, args: &CollapseCallsArgs) -> Result<CallKey, Box<dyn Error>> {
        let num_key = args
            .call_key
            .parse::<i64>()
            .map_err(|_| format!("{command}: call key {:?} is not an integer", args.call_key))?;
        if !self.calltrace.has_call(CallKey(num_key)) {
            return Err(format!("{command}: no call has key {num_key}").into());
        }
        Ok(CallKey(num_key))
    }

    /// `ct/collapse-calls`: hide the children of a call.
    ///
    /// Answered with an empty body once the state has changed: the request
    /// carries no data back (the caller reads the changed tree through its
    /// next `ct/load-calltrace-section`), but the DAP answers every request
    /// (<https://microsoft.github.io/debug-adapter-protocol/overview#requests>).
    /// A refused key is answered `success: false` by the caller's error path.
    pub fn collapse_calls(
        &mut self,
        req: dap::Request,
        collapse_calls_args: CollapseCallsArgs,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        // Shape the tree for this stop BEFORE applying the collapse, so the
        // read that follows it does not re-shape and drop it
        // (`Calltrace::reshape_if_stop_changed`).
        self.calltrace.reshape_if_stop_changed(self.step_id, &*self.reader);
        let call_key = self.expansion_call_key("ct/collapse-calls", &collapse_calls_args)?;
        self.calltrace.change_expand_state(call_key, false);
        self.respond_dap(req, serde_json::json!({}), sender)
    }

    /// `ct/expand-calls`: show a call's children, or unfold a collapsed
    /// stretch of the call stack, as `non_expanded_kind` says. Answered as
    /// `collapse_calls` is; a kind that names no expansion (`Siblings`,
    /// `Calls`, `CallstackInternalChild`) is refused by name.
    pub fn expand_calls(
        &mut self,
        req: dap::Request,
        collapse_calls_args: CollapseCallsArgs,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        // As in `collapse_calls`: shape for this stop first, then expand.
        self.calltrace.reshape_if_stop_changed(self.step_id, &*self.reader);
        let call_key = self.expansion_call_key("ct/expand-calls", &collapse_calls_args)?;
        match collapse_calls_args.non_expanded_kind {
            CalltraceNonExpandedKind::CallstackInternal => self
                .calltrace
                .expand_callstack_internal(call_key, collapse_calls_args.count),
            CalltraceNonExpandedKind::Callstack => self.calltrace.expand_callstack(call_key),
            CalltraceNonExpandedKind::Children => self.calltrace.change_expand_state(call_key, true),
            // These kinds name no expansion this command makes. Answering
            // them `success: true` would tell the client something changed
            // when nothing did, so they are refused by name, before (and
            // instead of) any change.
            other @ (CalltraceNonExpandedKind::Siblings
            | CalltraceNonExpandedKind::Calls
            | CalltraceNonExpandedKind::CallstackInternalChild) => {
                return Err(format!("ct/expand-calls: nonExpandedKind {other:?} names no expansion to make").into());
            }
        }
        self.respond_dap(req, serde_json::json!({}), sender)
    }

    fn load_local_calltrace(&mut self, args: CalltraceLoadArgs) -> Result<Vec<CallLine>, Box<dyn Error>> {
        // A recording with no steps has no calls either: its call tree is
        // empty. Such recordings are legitimate — a JS boundary recording
        // assembled by `ct-jsbound` opens with no steps, because the readers
        // skip the container members they do not know — so this is an
        // answer, not an error.
        //
        // This used to `expect()` the current step's call. On a trace with no
        // steps that panicked the replay-server's task thread, which sends no
        // DAP response and services no later request, so the client waited
        // for `ct/load-calltrace-section` until its own timeout.
        // `first_step_id`, not `step_count() == 0`: reload annotations occupy
        // execution IDs without being steps, so a count can be non-zero on a
        // recording with no step at all.
        if self.reader.first_step_id().is_none() {
            return Ok(Vec::new());
        }
        if self.reader.call_key_for_step(self.step_id).is_none() {
            return Err(format!(
                "load_local_calltrace: execution index {} is not a source step (the trace has {} execution IDs)",
                self.step_id.0,
                self.reader.step_count()
            )
            .into());
        }
        self.calltrace.optimize_collapse = args.optimize_collapse;
        // Remember how this client shapes the listing — smart collapse
        // (desktop, `auto_collapsing = true`) or every call expanded up to
        // `depth` (terminal, GPUI, Python API bridge) — so a collapse or an
        // expansion that reaches a new stop before any read there can shape
        // the tree first. Then shape it for this stop if no request has yet.
        self.calltrace
            .set_shape(CalltraceShape::of_load(args.auto_collapsing, args.depth));
        self.calltrace.reshape_if_stop_changed(self.step_id, &*self.reader);
        self.calltrace.load_lines(
            args.start_call_line_index,
            args.height,
            &*self.reader,
            &mut self.expr_loader,
        )
    }

    fn calc_total_calls(&mut self) -> usize {
        let mut collapsed_count: usize = 0;
        for state in self.calltrace.call_states.iter() {
            if !state.expanded {
                collapsed_count += 1;
            }
        }
        self.reader.call_count() - collapsed_count
    }

    /// A native (rr) recording's whole call tree: every call of the
    /// program's own functions, in the order they were made (pre-order),
    /// each row at its depth below the outermost of them.
    ///
    /// The recording stores no calls, so they are enumerated by a call
    /// search (`search_calls`: a companion replay that stops at each entry
    /// of a function the pattern names). The pattern names the functions the
    /// program's binary defines in its own compile units
    /// (`own_function_pattern`), so the search stops in no library and in no
    /// language runtime. Built once and cached; the search keeps at most
    /// `NATIVE_CALL_TREE_ROWS` rows but counts every call.
    fn native_call_tree(&mut self) -> Result<(Vec<CallLine>, usize), Box<dyn Error>> {
        if let Some(tree) = &self.native_call_tree {
            return Ok(tree.clone());
        }
        let pattern = own_function_pattern(&self.ct_rr_args.rr_trace_folder)?;
        let (calls, total) = self.replay.search_calls(&pattern, NATIVE_CALL_TREE_ROWS)?;
        // A call with no source line is no call the program's source makes:
        // the C `main` a Rust program's runtime is entered through.
        let found = calls.len();
        let calls: Vec<Call> = calls
            .into_iter()
            .filter(|call| {
                call.location.line > 0 && !call.location.path.is_empty() && call.location.path != "<unknown>"
            })
            .collect();
        let total = total.saturating_sub(found - calls.len());
        let hits: Vec<NativeHit> = calls
            .iter()
            .map(|call| NativeHit {
                name: call.raw_name.clone(),
                depth: call.depth,
                caller: call
                    .parent
                    .as_ref()
                    .map(|caller| (caller.raw_name.clone(), caller.depth)),
            })
            .collect();
        let depths = native_call_tree_depths(&hits);
        let rows: Vec<CallLine> = calls
            .into_iter()
            .zip(depths)
            .map(|(mut call, depth)| {
                // The row's depth is the call's: the query path reads the
                // call's own `depth`, which the search set to the stack depth.
                call.depth = depth;
                CallLine::call(call, false, 1, depth)
            })
            .collect();
        self.native_call_tree = Some((rows, total));
        Ok(self.native_call_tree.clone().unwrap_or_default())
    }

    pub fn load_calltrace_section(
        &mut self,
        req: dap::Request,
        args: CalltraceLoadArgs,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        // The agent query path asks for the whole call tree, which a native
        // recording does not store: the program's own functions' calls,
        // enumerated by a call search (`native_call_tree`). The call-trace
        // pane does not ask, and keeps the stack below; so does a recording
        // whose calls cannot be enumerated.
        let whole_tree = if self.trace_kind == TraceKind::Recreator && args.whole_tree {
            match self.native_call_tree() {
                Ok(tree) => Some(tree),
                Err(e) => {
                    warn!("native call tree unavailable, answering the stack: {e}");
                    None
                }
            }
        } else {
            None
        };
        let update = if let Some((rows, total)) = whole_tree {
            let start = args.start_call_line_index.0.min(rows.len());
            let end = start.saturating_add(args.height).min(rows.len());
            CallArgsUpdateResults::finished_update_call_lines(
                rows[start..end].to_vec(),
                args.start_call_line_index,
                total,
                0,
                self.calltrace.depth_offset,
            )
        } else if self.trace_kind == TraceKind::Recreator {
            // TODO: calltrace? eventually in the future
            // for now callstack!

            let start_call_line_index = GlobalCallLineIndex(0);
            let mut callstack_lines = self.replay.load_callstack()?;
            indent_from_the_visible_root(&mut callstack_lines);
            let total_count = callstack_lines.len();
            let position = 0;
            CallArgsUpdateResults::finished_update_call_lines(
                callstack_lines,
                start_call_line_index,
                total_count,
                position,
                self.calltrace.depth_offset,
            )
        } else {
            let start_call_line_index = args.start_call_line_index;
            let call_lines = self.load_local_calltrace(args)?;
            let total_count = self.calc_total_calls();
            let position = self.calltrace.calc_scroll_position();
            let mut update = CallArgsUpdateResults::finished_update_call_lines(
                call_lines,
                start_call_line_index,
                total_count,
                position,
                self.calltrace.depth_offset,
            );
            if let Some(current) = self.reader.call_key_for_step(self.step_id) {
                update.current_call_line_index = self.calltrace.call_line_index_at_or_before(current);
            }
            update
        };
        let raw_event = self.dap_client.updated_calltrace_event(&update)?;
        sender.send(raw_event)?;
        // Include calltrace data in the response body for customRequest().
        self.respond_dap(req, &update, sender)?;
        Ok(())
    }

    /// The replay session a `ct/load-flow` walks, separate from the
    /// handler's own replay so the flow walk does not move the position the
    /// user sees. A recreator trace gets a new `flow` worker whose index is
    /// reserved process-wide (`RecreatorReplaySession::with_reserved_index`),
    /// so it never shares a socket with this handler's own worker or another
    /// flow's. `command` names the request in the emulator refusal.
    pub fn new_flow_replay(&self, command: &str) -> Result<Box<dyn ReplaySession>, Box<dyn Error>> {
        // `TraceKind` has THREE variants, and this condition used to have
        // two arms: `== Materialized`, everything else into the rr branch.
        // That silently routed `TraceKind::Emulator` — the in-process MCR
        // emulator that backs the wasm browser client — into a
        // `RecreatorReplaySession`, which drives an out-of-process rr worker
        // over a Unix socket. In the browser there is no process to spawn and
        // no socket to open, and the emulator handler is built with an empty
        // `worker_exe`/`rr_trace_folder` (see `dap_server.rs`), so the
        // session was pointed at nothing on every platform.
        //
        // The two sibling call sites that make the same choice —
        // `load_history` and `run_tracepoints` — already test `== Recreator`
        // rather than `!= Materialized`. This matches them, and names the
        // remaining case instead of letting it fail as a worker-transport
        // error that says nothing about flow or about emulator traces.
        Ok(match self.trace_kind {
            TraceKind::Materialized => {
                let mut replay = MaterializedReplaySession::new(Arc::clone(&self.reader));
                replay.set_source_access(self.source_access.clone());
                Box::new(replay)
            }
            // A flow is one walk from one replay position, so its worker's
            // death ends the flow (reported by `CallFlowPreloader::load_flow`)
            // instead of being papered over by a fresh worker at the start of
            // the recording.
            // A newer `ct/load-flow` stops this worker in the middle of a
            // query (`flow_supersession`).
            TraceKind::Recreator => Box::new(
                RecreatorReplaySession::with_reserved_index("flow", self.ct_rr_args.clone())
                    .without_respawn_after_worker_death()
                    .with_flow_cancel(self.flow_cancel.clone()),
            ),
            TraceKind::Emulator => {
                return Err(format!(
                    "`{}`: flow is not supported on emulator traces yet. The emulator replays \
                     in-process, so it cannot be driven by the rr replay worker this command \
                     builds for recreator traces, and the emulator cannot widen a flow to the \
                     entry of a call (`EmulatorReplaySession::jump_to_call` reaches only the \
                     step a row names: no call-entry index is recorded). Refusing by name \
                     rather than failing later as a worker-transport error.",
                    command,
                )
                .into());
            }
        })
    }

    pub fn load_flow(
        &mut self,
        req: dap::Request,
        arg: CtLoadFlowArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let mut flow_replay = self.new_flow_replay(&req.command)?;
        self.flow_preloader.cancel = self.flow_cancel.clone();
        // TODO: eventually cleanup or manage in a more optimal way flow replays: caching
        // if possible for example

        let flow_update = if arg.flow_mode == FlowMode::Call {
            // For DB-based traces, populate function boundaries on the location
            // before passing it to the flow preloader. The DAP client may send
            // a location with function_first == 0. The Db has authoritative
            // boundary data from the trace's Call/Function records.
            let mut location = arg.location;
            // The flow's `jump_to_call` widens a location to the entry of the
            // call that contains it. A location carrying a call-stack
            // frame's `replay_position` asks the worker for a call-trace
            // row's jump instead (`calltrace_jump`), so it is dropped here
            // whatever the client sent.
            location.replay_position.clear();
            if self.trace_kind == TraceKind::Materialized
                && location.function_first <= 0
                && location.function_last <= 0
                && location.rr_ticks.0 >= 0
            {
                let step_id = StepId(location.rr_ticks.0);
                if (step_id.0 as usize) < self.reader.step_count() {
                    let call_key = self
                        .reader
                        .step(step_id)
                        .ok_or("flow location is not a source step")?
                        .call_key;
                    let enriched = self
                        .reader
                        .load_location(step_id, call_key, &mut self.flow_preloader.expr_loader);
                    location.function_first = enriched.function_first;
                    location.function_last = enriched.function_last;
                    if location.function_name.is_empty() || location.function_name == "<unknown>" {
                        location.function_name = enriched.function_name;
                        location.high_level_function_name = enriched.high_level_function_name;
                    }
                }
            }
            // The flow's answer is one event at the end of the walk, and a
            // walk on a replay can take tens of seconds; a front-end that
            // reads silence as a stalled engine (GPUI gives up after 30 s
            // without a message) is told how it is going meanwhile.
            //
            // A step can itself take longer than the front-end's patience on a
            // starved host (one rr step past 30 s at load 130), so a heartbeat
            // repeats the last count on a timer as well (`FlowHeartbeat`).
            let progress_sender = sender.clone();
            let heartbeat = FlowHeartbeat::start(
                sender.clone(),
                FLOW_HEARTBEAT_INTERVAL,
                FLOW_HEARTBEAT_CEILING,
                flow_replay.cpu_watch(),
            );
            let walked = heartbeat.steps_walked();
            self.flow_preloader
                .report_progress(FLOW_PROGRESS_INTERVAL, move |progress| {
                    walked.store(progress.steps_walked, std::sync::atomic::Ordering::Relaxed);
                    let _ = progress_sender.send(flow_progress_event(progress));
                });
            let flow_update = self
                .flow_preloader
                .load(location, arg.flow_mode, self.trace_kind, &mut *flow_replay);
            self.flow_preloader.stop_reporting_progress();
            drop(heartbeat);
            flow_update
            // let step_id = StepId(arg.location.rr_ticks.0);
            // let call_key = self.db.steps[step_id].call_key;
            // let function_id = self.db.calls[call_key].function_id;
            // let function_first = self.db.functions[function_id].line;
            // info!("load {arg:?}");
            // self.flow_preloader
            //     .load(arg.location, function_first, arg.flow_mode, &self.db)
        } else if let Some(raw_flow) = &self.raw_diff_index {
            serde_json::from_str::<FlowUpdate>(raw_flow)?
        } else {
            // TODO: notification? or ignore
            // eventually in the future: make a diff index now in the replay and send it
            let message = "no raw diff index in handler, can't send flow for diff for now";
            warn!("{}", message);
            return Err(message.into());
        };
        info!("  flow ready");
        // Per spec §3.2.3 the Omniscience-Flow overlay annotations
        // carry per-annotated-value `OriginSummary` entries. On M2
        // (materialized, no omniscient DB), every annotation defaults
        // to *placeholder* mode — the frontend lazily fills them via
        // `ct/originSummary` (spec §5.3.2). Walk each FlowStep's
        // after-values and emit a placeholder summary keyed by
        // variable name; the placeholder token captures the per-step
        // `(variable_name, step_id)` pair so each token round-trips
        // independently.
        //
        // M21 — when the trace is in Mode 3 (`classify_eager_mode`
        // returns a class that `flips_eager()`), the per-annotation
        // default flips to eager. The per-key lookup goes through the
        // M19 metadata decoder; lazy intervals fall back to a
        // placeholder so the frontend renders `[?]` until the
        // background analyser finishes (spec §3.2.3).
        //
        // Performance: snapshot the per-call state once. Per-row
        // helpers (e.g. `variable_id_for`) live on `self.reader`
        // (cheap), but cloning the decoder per row is not — the
        // decoder snapshot is taken once and the eager builder
        // reuses it across every (variable, step) pair.
        let eager_class = self.classify_eager_mode();
        let decoder_snapshot = if self.trace_kind == TraceKind::Materialized && eager_class.flips_eager() {
            self.clone_origin_metadata_decoder()
        } else {
            None
        };
        let patterns_fingerprint_snapshot = self.patterns_fingerprint_cached();
        let mut flow_update = flow_update;
        // The update names the query it answers, so a client holding a call
        // flow and a diff flow can tell the two apart on the one event.
        flow_update.mode = arg.flow_mode;
        // Keep the uncut values behind this flow's previews for
        // `ct/load-flow-value-elements` (they are never sent).
        let mut held_back = crate::value_budget::HeldBackValues::default();
        for view in flow_update.view_updates.iter_mut() {
            held_back.absorb(std::mem::take(&mut view.held_back));
        }
        if !held_back.is_empty() {
            let flow_ticks = flow_update.location.rr_ticks.0;
            info!(
                "  flow at tick {flow_ticks} keeps {} bytes of uncut values",
                held_back.stored_bytes()
            );
            self.flow_held_back.retain(|(ticks, _)| *ticks != flow_ticks);
            self.flow_held_back.push_back((flow_ticks, held_back));
            while self.flow_held_back.len() > MAX_FLOWS_HELD_BACK {
                self.flow_held_back.pop_front();
            }
        }
        if self.trace_kind == TraceKind::Materialized {
            for view in flow_update.view_updates.iter_mut() {
                for step in view.steps.iter_mut() {
                    let step_id = StepId(step.rr_ticks.0);
                    let names: Vec<String> = step
                        .after_values
                        .keys()
                        .chain(step.before_values.keys())
                        .cloned()
                        .collect();
                    for name in names {
                        if step.origin_summaries.contains_key(&name) {
                            continue;
                        }
                        let summary = build_flow_eager_or_placeholder(
                            &*self.reader,
                            decoder_snapshot.as_ref(),
                            eager_class,
                            &patterns_fingerprint_snapshot,
                            &name,
                            step_id,
                        );
                        step.origin_summaries.insert(name, summary);
                    }
                }
            }
        }
        // The flow is delivered ONCE, on the `ct/updated-flow` event, and the
        // response that follows it is an acknowledgement naming that event
        // (CodeTracer-DAP-Extensions.md, `ct/load-flow`). The response used to
        // carry the same `FlowUpdate` for `customRequest()` callers, so every
        // client received the window twice: at the first stop of a Python
        // program that was two 14.7 MB copies, and the VS Code extension host
        // decoded both (codetracer-pm issue
        // `2026-11-04-python-first-stop-load-flow-returns-14-mb-twice-and-stalls-the-vscode-extension-host`).
        //
        // The acknowledgement is not an empty body because a body-only
        // transport (the desktop's `DapApi.asyncSendCtRequest`) resolves a
        // refused or timed-out request with an empty body too; a client told
        // "wait for the event" by `{}` would wait for ever on a refusal.
        let raw_event = self.dap_client.updated_flow_event(flow_update)?;
        // Commit to delivering, or learn that a newer request superseded this
        // flow while it ran; then its result, partial or not, is dropped and
        // the request is answered as superseded (`flow_supersession`). After
        // the seal a newer request no longer supersedes it, so a client never
        // gets a `ct/updated-flow` for a request answered as superseded.
        if let Some(cancel) = &self.flow_cancel
            && let Err(newer_seq) = cancel.seal()
        {
            return Err(Box::new(crate::flow_supersession::FlowSuperseded {
                newer_seq,
                started: true,
            }));
        }
        sender.send(raw_event)?;
        self.respond_dap(req, serde_json::json!({ "event": "ct/updated-flow" }), sender)?;
        Ok(())
    }

    // we use &mut because we might process
    // an additional file in expr loader
    // in `load_location` at least
    // this is required to find out `function_first`
    // and mostly `function_last``
    #[allow(clippy::wrong_self_convention)]
    fn to_ct_calltrace_call(
        &mut self,
        db_call: &DbCall,
        depth: usize,
        depth_limit: usize,
        count_limit: usize,
    ) -> Result<(Call, usize), Box<dyn Error>> {
        // expanded children count not used here: we add actual children
        let mut call = self.reader.to_call(db_call, &mut self.expr_loader);
        let mut count = 1; // our call
        // TODO: on depth/count limit
        // generate something like Calls non-expanded/limited
        // similar to old isHiddenChildren / isHiddenSiblings
        // in commented out nim calltrace user interface code
        // instead of nothing, otherwise we're giving
        // WRONG info which is misleading
        //
        // e.g. we might stop after the 2nd child of a call
        //   with 4 children and then the interface would lead us
        //   to think it has exactly 2 calls, instead of
        //   2 calls and possibly non-loaded/non-expanded others more
        if depth < depth_limit && db_call.key.0 >= 0 {
            for child_call_id in &db_call.children_keys {
                assert!(child_call_id.0 >= 0);
                let child_db_call = self
                    .reader
                    .call(*child_call_id)
                    .expect("to_ct_calltrace_call: invalid child call_key")
                    .clone();
                let (child_call, child_call_count) =
                    self.to_ct_calltrace_call(&child_db_call, depth + 1, depth_limit, count_limit - count)?;
                call.children.push(child_call);
                count += child_call_count;
                if count >= count_limit {
                    break;
                }
            }
        }
        Ok((call, count))
    }

    /// Step In: to the next source line, or into the call the current line
    /// makes, whichever comes first (backwards: the previous one).
    ///
    /// A replay's `StepIn` moves one recorded step. On rr and MCR traces, and
    /// on materialized traces recorded one step per line, that is already the
    /// next line or the callee's first line. A column-aware materialized trace
    /// records one step per statement or sub-expression on a line: the Nim VM
    /// tracer writes `let name = counterName(prefix, i)` as five steps (the
    /// `let`, the callee, each argument, the call) before the call's first
    /// step. One recorded step there would leave the cursor on the same line,
    /// and the user would have to press Step In once per column to enter the
    /// call. So on those traces Step In keeps going while it stays on the same
    /// line of the same frame, as Step Over ([`Self::next`]) does: it stops at
    /// the first step on another line, in another call (the callee entered, or
    /// the caller returned to), or at the end of the trace. A line without a
    /// call therefore steps to the next line. The column-granular motions
    /// (`StepI`, the statement step) are unchanged.
    pub fn step_in(&mut self, forward: bool) -> Result<(), Box<dyn Error>> {
        let origin = self.step_id;
        self.replay.step(Action::StepIn, forward)?;
        self.step_id = self.replay.current_step_id();
        if self.trace_kind == TraceKind::Materialized {
            self.step_in_past_origin_line(origin, forward)?;
        }

        Ok(())
    }

    /// The column-aware half of [`Self::step_in`]: while the cursor is still
    /// on `origin`'s line in `origin`'s call, take another recorded step. A
    /// trace without columns (`column` is `None`) is left as the replay put it.
    fn step_in_past_origin_line(&mut self, origin: StepId, forward: bool) -> Result<(), Box<dyn Error>> {
        let Some(origin_step) = self.reader.step(origin).copied() else {
            return Ok(());
        };
        if origin_step.column.is_none() {
            return Ok(());
        }
        let mut count: usize = 0;
        while let Some(current) = self.reader.step(self.step_id).copied() {
            if current.path_id != origin_step.path_id
                || current.line != origin_step.line
                || current.call_key != origin_step.call_key
            {
                break;
            }
            let before = self.step_id;
            self.replay.step(Action::StepIn, forward)?;
            self.step_id = self.replay.current_step_id();
            count += 1;
            if self.step_id == before
                || count >= crate::db::NEXT_INTERNAL_STEP_OVERS_LIMIT
                || crate::move_cancel::requested()
            {
                break;
            }
        }
        Ok(())
    }

    fn on_step_id_limit(&self, step_index: usize, forward: bool) -> bool {
        self.reader
            .adjacent_step_id(StepId(step_index as i64), forward)
            .is_none()
    }

    fn single_step_line(&self, step_index: usize, forward: bool) -> usize {
        self.reader
            .adjacent_step_id(StepId(step_index as i64), forward)
            .map_or(step_index, |id| id.0 as usize)
    }

    pub fn next(&mut self, forward: bool) -> Result<(), Box<dyn Error>> {
        self.replay.step(Action::Next, forward)?;
        self.step_id = self.replay.current_step_id();
        Ok(())
    }

    /// M2 — statement-granularity step-over.
    ///
    /// Dispatches to [`ReplaySession::step_over_statement`] (default
    /// impl falls back to `Action::Next`; the materialised session
    /// overrides with the column-aware runner).
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M2.
    pub fn next_statement(&mut self, forward: bool) -> Result<(), Box<dyn Error>> {
        self.replay.step_over_statement(forward)?;
        self.step_id = self.replay.current_step_id();
        Ok(())
    }

    /// M2 — DAP `next` request entry point.
    ///
    /// Reads the DAP `granularity` field (previously dropped on the
    /// floor) and dispatches:
    ///
    ///   * `Some("statement")` → [`Handler::next_statement`] —
    ///     advance one /statement/ at a time using `DbStep.column`.
    ///   * `Some("line")` / `Some("instruction")` / `None` →
    ///     [`Handler::next`] — the existing line-granularity runner.
    ///     Native instruction requests are handled by the DAP dispatcher
    ///     before reaching this source-level entry point.
    ///     Per the M2 contract any non-`statement` value (including
    ///     unrecognised future values) maps to legacy line-granularity
    ///     so an over-eager DAP client never breaks back-compat.
    ///
    /// `granularity` is consumed lowercase per DAP spec §SteppingGranularity
    /// (`"statement" | "line" | "instruction"`).  Case-insensitive
    /// matching protects against future client variations without
    /// pinning a strict-mode rejection.
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M2.
    pub fn next_dap(
        &mut self,
        request: dap::Request,
        granularity: Option<String>,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        self.next_or_step_back_dap(request, granularity, /* forward = */ true, sender)
    }

    /// M7 — DAP `stepBack` request entry point.
    ///
    /// Reverse-direction counterpart of [`Handler::next_dap`].  Reads
    /// the DAP `granularity` field on the `stepBack` request (the DAP
    /// `StepBackArguments.granularity` slot) and dispatches:
    ///
    ///   * `Some("statement")` → column-aware statement-granularity
    ///     reverse runner — advance one /statement/ at a time
    ///     /backwards/ using `DbStep.column`.  Symmetric mirror of the
    ///     M2 forward path; the underlying runner
    ///     ([`MaterializedReplaySession::next_statement`] with
    ///     `forward = false`) uses the same `next_step_id_relative_to_with_granularity`
    ///     helper but flips the stop predicate to STRICTLY-LESS
    ///     column on the same line.
    ///   * `Some("line")` / `Some("instruction")` / `None` → legacy
    ///     line-granularity reverse runner ([`Handler::next`] with
    ///     `forward = false`). Native instruction requests are handled
    ///     earlier by the DAP dispatcher. Mirrors the M2 forward back-compat
    ///     contract: any non-`statement` value (including unrecognised
    ///     future values) keeps the legacy behaviour intact, so an
    ///     over-eager client never breaks back-compat.
    ///
    /// FU-D — reverse-direction formatted-view projection.
    ///
    /// When the user is viewing a formatted srcview and an active source
    /// view is set, the runner projects each candidate backward step
    /// through the SAME forward sourcemap used by the M3 / M8 forward
    /// path — direction of stepping does not change which sourcemap is
    /// consulted, only the direction the recorded step cursor walks.
    /// Without this projection the reverse-step cursor would land at a
    /// stale formatted (line, column) when the recorder emitted multiple
    /// minified anchors that project to the same formatted statement.
    ///
    /// Falls through to the legacy minified-coordinate runner when no
    /// active source view is set or the trace is non-materialised (the
    /// same back-compat contract as M3 / M8 forward).
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M7 + FU-D.
    pub fn step_back_dap(
        &mut self,
        request: dap::Request,
        granularity: Option<String>,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        self.next_or_step_back_dap(request, granularity, /* forward = */ false, sender)
    }

    /// Shared `next` / `stepBack` runner (M2 + M7 + FU-D).
    ///
    /// Direction is parametrised by `forward`.  For `forward = true`
    /// this is the M2 path; for `forward = false` it is the M7
    /// reverse-direction mirror.  The M3 / FU-D formatted-view runner is
    /// consulted in BOTH directions — the forward sourcemap projects
    /// recorded → formatted coordinates regardless of which way the
    /// recorded cursor walks.
    fn next_or_step_back_dap(
        &mut self,
        request: dap::Request,
        granularity: Option<String>,
        forward: bool,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let original_step_id = self.step_id;
        let was_at_end = self.last_location.end_of_trace;
        let use_statement = matches!(
            granularity.as_deref(),
            Some(g) if g.eq_ignore_ascii_case("statement")
        );
        // M3 + FU-D — Formatted-view step-over.  Forward (M3) and reverse
        // (FU-D) share the same runner; the only difference is which way
        // the recorded step cursor walks.  Both directions project
        // through the SAME forward sourcemap.
        let advanced_via_formatted_view =
            if self.active_source_view_path.is_some() && self.trace_kind == TraceKind::Materialized {
                self.next_or_step_back_dap_formatted_view(use_statement, forward)?
            } else {
                false
            };
        if !advanced_via_formatted_view {
            if use_statement {
                self.next_statement(forward)?;
            } else {
                self.next(forward)?;
            }
        }
        self.skip_internal_jit_registration_stops(&sender)?;
        // Surface the post-step location (mirrors `step()`'s
        // `complete_move(false, ...)` call so DAP clients receive the
        // ct/complete-move event the GUI listens on).
        self.complete_move(false, sender.clone())?;

        self.notify_record_limits(original_step_id, was_at_end, true, sender.clone())?;

        self.respond_dap(request, 0, sender)?;
        Ok(())
    }

    /// M3 — set / clear the active formatted source view.
    ///
    /// When ``Some(path)`` subsequent DAP ``next`` requests run through
    /// the formatted-view runner (see [`Handler::next_or_step_back_dap_formatted_view`]).
    /// When ``None`` the runner falls back to the legacy minified-
    /// coordinate path.
    ///
    /// The path is the absolute on-disk path of the materialised
    /// formatted-view sidecar (typically
    /// ``<trace_dir>/sourcemap-translate/<view_name>``).  It is the
    /// caller's responsibility to ensure a corresponding entry exists
    /// in [`Self::sourcemap_cache`] — either via [`Self::load_source_views`]
    /// (production recorder-baked srcviews) or via
    /// [`Self::install_source_view_for_test`] (test injection).
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M3.
    pub fn set_active_source_view(&mut self, view_path: Option<String>) {
        self.active_source_view_path = view_path;
    }

    /// M3 — test-only: install a synthetic ``SourcemapIndex`` under a
    /// recorded path so the formatted-view runner has a real
    /// projection to consult.
    ///
    /// Production code path: [`Handler::load_source_views`] reads
    /// ``srcviews.dat`` from the CTFS container and installs entries
    /// via this same code path.  This method exposes the install hook
    /// directly so headless ViewModel and GUI Playwright tests can
    /// drive the formatted-view runner without needing the JS
    /// recorder's autoformat step (which requires ``prettier`` on PATH
    /// — a brittle test dependency).
    ///
    /// Arguments:
    ///   * ``recorded_path`` — the absolute path of the recorded
    ///     minified source the synthetic view applies to.  Looked up
    ///     in the reader's `path_map` to get the `PathId`.
    ///   * ``formatted_view_path`` — the absolute path the view will
    ///     be surfaced under (used as the active-view key by
    ///     [`Self::set_active_source_view`]).  Does not need to exist
    ///     on disk for the runner contract; tests typically use a
    ///     synthetic ``/tmp/...fmt.js`` string.
    ///   * ``sourcemap_v3_json`` — the JSON bytes of the V3 sourcemap
    ///     projecting recorded minified ``(line, column)`` →
    ///     formatted ``(line, column)``.
    ///
    /// On unknown ``recorded_path`` returns an error so the caller can
    /// surface a clear diagnostic; on V3 parse failure ditto.
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M3.
    pub fn install_source_view_for_test(
        &mut self,
        recorded_path: &str,
        _formatted_view_path: &str,
        sourcemap_v3_json: &[u8],
    ) -> Result<(), Box<dyn Error>> {
        let path_id = self.reader.fuzzy_path_id_for(recorded_path).ok_or_else(|| {
            format!(
                "install_source_view_for_test: recorded_path {recorded_path} not registered in the trace's path table"
            )
        })?;
        let dir = self
            .sourcemap_cache_dir
            .clone()
            .unwrap_or_else(|| std::path::PathBuf::from("."));
        let idx = sourcemap_translate::SourcemapIndex::from_slice(sourcemap_v3_json, &dir)
            .map_err(|e| format!("install_source_view_for_test: failed to parse V3 JSON: {e}"))?;
        self.sourcemap_cache.install_index(path_id, recorded_path, idx);
        Ok(())
    }

    /// M3 + FU-D — formatted-view step-over runner.
    ///
    /// Strategy: option (b) from the M3 plan — step normally through
    /// the recorded stream, but project each candidate step's location
    /// through the forward sourcemap and stop at the first projection
    /// that differs from the entry projection.  This sidesteps the
    /// edge case where a single formatted line maps back to multiple
    /// disjoint minified ranges (prettier sometimes wraps a single
    /// minified expression across lines and back), because the
    /// projection-based stop predicate naturally handles it: any step
    /// whose forward projection lands inside the entry's formatted
    /// line gets skipped, regardless of how the underlying minified
    /// ranges look.
    ///
    /// Direction (``forward``):
    ///   * ``true``  — M3 forward step-over (DAP ``next``).  Step the
    ///     recorded cursor /forwards/ until the projected formatted
    ///     coordinates differ from the entry projection.
    ///   * ``false`` — FU-D reverse step-back (DAP ``stepBack``).  Step
    ///     the recorded cursor /backwards/ under the same
    ///     projection-comparison stop predicate.  The forward sourcemap
    ///     is the SAME map in both directions — direction of stepping
    ///     does not change which sourcemap is consulted; only the way
    ///     ``next_step_id_relative_to_with_granularity`` walks the
    ///     recorded stream changes.
    ///
    /// Granularity contract (identical in both directions):
    ///   * ``use_statement == false`` → stop at the first candidate
    ///     whose projected formatted /line/ differs from the entry's
    ///     projected line.  Column changes within the same formatted
    ///     line are NOT a boundary (one F10 / F9 = one formatted line).
    ///   * ``use_statement == true`` → stop at the first candidate
    ///     whose projected formatted ``(line, column)`` tuple differs
    ///     from the entry's projection.  Column changes within the
    ///     same formatted line ARE a boundary (one Shift-F10 /
    ///     Shift-F9 = one formatted statement).
    ///
    /// Returns:
    ///   * ``Ok(true)`` when the cursor advanced via the formatted-view
    ///     path.  The caller MUST NOT then run the legacy runner.
    ///   * ``Ok(false)`` when the formatted-view path was not
    ///     applicable (no projection for the entry step) and the
    ///     caller should fall through to the legacy runner.  This is
    ///     the defensive fallback so a stale active-view path can't
    ///     break navigation.
    ///   * ``Err(_)`` on a real error condition (replay step failure).
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M3 + FU-D.
    fn next_or_step_back_dap_formatted_view(
        &mut self,
        use_statement: bool,
        forward: bool,
    ) -> Result<bool, Box<dyn Error>> {
        // Snapshot the entry's projected formatted location.  If the
        // recorded coordinates do not project (e.g. the active view's
        // map has no segment covering them), bail out and let the
        // legacy runner take over — we cannot decide what "next
        // formatted line" means without a baseline projection.
        let Some(entry_projection) = self.project_active_view_for_current_step() else {
            return Ok(false);
        };

        let start_step_id = self.step_id;
        let mut last_step_id = start_step_id;
        let mut count: usize = 0;
        loop {
            let candidate = self
                .reader
                .next_step_id_relative_to_with_granularity(
                    last_step_id,
                    forward,
                    /* step_to_different_line = */ false,
                    /* step_to_different_column = */ false,
                )
                .0;
            if candidate == last_step_id {
                // No more steps — we've reached the trace boundary.
                // Mirror the legacy clamp-in-place behaviour so the
                // limit-reached notification fires downstream.
                break;
            }
            last_step_id = candidate;
            count += 1;
            if count >= crate::db::NEXT_INTERNAL_STEP_OVERS_LIMIT {
                break;
            }

            // Project the candidate's recorded coordinates through the
            // active view's map.  When the candidate has no projection
            // (sparse segment) we treat that as "no formatted-side
            // change" and keep stepping — the user expects intra-
            // formatted-line bookkeeping steps to be skipped.
            let Some(candidate_projection) = self.project_active_view_for_step(candidate) else {
                continue;
            };

            let line_changed = candidate_projection.path != entry_projection.path
                || candidate_projection.line != entry_projection.line;
            let column_changed = candidate_projection.column != entry_projection.column;
            let boundary = if use_statement {
                line_changed || column_changed
            } else {
                line_changed
            };
            if boundary {
                break;
            }
        }
        // Drive the replay session to the resolved step id so all the
        // downstream session state (last_location, call_key, etc.)
        // stays consistent with the materialised path.  This mirrors
        // the legacy ``next`` runner which goes through
        // ``MaterializedReplaySession::next``.
        if last_step_id != start_step_id {
            let moved = self.replay.jump_to(last_step_id)?;
            // ``jump_to`` returns the new step id via
            // ``current_step_id``; mirror it onto the handler's cursor.
            let _ = moved;
            self.step_id = self.replay.current_step_id();
        }
        Ok(true)
    }

    /// Helper — project the recorded coordinates of ``self.step_id``
    /// through [`Self::sourcemap_cache`].  Returns ``None`` when no
    /// projection exists (the cache has no entry for the recorded
    /// path, or the segment is sparse).
    fn project_active_view_for_current_step(&mut self) -> Option<crate::sourcemap_cache::TranslatedLocation> {
        let step_id = self.step_id;
        self.project_active_view_for_step(step_id)
    }

    /// Helper — project the recorded coordinates of ``step_id`` through
    /// [`Self::sourcemap_cache`].  See
    /// [`Self::project_active_view_for_current_step`].
    fn project_active_view_for_step(&mut self, step_id: StepId) -> Option<crate::sourcemap_cache::TranslatedLocation> {
        let step = self.reader.step(step_id)?;
        let path = self.reader.path(step.path_id)?.to_string();
        let workdir = self.reader.workdir().to_path_buf();
        let abs_path = if std::path::Path::new(&path).is_absolute() {
            path
        } else {
            workdir.join(&path).display().to_string()
        };
        let line = step.line.0.max(0) as u32;
        let col = step.column.map(|c| c.0.max(1) as u32).unwrap_or(1);
        if self.sourcemap_cache.is_empty() {
            return None;
        }
        let cache_dir = self.sourcemap_cache_dir.clone();
        self.sourcemap_cache
            .translate_for_path(&abs_path, line, col, cache_dir.as_deref())
    }

    /// M8 — formatted-view step-IN runner.
    ///
    /// Counterpart of M3's [`Self::next_or_step_back_dap_formatted_view`] but for
    /// the DAP ``stepIn`` request.  The user is at a call site under
    /// the active formatted srcview and wants to land at the FIRST
    /// executed formatted (line, column) inside the callee body — not
    /// at a minified-column-delta intra-statement step inside the call
    /// expression.
    ///
    /// Strategy mirror of M3, but with the step-in primitive instead
    /// of the same-or-shallower-depth primitive M3 uses:
    ///
    ///   1. Snapshot the entry's projected formatted (line, column).
    ///   2. Advance the recorded step cursor by ONE minified step
    ///      forward (the legacy ``step_in`` primitive — semantically
    ///      "go to the very next recorded step, whatever its depth").
    ///      This either descends into a callee (depth + 1) or stays at
    ///      the same depth when the current step does not actually
    ///      invoke a function.
    ///   3. While the new step projects to the SAME formatted (line,
    ///      column) as the entry, keep advancing forward by one
    ///      recorded step at a time (no depth filter — step-in
    ///      semantics allow the cursor to descend through nested
    ///      calls).  Stop when the projection differs (one formatted
    ///      step-in completed), or the trace boundary is reached, or
    ///      the safety cap fires.
    ///
    /// Returns ``Ok(true)`` when the cursor advanced via the
    /// formatted-view path; ``Ok(false)`` when no projection exists
    /// for the entry step so the caller should fall through to the
    /// legacy minified-coordinate runner — same defensive contract as
    /// M3's [`Self::next_or_step_back_dap_formatted_view`].
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M8.
    fn step_in_dap_formatted_view(&mut self) -> Result<bool, Box<dyn Error>> {
        let Some(entry_projection) = self.project_active_view_for_current_step() else {
            return Ok(false);
        };

        let start_step_id = self.step_id;
        let mut last_step_id = start_step_id;
        let mut count: usize = 0;
        loop {
            // step-in advances by exactly one recorded step, regardless
            // of call depth — this is the semantic difference vs M3's
            // next runner (which keeps stepping over deeper calls).
            //
            // Mirror the materialised session's ``step_in`` primitive
            // ([`crate::db::MaterializedReplaySession::step_in`]) which
            // is just ``last_step_id + 1`` clamped to the trace
            // boundary.  Replicating it inline (instead of calling the
            // primitive) lets the inner loop keep the same shape as M3
            // and avoids redundant ``self.replay.step(...)`` driver
            // calls that would advance ``self.step_id`` on every
            // iteration.
            let candidate = self.reader.adjacent_step_id(last_step_id, true).unwrap_or(last_step_id);
            if candidate == last_step_id {
                break;
            }
            last_step_id = candidate;
            count += 1;
            if count >= crate::db::NEXT_INTERNAL_STEP_OVERS_LIMIT {
                break;
            }

            let Some(candidate_projection) = self.project_active_view_for_step(candidate) else {
                // No projection at this step — the cursor sits at a
                // bookkeeping anchor not covered by the sourcemap.
                // Treat that as "no formatted-side change" and keep
                // stepping so the runner advances past intra-formatted-
                // line noise the way M3 does.
                continue;
            };

            let line_changed = candidate_projection.path != entry_projection.path
                || candidate_projection.line != entry_projection.line;
            let column_changed = candidate_projection.column != entry_projection.column;
            if line_changed || column_changed {
                break;
            }
        }
        if last_step_id != start_step_id {
            let _ = self.replay.jump_to(last_step_id)?;
            self.step_id = self.replay.current_step_id();
        }
        Ok(true)
    }

    /// M8 — formatted-view step-OUT runner.
    ///
    /// Counterpart of M3 / M8-step-in for the DAP ``stepOut`` request.
    /// The user is inside a callee under the active formatted srcview
    /// and wants to land at the formatted (line, column) where
    /// execution resumes in the CALLER — not at the recorded position
    /// the legacy ``step_out`` lands at (which might project back to
    /// the same formatted line as the entry when the caller's resume
    /// position is sourced from a recorded anchor that maps inside the
    /// same formatted block).
    ///
    /// Strategy:
    ///
    ///   1. Snapshot the entry's projected formatted (line, column).
    ///   2. Use the legacy ``step_out`` primitive to walk to the
    ///      caller's resume step — i.e. one call-depth shallower than
    ///      the entry frame.  This is the natural starting candidate.
    ///   3. While the resulting step still projects to the SAME
    ///      formatted (line, column) as the entry, advance forward at
    ///      the post-step-out call depth (or shallower) until the
    ///      projection differs.  This keeps the step-out semantic
    ///      (we never re-descend into another callee on the way out)
    ///      while still landing at a meaningful formatted-coordinate
    ///      boundary.
    ///
    /// Returns ``Ok(true)`` when the cursor advanced via the
    /// formatted-view path; ``Ok(false)`` when no projection exists
    /// for the entry step — same defensive fallback as
    /// [`Self::next_or_step_back_dap_formatted_view`].
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M8.
    fn step_out_dap_formatted_view(&mut self) -> Result<bool, Box<dyn Error>> {
        let Some(entry_projection) = self.project_active_view_for_current_step() else {
            return Ok(false);
        };

        let start_step_id = self.step_id;
        // Drive the underlying step-out to walk one call depth
        // shallower than the entry frame.  This mirrors the legacy
        // step-out semantics and produces the starting candidate for
        // the projection-based stop predicate below.
        self.replay.step(Action::StepOut, true)?;
        self.step_id = self.replay.current_step_id();
        let mut last_step_id = self.step_id;

        // If the step-out already landed at a different formatted
        // projection, we're done — no further advance needed.  This is
        // the common case when the caller's resume line is on a
        // separate formatted line than the call site.
        let mut count: usize = 0;
        loop {
            let projection = self.project_active_view_for_step(last_step_id);
            let projection_differs = match projection {
                Some(p) => {
                    p.path != entry_projection.path
                        || p.line != entry_projection.line
                        || p.column != entry_projection.column
                }
                None => false,
            };
            if projection_differs {
                break;
            }
            // Same projection — advance one same-or-shallower-depth
            // step forward.  Using delta=0 ensures we don't accidentally
            // re-descend into another nested call on the way out (which
            // would violate the step-out semantic).
            let candidate = self
                .reader
                .next_step_id_relative_to_with_granularity(
                    last_step_id,
                    /* forward = */ true,
                    /* step_to_different_line = */ false,
                    /* step_to_different_column = */ false,
                )
                .0;
            if candidate == last_step_id {
                // Trace boundary or no further same-depth step.
                break;
            }
            last_step_id = candidate;
            count += 1;
            if count >= crate::db::NEXT_INTERNAL_STEP_OVERS_LIMIT {
                break;
            }
        }

        if last_step_id != self.step_id {
            let _ = self.replay.jump_to(last_step_id)?;
            self.step_id = self.replay.current_step_id();
        }
        // Surface ``true`` even when the cursor did not actually move
        // (e.g. trace boundary), mirroring M3's contract: the
        // formatted-view path WAS taken; the caller MUST NOT then run
        // the legacy minified-coordinate runner on top.
        let _ = start_step_id;
        Ok(true)
    }

    /// M8 — DAP ``stepIn`` request entry point.
    ///
    /// Mirrors the M2 / M3 ``next_dap`` shape: when an active source
    /// view is set and the trace is materialised, route through
    /// [`Self::step_in_dap_formatted_view`] so the cursor advances by
    /// formatted-coordinate boundaries; otherwise dispatch the legacy
    /// minified-coordinate ``step_in`` so back-compat is bit-for-bit
    /// identical for clients that haven't opted in.
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M8.
    pub fn step_in_dap(&mut self, request: dap::Request, sender: Sender<DapMessage>) -> Result<(), Box<dyn Error>> {
        self.step_in_or_out_dap(request, /* is_step_in = */ true, sender)
    }

    /// M8 — DAP ``stepOut`` request entry point.
    ///
    /// Mirror of [`Self::step_in_dap`].  Consults the active source
    /// view; when set, routes through
    /// [`Self::step_out_dap_formatted_view`] so the cursor advances to
    /// the formatted-coordinate landing position in the caller frame
    /// instead of the recorded minified anchor.
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M8.
    pub fn step_out_dap(&mut self, request: dap::Request, sender: Sender<DapMessage>) -> Result<(), Box<dyn Error>> {
        self.step_in_or_out_dap(request, /* is_step_in = */ false, sender)
    }

    /// M8 — Shared ``stepIn`` / ``stepOut`` runner.
    ///
    /// Direction-of-descent is parametrised by ``is_step_in``:
    ///   * ``true`` → step-in semantics — advance into the next call.
    ///     Routes to [`Self::step_in_dap_formatted_view`] when the
    ///     formatted view is active.
    ///   * ``false`` → step-out semantics — walk to the caller frame.
    ///     Routes to [`Self::step_out_dap_formatted_view`] when the
    ///     formatted view is active.
    ///
    /// Without an active source view (or on non-materialised traces
    /// where the runner has no recorded column data to project), the
    /// dispatcher falls through to the legacy minified-coordinate
    /// step-in / step-out so the M8 contract preserves back-compat for
    /// the legacy path bit-for-bit.
    ///
    /// Post-step bookkeeping (skip JIT registration stops,
    /// complete-move event, limit-of-record notifications, DAP
    /// response) is shared with the M2 / M3 / M7 dispatchers — see
    /// [`Self::next_or_step_back_dap`] for the same shape.
    fn step_in_or_out_dap(
        &mut self,
        request: dap::Request,
        is_step_in: bool,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let original_step_id = self.step_id;
        let was_at_end = self.last_location.end_of_trace;
        // M8 — Formatted-view step-IN / step-OUT.  Mirrors the M3
        // forward-direction dispatch shape.  Reverse-direction
        // formatted-view step-in / step-out (``ct/reverseStepIn`` /
        // ``ct/reverseStepOut``) is deliberately out of scope for M8;
        // they fall through to the legacy minified-coordinate runner
        // so existing reverse-step UX stays bit-for-bit identical.
        // This matches M7's stance on reverse formatted-view.
        let advanced_via_formatted_view =
            if self.active_source_view_path.is_some() && self.trace_kind == TraceKind::Materialized {
                if is_step_in {
                    self.step_in_dap_formatted_view()?
                } else {
                    self.step_out_dap_formatted_view()?
                }
            } else {
                false
            };
        if !advanced_via_formatted_view {
            if is_step_in {
                self.step_in(true)?;
            } else {
                self.step_out(true)?;
            }
        }
        self.skip_internal_jit_registration_stops(&sender)?;
        // Surface the post-step location (mirrors M3 / M7's contract).
        self.complete_move(false, sender.clone())?;

        self.notify_record_limits(original_step_id, was_at_end, true, sender.clone())?;

        self.respond_dap(request, 0, sender)?;
        Ok(())
    }

    pub fn step_out(&mut self, forward: bool) -> Result<(), Box<dyn Error>> {
        self.replay.step(Action::StepOut, forward)?;
        self.step_id = self.replay.current_step_id();
        Ok(())
    }

    pub fn step_continue(&mut self, forward: bool, sender: Sender<DapMessage>) -> Result<(), Box<dyn Error>> {
        let hit_breakpoint = self.replay.step(Action::Continue, forward)?;
        // M10 — drain any DAP-pipeline tracepoint (logpoint) hits the
        // replay engine collected on the way to the eventual stop.
        // We emit ONE `output` event per hit BEFORE the
        // "no breakpoints were hit" notification (when applicable) so
        // the DAP client's event stream reads:
        //   output("hit b") output("hit c") notification("no bp")
        // i.e. the user's log lines appear in source order regardless
        // of whether a breakpoint ultimately stopped the run.
        let hits = self.replay.drain_tracepoint_hits();
        for hit in hits {
            // Append a newline so consumers that buffer by line — the
            // standard DAP `output` consumer pattern (terminals,
            // trace log panes) — render one log line per hit.
            let message = format!("{}\n", hit.log_message);
            let event = self
                .dap_client
                .output_event("console", &hit.path, hit.line as usize, &message)?;
            sender.send(event)?;
        }
        if !hit_breakpoint {
            self.send_notification(NotificationKind::Info, "No breakpoints were hit!", false, sender)?;
        }
        self.step_id = self.replay.current_step_id();
        Ok(())
    }

    pub fn step(
        &mut self,
        request: dap::Request,
        arg: StepArg,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        // for now not supporting repeat/skip_internal: TODO
        // TODO: reverse
        let original_step_id = self.step_id;
        let was_at_end = self.last_location.end_of_trace;
        // let original_step = self.db.steps[original_step_id];
        // let original_depth = self.db.calls[original_step.call_key].depth;
        match arg.action {
            Action::StepI | Action::NextI => {
                self.replay.step(arg.action, !arg.reverse)?;
                self.step_id = self.replay.current_step_id();
            }
            Action::StepIn => self.step_in(!arg.reverse)?,
            Action::Next => self.next(!arg.reverse)?,
            Action::StepOut => self.step_out(!arg.reverse)?,
            Action::Continue => self.step_continue(!arg.reverse, sender.clone())?,
            _ => error!("action {:?} not implemented", arg.action),
        }
        self.skip_internal_jit_registration_stops(&sender)?;
        if arg.complete {
            // && arg.action != Action::Continue {
            self.complete_move(false, sender.clone())?;
        }

        self.notify_record_limits(original_step_id, was_at_end, arg.complete, sender.clone())?;
        // } else if arg.action == Action::Next {
        //     let new_step = self.db.steps[self.step_id];
        //     let new_depth = self.db.calls[new_step.call_key].depth;
        //     if original_depth < new_depth {
        //         // assuming at beginning we always have depth 0, and we can't hit this situation for now hopefully
        //         if self.step_id.0 as usize == self.db.steps.len() - 1 {
        //             self.send_notification(NotificationKind::Warning, "Limit of record at the end reached!", false)?;
        //         } else {
        //             error!("next from #{original_step_id:?} ended at a deeper depth: original: {original_depth} new: {new_depth}");
        //         }
        //     }
        // }

        self.respond_dap(request, 0, sender)?;
        Ok(())
    }

    pub fn mcr_live_step(
        &mut self,
        request: dap::Request,
        args: McrLiveStepArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let action = match args.action.as_str() {
            "continue" => Action::Continue,
            "next" => Action::Next,
            "stepIn" | "step-in" | "step_in" => Action::StepIn,
            "stepOut" | "step-out" | "step_out" => Action::StepOut,
            other => return Err(format!("unsupported live MCR action: {other}").into()),
        };
        let _thread_id = args.thread_id;
        self.step(request, StepArg::new(action, false), sender)
    }

    pub fn mcr_get_recording_head(
        &mut self,
        request: dap::Request,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let head = self.replay.recording_head()?;
        self.respond_dap(
            request,
            RecordingHeadResponse {
                rr_ticks: head,
                recording_head: head,
                head,
            },
            sender,
        )
    }

    pub fn mcr_restore_at(
        &mut self,
        request: dap::Request,
        args: McrRestoreAtArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let restored = self.replay.restore_at(args.rr_ticks, None, None, None)?;
        self.step_id = self.replay.current_step_id();
        self.complete_move(false, sender.clone())?;
        self.respond_dap(request, restored, sender)
    }

    pub fn seek_to_geid(
        &mut self,
        request: dap::Request,
        args: SeekToGeidArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        // A replay that serves geid positions (a native recording's live
        // replay) seeks to the geid. A MATERIALIZED trace has none, but the
        // coordinates sent here for it are its own STEP ids: a request span's
        // `startGeid` is the span's `start_step` (`request_spans.rs`), and
        // for a materialized trace a step is exactly the position
        // `ct/goto-ticks` moves to. Refusing it ("restore-at is only available
        // for live replay sessions") made the Requests pane's "go to the
        // handler" a no-op on every completed recording.
        let restored = if self.trace_kind == TraceKind::Materialized && !self.replay.serves_geid_positions() {
            self.replay.jump_to(StepId(args.geid as i64))?
        } else {
            self.replay.seek_to_geid(args.geid)?
        };
        self.step_id = self.replay.current_step_id();
        self.complete_move(false, sender.clone())?;
        self.respond_dap(request, restored, sender)
    }

    /// Record the recording's directory so the request-span surface can find
    /// the container (and any legacy sidecar next to it) later.
    ///
    /// Called at trace-open time alongside the other per-trace loaders. It
    /// stores a path and nothing else: unlike `load_sourcemaps` /
    /// `load_source_views`, opening a trace must NOT read the span stream. RS-M1
    /// shipped a reader that decoded every chunk at open and it cost 20–210 ms
    /// on realistic streams; the `spans.idx` v2 cumulative column exists so the
    /// stream can be opened index-only, and RS-M3's live panel re-opens a
    /// growing container on every poll. Deferring all of it to the first
    /// `ct/load-request-spans` keeps trace-open free for the overwhelming
    /// majority of recordings, which have no spans at all.
    pub fn set_trace_folder(&mut self, trace_dir: &Path) {
        self.trace_folder = Some(trace_dir.to_path_buf());
        // The trace folder's `files/` holds the recording's copies of its
        // sources; every loader of the session reads them from here on.
        self.source_access.set_files_root(Some(trace_dir.join("files")));
    }

    /// IS-M2 — load and cache the container's **VM crossing spans** at trace open.
    ///
    /// Mirrors `request_spans::load_request_spans`' reader stack
    /// (`CtfsReader::open` + [`SpanStreamReader::open_from_ctfs`] +
    /// `settled_spans`) and the way `mixed_altitude_test.rs` reads the fixture,
    /// then filters to [`crate::mixed_altitude::is_vm_crossing_span`] so
    /// [`Handler::complete_move`] can compute the active altitude on every move
    /// as a pure scan over an already-settled `Vec` (see [`Handler::crossing_spans`]).
    ///
    /// This is deliberately additive and best-effort:
    ///
    /// * A trace with **no** `.ct` container, **no** span stream, or a span
    ///   stream carrying only non-VM spans (`web-request`, …) leaves
    ///   [`Handler::crossing_spans`] empty. Every altitude is then `Native`, so a
    ///   standalone materialized trace is completely unaffected — the whole point
    ///   of the additive surface (spec §2, P1).
    /// * A read error is logged and swallowed rather than failing trace open; a
    ///   crossing-span read must never break navigation on a trace that would
    ///   otherwise replay fine.
    ///
    /// Spec: `codetracer-specs/Planned-Features/Mixed-Trace-Implicit-Switch.md` §2.
    pub fn load_crossing_spans(&mut self, trace_dir: &Path) {
        let Some(ct_path) = find_ct_container(trace_dir) else {
            // No container (in-memory / VFS replay, or a bare directory) — a
            // standalone trace with no span stream: leave the cache empty.
            debug!(
                "crossing-spans: no .ct container under {} — no VM spans to cache",
                trace_dir.display()
            );
            return;
        };
        let mut ctfs = match CtfsReader::open(&ct_path) {
            Ok(ctfs) => ctfs,
            Err(e) => {
                warn!("crossing-spans: failed to open {}: {e}", ct_path.display());
                return;
            }
        };
        let reader = match SpanStreamReader::open_from_ctfs(&mut ctfs) {
            // The container declares a span stream — settle its records once.
            Ok(Some(reader)) => reader,
            // No span stream (the ordinary case for a standalone trace).
            Ok(None) => return,
            Err(e) => {
                warn!("crossing-spans: span stream read failed for {}: {e}", ct_path.display());
                return;
            }
        };
        let mut reader = reader;
        match reader.settled_spans() {
            Ok(spans) => {
                self.crossing_spans = spans.iter().filter(|s| is_vm_crossing_span(s)).cloned().collect();
                self.chronology_spans = spans;
                debug!(
                    "crossing-spans: cached {} VM crossing span(s) and {} chronology span(s) from {}",
                    self.crossing_spans.len(),
                    self.chronology_spans.len(),
                    ct_path.display()
                );
            }
            Err(e) => {
                warn!("crossing-spans: settling spans failed for {}: {e}", ct_path.display());
            }
        }
    }

    /// RS-M2 — dispatch handler for `ct/load-request-spans`.
    ///
    /// Returns a page of the recording's HTTP requests, shaped for the
    /// frontend's `RequestRecord`, from the container's span stream when it has
    /// one and from a legacy sidecar otherwise. See
    /// [`crate::request_spans`] for the source-selection rules and
    /// [`crate::request_spans::RequestSpans::page`] for why filtering happens
    /// before paging.
    ///
    /// A recording with neither source is not an error: it answers with an
    /// empty list, because "this program served no HTTP requests" is the
    /// ordinary case for almost every recording.
    pub fn load_request_spans(
        &mut self,
        request: dap::Request,
        args: crate::request_spans::LoadRequestSpansArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let Some(trace_folder) = self.trace_folder.clone() else {
            return Err("ct/load-request-spans: the session has no trace folder".into());
        };
        let mut response = match crate::request_spans::load_request_spans(&trace_folder)? {
            Some(spans) => spans.page(&args),
            None => crate::request_spans::LoadRequestSpansResponse {
                open: false,
                requests: Vec::new(),
                total: 0,
                next_span_id: None,
                source: "none".to_string(),
                skipped_lines: 0,
            },
        };
        response.open = self.follow_request_spans;
        self.respond_dap(request, response, sender)
    }

    /// RS-M3 — dispatch handler for `ct/load-request-spans-since`.
    ///
    /// The tailing counterpart of `ct/load-request-spans`: instead of decoding
    /// the whole stream, it returns only what was appended after the client's
    /// cursor, by holding a [`crate::request_spans::RequestSpanTail`] across
    /// calls. A poll costs the chunks the recording GAINED, not the chunks it
    /// has.
    ///
    /// Answers on two channels, matching `ct/originChain` /
    /// `ct/updated-origin-chain`: the DAP response (for a caller that awaits
    /// it) and a `ct/updated-http-requests` event (for the event-driven panel).
    /// The event is suppressed when the delta carries nothing and demands
    /// nothing — an idle poll loop must not push an event per tick.
    ///
    /// Deltas are deliberately UNFILTERED. `ct/load-request-spans`' filters are
    /// per-record predicates, so they would apply cleanly to a batch; but a
    /// filtered tail can strand the client, because a row that matched while
    /// open (status `0`) may not match once completed (status `404` against a
    /// `2xx` filter), and the completion that would have superseded it never
    /// arrives. The panel filters its own list instead — it already does, via
    /// `RequestPanelVM.filteredRequests`.
    pub fn load_request_spans_since(
        &mut self,
        request: dap::Request,
        args: crate::request_spans::LoadRequestSpansSinceArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let Some(trace_folder) = self.trace_folder.clone() else {
            return Err("ct/load-request-spans-since: the session has no trace folder".into());
        };
        // A cursor only means something against the container it was issued
        // for, so a trace change drops the tail rather than reusing it.
        if self
            .request_span_tail
            .as_ref()
            .is_none_or(|tail| tail.trace_path() != trace_folder)
        {
            self.request_span_tail = Some(crate::request_spans::RequestSpanTail::new(&trace_folder));
        }
        let tail = self
            .request_span_tail
            .as_mut()
            .ok_or("ct/load-request-spans-since: request span tail missing right after construction")?;
        let delta = tail.poll(args.cursor.unwrap_or(0))?;

        if !delta.spans.is_empty() || delta.reset {
            let raw_event = self.dap_client.updated_http_requests_event(&delta)?;
            sender.send(raw_event)?;
        }
        self.respond_dap(request, &delta, sender)
    }

    /// Ensure program events are loaded and cached.
    ///
    /// On the first call, events are loaded from the replay backend,
    /// registered in the event database, and cached in `self.cached_events`.
    /// Subsequent calls are no-ops (the cache is already populated).
    ///
    /// Used by `event_load()` and other handlers that need the full set of
    /// events.  `load_terminal()` uses a separate fast path
    /// (`ensure_terminal_events_loaded`) that avoids loading all events.
    /// Collect the correlation markers this recording carries.
    ///
    /// Markers reach a trace two different ways, and the cross-process
    /// composer needs both:
    ///
    /// * **Recorder-emitted** — the program called the marker API
    ///   (`__ct.markCorrelation` and its per-language equivalents), so the
    ///   marker is an ordinary event in the recorded event log. This is
    ///   the path every recorder uses today.
    /// * **Replay-evaluated** — a marker declared as a source comment
    ///   becomes a hidden tracepoint that fires during replay, landing in
    ///   `firings_by_source_location`.
    ///
    /// Only the second was wired up originally, which meant a recording
    /// whose markers came from the API had an empty pair index: the
    /// origin chain would walk correctly right up to the boundary and
    /// then stop, with nothing to explain why. Scanning the event log
    /// here is what makes recorder-emitted markers count.
    ///
    /// Takes `&mut self` because the event log is loaded lazily.
    pub fn correlation_markers(&mut self, recording_id: &str) -> Vec<crate::correlation_index::MarkerEventView> {
        use crate::correlation_index::MarkerEventView;
        use crate::correlation_markers::MarkerPayload;

        let mut out: Vec<MarkerEventView> = Vec::new();

        // Replay-evaluated markers (hidden tracepoint firings).
        for (_, firings) in self.event_db.firings_by_source_location.iter() {
            for firing in firings {
                let Some(event) = self.event_db.program_event_at(firing) else {
                    continue;
                };
                let Some(payload) = MarkerPayload::decode(&event.metadata) else {
                    continue;
                };
                out.push(MarkerEventView::new(
                    recording_id,
                    firing.step_id.0,
                    event.high_level_path.clone(),
                    event.high_level_line.max(0) as usize,
                    payload,
                ));
            }
        }

        // Recorder-emitted markers (recorded event log). Loading the log
        // can fail on a partially-written trace; that is not a reason to
        // fail the whole origin query, so we log and carry on with
        // whatever markers we do have.
        if let Err(err) = self.ensure_events_loaded() {
            log::warn!("correlation markers: could not load the event log: {err}");
            return out;
        }
        if let Some(events) = self.cached_events.as_ref() {
            for event in events {
                let Some(payload) = MarkerPayload::decode(&event.metadata) else {
                    continue;
                };
                out.push(MarkerEventView::new(
                    recording_id,
                    event.direct_location_rr_ticks,
                    event.high_level_path.clone(),
                    event.high_level_line.max(0) as usize,
                    payload,
                ));
            }
        }

        out
    }

    /// True while this handler is attached to a live streaming recreator
    /// recording whose event log is still growing.
    pub fn is_live_session(&self) -> bool {
        self.is_live_recreator_session()
    }

    /// Collect correlation markers for [`crate::sequence_diagram::StreamingSequenceModel`],
    /// enriching each firing with an optional wall-clock `timestamp_ns` extracted
    /// from the recorded log line when available.
    pub fn sequence_marker_inputs(&mut self, recording_id: &str) -> Vec<crate::sequence_diagram::SequenceMarkerInput> {
        use crate::correlation_markers::MarkerPayload;
        use crate::sequence_diagram::{SequenceMarkerInput, extract_log_timestamp_ns};

        let mut out: Vec<SequenceMarkerInput> = Vec::new();

        for (_, firings) in self.event_db.firings_by_source_location.iter() {
            for firing in firings {
                let Some(event) = self.event_db.program_event_at(firing) else {
                    continue;
                };
                let Some(payload) = MarkerPayload::decode(&event.metadata) else {
                    continue;
                };
                let ts_ns = extract_log_timestamp_ns(&event.content);
                out.push(SequenceMarkerInput::new(
                    recording_id,
                    firing.step_id.0,
                    firing.step_id.0,
                    ts_ns,
                    event.high_level_path.clone(),
                    event.high_level_line.max(0) as usize,
                    payload,
                ));
            }
        }

        if let Err(err) = self.ensure_events_loaded() {
            log::warn!("sequence markers: could not load the event log: {err}");
            return out;
        }
        if let Some(events) = self.cached_events.as_ref() {
            for event in events {
                let Some(payload) = MarkerPayload::decode(&event.metadata) else {
                    continue;
                };
                let ts_ns = extract_log_timestamp_ns(&event.content);
                out.push(SequenceMarkerInput::new(
                    recording_id,
                    event.direct_location_rr_ticks,
                    event.direct_location_rr_ticks,
                    ts_ns,
                    event.high_level_path.clone(),
                    event.high_level_line.max(0) as usize,
                    payload,
                ));
            }
        }

        out
    }

    fn ensure_sequence_diagram_model_with_config(&mut self, config_name: Option<&str>) {
        use crate::sequence_diagram::{SequenceParticipant, StreamingSequenceModel};
        use crate::sequence_diagram_config::{discover_sequence_diagram_configs, find_sequence_diagram_config};

        let live = self.is_live_recreator_session();
        let mut roots: Vec<std::path::PathBuf> = Vec::new();
        if let Some(dir) = self.trace_folder.as_ref() {
            roots.push(dir.clone());
            if let Some(parent) = dir.parent() {
                roots.push(parent.to_path_buf());
            }
        }
        let root_refs: Vec<&std::path::Path> = roots.iter().map(std::path::PathBuf::as_path).collect();
        let configs = discover_sequence_diagram_configs(&root_refs);
        let available_ids: Vec<String> = configs.iter().map(|c| c.id.clone()).collect();
        let prev_active_id = self
            .cached_sequence_diagram
            .as_ref()
            .and_then(|m| m.active_config_id().map(str::to_string));

        if live || self.cached_sequence_diagram.is_none() {
            let pid = "local".to_string();
            let participants = vec![SequenceParticipant {
                index: 0,
                process_id: pid.clone(),
                label: "Process".to_string(),
                language: "Process".to_string(),
                role: "local".to_string(),
                edge_count: 0,
            }];
            let mut model = StreamingSequenceModel::new(participants, std::collections::HashMap::new());
            model.set_available_configs(available_ids);
            let desired_cfg = match config_name {
                Some(sel) => find_sequence_diagram_config(&configs, sel),
                None => prev_active_id
                    .as_deref()
                    .and_then(|id| find_sequence_diagram_config(&configs, id)),
            };
            if let Some(cfg) = desired_cfg {
                model.apply_config(Some(cfg));
            }
            for marker in self.sequence_marker_inputs(&pid) {
                model.push_marker_event(marker);
            }
            if !self.chronology_spans.is_empty() {
                let spans = self.chronology_spans.clone();
                for span in &spans {
                    model.push_chronology_span(&pid, span);
                }
            }
            if !live {
                model.finalize_stream();
            }
            self.cached_sequence_diagram = Some(model);
        } else if let Some(sel) = config_name {
            let desired = find_sequence_diagram_config(&configs, sel);
            let desired_id = desired.map(|c| c.id.as_str());
            if let Some(model) = self.cached_sequence_diagram.as_mut() {
                model.set_available_configs(available_ids);
                if model.active_config_id() != desired_id {
                    model.apply_config(desired);
                }
            }
        }
    }

    /// Single-trace `ct/sequence-diagram-load` DAP handler.
    ///
    /// Multi-process sessions are answered at the `SessionHandler` layer in
    /// `dap_server.rs::handle_request_via_session`; this method provides the
    /// identical windowed wire contract for direct single-trace launches.
    pub fn sequence_diagram_load(
        &mut self,
        req: dap::Request,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        use crate::sequence_diagram::{PlayheadRef, SequenceDiagramLoadArgs, StreamingSequenceModel};

        let args: SequenceDiagramLoadArgs = if req.arguments.is_null() {
            SequenceDiagramLoadArgs::default()
        } else {
            req.load_args()?
        };

        self.ensure_sequence_diagram_model_with_config(args.config.as_deref());

        let playhead = PlayheadRef {
            process_id: Some("local".to_string()),
            tick: Some(self.step_id.0),
            step_id: Some(self.step_id.0),
            timestamp_ns: None,
        };
        let response = self
            .cached_sequence_diagram
            .as_ref()
            .map(|m| m.query(&args, Some(&playhead)))
            .unwrap_or_else(|| StreamingSequenceModel::default().query(&args, Some(&playhead)));
        self.respond_dap(req, serde_json::to_value(response)?, sender)?;
        Ok(())
    }

    /// Single-trace `ct/sequence-diagram-stats` DAP handler.
    pub fn sequence_diagram_stats(
        &mut self,
        req: dap::Request,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        use crate::sequence_diagram::{SequenceDiagramStatsArgs, StreamingSequenceModel};

        let args: SequenceDiagramStatsArgs = if req.arguments.is_null() {
            SequenceDiagramStatsArgs::default()
        } else {
            req.load_args()?
        };
        self.ensure_sequence_diagram_model_with_config(args.config.as_deref());
        let response = self
            .cached_sequence_diagram
            .as_ref()
            .map(|m| m.stats(&args))
            .unwrap_or_else(|| StreamingSequenceModel::default().stats(&args));
        self.respond_dap(req, serde_json::to_value(response)?, sender)?;
        Ok(())
    }

    /// Single-trace `ct/sequence-diagram-jump-match` DAP handler.
    pub fn sequence_diagram_jump_match(
        &mut self,
        req: dap::Request,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        use crate::sequence_diagram::{SequenceDiagramJumpMatchArgs, StreamingSequenceModel};

        let args: SequenceDiagramJumpMatchArgs = if req.arguments.is_null() {
            SequenceDiagramJumpMatchArgs::default()
        } else {
            req.load_args()?
        };
        self.ensure_sequence_diagram_model_with_config(args.config.as_deref());
        let response = self
            .cached_sequence_diagram
            .as_ref()
            .map(|m| m.jump_match(&args))
            .unwrap_or_else(|| StreamingSequenceModel::default().jump_match(&args));
        self.respond_dap(req, serde_json::to_value(response)?, sender)?;
        Ok(())
    }

    fn ensure_events_loaded(&mut self) -> Result<(), Box<dyn Error>> {
        if self.cached_events.is_none() || self.is_live_recreator_session() {
            let events_data = self.replay.load_events()?;

            // Register all events in the event database (needed by
            // tracepoints, terminal output, etc.).
            self.event_db.replace_record_events(&events_data.events);

            self.cached_events = Some(events_data.events);
            self.event_tick_index = None;
            // The marker projection is OF these events; a reloaded list
            // (a live session's growing log) needs it rebuilt.
            self.cached_marker_rows = None;
            // So is the terminal: its writes are this list's writes, and a
            // live session's terminal must show the output the reloaded log
            // gained since the terminal was last built.
            self.cached_terminal_events = None;
            self.cached_terminal_lines = None;
            self.cached_sequence_diagram = None;
        }
        Ok(())
    }

    /// Loads program events with optional pagination.
    ///
    /// On the first call, events are loaded from the replay backend and
    /// cached in `self.cached_events`.  Subsequent calls reuse the cache.
    /// The DAP request arguments may contain `start` (0-based offset) and
    /// `count` (max events to return).  When both are absent or zero, the
    /// first 20 events are returned for backwards compatibility.
    ///
    /// The daemon (`handle_py_events`) already forwards `start`/`count`
    /// from the Python API to this handler as part of the
    /// `ct/event-load` arguments.
    pub fn event_load(&mut self, req: dap::Request, sender: Sender<DapMessage>) -> Result<(), Box<dyn Error>> {
        // Parse optional pagination parameters from the request.
        let start = req
            .arguments
            .get("start")
            .and_then(serde_json::Value::as_i64)
            .unwrap_or(0)
            .max(0) as usize;
        let count = req
            .arguments
            .get("count")
            .and_then(serde_json::Value::as_i64)
            .unwrap_or(0)
            .max(0) as usize;

        self.ensure_events_loaded()?;
        // Before the events are borrowed below: the search reads a marker's
        // fields, and the page's marker rows are cut from this projection.
        self.ensure_marker_rows();

        // THE EVENT LOG'S EVENTS, as `ct/update-table` serves them: the
        // event database's global table — the recorded events plus the
        // trace-log events of each enabled tracepoint, in step order
        // (`EventDb::refresh_global`). Without a tracepoint run that table
        // IS the recorded events, and the cached list is read as it is.
        //
        // Each merged event's place in the RECORDED log (`recorded_of`): a
        // recorded event's index in `cached_events` (its index in the
        // event database's recorded table, `SingleTableId(0)`), none for a
        // trace-log event. The correlation markers are keyed by it.
        let merged: Option<(Vec<ProgramEvent>, Vec<Option<usize>>)> = {
            let cached_len = self.cached_events.as_ref().map_or(0, Vec::len);
            let table = &self.event_db.global_table;
            if table.len() != cached_len || table.iter().any(|(_, table_id, _)| table_id.0 != 0) {
                Some(
                    table
                        .iter()
                        .map(|(_, table_id, event_index)| {
                            let event = self.event_db.get_program_event(table_id, event_index).clone();
                            (event, (table_id.0 == 0).then_some(event_index.0))
                        })
                        .unzip(),
                )
            } else {
                None
            }
        };
        // Optional unified chronology filters (`importance`, `categories`, `schemaId`, `includeSpans`).
        let chronology_filter = crate::chronology::ChronologyFilter {
            importance: req
                .arguments
                .get("importance")
                .and_then(serde_json::Value::as_str)
                .and_then(|raw| {
                    if raw.eq_ignore_ascii_case("all") {
                        None
                    } else {
                        crate::chronology::EventImportance::parse_str(raw)
                    }
                }),
            categories: req
                .arguments
                .get("categories")
                .and_then(serde_json::Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(serde_json::Value::as_str)
                        .filter_map(crate::chronology::EventCategory::parse_str)
                        .collect()
                })
                .unwrap_or_default(),
            schema_id: req
                .arguments
                .get("schemaId")
                .and_then(serde_json::Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string),
        };
        let include_spans = req
            .arguments
            .get("includeSpans")
            .and_then(serde_json::Value::as_bool)
            .unwrap_or_else(|| chronology_filter.is_active());

        let chronology_merged: Option<Vec<ProgramEvent>> = if include_spans && !self.chronology_spans.is_empty() {
            let base: &[ProgramEvent] = match &merged {
                Some((events, _)) => events,
                None => self.cached_events.as_deref().unwrap_or_default(),
            };
            let max_step = base.iter().map(|e| e.max_rr_ticks).max().unwrap_or(0);
            Some(crate::chronology::merge_chronology_events(
                base,
                &self.chronology_spans,
                max_step,
            ))
        } else {
            None
        };

        let recorded_of = |i: usize| -> Option<usize> {
            if chronology_merged.is_some() {
                None
            } else {
                match &merged {
                    Some((_, recorded)) => recorded[i],
                    None => Some(i),
                }
            }
        };
        // Safety: `ensure_events_loaded` guarantees `cached_events` is Some.
        let all_events: &[ProgramEvent] = match &chronology_merged {
            Some(events) => events,
            None => match &merged {
                Some((events, _)) => events,
                None => match self.cached_events.as_ref() {
                    Some(events) => events,
                    None => {
                        return Err("internal error: cached_events is None after population".into());
                    }
                },
            },
        };

        // The order the event log's header click asked for (`sortKey`, a
        // column name, and `sortAscending`); the recorded order when absent.
        // The window below is cut from the ORDERED list, so a pane that pages
        // through a sorted log pages through it in that order.
        let order = req
            .arguments
            .get("sortKey")
            .and_then(serde_json::Value::as_str)
            .and_then(crate::event_db::EventOrderKey::from_column_name)
            .map(|key| crate::event_db::EventOrder {
                key,
                ascending: req
                    .arguments
                    .get("sortAscending")
                    .and_then(serde_json::Value::as_bool)
                    .unwrap_or(true),
            })
            .filter(|o| !o.is_recorded());

        // Determine the slice to return: the requested window of the
        // ordered list, or (legacy, `count` 0) its first 20 events.
        let positions: Vec<usize> = match order {
            Some(order) => crate::event_db::ordered_event_positions(all_events.len(), |i| &all_events[i], order),
            None => (0..all_events.len()).collect(),
        };
        // The pane's search (`search`): only the events whose content or
        // source path contains it, case-insensitively — what the GUI's
        // DataTables global search matched — or, for a correlation marker,
        // whose boundary, key or shown value does: what the pane shows for
        // it. It is the Event Log's ONE free-text filter (Correlation-Markers
        // §5.4), so the marker rows are not filtered by the text a second
        // time on the client. The window, `total` and `indexAtTick` are all
        // cut from the MATCHING list, so a pane that pages through a search
        // pages through its results.
        let search = req
            .arguments
            .get("search")
            .and_then(serde_json::Value::as_str)
            .map(|s| s.trim().to_lowercase())
            .filter(|q| !q.is_empty());
        let positions: Vec<usize> = match search {
            Some(query) => {
                let marker_text: HashMap<usize, String> = self
                    .cached_marker_rows
                    .as_deref()
                    .unwrap_or_default()
                    .iter()
                    .map(|row| (row.event_index, marker_search_text(row)))
                    .collect();
                positions
                    .into_iter()
                    .filter(|&i| {
                        let event = &all_events[i];
                        let mtext = recorded_of(i)
                            .and_then(|r| marker_text.get(&r))
                            .or_else(|| marker_text.get(&event.event_index))
                            .map(String::as_str);
                        event_matches_search(event, mtext, &query)
                    })
                    .collect()
            }
            None => positions,
        };
        // The pane's kind selection (`selectedKinds`, one flag per
        // `EventLogKind`, in any shape `ct/update-table` accepts): only the
        // events of a selected kind. Absent, every kind.
        let selected_kinds = match req.arguments.get("selectedKinds") {
            Some(value) if !value.is_null() => Some(task::selected_kinds_from_json(value)?),
            _ => None,
        };
        let positions: Vec<usize> = match selected_kinds {
            Some(flags) => positions
                .into_iter()
                .filter(|&i| flags[all_events[i].kind as usize])
                .collect(),
            None => positions,
        };
        let positions: Vec<usize> = if chronology_filter.is_active() {
            positions
                .into_iter()
                .filter(|&i| chronology_filter.matches(&all_events[i]))
                .collect()
        } else {
            positions
        };
        let (skip, take) = if count > 0 { (start, count) } else { (0, 20) };
        // `total` is the size of the list the pane pages through — the search
        // and the kind selection applied — which its scrollbar scrubber spans
        // (Scrollbar-Scrubbers.md §2); `unfilteredTotal` is the whole log's,
        // what the desktop footer reports as "filtered from N".
        let total = positions.len();
        let unfiltered_total = all_events.len();
        // The row of the CURRENT recording position in this order, when the
        // caller names the position (`atRRTicks`): the last event at or before
        // that tick (Scrollbar-Scrubbers.md §3.5, the track's current-position
        // mark). Not a parameter of the window — the rows are a property of
        // the recording, not of the position.
        let index_at_tick: i64 = match req.arguments.get("atRRTicks").and_then(serde_json::Value::as_i64) {
            Some(at) => {
                // The cached recorded list keeps its tick index; a merged
                // list (a tracepoint run's events among them) is indexed for
                // this request.
                let best = if merged.is_some() || chronology_merged.is_some() {
                    last_event_at_or_before(&event_tick_index_of(all_events), at)
                } else {
                    if self.event_tick_index.is_none() {
                        self.event_tick_index = Some(event_tick_index_of(all_events));
                    }
                    self.event_tick_index
                        .as_ref()
                        .and_then(|index| last_event_at_or_before(index, at))
                };
                match best {
                    Some(event_index) => positions
                        .iter()
                        .position(|&p| p == event_index)
                        .map(|p| p as i64)
                        .unwrap_or(-1),
                    None => -1,
                }
            }
            None => -1,
        };
        // `indexOnly`: the caller wants only where "now" is in the log (and its
        // size) — the scrubber's mark after a move — and NOT a window: no
        // `ct/updated-events` is sent, so a host whose table reloads on that
        // event (the desktop's) is not made to redraw by a move.
        if req
            .arguments
            .get("indexOnly")
            .and_then(serde_json::Value::as_bool)
            .unwrap_or(false)
        {
            self.respond_dap(
                req,
                serde_json::json!({
                    "total": total,
                    "unfilteredTotal": unfiltered_total,
                    "indexAtTick": index_at_tick,
                }),
                sender,
            )?;
            return Ok(());
        }
        // Each event carries its place in the RECORDED log (`eventIndex`),
        // whatever order the window was cut in, so a sorted pane still
        // numbers an event as the recording does. A trace-log event has no
        // such place and carries its place in the merged log.
        let page_positions: Vec<usize> = positions.iter().skip(skip).take(take).copied().collect();
        let page_recorded: Vec<Option<usize>> = page_positions.iter().map(|&i| recorded_of(i)).collect();
        let page_events: Vec<ProgramEvent> = page_positions
            .iter()
            .zip(&page_recorded)
            .map(|(&i, recorded)| {
                let mut event = all_events[i].clone();
                event.event_index = recorded.unwrap_or(i);
                event
            })
            .collect();
        let page_contents = page_events
            .iter()
            .map(|e| e.content.as_str())
            .collect::<Vec<_>>()
            .join("\n");

        let raw_event = self.dap_client.updated_events(page_events.clone())?;
        sender.send(raw_event)?;

        let raw_event_content = self.dap_client.updated_events_content(page_contents.clone())?;
        sender.send(raw_event_content)?;

        // M25b — Event Log surface for correlation markers.
        // Project the page's events into the marker-row view by
        // decoding `ProgramEvent.metadata` for any row that carries a
        // `MarkerPayload` shape. The decoded slice is cached so that
        // repeat `ct/event-load` calls serve marker rows from cache
        // without re-decoding (the §3.2.1 one-time-evaluation
        // contract — verified by the M25b DAP test
        // `test_dap_event_log_marker_response_serves_from_cache_post_load`).
        //
        // The cached projection is indexed by the *absolute* event index
        // (the row's offset into `cached_events`); each page event carries
        // that index as `event_index`, and the marker row is re-numbered by
        // the event's row in the page, which the consumer joins on.
        let marker_rows = self.collect_marker_rows_for_page(&page_recorded);

        // Include event data in the DAP response body so that
        // `session.customRequest("ct/event-load")` resolves with the data
        // (VS Code's customRequest returns the response body, not events).
        self.respond_dap(
            req,
            serde_json::json!({
                "events": page_events,
                "content": page_contents,
                "markers": marker_rows,
                "total": total,
                "unfilteredTotal": unfiltered_total,
                "indexAtTick": index_at_tick,
            }),
            sender,
        )?;

        Ok(())
    }

    /// M25b — Build the marker-row projection over the full
    /// `cached_events` slice, once. Honours the §3.2.1
    /// one-time-evaluation contract: repeat `ct/event-load` calls reuse
    /// the cached projection and do NOT re-decode `ProgramEvent.metadata`;
    /// the `marker_decode_calls` counter advances only on a build. The
    /// cache is dropped with the events it projects
    /// (`ensure_events_loaded`).
    fn ensure_marker_rows(&mut self) {
        if self.cached_marker_rows.is_some() {
            return;
        }
        let all_events = match self.cached_events.as_ref() {
            Some(events) => events,
            None => return,
        };
        let mut rows: Vec<MarkerEventRow> = Vec::new();
        for (absolute_index, event) in all_events.iter().enumerate() {
            self.marker_decode_calls
                .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let Some(payload) = decode_event_log_marker_payload(event, absolute_index) else {
                continue;
            };
            rows.push(MarkerEventRow {
                event_index: absolute_index,
                marker_id: payload.marker_id,
                boundary_id: payload.boundary_id,
                direction: payload.direction.as_str().to_string(),
                key_text: payload.key_text,
                key_value: payload.key_value,
                show_text: payload.show_text,
                show_value: payload.show_value,
                description: payload.description,
                format: payload.format,
                source_path: event.high_level_path.clone(),
                source_line: event.high_level_line.max(0) as usize,
                step_id: event.direct_location_rr_ticks,
            });
        }
        self.cached_marker_rows = Some(rows);
    }

    /// M25b — The marker rows of the events served by one `ct/event-load`
    /// page, from the projection `ensure_marker_rows` built.
    ///
    /// A page is not a contiguous run of recorded events once it is cut
    /// from a sorted or searched list, so a marker belongs to the page when
    /// its event does — matched by each page row's index in the recorded
    /// log (`page_recorded`; none for a trace-log row, which has no marker)
    /// — and is re-numbered by that event's row in
    /// the page, which is what the frontend joins against the
    /// `events: [...]` array on.
    fn collect_marker_rows_for_page(&mut self, page_recorded: &[Option<usize>]) -> Vec<MarkerEventRow> {
        self.ensure_marker_rows();
        // Each page row's recorded index; a trace-log row has none, and no
        // marker.
        let row_in_page: HashMap<usize, usize> = page_recorded
            .iter()
            .enumerate()
            .filter_map(|(row, recorded)| recorded.map(|r| (r, row)))
            .collect();
        let mut rows: Vec<MarkerEventRow> = self
            .cached_marker_rows
            .as_deref()
            .unwrap_or_default()
            .iter()
            .filter_map(|row| {
                row_in_page.get(&row.event_index).map(|&page_row| {
                    let mut adjusted = row.clone();
                    adjusted.event_index = page_row;
                    adjusted
                })
            })
            .collect();
        // In the page's order, as the events are.
        rows.sort_by_key(|row| row.event_index);
        rows
    }

    /// M25b — `ct/pairIndexLookup` handler. Returns the counterparts
    /// of the queried `(boundary_id, direction, key_value)` triple by
    /// walking this handler's local pair index. For a multi-trace
    /// session, the request is routed to the trace that the frontend
    /// resolved the marker against; cross-trace counterparts are
    /// resolved by the session-level [`crate::session_handler::
    /// SessionHandler::pair_index`] surface. This per-handler variant
    /// keeps the single-trace path cheap and avoids a session-wide
    /// re-derivation on every UI lookup.
    pub fn pair_index_lookup(
        &mut self,
        req: dap::Request,
        args: PairIndexLookupArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let direction =
            crate::correlation_markers::MarkerDirection::parse(&args.direction).ok_or_else(|| -> Box<dyn Error> {
                format!(
                    "ct/pairIndexLookup: unknown direction `{}` (expected `send` or `recv`)",
                    args.direction
                )
                .into()
            })?;

        let index = self.build_local_pair_index();
        let opposite = direction.opposite();
        let counterparts: Vec<PairIndexCounterpart> = index
            .get(&args.boundary_id, opposite)
            .iter()
            .filter(|view| view.payload.key_value == args.key_value)
            .map(|view| PairIndexCounterpart {
                recording_id: view.recording_id.clone(),
                role: None,
                step_id: view.step_id,
                source_path: view.source_path.clone(),
                source_line: view.source_line,
                marker_id: view.payload.marker_id,
                boundary_id: view.payload.boundary_id.clone(),
                direction: view.payload.direction.as_str().to_string(),
                key_text: view.payload.key_text.clone(),
                key_value: view.payload.key_value.clone(),
                show_text: view.payload.show_text.clone(),
                show_value: view.payload.show_value.clone(),
                format: view.payload.format.clone(),
            })
            .collect();

        self.respond_dap(req, serde_json::json!({ "counterparts": counterparts }), sender)?;
        Ok(())
    }

    /// Test-only setter for the per-handler `cached_events` slice.
    /// Mirrors the M21 pattern (`install_materialized_origin_metadata_decoder`)
    /// of seeding handler state without going through the full
    /// `replay.load_events()` pipeline. The setter also invalidates
    /// the M25b marker-row cache so subsequent `event_load` calls
    /// re-derive against the freshly-installed events.
    pub fn set_cached_events_for_tests(&mut self, events: Vec<ProgramEvent>) {
        // As `ensure_events_loaded` does: the event database's recorded table
        // is the same list, so the event log's global table is it too.
        self.event_db.replace_record_events(&events);
        self.cached_events = Some(events);
        self.event_tick_index = None;
        self.cached_marker_rows = None;
        self.cached_terminal_events = None;
        self.cached_terminal_lines = None;
        self.marker_decode_calls.store(0, std::sync::atomic::Ordering::Relaxed);
    }

    /// Build the per-handler [`crate::correlation_index::PairIndex`]
    /// by walking this handler's `event_db.firings_by_source_location`
    /// table and decoding the marker payload from each firing's
    /// `ProgramEvent.metadata` slot. Mirrors the session-level
    /// [`crate::session_handler::SessionHandler::pair_index`] surface
    /// scoped to a single trace — used by `pair_index_lookup` and by
    /// the M25b DAP tests.
    pub fn build_local_pair_index(&self) -> crate::correlation_index::PairIndex {
        use crate::correlation_index::MarkerEventView;
        use crate::correlation_markers::MarkerPayload;

        let mut events: Vec<MarkerEventView> = Vec::new();
        for (_, firings) in self.event_db.firings_by_source_location.iter() {
            for firing in firings {
                let Some(event) = self.event_db.program_event_at(firing) else {
                    continue;
                };
                let Some(payload) = MarkerPayload::decode(&event.metadata) else {
                    continue;
                };
                events.push(MarkerEventView::new(
                    String::new(),
                    firing.step_id.0,
                    event.high_level_path.clone(),
                    event.high_level_line.max(0) as usize,
                    payload,
                ));
            }
        }
        crate::correlation_index::PairIndex::build(&events)
    }

    pub fn event_jump(
        &mut self,
        req: dap::Request,
        event: ProgramEvent,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        if event.kind != EventLogKind::TraceLogEvent {
            let _ = self.replay.event_jump(&event)?;
        } else {
            self.replay.tracepoint_jump(&event)?;
        }
        self.step_id = self.replay.current_step_id();
        self.complete_move(false, sender.clone())?;

        // Same omission as `calltrace_jump`, found by reading the neighbours
        // rather than by measuring: `ct/event-jump` is the Event Log's own
        // row-click command and it had the identical shape — `_req` unused,
        // events emitted, no response. Nothing in the suite that found the
        // calltrace one exercises this command, so it would have kept waiting
        // silently until an Event Log pane awaited it.
        self.respond_dap(req, 0, sender)?;
        Ok(())
    }

    /// The recording's [`AsyncLinkIndex`](crate::async_continuation::AsyncLinkIndex),
    /// built once and reused while the trace (its step count and folder) stays
    /// the same. A materialized session is handed the same index, so the
    /// origin chain follows exactly the links `ct/async-links` reports.
    pub fn async_link_index(&mut self) -> Arc<crate::async_continuation::AsyncLinkIndex> {
        let step_count = self.reader.step_count();
        if let Some((count, folder, index)) = self.async_link_index.as_ref()
            && *count == step_count
            && folder.as_deref() == self.trace_folder.as_deref()
        {
            return index.clone();
        }
        let index = Arc::new(crate::async_continuation::AsyncLinkIndex::build(
            self.reader.as_ref(),
            self.trace_folder.as_deref(),
        ));
        if let Some(session) = self.replay.as_any_mut().downcast_mut::<MaterializedReplaySession>() {
            session.set_async_link_index(index.clone());
        }
        self.async_link_index = Some((step_count, self.trace_folder.clone(), index.clone()));
        index
    }

    /// `ct/async-links`: every async continuation link, the fork-join groups,
    /// and the links incident to the current execution position.
    pub fn async_links(&mut self, req: dap::Request, sender: Sender<DapMessage>) -> Result<(), Box<dyn Error>> {
        let index = self.async_link_index();
        let cur_step = self.step_id.0;
        let cur_call_key = self
            .reader
            .call_key_for_step(self.step_id)
            .map(|k| k.0.to_string())
            .unwrap_or_default();

        let current_links_from: Vec<_> = index
            .summaries
            .iter()
            .filter(|l| {
                l.registration_step == cur_step || (!cur_call_key.is_empty() && l.registration_call_key == cur_call_key)
            })
            .collect();
        let current_links_to: Vec<_> = index
            .summaries
            .iter()
            .filter(|l| {
                l.outcome != "unresolved"
                    && (l.continuation_step == cur_step
                        || (!cur_call_key.is_empty() && l.continuation_call_key == cur_call_key))
            })
            .collect();

        let body = serde_json::json!({
            "hasAsync": !index.summaries.is_empty() || !index.groups.is_empty(),
            "fromCache": index.from_cache,
            "currentStepId": cur_step,
            "currentCallKey": cur_call_key,
            "links": index.summaries,
            "forkJoinGroups": index.groups,
            "currentLinksFrom": current_links_from,
            "currentLinksTo": current_links_to,
        });
        self.respond_dap(req, body, sender)?;
        Ok(())
    }

    /// `ct/step-into-async` / `ct/follow-continuation` (`CoStepIn`): jump
    /// between an async registration (`await` / thread start) and its
    /// continuation, forward or reverse.
    ///
    /// Answers without moving (`moved: false`) when there is no link
    /// (`status: "none"`), when the only candidates were never resumed or point
    /// outside the trace (`"unresolved"`), and when several candidates fit
    /// (`"ambiguous"`, with `candidates`). A forward step never lands before
    /// the step it starts from, a reverse step never after it.
    pub fn step_into_async(
        &mut self,
        req: dap::Request,
        args: serde_json::Value,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        use crate::async_continuation::ContinuationLinkSummary;

        let direction = args.get("direction").and_then(|v| v.as_str()).unwrap_or("forward");
        let is_reverse = direction.eq_ignore_ascii_case("reverse")
            || direction.eq_ignore_ascii_case("backward")
            || args.get("reverse").and_then(|v| v.as_bool()).unwrap_or(false);
        let direction_str = if is_reverse { "reverse" } else { "forward" };
        let requested_link_id = args.get("linkId").and_then(|v| v.as_u64());
        let requested_call_key = args
            .get("callKey")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string())
            .unwrap_or_default();
        let requested_step = args.get("stepId").and_then(|v| v.as_i64()).unwrap_or(self.step_id.0);

        let index = self.async_link_index();
        let summaries = &index.summaries;
        let step_count = index.step_count as i64;

        let cur_call_key = if !requested_call_key.is_empty() {
            requested_call_key
        } else {
            self.reader
                .call_key_for_step(StepId(requested_step))
                .map(|k| k.0.to_string())
                .unwrap_or_default()
        };

        let not_moved = |status: &str, reason: &str| {
            serde_json::json!({
                "status": status,
                "outcome": status,
                "moved": false,
                "direction": direction_str,
                "reason": reason,
            })
        };

        let candidates: Vec<&ContinuationLinkSummary> = if let Some(lid) = requested_link_id {
            summaries.iter().filter(|l| l.id == lid).collect()
        } else if is_reverse {
            let exact: Vec<_> = summaries
                .iter()
                .filter(|l| l.outcome != "unresolved" && l.continuation_step == requested_step)
                .collect();
            if !exact.is_empty() {
                exact
            } else {
                // The latest continuation into this frame at or before the
                // current step, whose registration lies strictly before it.
                summaries
                    .iter()
                    .filter(|l| {
                        l.outcome != "unresolved"
                            && !cur_call_key.is_empty()
                            && l.continuation_call_key == cur_call_key
                            && l.continuation_step <= requested_step
                            && l.registration_step < requested_step
                    })
                    .collect()
            }
        } else {
            let exact: Vec<_> = summaries
                .iter()
                .filter(|l| l.registration_step == requested_step)
                .collect();
            if !exact.is_empty() {
                exact
            } else {
                // The next registration in this frame at or after the current
                // step whose continuation lies strictly after it — never an
                // earlier one, which would move backward in time.
                summaries
                    .iter()
                    .filter(|l| {
                        !cur_call_key.is_empty()
                            && l.registration_call_key == cur_call_key
                            && l.registration_step >= requested_step
                            && (l.outcome == "unresolved" || l.continuation_step > requested_step)
                    })
                    .collect()
            }
        };

        if candidates.is_empty() {
            let body = not_moved("none", "No async continuation link at the current execution point");
            self.respond_dap(req, body, sender)?;
            return Ok(());
        }

        if candidates.iter().all(|c| c.outcome == "unresolved") {
            let mut body = not_moved(
                "unresolved",
                "The async continuation was never resumed (cancelled, abandoned or still pending when the recording ended)",
            );
            body["link"] = serde_json::to_value(candidates[0])?;
            self.respond_dap(req, body, sender)?;
            return Ok(());
        }

        let mut actionable: Vec<&ContinuationLinkSummary> =
            candidates.into_iter().filter(|c| c.outcome != "unresolved").collect();
        let target_of = |c: &ContinuationLinkSummary| {
            if is_reverse {
                c.registration_step
            } else {
                c.continuation_step
            }
        };

        if requested_link_id.is_none() {
            let any_ambiguous = actionable.iter().any(|c| c.outcome == "ambiguous");
            if !any_ambiguous && actionable.len() > 1 {
                // Prefer links of the active frame, then the nearest target in
                // the requested direction.
                if !cur_call_key.is_empty() {
                    let same_frame: Vec<_> = actionable
                        .iter()
                        .copied()
                        .filter(|c| {
                            if is_reverse {
                                c.continuation_call_key == cur_call_key
                            } else {
                                c.registration_call_key == cur_call_key
                            }
                        })
                        .collect();
                    if !same_frame.is_empty() {
                        actionable = same_frame;
                    }
                }
                if is_reverse {
                    actionable.sort_by_key(|c| std::cmp::Reverse(c.registration_step));
                } else {
                    actionable.sort_by_key(|c| (c.registration_step, c.continuation_step));
                }
                actionable.truncate(1);
            }
            let distinct_targets: std::collections::HashSet<i64> = actionable.iter().map(|c| target_of(c)).collect();
            if any_ambiguous || distinct_targets.len() > 1 {
                let mut body = not_moved(
                    "ambiguous",
                    "Several async continuations match this execution point; pick one",
                );
                body["candidates"] = serde_json::to_value(&actionable)?;
                self.respond_dap(req, body, sender)?;
                return Ok(());
            }
        }

        let chosen = actionable[0];
        let target_step = target_of(chosen);
        if target_step < 0 || target_step >= step_count {
            let mut body = not_moved(
                "unresolved",
                "The async continuation's target step is outside the recording",
            );
            body["link"] = serde_json::to_value(chosen)?;
            self.respond_dap(req, body, sender)?;
            return Ok(());
        }

        self.replay.jump_to(StepId(target_step))?;
        self.step_id = self.replay.current_step_id();
        self.complete_move(false, sender.clone())?;

        let body = serde_json::json!({
            "status": "linked",
            "outcome": chosen.outcome,
            "moved": true,
            "direction": direction_str,
            "targetStepId": self.step_id.0,
            "link": chosen,
        });
        self.respond_dap(req, body, sender)?;
        Ok(())
    }

    pub fn calltrace_jump(
        &mut self,
        req: dap::Request,
        location: Location,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        // A call-trace row names a FRAME (Click-Navigation.md §2.1/§2.2), and
        // the jump must land in that frame wherever the session is now.
        match self.trace_kind {
            TraceKind::Materialized => {
                // A materialized row's `rr_ticks` is its call's entry step,
                // which identifies the call by itself.
                let step_id = StepId(location.rr_ticks.0); // using this field
                // for compat with rr/gdb core support
                self.replay.jump_to(step_id)?;
                self.step_id = self.replay.current_step_id();
            }
            TraceKind::Recreator => {
                // A native row is a frame of the call stack the replay worker
                // served at the moment the row was loaded (the recreator
                // branch of `load_calltrace_section`): `rr_ticks` is that
                // moment (rr ticks, or the MCR geid) and `callstack_depth`
                // the frame's depth in that stack.
                //
                // This used to be `callstack_jump(depth)` alone, which moves
                // along the CURRENT stack. A row loaded at another moment —
                // the call trace the pane held before the session moved —
                // names a call that need not be on the current stack, and
                // the session then stayed where it was or went to whatever
                // frame of the current stack had that depth (codetracer-pm
                // issue
                // `2026-10-21-native-calltrace-jump-moves-only-along-the-current-stack.md`).
                // The row's moment is not `rr_ticks`: every stop between two
                // MCR events shares one geid, and branch-free code shares one
                // rr tick count, so two calls of one function at one depth can
                // have rows that agree on every coordinate. The worker stamps
                // each frame with the exact stop (`replay_position`), the
                // client sends it back, and `jump_to_call` on such a location
                // moves to the row's frame — along the current stack when the
                // stop is the current one, otherwise by returning to that stop
                // first — or refuses (codetracer-native-backend,
                // `frame_position.rs`).
                //
                // A row without one (a client or a worker that predates it)
                // names no stop, and serving it would land in whichever stop
                // shares its coordinate: it is refused, by name, rather than
                // guessed (Click-Navigation.md §2.2, §3.3).
                if location.replay_position.is_empty() {
                    return Err(format!(
                        "ct/calltrace-jump: the call-trace row of {}:{} (depth {}) names no replay \
                         position, so the stop it was loaded at cannot be found again; reload the \
                         call trace (the row came from a replay worker or client that does not \
                         send one)",
                        location.path, location.line, location.callstack_depth
                    )
                    .into());
                }
                if let Err(refusal) = self.replay.jump_to_call(&location) {
                    // The worker may have run the replay while finding out
                    // that it cannot serve the row (it returns to where it
                    // was when it can, and says so). Report where the
                    // session is, then the refusal, so the client never shows
                    // a position the session has left.
                    return Err(self.report_stop_after_failed_move(refusal, sender));
                }
                let _ = self.replay.load_location(&mut self.expr_loader)?;
                self.step_id = self.replay.current_step_id();
            }
            TraceKind::Emulator => {
                // An emulator row's `rr_ticks` is an emulator step number and
                // its depth counts from the innermost frame
                // (`EmulatorReplaySession::load_callstack`). `jump_to_call`
                // re-executes to that step for the innermost frame and
                // refuses an outer one, which forward-only replay cannot
                // reach.
                let _ = self.replay.jump_to_call(&location)?;
                let _ = self.replay.load_location(&mut self.expr_loader)?;
                self.step_id = self.replay.current_step_id();
            }
        }
        self.complete_move(false, sender.clone())?;

        // The RESPONSE, which this handler used to omit entirely.
        //
        // `complete_move` emits EVENTS (`stopped`, `ct/complete-move`), and an
        // event is not a response: a DAP transport correlates a reply to a
        // request by `request_seq`, so a request that only ever produces events
        // is never settled. The caller does not get an error and does not get a
        // refusal — it waits forever. Measured over the published wasm engine:
        // `ct/calltrace-jump` was dispatched, moved the session, emitted its
        // stopped event, and returned no response in 20 s while the worker
        // stayed healthy and answered every later request.
        //
        // That is strictly worse than being unimplemented, because an
        // unimplemented command is REFUSED BY NAME (the `handle_request`
        // fallthrough returns "command … not supported here") and a caller can
        // render that. A pane awaiting this one spins with nothing on screen to
        // say why.
        //
        // `0` is the body every other move handler responds with — see
        // `next_or_step_back_dap` — so this is the existing convention being
        // applied, not a new one.
        self.respond_dap(req, 0, sender)?;
        Ok(())
    }

    /// `ct/load-value-elements`: the next slice of a collection the locals
    /// budget cut short ("Load More", UI-Data-Loading-Guidelines Pattern 3),
    /// out of the untruncated answer kept for the stop.
    pub fn load_value_elements(
        &mut self,
        req: dap::Request,
        args: task::LoadValueElementsArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let Some((ticks, locals)) = self.full_locals.as_ref() else {
            return Err("ct/load-value-elements: no ct/load-locals answer to continue".into());
        };
        if *ticks != args.rr_ticks {
            return Err(format!(
                "ct/load-value-elements: asked about tick {} but the locals are about tick {}",
                args.rr_ticks, ticks
            )
            .into());
        }
        let Some(local) = locals.iter().find(|l| l.expression == args.expression) else {
            return Err(format!("ct/load-value-elements: no local named {:?}", args.expression).into());
        };
        let slice = value_budget::elements_slice(&local.value, &args.path, args.start_index, args.count)
            .map_err(|e| format!("ct/load-value-elements: {e:?}"))?;
        self.respond_dap(
            req,
            task::LoadValueElementsResponseBody {
                elements: slice.elements,
                start_index: slice.start_index,
                total: slice.total,
                more: slice.more,
            },
            sender,
        )?;
        Ok(())
    }

    /// `ct/load-flow-value-elements`: the next slice of a collection a flow
    /// value's preview cut short (the popup's "k of N shown"). Out of the
    /// uncut value kept when the flow was sent, or, for a flow that loaded only
    /// its previews, out of the value loaded whole at the step's exact stop:
    /// the flow's replay returns there (`jump_to_call` with the stop's
    /// `replay_position`). The session's own debugger does not move.
    pub fn load_flow_value_elements(
        &mut self,
        req: dap::Request,
        args: task::LoadFlowValueElementsArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let Some((_, held_back)) = self
            .flow_held_back
            .iter()
            .rev()
            .find(|(ticks, _)| *ticks == args.flow_rr_ticks)
        else {
            return Err(format!(
                "ct/load-flow-value-elements: no flow at tick {} is kept (it was replaced by later ones)",
                args.flow_rr_ticks
            )
            .into());
        };
        let whole = match held_back.whole(args.step_count, args.after, &args.expression) {
            Some(whole) => whole,
            None => {
                let Some(stop) = held_back
                    .position(args.step_count, args.after, &args.expression)
                    .cloned()
                else {
                    return Err(format!(
                        "ct/load-flow-value-elements: the flow at tick {} kept no cut value of {:?} at step {}",
                        args.flow_rr_ticks, args.expression, args.step_count
                    )
                    .into());
                };
                self.load_flow_value_at_stop(&stop, &args.expression)?
            }
        };
        // At the root of a value that is not a collection (a struct whose
        // field the preview cut), the "elements" are its fields: the popup
        // asks for them whole to show the whole value.
        let slice = if args.path.is_empty() && !value_budget::is_collection(whole.kind) {
            let total = whole.elements.len();
            value_budget::ElementsSlice {
                elements: whole.elements.clone(),
                start_index: 0,
                total,
                more: false,
            }
        } else {
            value_budget::elements_slice(&whole, &args.path, args.start_index, args.count)
                .map_err(|e| format!("ct/load-flow-value-elements: {e:?}"))?
        };
        self.respond_dap(
            req,
            task::LoadValueElementsResponseBody {
                elements: slice.elements,
                start_index: slice.start_index,
                total: slice.total,
                more: slice.more,
            },
            sender,
        )?;
        Ok(())
    }

    /// `expression`'s value, whole, at the exact stop a flow kept for it.
    fn load_flow_value_at_stop(&mut self, stop: &Location, expression: &str) -> Result<Value, Box<dyn Error>> {
        // The popup waits on this one jump. On a host at load 109 it took
        // over the 10 s a side replay's query is given, and the popup stayed
        // cut (Pascal sudoku, 2026-11-20); a working worker is waited for.
        self.replay.set_waits_on_busy_motions(true);
        let jumped = self.replay.jump_to_call(stop);
        self.replay.set_waits_on_busy_motions(false);
        let landed = jumped.map_err(|e| {
            format!(
                "ct/load-flow-value-elements: the replay could not return to the step's stop at {}:{}: {e}",
                stop.path, stop.line
            )
        })?;
        info!(
            "  load-flow-value-elements: back at {}:{} (tick {}) for {expression:?}",
            landed.path, landed.line, landed.rr_ticks.0
        );
        let lang = crate::lang::lang_from_context(std::path::Path::new(&stop.path));
        let record = self.replay.load_value(expression, None, lang)?;
        Ok(crate::value::to_ct_value(&record))
    }

    /// `ct/load-symbols`: every function the recording called, once, with
    /// the tick of its first call — the omnibar's symbol index. It used to be
    /// derived from whatever call-trace section the client happened to hold,
    /// so a function outside that window could not be found.
    pub fn load_symbols(&mut self, req: dap::Request, sender: Sender<DapMessage>) -> Result<(), Box<dyn Error>> {
        let mut first_call: HashMap<usize, i64> = HashMap::new();
        for db_call in self.reader.calls_iter() {
            first_call.entry(db_call.function_id.0).or_insert(db_call.step_id.0);
        }
        let mut symbols: Vec<task::SymbolEntry> = Vec::new();
        for (id, function) in self.reader.functions_iter() {
            if let Some(&ticks) = first_call.get(&id.0) {
                symbols.push(task::SymbolEntry {
                    name: function.name.clone(),
                    path: self.reader.path(function.path_id).unwrap_or("").to_string(),
                    line: function.line.0,
                    first_call_ticks: ticks,
                });
            }
        }
        symbols.sort_by(|a, b| a.name.cmp(&b.name).then(a.first_call_ticks.cmp(&b.first_call_ticks)));
        self.respond_dap(req, task::LoadSymbolsResponseBody { symbols }, sender)?;
        Ok(())
    }

    pub fn calltrace_search(
        &mut self,
        req: dap::Request,
        arg: CallSearchArg,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        // Native recordings have no materialized calls in `reader`: ask the
        // replay to enumerate them, keeping the browsing session untouched.
        if self.trace_kind == TraceKind::Recreator {
            let (calls, total) = self.replay.search_calls(&arg.value, arg.limit)?;
            sender.send(self.dap_client.calltrace_search_event(calls.clone())?)?;
            self.respond_dap(req, CallSearchResponseBody { calls, total }, sender)?;
            return Ok(());
        }
        let mut calls: Vec<Call> = vec![];
        let mut list: Vec<usize> = vec![];
        let re = Regex::new(&arg.value)?;

        for (id, function) in self.reader.functions_iter() {
            if re.is_match(&function.name) {
                list.push(id.0);
            }
        }

        // Count every match, but build a `Call` only for the ones answered:
        // the search's `limit` is the requesting pane's window.
        let mut total = 0usize;
        for db_call in self.reader.calls_iter() {
            if list.contains(&db_call.function_id.0) {
                total += 1;
                if arg.limit == 0 || calls.len() < arg.limit {
                    // expanded children count not relevant here
                    //
                    // The SEEKABLE call stream is the record the calltrace
                    // pane reads (`Calltrace::new`), and it carries the
                    // call's return value. The materialized table
                    // `calls_iter` walks does not on a CTFS trace (its
                    // `return_value` is `None` for every call), so a search
                    // answered from it reported every function as returning
                    // nothing while the pane showed `=> "…"` for the same call.
                    let record = self.reader.seekable_call(db_call.key);
                    calls.push(
                        self.reader
                            .to_call(record.as_ref().unwrap_or(db_call), &mut self.expr_loader),
                    );
                }
            }
        }

        let raw_event = self.dap_client.calltrace_search_event(calls.clone())?;
        sender.send(raw_event)?;
        // Include search results in the response body for customRequest().
        //
        // Wrap the calls in ``CallSearchResponseBody { calls }`` instead
        // of sending the bare ``Vec<Call>``.  VS Code's
        // ``vscode.debug.activeDebugSession.customRequest`` rejects the
        // pending promise when the DAP response ``body`` is a top-level
        // JSON array (it expects an object); the WDIO leo + solana deep
        // suites' ``can search the calltrace for <fn>`` tests see
        // ``{ok: false}`` for this reason even though the in-process
        // reproducer (``leo_search_calltrace_returns_compute_call``)
        // confirms the handler returns ``success=true`` with the
        // correct calls.  Wrapping in an object brings this response
        // into the same shape every other ``ct/*`` custom command uses.
        self.respond_dap(req, CallSearchResponseBody { calls, total }, sender)?;
        Ok(())
    }

    fn id_to_name(&self, variable_id: VariableId) -> &str {
        self.reader.variable_name(variable_id).unwrap_or("<unknown>")
    }

    pub fn load_history(
        &mut self,
        req: dap::Request,
        load_history_arg: LoadHistoryArg,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        if self.trace_kind == TraceKind::Recreator {
            self.replay = Box::new(RecreatorReplaySession::with_reserved_index(
                "tracepoint",
                self.ct_rr_args.clone(),
            ));
        };
        let (all_history, address) = self.replay.load_history(&load_history_arg)?;
        // THE WINDOW the pane asked for (`start` / `count`), cut before the
        // per-entry origin summaries are built, so only the entries shown pay
        // for one. `count` 0 is every entry from `start` (the older callers).
        let total = all_history.len();
        let window_start = load_history_arg.start.min(total);
        let window_end = if load_history_arg.count == 0 {
            total
        } else {
            (window_start + load_history_arg.count).min(total)
        };
        let history_results_with_records = &all_history[window_start..window_end];
        // Per spec §3.2.3 (and the M2 deliverable expanding
        // `ct/load-history` with per-entry origin summaries), each
        // historic value carries its own `OriginSummary`. On a
        // materialized trace without an omniscient DB, the default
        // mode is *placeholder* — each entry encodes its
        // (variable_name, historic step_id) into the placeholder
        // token so the frontend can lazily fill it via
        // `ct/originSummary` (spec §5.3.2).
        //
        // M21 — when the trace is in Mode 3 (omniscient DB +
        // origin metadata; see `classify_eager_mode`), the
        // dispatcher flips the per-entry default to eager. Each
        // history entry's summary is computed directly from the
        // M19 metadata decoder. Lazy intervals (Mode 3 `lazy`)
        // fall through to the placeholder so the frontend renders
        // `[?]` until the background indexer fills the interval.
        //
        // Performance: we snapshot the per-call state ONCE (mode
        // class, decoder, variable id, patterns fingerprint) before
        // walking the entries.  The hot loop then makes zero
        // additional calls into `Handler` slots that would otherwise
        // re-read the trace's `meta_dat/` directory per row (which is
        // unreachable within the M21 spec's 700 ms budget for a
        // 10 000-entry history).
        let eager_class = self.classify_eager_mode();
        let decoder_snapshot = if self.trace_kind == TraceKind::Materialized && eager_class.flips_eager() {
            self.clone_origin_metadata_decoder()
        } else {
            None
        };
        let variable_id_snapshot = if eager_class.flips_eager() {
            self.reader.variable_id_for(&load_history_arg.expression)
        } else {
            None
        };
        let patterns_fingerprint_snapshot = self.patterns_fingerprint_cached();
        let builder_class = eager_class;
        let mut history_results: Vec<HistoryResult> = Vec::with_capacity(history_results_with_records.len());
        for r in history_results_with_records.iter() {
            let entry_step_id = StepId(r.location.rr_ticks.0);
            let summary = if self.trace_kind == TraceKind::Materialized {
                // Try eager path when the trace is Mode 3 + the
                // metadata decoder covers `(variable_id, step_id)`.
                let eager = if builder_class.flips_eager() {
                    if let (Some(var_id), Some(decoder)) = (variable_id_snapshot, decoder_snapshot.as_ref()) {
                        crate::eager_origin_mode::EagerSummaryBuilder::new(Some(decoder), builder_class)
                            .lookup_eager(var_id, entry_step_id)
                    } else {
                        None
                    }
                } else {
                    None
                };
                Some(eager.unwrap_or_else(|| {
                    self.build_origin_summary_placeholder_with_fingerprint(
                        &load_history_arg.expression,
                        entry_step_id,
                        &patterns_fingerprint_snapshot,
                    )
                }))
            } else if eager_class.flips_eager() {
                // Non-materialized backend in eager mode — same per-key
                // decoder hit, otherwise placeholder so the frontend
                // renders `[?]`.
                let eager = if let (Some(var_id), Some(decoder)) = (variable_id_snapshot, decoder_snapshot.as_ref()) {
                    crate::eager_origin_mode::EagerSummaryBuilder::new(Some(decoder), builder_class)
                        .lookup_eager(var_id, entry_step_id)
                } else {
                    None
                };
                Some(eager.unwrap_or_else(|| {
                    self.build_origin_summary_placeholder_with_fingerprint(
                        &load_history_arg.expression,
                        entry_step_id,
                        &patterns_fingerprint_snapshot,
                    )
                }))
            } else {
                None
            };
            history_results.push(HistoryResult {
                location: r.location.clone(),
                value: to_ct_value(&r.value),
                time: r.time,
                description: r.description.clone(),
                origin_summary: summary,
            });
        }

        let mut history_update = HistoryUpdate::new(load_history_arg.expression.clone(), address, &history_results);
        history_update.total = total;
        history_update.start = window_start;
        let raw_event = self.dap_client.updated_history_event(history_update.clone())?;

        sender.send(raw_event)?;

        // Include history data in the response body for customRequest().
        self.respond_dap(req, &history_update, sender)?;
        Ok(())
    }

    /// `ct/history-jump`: move to a recorded location. Answered with an empty
    /// body after the move's `stopped` / `ct/complete-move` (the DAP answers
    /// every request); a location the replay cannot reach is refused by the
    /// caller's error path before anything moves.
    pub fn history_jump(
        &mut self,
        req: dap::Request,
        loc: Location,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        info!("history_jump: doing location jump to {loc:?}");
        self.replay.location_jump(&loc)?;
        self.step_id = self.replay.current_step_id();
        self.complete_move(false, sender.clone())?;
        self.respond_dap(req, serde_json::json!({}), sender)
    }

    // -----------------------------------------------------------------
    // Value Origin Tracking — `ct/originChain` and `ct/originSummary`
    // dispatch (spec §5.3, §5.3.2). Materialized traces drive the Path B
    // algorithm in `db::MaterializedReplaySession`; emulator and
    // recreator sessions return DAP error 6103 until M11 / M18.
    // -----------------------------------------------------------------

    /// Normalise `args` and derive the per-request budget the way
    /// [`Self::origin_chain`] does, then run the per-backend single-trace
    /// algorithm and return the chain **without** touching the DAP wire.
    ///
    /// Factored out of [`Self::origin_chain`] so the session-level
    /// cross-process router
    /// ([`crate::dap_server::handle_origin_chain_via_session`]) can drive
    /// the very same computation on a sibling trace's `Handler` while
    /// composing a multi-recording chain. Keeping one implementation is
    /// what makes the cross-process chain's sibling hops identical to the
    /// hops a direct single-trace query on that sibling would produce.
    pub fn compute_origin_chain(
        &mut self,
        args: &task::CtOriginChainArguments,
    ) -> Result<task::OriginChain, crate::origin_query::OriginError> {
        let mut args = args.clone();
        if args.step_id < 0 && self.trace_kind != TraceKind::Recreator {
            args.step_id = self.step_id.0;
        }
        // Build the per-request budget. Defaults from spec §6.1.7. The
        // recreator (RR) backend caps `max_hops` lower than the
        // materialized backend per M11 spec §6.3 — half (8 vs 16) —
        // because each RR hop costs a reverse-continue.
        let mut budget = task::OriginBudget {
            max_hops: args.max_hops,
            wall_clock_ms: task::origin_wall_clock_ms(),
            max_steps_scanned: task::DEFAULT_ORIGIN_MAX_STEPS_SCANNED,
        };
        if self.trace_kind == TraceKind::Recreator && budget.max_hops > crate::recreator_origin::RR_DEFAULT_MAX_HOPS {
            budget.max_hops = crate::recreator_origin::RR_DEFAULT_MAX_HOPS;
        }
        // M17 — MCR backend caps `max_hops` at the raised default of 32
        // (per spec §12). Requests carrying a higher `args.max_hops`
        // are clamped down here so the per-tier latency stays bounded.
        if self.trace_kind == TraceKind::Emulator && budget.max_hops > crate::emulator_origin::MCR_DEFAULT_MAX_HOPS {
            budget.max_hops = crate::emulator_origin::MCR_DEFAULT_MAX_HOPS;
        }
        match self.trace_kind {
            TraceKind::Materialized => {
                let patterns = self.load_origin_patterns();
                let meta_dat_sources_root = self.meta_dat_sources_root();
                self.materialized_origin_chain(&args, &budget, &patterns, meta_dat_sources_root.as_deref())
            }
            TraceKind::Emulator => self.emulator_origin_chain(&args, &budget),
            TraceKind::Recreator => {
                let patterns = self.load_origin_patterns();
                let meta_dat_sources_root = self.meta_dat_sources_root();
                self.recreator_origin_chain(&args, &budget, &patterns, meta_dat_sources_root.as_deref())
            }
        }
    }

    /// Send an already-computed chain back over the DAP wire, emitting
    /// the companion `ct/updated-origin-chain` event first.
    ///
    /// Split out of [`Self::origin_chain`] so the session-level
    /// cross-process router can reuse the identical response shape after
    /// the composer has extended the chain across recordings.
    pub fn respond_origin_chain(
        &mut self,
        req: dap::Request,
        result: Result<task::OriginChain, crate::origin_query::OriginError>,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        match result {
            Ok(chain) => {
                // Emit the `ct/updated-origin-chain` event alongside the
                // response so the event-driven UI can react to lazy
                // continuations without re-issuing a fresh request.
                let raw_event = self.dap_client.updated_origin_chain_event(&chain)?;
                sender.send(raw_event)?;
                self.respond_dap(req, &chain, sender)?;
                Ok(())
            }
            Err(origin_err) => {
                self.send_origin_error(req, sender, origin_err)?;
                Ok(())
            }
        }
    }

    /// Dispatch handler for `ct/originChain` (spec §5.3).
    ///
    /// This is the **single-trace** entry point. Multi-recording sessions
    /// are intercepted one level up in
    /// [`crate::dap_server::handle_request_via_session`], which runs the
    /// same computation and then applies the §14.3 cross-process clause
    /// before responding.
    pub fn origin_chain(
        &mut self,
        req: dap::Request,
        args: task::CtOriginChainArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let result = self.compute_origin_chain(&args);
        self.respond_origin_chain(req, result, sender)
    }

    /// Dispatch handler for `ct/originSummary` — batch placeholder fill
    /// (spec §5.3.2).
    pub fn origin_summary(
        &mut self,
        req: dap::Request,
        args: task::CtOriginSummaryArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        // Per spec §5.3.2 per-token errors yield UnknownVariable /
        // UnknownSource summaries rather than request-level failures.
        let mut summaries = Vec::with_capacity(args.tokens.len());
        for token_str in &args.tokens {
            match self.resolve_single_placeholder(token_str) {
                Ok(summary) => summaries.push(summary),
                Err(_) => {
                    summaries.push(task::OriginSummary {
                        terminator_kind: task::TerminatorKindWire::UnknownVariable,
                        ..task::OriginSummary::default()
                    });
                }
            }
        }
        self.respond_dap(req, &task::CtOriginSummaryResponse { summaries }, sender)?;
        Ok(())
    }

    fn materialized_origin_chain(
        &mut self,
        args: &task::CtOriginChainArguments,
        budget: &task::OriginBudget,
        patterns: &origin_classifier::PatternSet,
        meta_dat_sources_root: Option<&Path>,
    ) -> Result<task::OriginChain, crate::origin_query::OriginError> {
        // The materialized algorithm lives on `MaterializedReplaySession`.
        // The handler keeps a `Box<dyn ReplaySession>` so we down-cast to
        // the concrete session before invoking the algorithm. Downcast
        // failure means the backend was constructed for a non-materialized
        // trace kind — surface 6103 so the frontend can render the
        // "coming soon" affordance.
        let any_session = self.replay.as_any_mut();
        match any_session.downcast_mut::<MaterializedReplaySession>() {
            Some(session) => session.origin_chain_inferred_with_metadata(
                args,
                budget,
                &mut self.expr_loader,
                patterns,
                meta_dat_sources_root,
                self.materialized_origin_metadata_decoder.as_ref(),
            ),
            None => Err(crate::origin_query::OriginError::unsupported_backend(
                "non-materialized backend (downcast failed)",
            )),
        }
    }

    /// M11 — dispatch to the RR-driver origin algorithm (spec §6.3).
    ///
    /// Mirrors [`Self::materialized_origin_chain`] but routes through
    /// the `RecreatorReplaySession` worker transport. The actual
    /// algorithm lives in [`crate::recreator_origin::run_rr_origin_chain`];
    /// this helper is just the trait-object down-cast + argument plumbing.
    ///
    /// When the down-cast fails (the backend was constructed for a
    /// non-Recreator trace kind despite `self.trace_kind ==
    /// TraceKind::Recreator`) we surface DAP error 6103 so the frontend
    /// renders the "coming soon" affordance instead of a misleading
    /// stack trace.
    fn recreator_origin_chain(
        &mut self,
        args: &task::CtOriginChainArguments,
        budget: &task::OriginBudget,
        patterns: &origin_classifier::PatternSet,
        meta_dat_sources_root: Option<&Path>,
    ) -> Result<task::OriginChain, crate::origin_query::OriginError> {
        let any_session = self.replay.as_any_mut();
        match any_session.downcast_mut::<RecreatorReplaySession>() {
            Some(session) => crate::recreator_origin::run_rr_origin_chain(
                session,
                args,
                budget,
                &mut self.expr_loader,
                patterns,
                meta_dat_sources_root,
            ),
            None => Err(crate::origin_query::OriginError::unsupported_backend(
                "recreator (downcast failed — handler initialised for a non-recreator trace kind)",
            )),
        }
    }

    /// M17 / M20 — dispatch to the appropriate MCR-backend origin
    /// algorithm.
    ///
    /// **Tier selection (spec §6.7 dispatch summary):**
    ///
    /// 1. **M20 omniscient tier** (spec §6.5 + §6.8.2) — selected when
    ///    the session surfaces an [`crate::omniscient_db::OmniscientDb`]
    ///    via [`crate::replay::ReplaySession::omniscient_db`]. The M19
    ///    [`crate::origin_metadata_indexer::OriginMetadataDecoder`]
    ///    routes us through the metadata-driven §6.8.2 path when also
    ///    present (Mode 3); otherwise we fall through to the §6.5
    ///    write-log + classifier shape (Mode 2). The omniscient log
    ///    supersedes both M17 tiers — no data-breakpoint or
    ///    reverse-step work is needed.
    ///
    /// 2. **M17 hybrid tier** (spec §6.4) — fallback when no
    ///    omniscient DB is attached to the trace. This keeps the
    ///    M17-era undo-map + reverse-step path live for traces
    ///    recorded before the omniscient indexer landed on the
    ///    recorder side.
    ///
    /// When the down-cast fails — i.e. `self.trace_kind ==
    /// TraceKind::Emulator` but the handler was constructed with a
    /// placeholder session that is NOT an `EmulatorReplaySession` —
    /// we surface DAP error 6103 so the frontend renders the
    /// "coming soon" affordance instead of a misleading stack trace.
    fn emulator_origin_chain(
        &mut self,
        args: &task::CtOriginChainArguments,
        budget: &task::OriginBudget,
    ) -> Result<task::OriginChain, crate::origin_query::OriginError> {
        let any_session = self.replay.as_any_mut();
        match any_session.downcast_mut::<crate::emulator_session::EmulatorReplaySession>() {
            Some(session) => {
                // Tier-select per spec §6.7. The omniscient log
                // supersedes M17's hybrid path whenever the trace
                // ships one; the metadata decoder is optional and
                // routes us through the §6.8.2 metadata-driven path
                // when present.
                //
                // The decoder is read first so the borrow doesn't
                // overlap with the mutable session borrow `run_*`
                // takes. We clone the decoder out via
                // `OriginMetadataDecoder: Clone`; the decoder owns its
                // sorted indexes so the clone is cheap relative to the
                // omniscient query work that follows.
                // Tier-select per spec §6.7. The omniscient log
                // supersedes M17's hybrid path whenever the trace
                // ships one; the metadata decoder is optional and
                // routes us through the §6.8.2 metadata-driven path
                // when present.
                //
                // `OmniscientDb` is consulted in a sequenced borrow:
                // we copy the (zero-sized) FFI handle out by value so
                // the M20 driver can be called with the session
                // unborrowed. The session itself isn't touched by the
                // omniscient driver — the algorithm is pure against
                // the trait surface.
                if session.omniscient_db().is_some_and(|db| db.is_present()) {
                    let handle = crate::omniscient_db::FfiOmniscientDb::new();
                    let decoder = session.origin_metadata_decoder().cloned();
                    return crate::omniscient_origin::run_omniscient_origin_chain(
                        &handle,
                        decoder.as_ref(),
                        args,
                        budget,
                    );
                }
                // No omniscient log on the trace — fall back to the
                // M17 hybrid path (undo-map last-mile + breakpoint
                // fallback).
                crate::emulator_origin::run_mcr_origin_chain(session, args, budget)
            }
            None => Err(crate::origin_query::OriginError::unsupported_backend(
                "emulator (downcast failed — handler initialised for a non-emulator trace kind, \
                 or the F5c-4 browser-replay session wasn't supplied)",
            )),
        }
    }

    fn resolve_single_placeholder(
        &mut self,
        token_str: &str,
    ) -> Result<task::OriginSummary, crate::origin_query::OriginError> {
        let token = crate::origin_query::OriginContinuationToken::decode(token_str)?;
        let args = task::CtOriginChainArguments {
            variable_name: token.query_variable.clone(),
            variable_path: Vec::new(),
            frame_id: token.current_frame,
            step_id: token.query_step_id,
            thread_id: 0,
            max_hops: task::DEFAULT_ORIGIN_MAX_HOPS,
            lazy: false,
            continuation_token: None,
            session_id: String::new(),
            classify_source: true,
        };
        let budget = task::OriginBudget::default();
        let patterns = self.load_origin_patterns();
        let meta_dat_sources_root = self.meta_dat_sources_root();
        let chain = self.materialized_origin_chain(&args, &budget, &patterns, meta_dat_sources_root.as_deref())?;
        Ok(origin_chain_to_summary(&chain, false))
    }

    fn send_origin_error(
        &mut self,
        req: dap::Request,
        sender: Sender<DapMessage>,
        origin_err: crate::origin_query::OriginError,
    ) -> Result<(), Box<dyn Error>> {
        let body = serde_json::json!({
            "originErrorCode": origin_err.code.as_u32(),
            "message": origin_err.message,
            "detail": origin_err.detail,
        });
        let response = dap::DapMessage::Response(dap::Response {
            base: dap::ProtocolMessage {
                seq: self.dap_client.seq,
                type_: "response".to_string(),
            },
            request_seq: req.base.seq,
            success: false,
            command: req.command.clone(),
            message: Some(origin_err.message.clone()),
            body,
        });
        self.dap_client.seq += 1;
        sender.send(response)?;
        Ok(())
    }

    /// Locate the bundled-sources directory `meta_dat/sources/` for the
    /// active trace, if it exists. Returns `None` when the trace was
    /// recorded without bundled sources (the classifier falls back to
    /// filesystem reads — spec §6.1 "Source-file resolution").
    fn meta_dat_sources_root(&self) -> Option<std::path::PathBuf> {
        // §5.2 — a container that BUNDLED its sources (a self-contained
        // GDScript `.ct`, whose `res://` paths never exist on disk) wins: the
        // bundle was extracted to `bundled_sources_root` at trace open and is
        // authoritative for the classifier's source probe (spec §6.1).
        if let Some(root) = &self.bundled_sources_root {
            return Some(root.clone());
        }
        // Fall back to the recorded workdir's `meta_dat/sources/` for traces
        // that ship on-disk-relative bundled sources (and legacy layouts).
        // That directory is on THIS host, under a working directory the
        // recording names, so a session with host reads off never uses it.
        if !self.source_access.get().host_reads_allowed() {
            return None;
        }
        let candidate = self.reader.workdir().join("meta_dat").join("sources");
        if candidate.is_dir() { Some(candidate) } else { None }
    }

    /// §5.2 — extract the raw source views the `.ct` container bundled to a
    /// stable per-trace directory and remember it as
    /// [`Handler::bundled_sources_root`].
    ///
    /// Godot GDScript traces record `res://` virtual paths that never exist on
    /// the replay host, so the recorder bundles each `.gd`'s source TEXT into
    /// the container's `srcviews.dat` stream (view_kind 0 = raw). We materialise
    /// those raw views onto disk under the file path
    /// [`crate::expr_loader::bundled_source_path`] derives — i.e. the same
    /// `res://`-scheme-stripped layout the value-origin classifier probes (spec
    /// §6.1) — so `ExprLoader::load_file`/`get_source_line_v2` resolve the
    /// self-contained copy WITHOUT the original project checkout or an explicit
    /// sources-root hook.
    ///
    /// Only view_kind 0 (raw original source) is extracted; formatted
    /// deminification views (kind 1/2, which carry a sourcemap and are consumed
    /// by [`Self::load_source_views`]) are left alone. A trace that bundled no
    /// raw sources leaves `bundled_sources_root` `None`, preserving the prior
    /// filesystem-read behaviour exactly.
    ///
    /// # Native only — do not wire this into the browser path
    ///
    /// This function is filesystem-bound end to end and CANNOT be made to work
    /// in a browser by calling it from `dap_server::setup_from_vfs`. Every
    /// stage is a `std` filesystem call that is a no-op or an error on
    /// `wasm32-unknown-unknown`:
    ///
    /// * [`find_ct_container`] discovers the container with `is_file()` /
    ///   `is_dir()` / `std::fs::read_dir` — `false`, `false`, `Err`. It returns
    ///   `None` and the function exits at its first line. In the browser the
    ///   container is not on disk at all; it is a `Vec<u8>` in the VFS.
    /// * The extraction loop writes each view with `std::fs::create_dir_all` +
    ///   `std::fs::write` under `std::env::temp_dir()` — `Unsupported`, so
    ///   `extracted` stays `0` and `bundled_sources_root` stays `None`.
    /// * `bundled_sources_root` is consumed as a filesystem root by
    ///   [`Self::meta_dat_sources_root`], which hands it to
    ///   `ExprLoader::get_source_line_v2`'s bundled branch.
    ///
    /// So the answer to "should the browser path call this?" is no — calling it
    /// would be three guaranteed no-ops in a row and would look like the
    /// capability had been wired.
    ///
    /// The capability is NOT superseded by the VFS route, though: the VFS
    /// serves source text a HOST pushed in, and nothing on the browser path
    /// read `srcviews.dat` out of the container, so a container that shipped
    /// its own sources really was unreachable there. What supersedes is the
    /// *materialisation strategy*, not the feature. The browser equivalent is
    /// [`Self::load_bundled_sources_from_vfs`], which takes the container bytes
    /// the caller already holds and writes the same kind-0 views into the VFS
    /// at the same [`crate::expr_loader::bundled_source_path`] layout — so both
    /// entry points converge on one read side and one origin kind
    /// (`BundledMetaData`).
    pub fn load_bundled_sources(&mut self, trace_dir: &Path) {
        let Some(ct_path) = find_ct_container(trace_dir) else {
            return;
        };
        let views = match crate::source_views::SourceViews::load(&ct_path) {
            Ok(v) => v,
            // Pre-extension trace (no srcviews) — the common case; silent.
            Err(crate::source_views::SourceViewsError::Absent) => return,
            Err(e) => {
                debug!(
                    "bundled-sources: failed to read srcviews from {}: {e}",
                    ct_path.display()
                );
                return;
            }
        };
        if views.is_empty() {
            return;
        }

        // Map the srcviews `path_id` back to the recorded path string (e.g.
        // `res://gf_values.gd`) the classifier probes with.
        //
        // GDH-M7: `path_entries_iter` now yields one item per (string, id)
        // PAIR, so a file interned in three versions contributes three
        // entries and every one of them gets a destination below. Under the
        // old string-keyed map it contributed one, and two of the three views
        // had nowhere to go.
        let path_strings: HashMap<u64, String> = self
            .reader
            .path_entries_iter()
            .map(|(p, id)| (id.0 as u64, p.to_string()))
            .collect();

        // Extract into a deterministic per-container directory so repeated
        // opens reuse the same files and concurrent traces do not collide. The
        // container path is unique per recording, so its hash keys the dir.
        let mut hasher = std::collections::hash_map::DefaultHasher::new();
        std::hash::Hash::hash(&ct_path, &mut hasher);
        let key = std::hash::Hasher::finish(&hasher);
        let root = std::env::temp_dir()
            .join("codetracer-bundled-sources")
            .join(format!("{key:016x}"));

        let mut extracted = 0usize;
        for sv in views.entries() {
            // Only raw (kind 0) views are the source itself; skip formatted
            // deminification views.
            if sv.view_kind != 0 {
                continue;
            }
            let Some(recorded_path) = path_strings.get(&sv.path_id) else {
                warn!("bundled-sources: srcview references unknown path_id {}", sv.path_id);
                continue;
            };
            // Write to exactly the path the read side derives, so the write and
            // read layouts can never drift — and through the CONTAINED form of
            // that mapping, because `recorded_path` is a string this process
            // did not write. A container naming `res://../../.bashrc` would
            // otherwise have `create_dir_all` + `write` place container-supplied
            // bytes anywhere the replay process can reach. The read side refuses
            // the same paths, so skipping here loses nothing that could have
            // been served.
            //
            // GDH-M7 / design §7.1(3). The destination now carries the VERSION
            // ORDINAL of `sv.path_id`. Without it every raw view for one path
            // string wrote to one file and the last one silently won, so a
            // container that recorded all three versions of `res://probe.gd`
            // still served exactly one of them for the whole session — the
            // defect §2.2(f) measured.
            #[cfg(not(feature = "gdh7-falsify-single-destination"))]
            let generation = self.reader.path_version_ordinal(PathId(sv.path_id as usize));
            #[cfg(feature = "gdh7-falsify-single-destination")]
            // FALSIFIER ARM (gdh7_reverse_across_the_boundary_shows_v1, arm 2):
            // restore the single-destination write. Every version materialises
            // to one file on disk and the newest wins, so a backward read
            // across the boundary serves v3's text under v1's line numbers.
            // This is a DIFFERENT mechanism from the string-keyed-cache arm
            // and the entry requires both: one breaks the lookup, this one
            // breaks the bytes underneath a correct lookup.
            let generation = 0i64;
            let Some(dest) =
                crate::expr_loader::contained_bundled_source_path(&root, Path::new(recorded_path), generation)
            else {
                warn!("bundled-sources: refusing to extract {recorded_path}: it does not map inside the bundle root");
                continue;
            };
            if let Some(parent) = dest.parent()
                && let Err(e) = std::fs::create_dir_all(parent)
            {
                warn!("bundled-sources: cannot create {}: {e}", parent.display());
                continue;
            }
            if let Err(e) = publish_bundled_source(&dest, &sv.content) {
                warn!("bundled-sources: cannot write {}: {e}", dest.display());
                continue;
            }
            extracted += 1;
        }

        if extracted > 0 {
            info!(
                "bundled-sources: extracted {extracted} bundled source(s) from {} to {}",
                ct_path.display(),
                root.display()
            );
            self.source_access.set_bundled_root(Some(root.clone()));
            self.bundled_sources_root = Some(root);
        }
    }

    /// §5.2, browser path — the VFS-targeted sibling of
    /// [`Self::load_bundled_sources`].
    ///
    /// `setup_from_vfs` already holds the container's bytes (it read them out
    /// of the VFS to sniff the CTFS magic), so there is nothing to discover on
    /// disk and no reason to touch the filesystem. This extracts the same
    /// kind-0 raw views and `vfs_write`s them at exactly the paths
    /// [`crate::expr_loader::bundled_source_path`] derives — the same layout
    /// the native extraction writes to disk — then sets
    /// `bundled_sources_root` to the same virtual root the read side probes.
    ///
    /// The read side needs no second implementation:
    /// `get_source_line_v2`'s bundled branch now reads through
    /// `expr_loader::source_text`, which tries the filesystem and then the VFS.
    /// A native session finds the extracted file; a browser session finds the
    /// VFS entry; both report `SourceOrigin::BundledMetaData`, so provenance is
    /// not silently downgraded to `Filesystem` in one of the two.
    ///
    /// `root` is a virtual key prefix, not a path that will ever be created.
    /// It is namespaced per container so two traces open in the same tab cannot
    /// collide, matching the native hashing for the same reason.
    ///
    /// Returns the number of views written, so a caller (and a test) can assert
    /// the count rather than infer it from a side effect.
    pub fn load_bundled_sources_from_vfs(&mut self, container_key: &str, container_bytes: Vec<u8>) -> usize {
        let mut reader = match CtfsReader::from_bytes(container_bytes) {
            Ok(r) => r,
            Err(e) => {
                debug!("bundled-sources(vfs): not a readable CTFS container at {container_key}: {e}");
                return 0;
            }
        };
        let views = match crate::source_views::SourceViews::load_from_reader(&mut reader) {
            Ok(v) => v,
            // Pre-extension trace (no srcviews) — the common case; silent.
            Err(crate::source_views::SourceViewsError::Absent) => return 0,
            Err(e) => {
                debug!("bundled-sources(vfs): failed to read srcviews from {container_key}: {e}");
                return 0;
            }
        };
        if views.is_empty() {
            return 0;
        }

        let path_strings: HashMap<u64, String> = self
            .reader
            .path_entries_iter()
            .map(|(p, id)| (id.0 as u64, p.to_string()))
            .collect();

        let mut hasher = std::collections::hash_map::DefaultHasher::new();
        std::hash::Hash::hash(&container_key, &mut hasher);
        let key = std::hash::Hasher::finish(&hasher);
        let root = std::path::PathBuf::from(format!("/codetracer-bundled-sources/{key:016x}"));

        let mut extracted = 0usize;
        for sv in views.entries() {
            // Only raw (kind 0) views are the source itself; skip formatted
            // deminification views, exactly as the native path does.
            if sv.view_kind != 0 {
                continue;
            }
            let Some(recorded_path) = path_strings.get(&sv.path_id) else {
                warn!(
                    "bundled-sources(vfs): srcview references unknown path_id {}",
                    sv.path_id
                );
                continue;
            };
            // Contained, for the same reason the native extraction is, and with
            // the same answer — a VFS key is not a filesystem path, so nothing
            // escapes here, but the read side
            // (`expr_loader::contained_bundled_source_path`) refuses a `..` key
            // and the two must not disagree about which views exist.
            //
            // GDH-M7: same version key as the native path — the two layouts
            // are derived from ONE function precisely so they cannot drift.
            let generation = self.reader.path_version_ordinal(PathId(sv.path_id as usize));
            let Some(dest) =
                crate::expr_loader::contained_bundled_source_path(&root, Path::new(recorded_path), generation)
            else {
                warn!(
                    "bundled-sources(vfs): refusing to extract {recorded_path}: it does not map inside the bundle root"
                );
                continue;
            };
            crate::vfs::vfs_write(dest.to_string_lossy().as_ref(), sv.content.clone());
            extracted += 1;
        }

        if extracted > 0 {
            info!(
                "bundled-sources(vfs): extracted {extracted} bundled source(s) from {container_key} to {}",
                root.display()
            );
            self.source_access.set_bundled_root(Some(root.clone()));
            self.bundled_sources_root = Some(root);
        }
        extracted
    }

    /// Load the layered origin-pattern set per spec §7.4.
    ///
    /// Honours, in precedence order:
    ///
    /// 1. The trace's `meta_dat/origin-patterns/_overrides.toml`
    ///    (trace-local overrides).
    /// 2. The user's `~/.config/codetracer/origin-patterns.toml`
    ///    (personal overrides).
    /// 3. Embedded library patterns under
    ///    `meta_dat/origin-patterns/<library>/...` inside the trace.
    /// 4. The built-in catalogue (spec §7.3).
    ///
    /// On any load error we fall back to the built-in catalogue so the
    /// chain query still succeeds — the alternative of failing the
    /// whole DAP request because one TOML file has a typo would be a
    /// worse UX.
    fn load_origin_patterns(&self) -> origin_classifier::PatternSet {
        let patterns_root = self.reader.workdir().join("meta_dat").join("origin-patterns");
        let trace_overrides = patterns_root.join("_overrides.toml");
        let trace_overrides_path = if trace_overrides.exists() {
            Some(trace_overrides.as_path())
        } else {
            None
        };
        let embedded_root = if patterns_root.is_dir() {
            Some(patterns_root.as_path())
        } else {
            None
        };

        let personal_overrides_buf = personal_origin_patterns_path();
        let personal_overrides_path = personal_overrides_buf
            .as_ref()
            .filter(|p| p.exists())
            .map(|p| p.as_path());

        match origin_classifier::PatternSet::load_layered(trace_overrides_path, personal_overrides_path, embedded_root)
        {
            Ok(set) => set,
            Err(e) => {
                log::warn!(
                    "origin-patterns layered load failed at {}: {e}; falling back to built-in catalogue",
                    patterns_root.display()
                );
                origin_classifier::PatternSet::built_in()
            }
        }
    }

    /// M21 — classify the active trace's eager-mode state per spec
    /// §6.8.6.  Combines the on-disk
    /// `meta_dat/origin-config.toml` (M19 [`OriginConfig`]) with the
    /// runtime omniscient-DB + metadata-decoder presence so the
    /// dispatcher can flip `ct/load-history` / `ct/load-flow` defaults
    /// to eager only when the trace genuinely supports it (Mode 3).
    ///
    /// The class also drives the State Pane "Origin metadata: …"
    /// indicator surfaced through `ct/originMode`.
    pub fn classify_eager_mode(&mut self) -> crate::eager_origin_mode::EagerModeClass {
        let workdir = self.reader.workdir().to_path_buf();
        let omniscient_present = self.replay.omniscient_db().is_some_and(|db| db.is_present());
        let metadata_decoder_present = self.origin_metadata_decoder_present();
        crate::eager_origin_mode::classify_eager_mode(&workdir, omniscient_present, metadata_decoder_present)
    }

    /// Whether the active session ships an
    /// [`crate::origin_metadata_indexer::OriginMetadataDecoder`].
    /// Browser-replay (Emulator) sessions surface the decoder via
    /// [`crate::emulator_session::EmulatorReplaySession::origin_metadata_decoder`];
    /// materialized traces (which have no session to hang the decoder
    /// off) use the in-handler slot
    /// [`Handler::materialized_origin_metadata_decoder`]. The helper
    /// centralises probing so callers don't need to know which slot
    /// the decoder lives in.
    fn origin_metadata_decoder_present(&mut self) -> bool {
        if self.materialized_origin_metadata_decoder.is_some() {
            return true;
        }
        if let Some(session) = self
            .replay
            .as_any_mut()
            .downcast_mut::<crate::emulator_session::EmulatorReplaySession>()
        {
            return session.origin_metadata_decoder().is_some();
        }
        false
    }

    /// M21 — install a materialized-trace
    /// [`crate::origin_metadata_indexer::OriginMetadataDecoder`].
    /// Used by the M21 verification fixture to inject a pre-populated
    /// decoder; the production recorder-driven boot path replaces this
    /// hook with an automatic decoder load alongside the
    /// `meta_dat/origin-config.toml` read.
    pub fn install_materialized_origin_metadata_decoder(
        &mut self,
        decoder: crate::origin_metadata_indexer::OriginMetadataDecoder,
    ) {
        self.materialized_origin_metadata_decoder = Some(decoder);
    }

    /// M21 — test/bench accessor: clone the active trace's
    /// `OriginMetadataDecoder` (materialized slot, or browser-replay
    /// session). Lets the M21 latency assertions exercise the
    /// `EagerSummaryBuilder` against the same decoder the dispatcher
    /// would use, without going through the DAP request/response
    /// round-trip whose dominant cost (M2 step walks) is outside
    /// M21's scope.
    pub fn clone_origin_metadata_decoder_for_test(
        &mut self,
    ) -> Option<crate::origin_metadata_indexer::OriginMetadataDecoder> {
        self.clone_origin_metadata_decoder()
    }

    /// DAP `source` — return the text of one recorded source file.
    ///
    /// <https://microsoft.github.io/debug-adapter-protocol/specification#Requests_Source>
    ///
    /// # Why the engine answers this at all
    ///
    /// The desktop never needed it: Electron reads the file with node's `fs`
    /// and hands it to Monaco. Every other front-end does need it — a terminal
    /// UI has no Monaco, and a browser session driving this engine in a worker
    /// has no filesystem at all — and until this arm existed `source` fell
    /// through to `dap_command_to_step_action`, which answered
    /// `command source not supported here`. So the whole DAP route to source
    /// text was closed, and a client could only ever read files itself.
    ///
    /// # Resolution order, most authoritative first
    ///
    /// 1. the container's own bundled raw source views
    ///    ([`Self::meta_dat_sources_root`]), which is the only copy that exists
    ///    for a recording whose paths are virtual (`res://…`);
    /// 2. the trace folder's `files/` payload — the self-contained copy `ct`
    ///    unpacks from the container. It is the RECORDING's source, so it is
    ///    preferred over the working tree, which may be any build at all;
    /// 3. the recorded path itself, through [`crate::expr_loader::source_text`]
    ///    (filesystem, then the VFS a host pushed in) — and only when the
    ///    client allows it (`SourceArgumentsExt::allow_working_tree`).
    ///
    /// Steps 1 and 2 both go through
    /// [`crate::expr_loader::resolve_bundled_source`], NOT through
    /// [`crate::expr_loader::bundled_source_path`] alone. That distinction is
    /// the whole of the preference above being real rather than stated: the
    /// writer's exact mapping is only one of the two payload layouts this
    /// workspace produces, and the Noir recorder writes the other one. With the
    /// exact mapping alone, every Noir recording missed its own payload and
    /// fell through to step 3 — measured on the `noir_space_ship` fixture: a
    /// marker prepended to the trace's `files/src/main.nr` did not appear in
    /// the served content, while the same experiment on `calc` (whose layout
    /// the exact mapping does hit) did.
    ///
    /// # Both bundle roots are containment boundaries
    ///
    /// Steps 1 and 2 may only ever answer with a file that is genuinely inside
    /// the root they were given. `resolve_bundled_source` enforces that (see
    /// [`crate::expr_loader::is_within_bundle_root`]), and it has to, because
    /// the recorded path is untrusted: it is whatever a container this process
    /// did not write happened to intern. Without the check a recorded
    /// `/../../secret.txt` resolved through the OS, was served, and was
    /// labelled `sourceOrigin: "payload"` — the recording's own copy — to a
    /// client that had explicitly set `allowWorkingTree: false` precisely
    /// because it would not render anything less than that.
    ///
    /// # Every answer says where it came from
    ///
    /// The response carries [`crate::dap_ext::SourceOriginKind`]. A client that only
    /// sees `success: true` cannot tell the recording's copy from a same-named
    /// file that happens to sit on the replay host, so it cannot render the
    /// second as unverified — and it cannot notice if a future change to the
    /// resolution above silently reintroduces exactly the bug described in the
    /// previous paragraph.
    ///
    /// # Failure is a failure response, not empty content
    ///
    /// A path with no reachable source is refused rather than answered
    /// `content: ""`. An empty string is indistinguishable from a genuinely
    /// empty file, and a client that rendered it would show a blank pane over
    /// a working debugger — which is exactly the silent-blank failure the
    /// client's own `SourceVM` refuses to produce one layer up. The refusal
    /// carries `sourceOrigin: "unavailable"` so the client can separate it from
    /// an engine that does not implement `source` at all.
    pub fn source(
        &mut self,
        req: dap::Request,
        args: crate::dap_ext::SourceArgumentsExt,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let path = args
            .dap
            .source
            .as_ref()
            .and_then(|s| s.path.clone())
            .unwrap_or_default();
        if path.is_empty() {
            return Err("source requires source.path".into());
        }
        let requested = PathBuf::from(&path);
        // Absent means yes, so a generic DAP client keeps today's behaviour.
        // A session launched with host reads off never reads the working
        // tree, whatever the client asks (see `crate::source_access`).
        let host_reads_allowed = self.source_access.get().host_reads_allowed();
        let allow_working_tree = args.allow_working_tree.unwrap_or(true) && host_reads_allowed;

        // Both payload roots are read through `source_access::read_beneath`:
        // the same candidates `resolve_bundled_source` walks, each opened
        // beneath its root without following a symlink below it, so a link
        // planted in the bundle or in `files/` cannot be served as
        // `sourceOrigin: "payload"`.
        let mut resolved: Option<(String, crate::dap_ext::SourceOriginKind)> = None;
        if let Some(root) = self.meta_dat_sources_root()
            && let Some(text) = crate::source_access::read_beneath(&root, &requested)
        {
            resolved = Some((text, crate::dap_ext::SourceOriginKind::Payload));
        }
        if resolved.is_none()
            && let Some(trace_folder) = self.trace_folder.clone()
            && let Some(text) = crate::source_access::read_beneath(&trace_folder.join("files"), &requested)
        {
            resolved = Some((text, crate::dap_ext::SourceOriginKind::Payload));
        }
        if resolved.is_none()
            && allow_working_tree
            && let Some(text) = crate::expr_loader::source_text(&requested)
        {
            resolved = Some((text, crate::dap_ext::SourceOriginKind::WorkingTree));
        }

        match resolved {
            Some((content, origin)) => {
                self.respond_dap(
                    req,
                    crate::dap_ext::SourceResponseBodyExt {
                        dap: dap_types::SourceResponseBody {
                            content,
                            mime_type: None,
                        },
                        // Every `Location` this engine emits carries
                        // `source_generation: 0` (`db.rs`, `event_db.rs`,
                        // `task.rs`), because a materialized recording holds
                        // exactly one revision of each path. Naming it here is
                        // what lets a client asking for a LATER generation —
                        // a live-HCR patch the container predates — get a
                        // typed refusal instead of this text.
                        source_generation: Some(RECORDED_SOURCE_GENERATION),
                        source_digest: None,
                        source_origin: Some(origin),
                    },
                    sender,
                )?;
                Ok(())
            }
            None => {
                let message = if allow_working_tree {
                    format!("no source available for {path}")
                } else if !host_reads_allowed {
                    format!(
                        "no recorded source available for {path}: {}",
                        crate::source_access::HOST_READS_REFUSED
                    )
                } else {
                    format!("no recorded source available for {path}, and the working tree was not consulted")
                };
                self.respond_dap_failure(
                    req,
                    message,
                    serde_json::json!({ "sourceOrigin": crate::dap_ext::SourceOriginKind::Unavailable }),
                    sender,
                )?;
                Ok(())
            }
        }
    }

    /// M21 — dispatcher handler for `ct/originMode`. Returns the
    /// active trace's eager-mode indicator label (`"on"` / `"lazy"` /
    /// `"off"` / `"unavailable"`) per spec §3.7 + M21 deliverable #4.
    /// The State Pane settings sub-menu renders the literal value.
    pub fn origin_mode(&mut self, req: dap::Request, sender: Sender<DapMessage>) -> Result<(), Box<dyn Error>> {
        let class = self.classify_eager_mode();
        let body = serde_json::json!({ "mode": class.indicator_label() });
        self.respond_dap(req, body, sender)?;
        Ok(())
    }

    /// Compute the per-variable origin summary for an *eager* surface
    /// (e.g. `ct/load-locals`). On the materialized backend this is a
    /// truncated origin-chain query; on backends without origin support
    /// the summary degrades to a UnknownSource placeholder.
    ///
    /// Consults the per-session `(VariableId, StepId)` cache (M2
    /// deliverable, spec §3.2.3). On classifier / chain-build failure
    /// returns an `UnknownSource` summary rather than propagating —
    /// the surrounding response (load-locals etc.) must not fail just
    /// because one variable's origin is unknown.
    pub(crate) fn build_origin_summary_for_local(&mut self, var_name: &str) -> task::OriginSummary {
        self.build_origin_summary_for_local_at(var_name, self.step_id)
    }

    /// Variant of `build_origin_summary_for_local` that takes an
    /// explicit step. Used by callers that want the origin of a
    /// historical value (e.g. the eager `ct/load-history` path used
    /// when an omniscient DB is present per spec §3.2.3 / §6.8).
    pub(crate) fn build_origin_summary_for_local_at(&mut self, var_name: &str, step_id: StepId) -> task::OriginSummary {
        if self.trace_kind != TraceKind::Materialized {
            return placeholder_unknown_summary();
        }
        // Cache key is `(variable_id, step_id)`. We resolve the
        // variable name to a VariableId via the reader's name table.
        // Unknown names fall through to a fresh build (no cache key
        // possible — but they will produce a placeholder UnknownSource
        // summary anyway). `StepId` is wrapped i64 without a `Hash`
        // derive in the trace-types crate, so the key is stored as
        // `(usize, i64)` (the wrapper-id newtype's payload pair).
        let cache_key: Option<(usize, i64)> = self.reader.variable_id_for(var_name).map(|vid| (vid.0, step_id.0));
        if let Some(ref key) = cache_key
            && let Some(cached) = self.origin_summary_cache.get(key)
        {
            return cached.clone();
        }

        // Cache miss — perform the actual chain build. Bump the
        // per-session chain-build counter for test instrumentation.
        self.origin_summary_chain_builds
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);

        let args = task::CtOriginChainArguments {
            variable_name: var_name.to_string(),
            variable_path: Vec::new(),
            frame_id: -1,
            step_id: step_id.0,
            thread_id: 0,
            max_hops: task::DEFAULT_ORIGIN_MAX_HOPS,
            lazy: false,
            continuation_token: None,
            session_id: String::new(),
            classify_source: true,
        };
        let budget = task::OriginBudget::default();
        let patterns = self.load_origin_patterns();
        let meta_dat_sources_root = self.meta_dat_sources_root();
        let summary = match self.materialized_origin_chain(&args, &budget, &patterns, meta_dat_sources_root.as_deref())
        {
            Ok(chain) => origin_chain_to_summary(&chain, false),
            Err(_) => placeholder_unknown_summary(),
        };
        if let Some(key) = cache_key {
            self.origin_summary_cache.insert(key, summary.clone());
        }
        summary
    }

    /// Build a *placeholder* summary suitable for off-screen / history /
    /// flow surfaces (spec §3.2.3 default-mode table) — uses the
    /// current step.
    pub(crate) fn build_origin_summary_placeholder(&mut self, var_name: &str) -> task::OriginSummary {
        self.build_origin_summary_placeholder_at(var_name, self.step_id)
    }

    /// M21 — build the per-entry origin summary for `ct/load-history`.
    /// On a Mode 3 trace returns the eager summary (decoder hit or
    /// placeholder when the lazy interval isn't yet analysed); on
    /// Mode 1 / Mode 2 falls back to the V1 placeholder default per
    /// spec §3.2.3.
    pub(crate) fn build_history_origin_summary(
        &mut self,
        class: crate::eager_origin_mode::EagerModeClass,
        var_name: &str,
        step_id: StepId,
    ) -> task::OriginSummary {
        if class.flips_eager() {
            return self.build_eager_or_placeholder_summary(class, var_name, step_id);
        }
        self.build_origin_summary_placeholder_at(var_name, step_id)
    }

    /// M21 — build the per-annotation origin summary for
    /// `ct/load-flow`. Same eager-vs-placeholder choice as
    /// `build_history_origin_summary` but used by the flow overlay
    /// pass.
    pub(crate) fn build_flow_origin_summary(
        &mut self,
        class: crate::eager_origin_mode::EagerModeClass,
        var_name: &str,
        step_id: StepId,
    ) -> task::OriginSummary {
        if class.flips_eager() {
            return self.build_eager_or_placeholder_summary(class, var_name, step_id);
        }
        self.build_origin_summary_placeholder_at(var_name, step_id)
    }

    /// M21 — shared resolver: ask the metadata decoder for an eager
    /// summary; fall back to the V1 placeholder on a miss so the
    /// frontend renders `[?]` for lazy-mode intervals that have not
    /// yet been analysed (spec §3.2.3).
    pub(crate) fn build_eager_or_placeholder_summary(
        &mut self,
        class: crate::eager_origin_mode::EagerModeClass,
        var_name: &str,
        step_id: StepId,
    ) -> task::OriginSummary {
        let var_id = self.reader.variable_id_for(var_name);
        if let Some(var_id) = var_id {
            // Clone the decoder so we can release the session borrow
            // before mutating the placeholder fallback path. The
            // decoder is `Clone` and owns its sorted indexes — the
            // clone is cheap relative to the per-row dispatcher work
            // that follows.
            let decoder = self.clone_origin_metadata_decoder();
            let builder = crate::eager_origin_mode::EagerSummaryBuilder::new(decoder.as_ref(), class);
            if let Some(summary) = builder.lookup_eager(var_id, step_id) {
                return summary;
            }
        }
        // Either the variable name didn't resolve, the decoder isn't
        // attached, or the (var, step) pair is in a not-yet-analysed
        // lazy interval. Surface a placeholder so the frontend can
        // either render `[?]` (lazy Mode 3) or fall back to the V1
        // batch-fill path (Mode 1 / Mode 2).
        self.build_origin_summary_placeholder_at(var_name, step_id)
    }

    /// Helper: clone the active trace's
    /// [`crate::origin_metadata_indexer::OriginMetadataDecoder`] when
    /// one is attached. Materialized traces hang the decoder off the
    /// handler directly; browser-replay (Emulator) sessions surface it
    /// through `EmulatorReplaySession::origin_metadata_decoder`.
    fn clone_origin_metadata_decoder(&mut self) -> Option<crate::origin_metadata_indexer::OriginMetadataDecoder> {
        if let Some(decoder) = self.materialized_origin_metadata_decoder.as_ref() {
            return Some(decoder.clone());
        }
        if let Some(session) = self
            .replay
            .as_any_mut()
            .downcast_mut::<crate::emulator_session::EmulatorReplaySession>()
        {
            return session.origin_metadata_decoder().cloned();
        }
        None
    }

    /// Build a placeholder summary for `(var_name, step_id)` — used by
    /// `ct/load-history` so each placeholder token round-trips through
    /// `ct/originSummary` with the *historic* variable+step pair (per
    /// spec §3.2.3 "the origin of *that historic value*, not the
    /// current value").
    pub(crate) fn build_origin_summary_placeholder_at(
        &mut self,
        var_name: &str,
        step_id: StepId,
    ) -> task::OriginSummary {
        let fingerprint = self.patterns_fingerprint_cached();
        self.build_origin_summary_placeholder_with_fingerprint(var_name, step_id, &fingerprint)
    }

    /// Return the cached classifier-pattern fingerprint, computing it
    /// lazily on first use. The fingerprint is invariant for the
    /// session — patterns are loaded once at trace open and never
    /// reloaded — so a per-session cache is safe and obviates the
    /// per-entry TOML read in the M21 hot loops.
    pub(crate) fn patterns_fingerprint_cached(&mut self) -> String {
        if let Some(fp) = &self.cached_patterns_fingerprint {
            return fp.clone();
        }
        let fp = self.load_origin_patterns().fingerprint().hex.clone();
        self.cached_patterns_fingerprint = Some(fp.clone());
        fp
    }

    /// M21 — fast-path variant of [`Self::build_origin_summary_placeholder_at`]
    /// that takes the pre-computed pattern fingerprint as input. The
    /// `ct/load-history` + `ct/load-flow` hot loops iterate over
    /// thousands of entries — calling [`Self::load_origin_patterns`]
    /// once per entry would re-read every TOML file off disk and walk
    /// the classifier-pattern catalogue 10 000 times. Caching the
    /// fingerprint at the loop's outer scope brings the per-entry
    /// allocation down to a single `String::to_string`.
    pub(crate) fn build_origin_summary_placeholder_with_fingerprint(
        &mut self,
        var_name: &str,
        step_id: StepId,
        patterns_fingerprint: &str,
    ) -> task::OriginSummary {
        let token = crate::origin_query::OriginContinuationToken {
            v: crate::origin_query::OriginContinuationToken::CURRENT_VERSION,
            query_variable: var_name.to_string(),
            query_step_id: step_id.0,
            current_step: step_id.0,
            current_frame: -1,
            current_var_name: var_name.to_string(),
            hops_emitted: 0,
            max_hops: task::DEFAULT_ORIGIN_MAX_HOPS,
            patterns_fingerprint: patterns_fingerprint.to_string(),
            source_digests: Vec::new(),
            issued_at: 0,
            replay_resume: None,
        };
        crate::origin_query::placeholder_summary(token)
    }

    /// Resolve a caller-supplied source path against the trace's path table.
    ///
    /// FUZZY, not exact, and that difference is a defect fix rather than a
    /// loosening. This engine REPORTS one spelling of a path and used to
    /// ACCEPT only another. `ct/complete-move` builds its location as
    /// `workdir.join(stored_path)` (`trace_reader.rs`), and for a trace whose
    /// `workdir` is `"."` — the in-repo fixture, among others — that yields
    /// `./test_code/x.rs` while the path table stores `test_code/x.rs`.
    /// Handing a reported location straight back to `ct/source-line-jump` was
    /// therefore answered `unknown location: ./test_code/x.rs:18`, and the
    /// session did not move.
    ///
    /// That round-trip is not hypothetical: `ui/editor.nim` keys its tabs off
    /// the reported path and passes that key to `sourceLineJump` /
    /// `sourceCallJump`.
    ///
    /// `Handler::load_path_id` was the only holdout. `MaterializedReplaySession
    /// ::load_path_id` (`db.rs`) — an identically-named method one layer down —
    /// already calls `fuzzy_path_id_for`, which is why `setBreakpoints`,
    /// `ct/load-flow` and `ct/install-source-view` accept the reported form and
    /// only the two jump arms did not. Two methods with one name and opposite
    /// tolerance is what kept re-teaching this bug; they now agree.
    ///
    /// The ladder tries exact match first, so every path that resolved before
    /// still resolves to the same id. What is new is that paths which
    /// previously returned `None` may now resolve.
    ///
    /// GDH-M7 CORRECTION: this comment used to end "…its filename-only
    /// strategy, which is gated on the filename matching exactly one entry
    /// (`matches.len() == 1`), so an ambiguous name still fails rather than
    /// guessing." That gate is GONE — removing it is deliverable 2 of GDH-M7,
    /// because a hot reload interns one file twice and the gate turned an
    /// ambiguous name into "absent". Stage 6 now returns the whole candidate
    /// SET, and THIS method takes the newest of it. The disambiguation moved
    /// from the ladder into the caller, which is the point: a jump is a
    /// question about the file the user is looking at, so the current content
    /// is the right answer and saying so is better than the ladder declining.
    /// A step's own rendering never comes through here — it resolves through
    /// the step's recorded `path_id`.
    fn load_path_id(&self, path: &str) -> Option<PathId> {
        self.load_path_ids(path).last().copied()
    }

    /// Every `PathId` the fuzzy ladder resolves `path` to, oldest version
    /// first. GDH-M7: see `MaterializedReplaySession::load_path_ids`.
    fn load_path_ids(&self, path: &str) -> Vec<PathId> {
        self.reader
            .fuzzy_path_ids_for_under(path, self.source_access.get().host_reads)
    }

    /// The step on `line` that a jump with `behaviour` should land on.
    ///
    /// M26 — resolve the line's step ids via `step_ids_on_line`, which on the
    /// CTFS reader PREFERS the prepopulated `step-map.ns` index (O(unique
    /// lines), no whole-table build) and falls back to the whole-table build
    /// when no index is present. The ids are ascending.
    ///
    /// THE DIRECTION IS HONOURED HERE, and this is the whole of *Run to
    /// Cursor*. `Smart` is the behaviour this function has always had: prefer
    /// the next hit after the current step, and if the line has none, settle
    /// for its last hit — which is BEHIND. That fallback is right for "jump to
    /// line" and wrong for "run to cursor": pointing at a loop body you have
    /// already finished iterating would silently rewind the session instead of
    /// reporting that there is nothing left to run to. `Forward` therefore
    /// refuses rather than falling back, and `Backward` is its mirror.
    ///
    /// `behaviour` reached this engine on every source-line jump since the
    /// frontend was written and was dropped on the floor by the deserializer;
    /// see the doc on `task::SourceLocation`.
    fn find_step_for_jump(&self, path_id: PathId, line: usize, behaviour: JumpBehaviour) -> Option<StepId> {
        let step_ids = self.reader.step_ids_on_line(path_id, line)?;
        match behaviour {
            JumpBehaviour::Forward => step_ids.iter().find(|s| **s > self.step_id).copied(),
            JumpBehaviour::Backward => step_ids.iter().rev().find(|s| **s < self.step_id).copied(),
            JumpBehaviour::Smart => {
                for step_id in &step_ids {
                    if *step_id > self.step_id {
                        return Some(*step_id);
                    }
                }
                step_ids.last().copied()
            }
        }
    }

    fn find_next_step(&self, path_id: PathId, line: usize) -> Option<StepId> {
        self.find_step_for_jump(path_id, line, JumpBehaviour::Smart)
    }

    fn get_closest_step_id(&self, loc: &SourceLocation) -> Option<StepId> {
        self.get_step_id_for_jump(loc, JumpBehaviour::Smart)
    }

    /// `get_closest_step_id`, with the direction constraint applied at both
    /// places a step is resolved: the requested line, and the nearest line
    /// that has any steps when the requested one has none (a cursor parked on
    /// a brace or a blank line). Only the fallback's LINE choice is
    /// direction-blind — it still prefers the closest preceding source line,
    /// exactly as before — because that is a question about the source text,
    /// not about execution order.
    fn get_step_id_for_jump(&self, loc: &SourceLocation, behaviour: JumpBehaviour) -> Option<StepId> {
        // Check if there is a step on the line.
        let path_id = self.load_path_id(&loc.path)?;
        if let Some(step_id) = self.find_step_for_jump(path_id, loc.line, behaviour) {
            return Some(step_id);
        }

        // Get the closest step if not.
        let empty_map = HashMap::new();
        let line_map = self.reader.step_map_for_path(path_id).unwrap_or(&empty_map);
        let mut lines: Vec<&usize> = line_map.keys().collect();
        lines.sort();
        let mut closest_line: Option<usize> = None;

        // Search for the closest preceding line first.
        for &line in lines.iter().rev() {
            if line <= &loc.line {
                closest_line = Some(*line);
                break;
            }
        }

        // If no preceding line has a step, fall back to the closest succeeding line.
        if closest_line.is_none() {
            for &line in lines.iter() {
                if line >= &loc.line {
                    closest_line = Some(*line);
                    break;
                }
            }
        }

        if let Some(step_id) = self.find_step_for_jump(path_id, closest_line?, behaviour) {
            return Some(step_id);
        }

        // If no step found.
        None
    }

    pub fn source_line_jump(
        &mut self,
        req: dap::Request,
        source_location: SourceLocation,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let behaviour = source_location.behaviour;
        if self.trace_kind == TraceKind::Materialized {
            if let Some(step_id) = self.get_step_id_for_jump(&source_location, behaviour) {
                self.replay.jump_to(step_id)?;
                self.step_id = self.replay.current_step_id();
                self.complete_move(false, sender.clone())?;
                // DAP requires a response for every request — the
                // `complete_move` above only emits the `stopped` event.
                // Without this respond_dap, headless DAP clients (the
                // bench, IDE adapters speaking strict DAP) block
                // indefinitely waiting for the response.
                self.respond_dap(req, 0, sender)?;
                Ok(())
            } else if behaviour != JumpBehaviour::Smart {
                // "NOTHING LEFT TO RUN TO" IS NOT AN ERROR, AND MUST NOT HANG.
                //
                // A directional jump that finds no hit in its direction is an
                // ordinary outcome of *Run to Cursor* — the user pointed at a
                // line the program will not reach again. `Smart` keeps the
                // historical `Err`, because for it a miss really does mean the
                // location is unknown.
                //
                // So it is answered as a success, with a warning saying why
                // nothing moved. Returning `Err` would answer the request
                // `success: false` (`dap_server.rs`'s task thread answers
                // every handler error that way), reporting an ordinary
                // outcome as a failed request.
                let direction = if behaviour == JumpBehaviour::Forward {
                    "forward"
                } else {
                    "backward"
                };
                let msg = format!("no {direction} step on {}", &source_location);
                warn!("  source line jump: {msg}");
                self.send_notification(NotificationKind::Warning, &msg, false, sender.clone())?;
                self.respond_dap(req, 0, sender)?;
                Ok(())
            } else {
                let err: String = format!("unknown location: {}", &source_location);
                Err(err.into())
            }
        } else {
            // TODO: eventually do this in a separate replay and if we can't get to this place
            //   just discard it? or jump back to original start?
            //   for now if we can't go there, we run to entry(maybe TODO notification)

            // A failed move is reported below rather than returned, so the
            // bracket's `moves` hand it back as a value; only opening or
            // closing the bracket fails the request, and the bracket is
            // closed again on every one of those paths. Closing can fail
            // after the moves have run, so that failure reports where they
            // left the replay too.
            let moves = match self.with_run_to_line_bracket(
                &source_location.path,
                source_location.line as i64,
                source_location.column,
                source_location.condition.clone(),
                |handler| Ok(handler.source_line_jump_moves_for_rr(&source_location)),
            ) {
                Ok(moves) => moves,
                Err(failure) => return Err(self.report_stop_after_failed_move(failure, sender)),
            };

            let mut move_error = false;
            if let Err(e) = moves {
                warn!("  error in source line jump moves: {e:?}");
                warn!("  will try to run to entry");
                move_error = true;
            }

            let location = self.replay.load_location(&mut self.expr_loader)?;
            if move_error || location.path != source_location.path || location.line != source_location.line as i64 {
                self.send_notification(NotificationKind::Error, "can't jump to line", false, sender.clone())?;
                // (alexander): for now, less bad is to stay here: running to entry seems very confusing when you tried to jump to a completely different place IMO
                // self.replay.run_to_entry()?;
                // TODO: find a way to return to/stay in original place?
            }

            self.step_id = self.replay.current_step_id();
            self.complete_move(false, sender.clone())?;
            self.respond_dap(req, 0, sender)?;
            Ok(())
        }
    }

    fn source_line_jump_moves_for_rr(&mut self, source_location: &SourceLocation) -> Result<(), Box<dyn Error>> {
        // easier to handle errors from here in one place where we call it, so we can cleanup/restore breakpoints after it

        // THE DIRECTION IS HONOURED ON THIS ARM TOO. The caller has bracketed
        // these moves with a temporary breakpoint on the target line and
        // `disable_breakpoints()`, so a Continue in either direction stops at
        // the target and nowhere else. What `behaviour` decides is which
        // Continues are allowed to run at all:
        //
        // * `Smart` — the historical two-step probe: forward, and if that did
        //   not land on the line, backward. "Get me there, either way."
        // * `Forward` (*Run to Cursor*) — forward only. A miss stays put, and
        //   the caller reports it, rather than rewinding past where the user
        //   was.
        // * `Backward` — backward only, its mirror.
        let forward_allowed = source_location.behaviour != JumpBehaviour::Backward;
        let backward_allowed = source_location.behaviour != JumpBehaviour::Forward;

        if forward_allowed {
            // forward-continue
            self.replay.step(Action::Continue, true)?;
            // self.source_line_jump_in_direction(source_location, Direction::Forward)?;
            let location = self.replay.load_location(&mut self.expr_loader)?;
            if location.path == source_location.path && location.line == source_location.line as i64 {
                return Ok(());
            }
        }
        if backward_allowed {
            // reverse-continue
            self.replay.step(Action::Continue, false)?;
        }
        Ok(())
    }

    // fn step_id_jump(&mut self, step_id: StepId) {
    //     if step_id.0 != NO_INDEX {
    //         self.step_id = step_id;
    //     }
    // }

    fn get_call_target(&self, loc: &SourceCallJumpTarget) -> Option<StepId> {
        let mut matched_step_id: Option<StepId> = None;
        // M0/3 — a BOUNDED forward walk. This used to iterate
        // `steps_from(self.step_id)`, whose borrowed slice runs to the end of
        // the trace and so forced the whole step table to be materialized for a
        // loop that breaks at the first step whose enclosing function matches
        // the clicked token — normally within a few steps of the cursor.
        //
        // Returning the matched `step.step_id` directly guarantees we enter the
        // exact call reached from the current cursor position (for example, the
        // call in loop iteration `k` after moving to iteration `k`), even when
        // the callee's signature line itself recorded no step.
        //
        // `scan_steps_from` skips its start step and `steps_from` included it,
        // so the current step is tested first.
        let mut check = |step: &crate::db::DbStep| -> bool {
            let Some(call) = self.reader.call(step.call_key) else {
                // A frameless step has no enclosing call; it cannot match a
                // function name, so keep walking rather than panicking. The
                // `expect` this replaces would have killed the worker.
                return true;
            };
            let Some(function) = self.reader.function(call.function_id) else {
                return true;
            };
            if loc.token == function.name {
                // `TraceProcessor` stamps the call-site step itself (`self.step_id`)
                // with the callee's `call_key` when `Call` immediately follows `Step`.
                // Only accept `self.step_id` itself when it is already at `function.line`
                // (e.g. `<top-level>` entry); otherwise continue to the first executed
                // step inside the callee.
                if step.step_id == self.step_id && (step.path_id != function.path_id || step.line != function.line) {
                    return true;
                }
                matched_step_id = Some(step.step_id);
                return false;
            }
            true
        };
        let keep_going = match self.reader.step(self.step_id) {
            Some(current) => check(current),
            None => true,
        };
        if keep_going {
            self.reader.scan_steps_from(self.step_id, true, &mut check);
        }

        matched_step_id
    }

    pub fn source_call_jump(
        &mut self,
        req: dap::Request,
        call_target: SourceCallJumpTarget,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        // If the debugger cursor is already on `(call_target.path, call_target.line)`
        // (for instance, right after changing a loop iteration moved the cursor to
        // the first statement of that iteration's block, and that statement calls
        // `call_target.token`), stay at `self.step_id` instead of calling
        // `get_closest_step_id`, whose strict `> self.step_id` search would skip
        // this iteration and enter the NEXT iteration's call.
        let target_path_ids = self.load_path_ids(&call_target.path);
        let already_on_target_line = self
            .reader
            .step(self.step_id)
            .is_some_and(|cur| cur.line == Line(call_target.line as i64) && target_path_ids.contains(&cur.path_id));
        if !already_on_target_line
            && let Some(line_step_id) = self.get_closest_step_id(&SourceLocation {
                line: call_target.line,
                path: call_target.path.clone(),
                column: None,
                condition: None,
                log_message: None,
                behaviour: JumpBehaviour::Smart,
            })
        {
            self.replay.jump_to(line_step_id)?;
            self.step_id = self.replay.current_step_id();
        }

        if let Some(call_step_id) = self.get_call_target(&call_target) {
            self.replay.jump_to(call_step_id)?;
            self.step_id = self.replay.current_step_id();
            self.complete_move(false, sender.clone())?;
            // DAP requires a response for every request — see the
            // matching note on `source_line_jump` above.
            self.respond_dap(req, 0, sender)?;
            Ok(())
        } else {
            let err: String = format!("unknown call location: {}", &call_target);
            self.complete_move(false, sender.clone())?;
            self.send_notification(
                NotificationKind::Error,
                "Line reached but couldn't find the function!",
                false,
                sender.clone(),
            )?;
            Err(err.into())
        }
    }

    // ── Data breakpoints (watchpoints) ──────────────────────────────
    //
    // See `ct_data_breakpoints` for what a data breakpoint means over a
    // recording, and for why the admission rules live in a crate shared
    // with the daemon's mock DAP backend rather than here.
    //
    // Short version: `setDataBreakpoints` had NO arm in this backend's
    // dispatch for the whole life of the watchpoint feature.  It fell
    // through to `dap_command_to_step_action` and came back as the
    // free-text `command setDataBreakpoints not supported here`.  The
    // only implementation anywhere in the tree was the daemon's mock,
    // which answered `verified: true` unconditionally — a test double
    // more capable than the component it stood in for, which is why no
    // test could see that watchpoints had never worked.

    /// A `TraceVocabulary` view of whatever replay engine this handler
    /// is driving.  The admission rules ask a backend exactly two
    /// questions; everything else about a verdict is a property of the
    /// request and is therefore identical for every backend, which is
    /// what lets the mock and the real thing be held to one standard.
    fn data_breakpoint_vocabulary(&self) -> ReplayVocabulary<'_> {
        ReplayVocabulary(self.replay.as_ref())
    }

    /// Decode one DAP `DataBreakpoint` into the shared request shape.
    fn decode_data_breakpoint(entry: &dap_types::DataBreakpoint) -> ct_data_breakpoints::DataBreakpointRequest {
        ct_data_breakpoints::DataBreakpointRequest {
            data_id: entry.data_id.clone(),
            access_type: entry.access_type.clone(),
            // Empty-string normalisation, the same back-compat hazard
            // `SourceBreakpoint.condition` has: a frontend that cannot
            // elide the key ships `""` to mean "no condition", and
            // treating that as a condition would refuse every
            // watchpoint such a client sets.
            condition: entry.condition.clone().filter(|c| !c.is_empty()),
            hit_condition: entry.hit_condition.clone().filter(|c| !c.is_empty()),
        }
    }

    /// DAP `dataBreakpointInfo` — the handshake a client uses to ask
    /// "can I watch this?" before setting anything.
    ///
    /// Answering it is what makes the feature discoverable: a
    /// conforming DAP client greys out its "break on value change"
    /// affordance unless this returns a non-null `dataId`.  A backend
    /// that never answers it has a feature no client will ever offer.
    ///
    /// Per the DAP spec a refusal here is `dataId: null` plus a
    /// human-readable `description` — NOT an error response.  We add
    /// `refusalCode` from the closed set beside it, mirroring the
    /// `originErrorCode` convention, so a caller branches on an
    /// integer instead of parsing English.
    pub fn data_breakpoint_info(
        &mut self,
        request: dap::Request,
        args: dap_types::DataBreakpointInfoArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let probe = ct_data_breakpoints::DataBreakpointRequest::new(args.name.clone());
        let body = match ct_data_breakpoints::verdict(&probe, &self.data_breakpoint_vocabulary()) {
            Ok(watched) => serde_json::json!({
                "dataId": watched.name,
                "description": format!("stop when the value of `{}` changes", watched.name),
                // `write` and ONLY `write`.  A recording samples what
                // each variable held at each step; it does not record
                // reads, which leave no trace in the data.  Advertising
                // `read` here would put an affordance in front of the
                // user that can only ever refuse.
                "accessTypes": ["write"],
                // A `dataId` here is a variable NAME, which stays
                // meaningful across sessions over the same recording.
                "canPersist": true,
            }),
            Err(refusal) => serde_json::json!({
                "dataId": serde_json::Value::Null,
                "description": refusal.description(),
                "refusalCode": refusal.as_u32(),
                "refusal": refusal.token(),
            }),
        };
        self.respond_dap(request, body, sender)
    }

    /// DAP `setDataBreakpoints` — install the watchpoint set.
    ///
    /// Replace semantics, like `setBreakpoints`: this request defines
    /// the complete set, and an empty `breakpoints` array clears it.
    ///
    /// Every entry is answered INDIVIDUALLY with its own `verified`
    /// flag and, when refused, its own closed-set `refusalCode`.  The
    /// request as a whole still succeeds — a refusable entry is not a
    /// malformed request, and collapsing the two would put the daemon
    /// back to reading a single free-text string for a set of
    /// watchpoints that may have differing verdicts.
    ///
    /// Only admitted entries are installed.  Refusing on the wire and
    /// watching anyway would be the same class of dishonesty as
    /// accepting and doing nothing.
    pub fn set_data_breakpoints(
        &mut self,
        request: dap::Request,
        args: dap_types::SetDataBreakpointsArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let mut admitted: Vec<String> = Vec::new();
        let mut results: Vec<serde_json::Value> = Vec::with_capacity(args.breakpoints.len());

        for entry in &args.breakpoints {
            let decoded = Self::decode_data_breakpoint(entry);
            match ct_data_breakpoints::verdict(&decoded, &self.data_breakpoint_vocabulary()) {
                Ok(watched) => {
                    // 1-based, assigned by position, so the daemon can
                    // pair each verdict back with the watchpoint id
                    // that asked for it.  `python_bridge`'s
                    // `format_add_watchpoint_response` indexes into
                    // this array by request position.
                    let id = admitted.len() as i64 + 1;
                    admitted.push(watched.name.clone());
                    results.push(serde_json::json!({
                        "id": id,
                        "verified": true,
                        "dataId": watched.name,
                    }));
                }
                Err(refusal) => {
                    results.push(serde_json::json!({
                        "verified": false,
                        "message": refusal.description(),
                        "refusalCode": refusal.as_u32(),
                        "refusal": refusal.token(),
                        "dataId": entry.data_id,
                    }));
                }
            }
        }

        // Install last, so a backend-level failure cannot leave the
        // client holding verdicts for a set that was never applied.
        if let Err(e) = self.replay.set_watchpoints(admitted) {
            // The engine refused a set the admission rules admitted.
            // That is a disagreement between this handler and the
            // engine, not a user error, and it must NOT be reported as
            // a per-entry refusal — the closed set has no variant for
            // it because it should not happen.
            error!("set_watchpoints refused an admitted set: {e}");
            return Err(e);
        }

        self.respond_dap(request, serde_json::json!({ "breakpoints": results }), sender)
    }

    pub fn set_breakpoints(
        &mut self,
        request: dap::Request,
        args: dap_types::SetBreakpointsArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let mut results = Vec::new();
        if let Some(path) = args.source.path.clone() {
            self.clear_breakpoints_for_source(&path)?;
            // M1: keep the `(line, column)` pair from the DAP request so
            // the breakpoint can be registered at the column the client
            // asked for.  The legacy `args.lines` fallback (used by very
            // old DAP clients that don't carry the structured
            // `breakpoints` array) is column-less by construction.
            // M1: normalise `column == Some(0)` to `None`.  The DAP
            // spec doesn't permit column 0 (columns are 1-indexed),
            // but the Nim frontend's strict ``DapSourceBreakpoint``
            // ref-object can't elide the key — it ships
            // ``"column": 0`` to mean "no column" for legacy
            // line-only breakpoints.  Treating 0 as None preserves
            // back-compat without forcing every existing UI surface
            // to switch to an Option-shaped field.
            // M9: in addition to `column`, also forward
            // `SourceBreakpoint.condition` to the replay engine so the
            // Continue stop check can evaluate it.  An empty-string
            // condition (the same back-compat hazard as `column: 0`)
            // is normalised to `None` so the unconditional behaviour
            // M1 shipped with is preserved when frontends ship an
            // empty placeholder.
            // M10: also clear the parallel tracepoint registry for this
            // source so back-to-back `setBreakpoints` requests fully
            // redefine the per-source logpoint set (matching the DAP
            // `setBreakpoints` replace semantics for breakpoints).
            self.clear_tracepoints_for_source(&path)?;
            // M1: keep the `(line, column)` pair from the DAP request so
            // the breakpoint can be registered at the column the client
            // asked for.  The legacy `args.lines` fallback (used by very
            // old DAP clients that don't carry the structured
            // `breakpoints` array) is column-less by construction.
            // M1: normalise `column == Some(0)` to `None`.  The DAP
            // spec doesn't permit column 0 (columns are 1-indexed),
            // but the Nim frontend's strict ``DapSourceBreakpoint``
            // ref-object can't elide the key — it ships
            // ``"column": 0`` to mean "no column" for legacy
            // line-only breakpoints.  Treating 0 as None preserves
            // back-compat without forcing every existing UI surface
            // to switch to an Option-shaped field.
            // M9: forward `SourceBreakpoint.condition` (empty-string
            // normalised to `None`) so the Continue stop check can
            // evaluate the M9 conditional layer.
            // M10: forward `SourceBreakpoint.log_message`.  When
            // present, the `(line, column)` pair registers as a
            // *tracepoint* (DAP logpoint) rather than a breakpoint:
            // execution passing through `(path, line, column)` emits
            // an `output` event with `log_message` and continues
            // without stopping.  Empty-string `log_message` is
            // normalised to `None` so the conventional "no log" case
            // takes the breakpoint path even when the Nim frontend
            // ships an empty placeholder.
            // M10 alias — the per-breakpoint tuple now carries four
            // axes (line, column, condition, log_message); clippy's
            // type-complexity lint trips on the bare tuple so we name
            // it.  Read it as a "decoded SourceBreakpoint": the
            // intent-bearing fields after normalisation
            // (`column == Some(0)` and empty strings collapsed to
            // `None`).
            type DecodedSourceBreakpoint = (i64, Option<i64>, Option<String>, Option<String>);
            let line_specs: Vec<DecodedSourceBreakpoint> = if let Some(bps) = args.breakpoints {
                bps.into_iter()
                    .map(|b| {
                        (
                            b.line,
                            b.column.filter(|c| *c > 0),
                            b.condition.filter(|c| !c.is_empty()),
                            b.log_message.filter(|m| !m.is_empty()),
                        )
                    })
                    .collect()
            } else {
                args.lines
                    .unwrap_or_default()
                    .into_iter()
                    .map(|l| (l, None, None, None))
                    .collect()
            };

            for (line, column, condition, log_message) in line_specs {
                let source = Some(dap_types::Source {
                    name: args.source.name.clone(),
                    path: Some(path.clone()),
                    source_reference: args.source.source_reference,
                    presentation_hint: None,
                    origin: None,
                    sources: None,
                    adapter_data: None,
                    checksums: None,
                });
                // M10 — route to the tracepoint pipeline when
                // `log_message` is present, otherwise the legacy
                // breakpoint pipeline.  The DAP response shape is the
                // same `Breakpoint{verified, column, line, ...}`
                // either way — DAP clients consult `verified` to know
                // the request was honoured; they don't currently see a
                // distinction between bound logpoints and bound
                // breakpoints on the wire.
                if let Some(message_text) = log_message.clone() {
                    match self.add_tracepoint(SourceLocation {
                        path: path.clone(),
                        line: line as usize,
                        column,
                        condition: condition.clone(),
                        log_message: Some(message_text),
                        // A tracepoint is a place, not a move: direction is
                        // meaningless and unread here.
                        behaviour: JumpBehaviour::default(),
                    }) {
                        Ok(tracepoint) => {
                            results.push(dap_types::Breakpoint {
                                id: Some(tracepoint.id),
                                verified: tracepoint.enabled,
                                message: None,
                                source,
                                line: Some(line),
                                column: tracepoint.column,
                                end_line: None,
                                end_column: None,
                                instruction_reference: None,
                                offset: None,
                                reason: None,
                            });
                        }
                        Err(e) => {
                            let message = format!(
                                "failed to set tracepoint at {path}:{line}{}: {e}",
                                column.map(|c| format!(":{c}")).unwrap_or_default()
                            );
                            warn!("{message}");
                            results.push(dap_types::Breakpoint {
                                id: None,
                                verified: false,
                                message: Some(message),
                                source,
                                line: Some(line),
                                column,
                                end_line: None,
                                end_column: None,
                                instruction_reference: None,
                                offset: None,
                                reason: Some("failed".to_string()),
                            });
                        }
                    }
                    continue;
                }
                match self.add_breakpoint(SourceLocation {
                    path: path.clone(),
                    line: line as usize,
                    column,
                    condition: condition.clone(),
                    log_message: None,
                    // As above: a breakpoint has no direction.
                    behaviour: JumpBehaviour::default(),
                }) {
                    Ok(breakpoint) => {
                        results.push(dap_types::Breakpoint {
                            id: Some(breakpoint.id),
                            verified: breakpoint.enabled,
                            message: None,
                            source,
                            line: Some(line),
                            // M1: surface the bound column on the
                            // response (the legacy implementation
                            // returned `None` unconditionally).  DAP
                            // clients consume this to anchor their
                            // gutter marker at the right column.
                            column: breakpoint.column,
                            end_line: None,
                            end_column: None,
                            instruction_reference: None,
                            offset: None,
                            reason: None,
                        });
                    }
                    Err(e) => {
                        let message = format!(
                            "failed to set breakpoint at {path}:{line}{}: {e}",
                            column.map(|c| format!(":{c}")).unwrap_or_default()
                        );
                        warn!("{message}");
                        results.push(dap_types::Breakpoint {
                            id: None,
                            verified: false,
                            message: Some(message),
                            source,
                            line: Some(line),
                            column,
                            end_line: None,
                            end_column: None,
                            instruction_reference: None,
                            offset: None,
                            reason: Some("failed".to_string()),
                        });
                    }
                }
            }
        } else {
            let lines = args
                .breakpoints
                .unwrap_or_default()
                .into_iter()
                .map(|b| b.line)
                .collect::<Vec<_>>();
            for line in lines {
                results.push(dap_types::Breakpoint {
                    id: None,
                    verified: false,
                    message: Some("missing source path".to_string()),
                    source: None,
                    line: Some(line),
                    column: None,
                    end_line: None,
                    end_column: None,
                    instruction_reference: None,
                    offset: None,
                    reason: None,
                });
            }
        }
        self.respond_dap(
            request,
            dap_types::SetBreakpointsResponseBody { breakpoints: results },
            sender,
        )?;
        Ok(())
    }

    pub fn add_breakpoint(&mut self, loc: SourceLocation) -> Result<Breakpoint, Box<dyn Error>> {
        // M9: thread `loc.condition` to the replay engine so the
        // Continue stop check can evaluate it.  The breakpoint
        // registry is still keyed by `(path, line, column)` — the
        // condition is carried on the stored `Breakpoint` records.
        let breakpoint = self
            .replay
            .add_breakpoint(&loc.path, loc.line as i64, loc.column, loc.condition.clone())?;
        let entry = self
            .breakpoints
            .entry((loc.path.clone(), loc.line as i64, loc.column))
            .or_default();
        entry.push(breakpoint.clone());
        Ok(breakpoint)
    }

    /// M10 — Column-Aware Replay Navigation §M10.  Forward the
    /// `(path, line, column, log_message)` triple to the replay
    /// engine's tracepoint registry.  The Continue stop check will
    /// emit a DAP `output` event with `log_message` when execution
    /// passes through the matched step and continue WITHOUT
    /// stopping.  `loc.log_message` must be `Some(...)` — callers
    /// (currently only `set_breakpoints`) only invoke this when the
    /// DAP `SourceBreakpoint.logMessage` field is present and
    /// non-empty.
    ///
    /// The local `tracepoints` registry on `Handler` mirrors the
    /// breakpoint registry shape (keyed by `(path, line, column)`)
    /// so future per-source clear / delete paths follow the same
    /// pattern.
    pub fn add_tracepoint(&mut self, loc: SourceLocation) -> Result<DapTracepoint, Box<dyn Error>> {
        let log_message = loc
            .log_message
            .clone()
            .ok_or_else(|| Box::<dyn Error>::from("add_tracepoint requires loc.log_message"))?;
        let tracepoint = self
            .replay
            .add_tracepoint(&loc.path, loc.line as i64, loc.column, log_message.clone())?;
        let entry = self
            .tracepoints
            .entry((loc.path.clone(), loc.line as i64, loc.column))
            .or_default();
        entry.push(tracepoint.clone());
        Ok(tracepoint)
    }

    /// M10 — clear every registered DAP-pipeline tracepoint for the
    /// given source path.  Invoked at the top of `set_breakpoints` so
    /// successive requests fully redefine the per-source logpoint
    /// set (matching the DAP `setBreakpoints` replace semantics).
    pub fn clear_tracepoints_for_source(&mut self, source_path: &str) -> Result<(), Box<dyn Error>> {
        let keys = self
            .tracepoints
            .keys()
            .filter(|(path, _line, _column)| path == source_path)
            .cloned()
            .collect::<Vec<_>>();
        for key in keys {
            self.tracepoints.remove(&key);
        }
        // Blanket-clear the replay-engine-side registry.  M10 ships
        // the materialised path; non-materialised backends have a
        // no-op default impl so this is safe regardless of trace
        // kind.  A finer per-source delete is a follow-up — the M10
        // contract only requires that successive `set_breakpoints`
        // requests don't accumulate stale tracepoints from prior
        // calls.
        let _ = self.replay.delete_tracepoints();
        Ok(())
    }

    pub fn delete_breakpoints_for_location(&mut self, loc: SourceLocation, _task: Task) -> Result<(), Box<dyn Error>> {
        let key = (loc.path.clone(), loc.line as i64, loc.column);
        if self.breakpoints.contains_key(&key) {
            for breakpoint in &self.breakpoints[&key] {
                self.replay.delete_breakpoint(breakpoint)?;
            }
        }
        Ok(())
    }

    pub fn clear_breakpoints_for_source(&mut self, source_path: &str) -> Result<(), Box<dyn Error>> {
        let keys = self
            .breakpoints
            .keys()
            .filter(|(path, _line, _column)| path == source_path)
            .cloned()
            .collect::<Vec<_>>();

        for key in keys {
            if let Some(breakpoints) = self.breakpoints.remove(&key) {
                for breakpoint in breakpoints {
                    self.replay.delete_breakpoint(&breakpoint)?;
                }
            }
        }

        Ok(())
    }

    pub fn clear_breakpoints(&mut self) -> Result<(), Box<dyn Error>> {
        let _ = self.replay.delete_breakpoints()?;
        self.breakpoints.clear();
        self.initialize_breakpoint_cache();
        Ok(())
    }

    fn initialize_breakpoint_cache(&mut self) {
        if !self.breakpoints.is_empty() {
            return;
        }
        if let Some(first_step) = self.reader.first_step_id().and_then(|id| self.reader.step(id)) {
            let path = self.reader.path(first_step.path_id).unwrap_or("").to_string();
            // M1: the sentinel cache entry mirrors the legacy line-only
            // slot — column `None` matches every step on the line.
            self.breakpoints.entry((path, first_step.line.0, None)).or_default();
        }
    }

    pub fn toggle_breakpoint(&mut self, _loc: SourceLocation, _task: Task) -> Result<(), Box<dyn Error>> {
        // TODO: use path,line to id map: self.replay.toggle_breakpoint()?;
        Ok(())
    }

    fn handle_trace_steps(&mut self, args: &RunTracepointsArg) -> Result<Vec<Stop>, Box<dyn Error>> {
        let tracepoints = args.session.tracepoints.clone();
        let mut registered = vec![false; tracepoints.len()];
        let mut tracepoint_locations: HashMap<String, HashMap<usize, Vec<usize>>> = HashMap::new();
        let mut tracepoint_errors = HashMap::new();

        // counting visits to each location, so tracepoints results
        // know that they're on the n-th iteration through the tracepoint
        let mut location_visit_indices: HashMap<String, HashMap<usize, usize>> = HashMap::new();

        let mut interpreter = TracepointInterpreter::new(tracepoints.len());

        let mut results = vec![];

        for (i, tracepoint) in tracepoints.iter().enumerate() {
            if let Err(error) = interpreter.register_tracepoint(i, &tracepoint.expression) {
                registered[i] = false;
                warn!("register tracepoint error: {error:?}");

                let mut error_text = format!("{:?}", error);
                if error_text.len() > 2 {
                    error_text.remove(0);
                    error_text.pop();
                }
                tracepoint_errors.insert(tracepoint.tracepoint_id, error_text);
            } else {
                registered[i] = true;
                tracepoint_locations
                    .entry(tracepoint.name.clone())
                    .or_default()
                    .entry(tracepoint.line)
                    .or_default()
                    .push(i);
                location_visit_indices
                    .entry(tracepoint.name.clone())
                    .or_default()
                    .entry(tracepoint.line)
                    .or_insert(0);
            }
        }

        let tracepoint_id_list: Vec<usize> = tracepoints.iter().map(|t| t.tracepoint_id).collect();
        self.event_db.reset_tracepoint_data(&tracepoint_id_list); // for now no smart cache non-changed optimizations(?)

        let original_step_id = self.replay.current_step_id();
        // M1 — the breakpoint registry key is `(path, line, column)`.
        // We hoist that triple into a local alias so clippy stops
        // flagging the `Vec<(.., usize)>` as "very complex type".
        type BreakpointKey = (String, i64, Option<i64>);
        let mut disabled_breakpoints: Vec<(BreakpointKey, usize)> = vec![];

        {
            let replay = &mut self.replay;
            for ((path, line, column), breakpoints) in self.breakpoints.iter_mut() {
                for (index, breakpoint) in breakpoints.iter_mut().enumerate() {
                    if breakpoint.enabled {
                        let toggled = replay.toggle_breakpoint(breakpoint)?;
                        disabled_breakpoints.push(((path.clone(), *line, *column), index));
                        *breakpoint = toggled;
                    }
                }
            }
        }

        let mut tracepoint_breakpoints: Vec<Breakpoint> = vec![];
        let mut run_error: Option<Box<dyn Error>> = None;

        {
            let run_result = (|| -> Result<(), Box<dyn Error>> {
                if tracepoints.is_empty() {
                    return Ok(());
                }

                // Go to the start BEFORE the tracepoint breakpoints exist, so
                // the run to the start cannot stop at one of them.  (On a
                // recreator replay the run to entry used to end with a
                // `DeleteBreakpoints` that removed every breakpoint of the
                // session; tracepoint breakpoints added first were removed
                // with them and the Continue below ran to the end, measured on
                // an MCR recording. The worker now removes only the
                // breakpoints its run to entry set for itself.)
                self.go_to_tracepoint_run_start()?;

                for (path, line_map) in tracepoint_locations.iter() {
                    if line_map.is_empty() {
                        continue;
                    }
                    for (&line, tracepoint_indices) in line_map.iter() {
                        if !tracepoint_indices.iter().any(|idx| registered[*idx]) {
                            continue;
                        }
                        match self.replay.add_breakpoint(path, line as i64, None, None) {
                            Ok(breakpoint) => tracepoint_breakpoints.push(breakpoint),
                            Err(error) => {
                                warn!("tracepoint breakpoint error: {error:?}");
                                let mut error_text = format!("{:?}", error);
                                if error_text.len() > 2 {
                                    error_text.remove(0);
                                    error_text.pop();
                                }
                                for tracepoint_index in tracepoint_indices {
                                    registered[*tracepoint_index] = false;
                                    tracepoint_errors
                                        .insert(tracepoints[*tracepoint_index].tracepoint_id, error_text.clone());
                                }
                            }
                        }
                    }
                }

                if tracepoint_breakpoints.is_empty() {
                    return Ok(());
                }

                // Whether we need a Continue to reach the next breakpoint,
                // or have already landed on a new location via a Next step.
                let mut need_continue = true;

                loop {
                    if need_continue && !self.replay.step(Action::Continue, true)? {
                        break;
                    }
                    need_continue = true;

                    let current_step_id = self.replay.current_step_id();
                    let location = self.replay.load_location(&mut self.expr_loader)?;
                    let path = location.path.clone();
                    let line = location.line as usize;

                    if let Some(line_map) = tracepoint_locations.get(path.as_str())
                        && let Some(tracepoint_indices) = line_map.get(&line)
                    {
                        let visit_counts = location_visit_indices.entry(path.clone()).or_default();
                        let visit_entry = visit_counts.entry(line).or_insert(0);
                        let mut visit_index = *visit_entry;

                        for tracepoint_index in tracepoint_indices {
                            if !registered[*tracepoint_index] {
                                continue;
                            }
                            let tracepoint = &tracepoints[*tracepoint_index];
                            let locals = self.evaluate_tracepoint(
                                &interpreter,
                                *tracepoint_index,
                                &tracepoint.expression,
                                current_step_id,
                                lang_from_context(Path::new(&location.path)),
                            );
                            if locals.is_empty() {
                                continue;
                            }
                            let stop = Stop::new(
                                path.clone(),
                                location.line,
                                locals,
                                current_step_id.0 as usize,
                                tracepoint.tracepoint_id,
                                visit_index,
                                StopType::Trace,
                            );
                            results.push(stop);

                            visit_index += 1;
                            if args.stop_after > 0 && results.len() as i64 >= args.stop_after {
                                // The caller's limit: no further hit is asked for.
                                *visit_entry = visit_index;
                                return Ok(());
                            }
                        }

                        *visit_entry = visit_index;

                        // An engine whose breakpoints already stop once per
                        // visit is Continued from the hit: the next stop is
                        // the next visit, a loop's next iteration on this
                        // same line included.
                        if self.replay.breakpoints_stop_once_per_visit() {
                            continue;
                        }

                        // Step past the current source line to skip any
                        // remaining sub-breakpoint addresses. GDB/LLDB can
                        // resolve a single source-line breakpoint to
                        // multiple addresses (e.g. macro expansion), and
                        // without this, each address triggers a separate
                        // Continue stop, duplicating tracepoint results.
                        // Loop `next` until the source line actually
                        // changes, since `next` may stop at another
                        // sub-breakpoint address on the same line.
                        let mut program_ended = false;
                        for _ in 0..16 {
                            if !self.replay.step(Action::Next, true).unwrap_or(false) {
                                program_ended = true;
                                break;
                            }
                            let next_loc = self.replay.load_location(&mut self.expr_loader)?;
                            if next_loc.path != path || next_loc.line as usize != line {
                                break;
                            }
                        }
                        if program_ended {
                            break;
                        }
                        // We've landed on a new line after stepping past
                        // sub-breakpoints. Check it for tracepoints before
                        // doing Continue — GDB's Continue skips breakpoints
                        // at the current PC, so we'd miss adjacent-line
                        // tracepoints if we didn't check here.
                        need_continue = false;
                        continue;
                    }
                }

                Ok(())
            })();

            if let Err(err) = run_result {
                run_error = Some(err);
            }
        }

        let mut cleanup_error: Option<Box<dyn Error>> = None;

        for breakpoint in tracepoint_breakpoints.iter() {
            if let Err(err) = self.replay.delete_breakpoint(breakpoint)
                && cleanup_error.is_none()
            {
                cleanup_error = Some(err);
            }
        }

        // A recreator replay is returned to its entry. The replay is the
        // tracepoint session `run_tracepoints` opened for this run, so no
        // position the user navigated to is lost, and `run_to_entry` is
        // answered by every worker kind where a tick seek is not (see
        // `go_to_tracepoint_run_start`).
        let restore = if self.trace_kind == TraceKind::Recreator {
            self.replay.run_to_entry()
        } else {
            self.replay.jump_to(original_step_id).map(|_| ())
        };
        if let Err(err) = restore
            && cleanup_error.is_none()
        {
            cleanup_error = Some(err);
        }
        self.step_id = original_step_id;

        for (key, index) in disabled_breakpoints {
            match self.breakpoints.get_mut(&key) {
                Some(breakpoints) => {
                    if let Some(breakpoint) = breakpoints.get_mut(index) {
                        match self.replay.toggle_breakpoint(breakpoint) {
                            Ok(toggled) => {
                                *breakpoint = toggled;
                            }
                            Err(err) => {
                                if cleanup_error.is_none() {
                                    cleanup_error = Some(err);
                                }
                            }
                        }
                    } else if cleanup_error.is_none() {
                        cleanup_error = Some(io::Error::other("missing breakpoint index during restore").into());
                    }
                }
                None => {
                    if cleanup_error.is_none() {
                        cleanup_error = Some(io::Error::other("missing breakpoint entry during restore").into());
                    }
                }
            }
        }

        if let Some(err) = run_error {
            if let Some(cleanup_err) = cleanup_error {
                warn!("cleanup error after tracepoint run: {cleanup_err:?}");
            }
            return Err(err);
        }

        if let Some(err) = cleanup_error {
            return Err(err);
        }

        self.event_db.tracepoint_errors = tracepoint_errors;
        self.event_db.register_tracepoint_results(&results);
        Ok(results)
    }

    fn evaluate_tracepoint(
        &mut self,
        interpreter: &TracepointInterpreter,
        tracepoint_index: usize,
        tracepoint_expression: &str,
        step_id: StepId,
        lang: Lang,
    ) -> Vec<StringAndValueTuple> {
        let step_raw = step_id.0;
        if step_raw < 0 {
            warn!(
                "tracepoint evaluation requested for negative step id {} (tracepoint index {})",
                step_raw, tracepoint_index
            );
            let mut err_value = Value::new(TypeKind::Error, Type::new(TypeKind::Error, "TracepointEvaluationError"));
            err_value.msg = "Tracepoint evaluation unavailable for negative replay step.".to_string();
            return vec![StringAndValueTuple {
                field0: tracepoint_expression.to_string(),
                field1: err_value,
            }];
        }

        // let step_index = step_raw as usize;
        // let known_step_count = self.db.variables.len();
        // if step_index >= known_step_count {
        //     warn!(
        //         "tracepoint evaluation requested for step {} (tracepoint index {}) but db only contains {} steps",
        //         step_index, tracepoint_index, known_step_count
        //     );

        //     let mut err_value = Value::new(TypeKind::Error, Type::new(TypeKind::Error, "TracepointEvaluationError"));
        //     err_value.msg = format!("Tracepoint evaluation unavailable for this replay backend at step {step_index}.");

        //     return vec![StringAndValueTuple {
        //         field0: tracepoint_expression.to_string(),
        //         field1: err_value,
        //     }];
        // }

        interpreter.evaluate(tracepoint_index, step_id, &mut *self.replay, lang)
    }

    /// Move the replay to where a tracepoint run starts: the first step of
    /// a materialized trace, the entry of a recreator replay.
    ///
    /// A recreator replay's `jump_to` seeks to an rr tick count and is
    /// refused by workers whose positions are not ticks (MCR, Delve, GDB,
    /// TTD), so the run reaches the beginning by `run_to_entry`, which every
    /// worker answers.
    fn go_to_tracepoint_run_start(&mut self) -> Result<(), Box<dyn Error>> {
        if self.trace_kind == TraceKind::Recreator {
            self.replay.run_to_entry()
        } else {
            self.replay
                .jump_to(self.reader.first_step_id().unwrap_or(StepId(0)))
                .map(|_| ())
        }
    }

    /// `ct/run-tracepoints`: sweep the recording for the session's tracepoints.
    ///
    /// The results travel as events (`ct/updated-trace` per tracepoint, then
    /// `ct/tracepoint-results`), and the request is answered with an empty
    /// body after the last of them.
    pub fn run_tracepoints(
        &mut self,
        req: dap::Request,
        args: RunTracepointsArg,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        if self.trace_kind == TraceKind::Recreator {
            self.replay = Box::new(RecreatorReplaySession::with_reserved_index(
                "tracepoint",
                self.ct_rr_args.clone(),
            ));
        };
        info!("run_tracepoints trace_kind {:?}", self.trace_kind);

        // The tables only: `setup_trace_session` would answer the request,
        // and this one is answered once the sweep is over (below).
        self.prepare_trace_tables(&args);

        let tracepoints = &args.session.tracepoints;
        let is_empty = false; // TODO: check if there is at least one enabled non-empty log?

        let results = if !is_empty {
            // Handle id_table and results for the TraceUpdate
            let results = self.handle_trace_steps(&args)?;
            info!("{:?}", self.event_db);
            results
        } else {
            Vec::new()
        };

        for trace in tracepoints.iter() {
            let trace_update = TraceUpdate::new(
                args.session.id,
                true,
                trace.tracepoint_id,
                self.event_db.tracepoint_errors.clone(),
            );
            let raw_event = self.dap_client.updated_trace_event(trace_update)?;
            sender.send(raw_event)?;
        }

        // Emit the aggregate results event so the daemon's Python bridge
        // can build a single `ct/py-run-tracepoints` response.
        // The hits' locals stay in the event store (`ct/update-table` serves
        // them by window); the event carries them only when asked (Q4).
        let results = if args.with_locals {
            results
        } else {
            results
                .into_iter()
                .map(|mut stop| {
                    stop.locals.clear();
                    stop
                })
                .collect()
        };
        let aggregate = TracepointResultsAggregate {
            session_id: args.session.id,
            results,
            errors: self.event_db.tracepoint_errors.clone(),
        };
        let results_event = self.dap_client.tracepoint_results_event(aggregate)?;
        sender.send(results_event)?;

        // The answer comes last, once every event of the sweep is out: a
        // client that reads the results event and then its response (or
        // only the response) never sees one without the other. The DAP
        // answers every request; the results travel in the events, so the
        // body is empty.
        self.respond_dap(req, serde_json::json!({}), sender)
    }

    pub fn trace_jump(
        &mut self,
        req: dap::Request,
        event: ProgramEvent,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        info!(
            "trace_jump: received request with event direct_location_rr_ticks = {}",
            event.direct_location_rr_ticks
        );
        self.replay.tracepoint_jump(&event)?;
        // self.replay.jump_to(StepId(event.direct_location_rr_ticks))?;
        _ = self.replay.load_location(&mut self.expr_loader)?;
        self.complete_move(false, sender.clone())?;

        // The third member of the same family, and the one the earlier pass
        // missed: `ct/trace-jump` is the tracepoint-results row click and it
        // still had the `_req`-discarded shape that `calltrace_jump` and
        // `event_jump` were fixed out of. Same consequence — events without a
        // response leave the caller's request unsettled forever — so it gets
        // the same one-line ending and the same gate.
        self.respond_dap(req, 0, sender)?;
        Ok(())
    }

    /// `ct/tracepoint-delete`: drop a tracepoint's results.
    ///
    /// Only a tracepoint that has been run has a table to clear, so an id
    /// with none is refused by name before anything changes (it used to
    /// index past the tables and panic). Answered with an empty body after
    /// the `ct/updated-trace` event.
    pub fn tracepoint_delete(
        &mut self,
        req: dap::Request,
        tracepoint_id: TracepointId,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let Some(table_id) = self.event_db.tracepoint_table(tracepoint_id.id) else {
            return Err(format!("ct/tracepoint-delete: no tracepoint has id {}", tracepoint_id.id).into());
        };
        self.event_db.clear_single_table(table_id);
        self.event_db.refresh_global();
        let mut t_update = TraceUpdate::new(0, false, tracepoint_id.id, self.event_db.tracepoint_errors.clone());
        t_update.refresh_event_log = true;
        let raw_event = self.dap_client.updated_trace_event(t_update)?;
        sender.send(raw_event)?;
        self.respond_dap(req, serde_json::json!({}), sender)
    }

    /// `ct/tracepoint-toggle`: enable or disable a tracepoint's results.
    ///
    /// The disabled state is kept by table id whether or not the tracepoint
    /// has been run yet, so a tracepoint switched off before its first run
    /// gets its (empty) table here, and stays off when it is run. Answered
    /// with an empty body after the `ct/updated-trace` event.
    pub fn tracepoint_toggle(
        &mut self,
        req: dap::Request,
        tracepoint_id: TracepointId,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let table_id = self.event_db.ensure_tracepoint_table(tracepoint_id.id);
        if self.event_db.disabled_tables.contains(&table_id) {
            self.event_db.enable_table(table_id);
        } else {
            self.event_db.disable_table(table_id);
        }
        self.event_db.refresh_global();
        let mut t_update = TraceUpdate::new(0, false, tracepoint_id.id, self.event_db.tracepoint_errors.clone());
        t_update.refresh_event_log = true;
        let raw_event = self.dap_client.updated_trace_event(t_update)?;
        sender.send(raw_event)?;
        self.respond_dap(req, serde_json::json!({}), sender)
    }

    pub fn search_program(&mut self, query: String, _task: Task) -> Result<(), Box<dyn Error>> {
        let program_search_tool = ProgramSearchTool::new(&*self.reader);
        let _results = program_search_tool.search(&query, &mut self.expr_loader)?;
        // TODO: send with DAP
        // self.send_event((
        //     EventKind::ProgramSearchResults,
        //     gen_event_id(EventKind::ProgramSearchResults),
        //     self.serialize(&results)?,
        //     false,
        // ))?;
        // self.return_void(task)?;
        Ok(())
    }

    /// Answers `ct/load-step-lines`: the executed lines either side of
    /// `arg.location` — `backwardCount` steps before it and `forwardCount`
    /// from it on — with a synthesised call / return row wherever the call
    /// depth changes, and each row's values from the flow of its call
    /// (`StepLinesLoader::load_lines`). The Step List pane asks for the rows
    /// it shows (Viewport-Driven-Loading V1/V2), so both counts are its
    /// measured height.
    ///
    /// The rows are answered in the response body (a `LoadStepLinesUpdate`,
    /// `finish: true` — one batch, nothing streams), which is what the
    /// ViewModel's `customRequest`-style backends read.
    ///
    /// The loader indexes a materialized trace's steps by `rr_ticks`, so only
    /// a materialized trace can answer; any other kind is refused by name
    /// rather than answered with rows from the wrong index space.
    pub fn load_step_lines(
        &mut self,
        req: dap::Request,
        arg: LoadStepLinesArg,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        if self.trace_kind != TraceKind::Materialized {
            return self.respond_dap_failure(
                req,
                format!(
                    "ct/load-step-lines needs a materialized trace (this one is {:?})",
                    self.trace_kind
                ),
                serde_json::Value::Null,
                sender,
            );
        }
        let results = self.step_lines_loader.load_lines(
            &arg.location,
            arg.backward_count,
            arg.forward_count,
            Arc::clone(&self.reader),
            &mut self.flow_preloader,
        );
        let update = LoadStepLinesUpdate {
            results,
            arg_location: arg.location,
            finish: true,
        };
        self.respond_dap(req, &update, sender)
    }

    /// Jump the replay to a specific execution timestamp (RR ticks / step ID).
    ///
    /// Used by the Python API `trace.goto_ticks(n)` to navigate directly to
    /// a known point in the execution trace.
    pub fn goto_ticks(
        &mut self,
        req: dap::Request,
        arg: GoToTicksArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        // If this recording's worker is already stopped at the exact landing
        // position of the requested `ticks` (e.g. bouncing back to a correlated
        // peer that has not been stepped away from), skip the redundant
        // `SeekToTicks` so cross-process navigation stays instantaneous.
        let already_at_target = self.trace_kind == TraceKind::Recreator
            && self
                .last_goto_ticks
                .is_some_and(|(req_ticks, landed)| req_ticks == arg.ticks && landed == self.step_id)
            && self
                .replay
                .load_location(&mut self.expr_loader)
                .map(|loc| !loc.path.is_empty() && loc.line > 0)
                .unwrap_or(false);
        if !already_at_target {
            self.replay.jump_to(StepId(arg.ticks))?;
            // On multi-threaded rr recordings, a background logger thread's tick
            // count can be smaller than the main thread's dynamic-linker startup,
            // landing before user symbols are mapped (empty path / line <= 0).
            // When that happens, advance to the binary's entry point so the user
            // always lands on real source with a valid stack frame.
            if self.trace_kind == TraceKind::Recreator
                && let Ok(loc) = self.replay.load_location(&mut self.expr_loader)
                && (loc.path.is_empty() || loc.line <= 0)
            {
                info!(
                    "goto_ticks({}) landed at unresolved location ({}:{}); advancing to entry",
                    arg.ticks, loc.path, loc.line
                );
                let _ = self.replay.run_to_entry();
            }
            self.step_id = self.replay.current_step_id();
            self.last_goto_ticks = Some((arg.ticks, self.step_id));
        }
        self.complete_move(false, sender.clone())?;
        self.respond_dap(req, serde_json::json!({}), sender)?;
        Ok(())
    }

    /// `ct/local-step-jump`: move to another iteration of a loop. Answered
    /// with an empty body after the move's `stopped` / `ct/complete-move`.
    pub fn local_step_jump(
        &mut self,
        req: dap::Request,
        arg: LocalStepJump,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        if self.trace_kind == TraceKind::Materialized {
            self.replay.jump_to(StepId(arg.rr_ticks))?;
            self.step_id = self.replay.current_step_id();

            self.complete_move(false, sender.clone())?;
        } else {
            // The moves run inside a run-to-line bracket, which is closed
            // again however they end: a `Continue` that fails part-way must
            // not leave the user's breakpoints disabled. The `Continue`s
            // before it have moved the replay all the same, so a failure
            // reports where they left it before the request fails.
            if let Err(failure) =
                self.with_run_to_line_bracket(&arg.path, arg.first_loop_line + 1, None, None, |handler| {
                    handler.local_step_jump_moves_for_rr(&arg)
                })
            {
                return Err(self.report_stop_after_failed_move(failure, sender));
            }

            self.step_id = self.replay.current_step_id();

            self.complete_move(false, sender.clone())?;
        }
        self.respond_dap(req, serde_json::json!({}), sender)
    }

    /// The `Continue`s of `ct/local-step-jump` on a replay that is not
    /// materialized: onto the loop's first line, across the iterations
    /// between the active and the target one, then onto the line after.
    /// Runs inside [`Self::with_run_to_line_bracket`], whose temporary
    /// breakpoint on `first_loop_line + 1` is where every `Continue` stops.
    fn local_step_jump_moves_for_rr(&mut self, arg: &LocalStepJump) -> Result<(), Box<dyn Error>> {
        let location = self.replay.load_location(&mut self.expr_loader)?;
        if location.line < arg.first_loop_line {
            self.replay.step(Action::Continue, true)?;
        } else if location.line > arg.first_loop_line {
            self.replay.step(Action::Continue, false)?;
        }

        if arg.active_iteration < arg.target_iteration {
            for _ in arg.active_iteration..arg.target_iteration {
                self.replay.step(Action::Continue, true)?;
            }
        } else {
            for _ in arg.target_iteration..arg.active_iteration {
                self.replay.step(Action::Continue, false)?;
            }
        }

        if location.line < arg.first_loop_line + 1 {
            self.replay.step(Action::Continue, true)?;
        } else if location.line > arg.first_loop_line + 1 {
            self.replay.step(Action::Continue, false)?;
        }
        Ok(())
    }

    /// Report where a request that failed part-way left the replay, and hand
    /// back its failure for the `success: false` answer.
    ///
    /// A request that moves the replay several times in a row (the
    /// `Continue`s of a run-to-line bracket, the `Continue`s a live session
    /// makes past the JIT registration stop after a step) does not move it
    /// back when one of them fails: the moves before it have run. The
    /// handler's step is brought up to the replay's real position and that
    /// stop is sent as `stopped` / `ct/complete-move`, so the client shows
    /// the position the next move starts from (DAP-extensions spec, "Every
    /// request is answered", "The handler returns an error"). A failure to
    /// report it is appended to `failure`, never put in its place.
    fn report_stop_after_failed_move(&mut self, failure: Box<dyn Error>, sender: Sender<DapMessage>) -> Box<dyn Error> {
        // `complete_move` sets the step again once it has the location; this
        // one keeps the step current when loading the location fails.
        self.step_id = self.replay.current_step_id();
        match self.complete_move(false, sender) {
            Ok(()) => failure,
            Err(report) => format!("{failure}; and where the session is now could not be reported: {report}").into(),
        }
    }

    /// Run `moves` inside a *run-to-line bracket*: the user's breakpoints
    /// suppressed (`disable_breakpoints`) and one temporary breakpoint set at
    /// `path:line` (with `column` and `condition`), so that a `Continue`
    /// stops at that line and nowhere else.
    ///
    /// The bracket is closed on every way out — the temporary breakpoint
    /// deleted and the suppression lifted — whether opening it, or `moves`,
    /// failed part-way or not. A request that fails must leave its session
    /// consistent (DAP-extensions spec, "Every request is answered"), and a
    /// session left with its breakpoints suppressed goes on serving while
    /// never stopping at them again, with nothing saying so.
    ///
    /// The first error wins. When closing the bracket fails as well, that
    /// failure is appended to the first error's message rather than lost.
    fn with_run_to_line_bracket<T>(
        &mut self,
        path: &str,
        line: i64,
        column: Option<i64>,
        condition: Option<String>,
        moves: impl FnOnce(&mut Self) -> Result<T, Box<dyn Error>>,
    ) -> Result<T, Box<dyn Error>> {
        // A `disable_breakpoints` that fails may have suppressed some
        // breakpoints already; lifting the suppression is harmless when it
        // did not, so it is lifted either way.
        if let Err(e) = self.replay.disable_breakpoints() {
            let restored = self.replay.enable_breakpoints();
            return Err(error_with_cleanup_failures(e, [restored.err()]));
        }
        let temporary = match self.replay.add_breakpoint(path, line, column, condition) {
            Ok(breakpoint) => breakpoint,
            Err(e) => {
                let restored = self.replay.enable_breakpoints();
                return Err(error_with_cleanup_failures(e, [restored.err()]));
            }
        };
        let outcome = moves(self);
        // Both closing steps run even when the first fails: a temporary
        // breakpoint that cannot be deleted is no reason to keep the user's
        // breakpoints suppressed as well.
        let deleted = self.replay.delete_breakpoint(&temporary).err();
        let restored = self.replay.enable_breakpoints().err();
        match (outcome, deleted, restored) {
            (Ok(value), None, None) => Ok(value),
            (Ok(_), Some(first), later) => Err(error_with_cleanup_failures(first, [later])),
            (Ok(_), None, Some(first)) => Err(first),
            (Err(e), deleted, restored) => Err(error_with_cleanup_failures(e, [deleted, restored])),
        }
    }

    pub fn register_events(&mut self, arg: RegisterEventsArg, _task: Task) -> Result<(), Box<dyn Error>> {
        self.event_db.register_events(arg.kind, &arg.events, vec![-1]);
        self.event_db.refresh_global();
        // TODO: rr-backend virtualization layers support self.return_void(task)?;
        Ok(())
    }

    /// Make sure every tracepoint of the session has its event table.
    ///
    /// The shared half of `ct/setup-trace-session` and `ct/run-tracepoints`,
    /// kept apart from both so that each answers its own request once.
    ///
    /// One table per tracepoint id the request names, and none for any id it
    /// does not: an id is a label the client chose, so its size says nothing
    /// about how many tracepoints there are (see
    /// `EventDb::ensure_tracepoint_table`).
    fn prepare_trace_tables(&mut self, arg: &RunTracepointsArg) {
        for trace in &arg.session.tracepoints {
            self.event_db.ensure_tracepoint_table(trace.tracepoint_id);
        }
    }

    /// `ct/setup-trace-session`: make the session's tracepoint tables.
    /// Answered with an empty body (the DAP answers every request).
    pub fn setup_trace_session(
        &mut self,
        req: dap::Request,
        arg: RunTracepointsArg,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        self.prepare_trace_tables(&arg);
        self.respond_dap(req, serde_json::json!({}), sender)
    }

    pub fn register_tracepoint_logs(&mut self, arg: TracepointResults, _task: Task) -> Result<(), Box<dyn Error>> {
        self.event_db
            .register_tracepoint_values(arg.tracepoint_id, arg.tracepoint_values);
        self.event_db
            .register_events(DbEventKind::Trace, &arg.events, vec![arg.tracepoint_id as i64]);
        self.event_db.refresh_global();

        let trace_count = self.event_db.get_trace_length(arg.tracepoint_id);
        let total_count = self.event_db.get_events_count();

        let mut trace_update = TraceUpdate::new(
            arg.session_id,
            arg.first_update,
            arg.tracepoint_id,
            self.event_db.tracepoint_errors.clone(),
        );
        trace_update.total_count = total_count;
        trace_update.count = trace_count;
        trace_update.update_id = arg.tracepoint_id;
        // TODO: send with DAP for virtualization layers
        // self.send_event((
        //     EventKind::UpdatedTrace,
        //     gen_event_id(EventKind::UpdatedTrace),
        //     self.serialize(&trace_update)?,
        //     false,
        // ))?;
        // self.return_void(task)?;
        Ok(())
    }

    pub fn update_table(
        &mut self,
        req: dap::Request,
        args: UpdateTableArgs,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        log::debug!(
            "update_table: event_db single_tables={}, global_table={}",
            self.event_db.single_tables.len(),
            self.event_db.global_table.len()
        );
        let (table_update, trace_values_option) = self.event_db.update_table(args)?;
        log::debug!("update_table: result returned");
        if let Some(trace_values) = trace_values_option.as_ref() {
            let trace_event = self.dap_client.tracepoint_locals_event(trace_values)?;
            sender.send(trace_event)?;
        }
        let trace_locals = trace_values_option
            .as_ref()
            .map(|values| serde_json::to_value(&values.locals))
            .transpose()?;
        let table_body = task::CtUpdatedTableResponseBody {
            table_update,
            trace_locals,
        };
        let raw_event = self.dap_client.updated_table_event(&table_body)?;
        sender.send(raw_event)?;
        // Include table data in the response body for customRequest().
        self.respond_dap(req, &table_body, sender)?;
        Ok(())
    }

    /// The step each line of `call_key`'s function was (or will next be)
    /// reached at in that call. `call_key` comes from the client (the `key`
    /// of `ct/load-asm-function`), so a key no call has, or a call the trace
    /// records incompletely, is a named `Err` rather than a panic.
    fn load_steps_for_call(&mut self, call_key: CallKey) -> Result<IndexMap<i64, StepId>, Box<dyn Error>> {
        let mut list: IndexMap<i64, StepId> = IndexMap::default();
        let Some(db_call) = self.reader.call(call_key).cloned() else {
            return Err(format!("no call has key {}", call_key.0).into());
        };
        let Some(function_step) = self.reader.step(db_call.step_id).copied() else {
            return Err(format!(
                "call {} starts at step {}, which the trace does not record",
                call_key.0, db_call.step_id.0
            )
            .into());
        };
        let Some(function_path_id) = self.reader.function(db_call.function_id).map(|f| f.path_id) else {
            return Err(format!(
                "call {} names function {}, which the trace does not record",
                call_key.0, db_call.function_id.0
            )
            .into());
        };
        // The function's line range. The reader's location loads the file into
        // the expression loader when a grammar can read it (so the answer
        // does not depend on whether a flow was loaded for the file first)
        // and otherwise takes the range from the trace's own steps of this
        // call — the only range a language without a grammar here (Noir,
        // Cairo, Circom …) has. Before, such a function listed no lines at
        // all.
        let enriched = self
            .reader
            .load_location(db_call.step_id, call_key, &mut self.flow_preloader.expr_loader);
        let location = self.load_location(db_call.step_id);
        let function_location = self
            .flow_preloader
            .expr_loader
            .find_function_location(&location, &function_step.line);
        let (first_line, last_line) = if function_location.function_last > 0 {
            (function_location.function_first, function_location.function_last)
        } else {
            (enriched.function_first, enriched.function_last)
        };
        // Both ends belong to the function: the last line is its last line,
        // and for a trace-derived range the last line a step reached.
        for line in first_line..=last_line {
            let Some(step_map) = self.reader.step_map_for_path(function_path_id) else {
                return Err(format!(
                    "call {}'s function is in path {}, for which the trace has no step map",
                    call_key.0, function_path_id.0
                )
                .into());
            };
            if let Some(steps) = step_map.get(&(line as usize)) {
                for step in steps {
                    if step.call_key == call_key {
                        if !list.contains_key(&line) {
                            list.insert(line, step.step_id);
                        } else if step.step_id >= self.step_id {
                            list.entry(line)
                                .and_modify(|e| *e = step.step_id)
                                .or_insert(step.step_id);
                            // We change the line entry and break because we have found the next closest
                            break;
                        }
                    }
                }
            } else {
                list.insert(line, StepId(-1));
            }
        }
        Ok(list)
    }

    pub fn load_asm_function(
        &mut self,
        request: dap::Request,
        args: FunctionLocation,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        // Native replay has no materialized call/step table. Its replay
        // session owns the loaded executable and its source-mapped instructions.
        if matches!(self.trace_kind, TraceKind::Recreator | TraceKind::Emulator) {
            let instructions = self
                .replay
                .load_asm_function(&args)
                .map_err(|error| format!("ct/load-asm-function: {error}"))?;
            self.respond_dap(request, instructions, sender)?;
            return Ok(());
        }
        let mut instructions: Vec<Instruction> = vec![];
        match args.key.parse::<i64>() {
            Ok(number) => {
                let call_key = CallKey(number);
                let interesting_steps = self
                    .load_steps_for_call(call_key)
                    .map_err(|e| format!("ct/load-asm-function: {e}"))?;
                for (line, step_id) in interesting_steps.iter() {
                    if step_id.0 != NO_STEP_ID {
                        let Some(current_step) = self.reader.step(*step_id).copied() else {
                            continue;
                        };
                        if let Some(asm_instructions) = self.reader.instructions_at(*step_id) {
                            if asm_instructions.is_empty() {
                                instructions.push(Instruction::empty(
                                    *line,
                                    self.reader.path(current_step.path_id).unwrap_or(""),
                                    step_id.0,
                                ))
                            }
                            for arg in asm_instructions {
                                instructions.push(Instruction {
                                    args: "".to_string(),
                                    high_level_line: *line,
                                    high_level_path: self.reader.path(current_step.path_id).unwrap_or("").to_string(),
                                    name: arg.to_string(),
                                    offset: current_step.step_id.0,
                                    other: "".to_string(),
                                });
                            }
                        }
                    } else {
                        // `load_steps_for_call` has already refused a key
                        // with no call or no function, so this `Err` is
                        // unreachable today; it is one so that it stays an
                        // answer if that ever changes.
                        let fn_path_id = self
                            .reader
                            .call(call_key)
                            .and_then(|call| self.reader.function(call.function_id))
                            .map(|function| function.path_id)
                            .ok_or_else(|| format!("ct/load-asm-function: no function for call {}", call_key.0))?;
                        instructions.push(Instruction::empty(
                            *line,
                            self.reader.path(fn_path_id).unwrap_or(""),
                            NO_STEP_ID,
                        ))
                    }
                }
                let instructions: Instructions = Instructions {
                    address: 0,
                    instructions,
                    error: "".to_string(),
                };
                self.respond_dap(request, instructions, sender)?;
                Ok(())
            }
            Err(e) => Err(Box::new(e)),
        }
    }

    /// Load macro sourcemaps from the trace directory.
    ///
    /// Searches for `macro_sourcemap*.json` files and populates the
    /// `macro_sourcemaps` field. Should be called during trace setup.
    pub fn load_macro_sourcemaps(&mut self, trace_dir: &Path) {
        self.macro_sourcemaps = macro_sourcemap::load_macro_sourcemaps(trace_dir);
        if !self.macro_sourcemaps.is_empty() {
            info!(
                "macro_sourcemap: loaded {} macro sourcemap(s) from {}",
                self.macro_sourcemaps.maps.len(),
                trace_dir.display()
            );
        }
    }

    /// Discover and load Source Map V3 indexes for every recorded
    /// source path that has one.  Populates [`Self::sourcemap_cache`].
    ///
    /// Should be called during trace setup, right after the reader's
    /// path interning table is populated.  No-ops when the
    /// `CT_SOURCEMAP_TRANSLATION` environment variable disables
    /// translation (e.g. for bisection or to debug the minified
    /// form directly).
    ///
    /// Spec: `codetracer-specs/Planned-Features/Column-Aware-Tracing-And-Deminification.milestones.org` §P3.2.
    pub fn load_sourcemaps(&mut self, trace_dir: &Path) {
        if !translation_enabled() {
            info!("sourcemap_cache: translation disabled via CT_SOURCEMAP_TRANSLATION");
            return;
        }
        // The maps found here are files on THIS host beside each recorded
        // path (`<path>.map`, a `sourceMappingURL`), and a map can carry
        // `sourcesContent`. A session with host reads off does not look for
        // them; recorder-baked views (`srcviews.dat`) are the recording's
        // own and still load.
        if !self.source_access.get().host_reads_allowed() {
            info!("sourcemap_cache: host source reads are off; sibling source maps are not looked up");
            return;
        }
        self.sourcemap_cache_dir = Some(trace_dir.to_path_buf());
        let workdir = self.reader.workdir().to_path_buf();
        // Snapshot the path entries up-front so we don't borrow
        // `self.reader` while mutating `self.sourcemap_cache`.
        let entries: Vec<(String, PathId)> = self
            .reader
            .path_entries_iter()
            .map(|(p, id)| (p.to_string(), id))
            .collect();
        let mut loaded = 0usize;
        for (recorded, path_id) in entries {
            // The recorded path may be absolute (most CTFS traces are)
            // or relative to the workdir (legacy traces).  We try the
            // recorded form first, then join with workdir.
            let recorded_path = std::path::Path::new(&recorded);
            let probe = if recorded_path.is_absolute() {
                recorded_path.to_path_buf()
            } else {
                workdir.join(recorded_path)
            };
            if !probe.is_file() {
                continue;
            }
            let before = self.sourcemap_cache.len();
            self.sourcemap_cache.try_load(path_id, &probe);
            if self.sourcemap_cache.len() > before {
                loaded += 1;
            }
        }
        if loaded > 0 {
            info!(
                "sourcemap_cache: loaded {loaded} sourcemap(s) from trace at {}",
                trace_dir.display()
            );
        }
    }

    /// §P6.2 — discover and load `srcviews.dat` records from the CTFS
    /// container in `trace_dir` and feed them into the sourcemap cache.
    ///
    /// `srcviews.dat` ships recorder-baked formatted views of minified
    /// sources (the alternate-views extension of the CTFS spec); the
    /// recorder pre-formatted the content and baked a Source Map V3
    /// alongside it so the replay-server never has to fork a
    /// `prettier` / `black` subprocess at trace-open time.
    ///
    /// ## Precedence
    ///
    /// This loader runs AFTER [`Self::load_sourcemaps`] so a srcviews
    /// record OVERWRITES any sibling `<path>.map` previously discovered
    /// for the same recorded path.  The recorder explicitly baked this
    /// view, so its intent supersedes the heuristic sibling-map lookup
    /// (per the spec's "prefer the alternate view for UI display" rule).
    ///
    /// ## Materialisation
    ///
    /// For each parsed view the loader writes:
    ///
    /// * `<trace_dir>/sourcemap-translate/<sanitised view_name>` — the
    ///   formatted content, so the UI's filesystem-based source reader
    ///   picks it up.
    /// * `<trace_dir>/sourcemap-translate/<sanitised view_name>.map` —
    ///   the V3 JSON, mirrored for diagnosability (the cache holds the
    ///   parsed `SourcemapIndex` directly so the file is purely for
    ///   the developer's benefit).
    ///
    /// Failures are logged at `warn!` and the cache is left unchanged
    /// — same best-effort contract as the P3 loader.
    pub fn load_source_views(&mut self, trace_dir: &Path) {
        if !translation_enabled() {
            // The same kill switch covers both the §P3 sibling-map path
            // and this §P6.2 srcviews path: the user asked to debug the
            // minified form directly.
            return;
        }
        // Discover the .ct container.  The caller hands us the trace
        // directory; the dispatcher's CTFS open path tries the dir
        // itself + `<dir>/trace.ct` as candidates, so we mirror those
        // probes here.
        let ct_path = find_ct_container(trace_dir);
        let Some(ct_path) = ct_path else {
            debug!(
                "srcviews: no .ct container found under {} — skipping",
                trace_dir.display()
            );
            return;
        };

        let views = match crate::source_views::SourceViews::load(&ct_path) {
            Ok(v) => v,
            Err(crate::source_views::SourceViewsError::Absent) => {
                // Pre-extension trace — legacy, expected, silent.
                debug!("srcviews: extension absent in {}", ct_path.display());
                return;
            }
            Err(e) => {
                warn!("srcviews: failed to load from {}: {e}", ct_path.display());
                return;
            }
        };
        if views.is_empty() {
            return;
        }

        // Make sure cache_dir is set so materialisation has a place to
        // write — `load_sourcemaps` would normally have done this but
        // we may be called even on traces with no sibling-map paths.
        if self.sourcemap_cache_dir.is_none() {
            self.sourcemap_cache_dir = Some(trace_dir.to_path_buf());
        }

        // Snapshot the recorded path strings keyed by PathId.  We need
        // to map srcviews' `path_id: u64` back to the canonical
        // (path_string, PathId) pair the cache indexes off.
        let path_strings: HashMap<u64, String> = self
            .reader
            .path_entries_iter()
            .map(|(p, id)| (id.0 as u64, p.to_string()))
            .collect();

        let mut installed = 0usize;
        for sv in views.entries() {
            let Some(recorded_path) = path_strings.get(&sv.path_id) else {
                warn!(
                    "srcviews: record references unknown path_id {} (view_name={:?})",
                    sv.path_id, sv.view_name
                );
                continue;
            };
            // Parse the Source Map V3 bytes through the existing
            // production wrapper so the cache-side code path is
            // identical to the §P3 sibling-map case.
            //
            // The "sourcemap_dir" we hand to `from_slice` is the trace
            // directory — it's only consulted by
            // `SourcemapIndex::resolve_source_path` to anchor relative
            // `sources[i]` entries.  For srcviews the `sources[0]`
            // entry refers conceptually to the ORIGINAL recorded
            // source; we leave it at the trace dir so the resolver
            // returns a sensible-looking path even when the original
            // file isn't physically on disk.
            let idx = match sourcemap_translate::SourcemapIndex::from_slice(&sv.sourcemap_v3, trace_dir) {
                Ok(i) => i,
                Err(e) => {
                    warn!(
                        "srcviews: failed to parse map for path_id {} ({}): {e}",
                        sv.path_id, sv.view_name
                    );
                    continue;
                }
            };

            // Materialise the formatted content + map JSON under the
            // trace's cache directory.  These on-disk sidecars let the
            // UI's filesystem-based source reader pick up the formatted
            // view through the path the translated `StackFrame`
            // surfaces.
            let view_path = match materialise_source_view(trace_dir, &sv.view_name, &sv.content, &sv.sourcemap_v3) {
                Some(p) => p,
                None => {
                    // Materialisation failures are logged inside the
                    // helper; we still install the in-memory index so
                    // the cache can serve the translated coordinates
                    // even without a sidecar to point the UI at.
                    sv.view_name.clone()
                }
            };

            // Insert under BOTH the recorded minified path AND the
            // newly-materialised formatted-view path so callers can
            // resolve from either side:
            //  * `recorded_path` keys the by_path index that the §P3
            //    `apply_sourcemap_translation` consults.
            //  * `view_path` keys the cache for ad-hoc DAP `source`
            //    handlers that arrive holding the formatted file path.
            //
            // Both keys share one `Arc<SourcemapIndex>`, so they stay
            // consistent if we ever extend the cache.
            self.sourcemap_cache
                .install_index(PathId(sv.path_id as usize), recorded_path, idx);

            info!(
                "srcviews: installed view {} → {} (path_id {})",
                sv.view_name, view_path, sv.path_id
            );
            installed += 1;
        }

        if installed > 0 {
            info!(
                "srcviews: loaded {installed} alternate source view(s) from {}",
                ct_path.display()
            );
        }
    }

    /// Translate a recorded `(path_id, line, column)` triple through
    /// the per-trace sourcemap cache.
    ///
    /// Returns `None` when:
    /// * The translation cache is empty (no sourcemaps loaded).
    /// * The path has no associated sourcemap.
    /// * The segment is sparse (no original mapping).
    ///
    /// The DAP `stackTrace` handler uses this to surface original
    /// source coordinates instead of minified ones.  When `None`
    /// is returned the recorded coordinates flow through unchanged.
    pub fn translate_via_sourcemap(&mut self, path_id: PathId, line: u32, column: u32) -> Option<TranslatedLocation> {
        if self.sourcemap_cache.is_empty() {
            return None;
        }
        let cache_dir = self.sourcemap_cache_dir.clone();
        self.sourcemap_cache
            .translate(path_id, line, column, cache_dir.as_deref())
    }

    /// Translate by absolute path string — fallback for code paths
    /// that don't carry `PathId` through.  See
    /// [`Self::translate_via_sourcemap`] for the contract.
    pub fn translate_via_sourcemap_for_path(
        &mut self,
        path: &str,
        line: u32,
        column: u32,
    ) -> Option<TranslatedLocation> {
        if self.sourcemap_cache.is_empty() {
            return None;
        }
        let cache_dir = self.sourcemap_cache_dir.clone();
        self.sourcemap_cache
            .translate_for_path(path, line, column, cache_dir.as_deref())
    }

    /// §P5 — discover + install a user-provided variable rename list.
    ///
    /// Resolution order:
    ///
    /// 1. When `explicit_path` is `Some(_)` the loader uses it
    ///    verbatim — this is the path the CLI `--rename-list <p>` flag
    ///    or the DAP `launch.renameList` field carries.
    /// 2. Otherwise the loader probes `<trace_dir>/renames.toml`.
    /// 3. When neither is found, the cache is left without a rename
    ///    list and [`crate::sourcemap_cache::SourcemapCache::resolve_name`]
    ///    falls back to the §P3 sourcemap-names data alone.
    ///
    /// The kill switch `CT_RENAME_LIST={0,off,false,no}` short-circuits
    /// the loader before any filesystem probe — useful when the user
    /// wants to debug the minified binding names directly.
    ///
    /// Errors are logged at `warn!` and the cache stays empty;
    /// failure to load is never fatal.
    ///
    /// Spec: `codetracer-specs/Planned-Features/Column-Aware-Tracing-And-Deminification.milestones.org` §P5.1 / §P5.4.
    pub fn load_rename_list(&mut self, trace_dir: &Path, explicit_path: Option<&Path>) {
        if !crate::rename_list::rename_list_enabled() {
            info!("rename_list: disabled via CT_RENAME_LIST");
            return;
        }
        let load_result = match explicit_path {
            Some(p) => {
                info!("rename_list: loading explicit path {}", p.display());
                match crate::rename_list::RenameList::load(p) {
                    Ok(list) => Some(list),
                    Err(e) => {
                        warn!(
                            "rename_list: failed to load explicit rename list at {}: {e}",
                            p.display()
                        );
                        None
                    }
                }
            }
            None => match crate::rename_list::RenameList::try_load_sibling(trace_dir) {
                Ok(opt) => opt,
                Err(e) => {
                    warn!(
                        "rename_list: failed to load sibling renames.toml in {}: {e}",
                        trace_dir.display()
                    );
                    None
                }
            },
        };
        if let Some(list) = load_result {
            info!(
                "rename_list: installed {} entries (meta version = {})",
                list.len(),
                list.meta()
                    .and_then(|m| m.version.as_deref())
                    .unwrap_or("<unspecified>")
            );
            self.sourcemap_cache.set_rename_list(Some(list));
        }
    }

    /// §P8 — scan recorded sources for catalog matches and (optionally)
    /// auto-apply them.
    ///
    /// Behaviour:
    ///
    /// 1. Snapshot every recorded absolute path (the recordings' path
    ///    interning table, filtered to files that exist on disk).
    /// 2. Skip any path that already has a sibling `renames.toml` —
    ///    the user's explicit rename list always wins over the catalog.
    /// 3. For each remaining path, call [`crate::catalog_autoload::scan_single_path`]
    ///    against the catalog directory resolved via
    ///    [`mapping_catalog::catalog_path_from_env`] (or the
    ///    `explicit_catalog_path` argument when supplied).
    /// 4. On `Applied`, merge the cataloged rename list into the
    ///    in-memory `SourcemapCache`.  We do NOT write to disk by
    ///    default — opt-in apply is in-memory only so the recording
    ///    isn't mutated under the user.
    /// 5. On `MatchLogged`, do nothing further — the autoload module
    ///    already logged the friendly hint.
    ///
    /// The kill switches mirror the rest of the §P3-§P8 trace-open
    /// hooks: `CT_CATALOG_AUTOLOAD_DISABLED=1` skips the scan
    /// entirely; `CT_CATALOG_AUTOLOAD=1` enables auto-apply.
    ///
    /// Spec: `codetracer-specs/Planned-Features/Column-Aware-Tracing-And-Deminification.milestones.org` §P8.3.
    pub fn load_catalog_autoload(&mut self, trace_dir: &Path, explicit_catalog_path: Option<&Path>) {
        use crate::catalog_autoload::{AutoloadOutcome, autoload_disabled, scan_single_path};

        if autoload_disabled() {
            info!("catalog_autoload: skipped via CT_CATALOG_AUTOLOAD_DISABLED");
            return;
        }
        // The scan reads every recorded path on this host to fingerprint it,
        // so a session with host reads off does not run it.
        if !self.source_access.get().host_reads_allowed() {
            info!("catalog_autoload: host source reads are off; recorded paths are not scanned");
            return;
        }
        // If the trace already has a sibling renames.toml, the user's
        // explicit list wins — don't even consult the catalog.
        let sibling = trace_dir.join("renames.toml");
        if sibling.is_file() {
            debug!(
                "catalog_autoload: sibling renames.toml present at {} — skipping catalog scan",
                sibling.display()
            );
            return;
        }
        let catalog_path = match explicit_catalog_path {
            Some(p) => p.to_path_buf(),
            None => crate::catalog_autoload::default_catalog_path(),
        };
        let workdir = self.reader.workdir().to_path_buf();
        let entries: Vec<String> = self.reader.path_entries_iter().map(|(p, _id)| p.to_string()).collect();
        for recorded in entries {
            let recorded_path = std::path::Path::new(&recorded);
            let probe = if recorded_path.is_absolute() {
                recorded_path.to_path_buf()
            } else {
                workdir.join(recorded_path)
            };
            if !probe.is_file() {
                continue;
            }
            let outcome = scan_single_path(&probe, &catalog_path);
            match outcome {
                AutoloadOutcome::Applied {
                    list, library, version, ..
                } => {
                    info!(
                        "catalog_autoload: installing {library}@{version} ({} entries) in-memory",
                        list.len()
                    );
                    // Compose: the in-memory rename list wins over any
                    // future sibling-loaded list because this method
                    // is called AFTER `load_rename_list`.  The
                    // composition rule from the §P5 spec ("explicit
                    // user list wins") still holds: when the user
                    // ships a sibling renames.toml, we exit early
                    // above before installing the catalog list.
                    self.sourcemap_cache.set_rename_list(Some(list));
                }
                AutoloadOutcome::MatchLogged { .. } => {
                    // Already logged by the scanner; nothing else to do.
                }
                AutoloadOutcome::ShaMismatch {
                    recorded_sha,
                    indexed_sha,
                    toml_path,
                } => {
                    warn!(
                        "catalog_autoload: sha mismatch (recorded {recorded_sha}, indexed {indexed_sha}) for {} — refusing to apply",
                        toml_path.display()
                    );
                }
                AutoloadOutcome::NoMatch | AutoloadOutcome::SourceUnreadable | AutoloadOutcome::CatalogUnavailable => {}
            }
        }
    }

    /// Show a move's stop at the macro expansion level the user chose for its
    /// call (`MacroSourceMapCollection::stop_location`,
    /// Editor-Hosted-Front-Ends §E15). A stop in `expanded.nim` whose call is
    /// collapsed becomes the call site; one whose call is expanded keeps its
    /// expanded line and gains the expansion's fields — the parent call site
    /// and the range — which `ct/complete-move` carries to every front-end.
    /// Until 2026-11-17 such a stop arrived as a bare `expanded.nim:3` with
    /// `isExpanded` false, and every surface showed the whole generated file,
    /// or nothing.
    fn apply_macro_expansion_level(&self, location: &mut Location) {
        if self.macro_sourcemaps.is_empty() {
            return;
        }
        let Some(resolved) = self.macro_sourcemaps.stop_location(&location.path, location.line) else {
            return;
        };
        if resolved.is_expanded {
            location.expansion_parents = resolved.expansion_parents;
            location.expansion_depth = resolved.expansion_depth;
            location.expansion_id = resolved.expansion_id;
            location.expansion_first_line = resolved.expansion_first_line;
            location.expansion_last_line = resolved.expansion_last_line;
            location.is_expanded = true;
            // The expanded file is the stop's high-level source, as in the
            // `ct/update-expansion` answer: the desktop loads an expansion's
            // text from it (`config.open`).
            location.high_level_path.clone_from(&location.path);
            location.high_level_line = location.line;
        } else {
            // The column was the expanded line's; the call site has its own,
            // which this answer does not carry, so none is claimed.
            location.path.clone_from(&resolved.high_level_path);
            location.line = resolved.high_level_line;
            location.high_level_path = resolved.high_level_path;
            location.high_level_line = resolved.high_level_line;
            location.column = None;
        }
    }

    /// Handle the `ct/update-expansion` custom DAP request.
    ///
    /// When the user presses ALT+E on a macro call in the editor, the frontend
    /// sends this request with the path, line, and expansion level update. We
    /// look up the macro sourcemap, resolve the expansion, and return a
    /// `Location` with expansion fields populated.
    pub fn update_expansion(
        &mut self,
        request: dap::Request,
        args: UpdateExpansionArgs,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        if self.macro_sourcemaps.is_empty() {
            warn!("update_expansion: no macro sourcemaps loaded");
            let empty_loc = Location::default();
            self.respond_dap(request, empty_loc, sender)?;
            return Ok(());
        }

        let location = self
            .macro_sourcemaps
            .update_expansion(&args.path, args.line, &args.update);

        info!(
            "update_expansion: path={} line={} -> high_level={}:{} is_expanded={} depth={}",
            args.path,
            args.line,
            location.high_level_path,
            location.high_level_line,
            location.is_expanded,
            location.expansion_depth,
        );

        self.respond_dap(request, location, sender)?;
        Ok(())
    }

    /// Loads terminal output (stdout/stderr Write events) from the trace.
    ///
    /// Materialized traces use a dedicated fast path that only loads terminal
    /// events from the database, avoiding `ensure_events_loaded()` which
    /// loads ALL events into memory. On large traces with thousands of
    /// non-terminal events this makes a significant difference and prevents
    /// timeouts when `terminal_output()` is called as the first operation.
    ///
    /// If the full event cache is already populated (e.g. by a prior
    /// `ct/event-load` request), Write events are extracted from it instead.
    ///
    /// The request may include `startLine` and `endLine` parameters for
    /// pagination (forwarded by the daemon from the Python API).
    pub fn load_terminal(&mut self, req: dap::Request, sender: Sender<DapMessage>) -> Result<(), Box<dyn Error>> {
        // Ensure terminal events are cached.
        self.ensure_terminal_events_loaded()?;

        // Safety: `ensure_terminal_events_loaded` guarantees the cache is Some.
        let write_events = match self.cached_terminal_events.as_ref() {
            Some(events) => events,
            None => {
                return Err("internal error: cached_terminal_events is None after population".into());
            }
        };

        // Apply optional line-based pagination (startLine / endLine).
        let start_line = req
            .arguments
            .get("startLine")
            .and_then(serde_json::Value::as_i64)
            .unwrap_or(0)
            .max(0) as usize;
        let end_line = req
            .arguments
            .get("endLine")
            .and_then(serde_json::Value::as_i64)
            .unwrap_or(-1);

        let page = if end_line >= 0 {
            let end = (end_line as usize + 1).min(write_events.len());
            let start = start_line.min(end);
            write_events[start..end].to_vec()
        } else {
            // No end_line specified (-1): return all Write events from
            // start_line onward.
            let start = start_line.min(write_events.len());
            write_events[start..].to_vec()
        };

        let raw_event = self.dap_client.loaded_terminal_event(page.clone())?;
        sender.send(raw_event)?;

        // Include terminal data in the response body for customRequest().
        self.respond_dap(req, &page, sender)?;
        Ok(())
    }

    /// Answers a window of the terminal output's LINES with their total
    /// (Viewport-Driven-Loading, Decided Q3): the line view asks for the lines
    /// it shows instead of every write. Arguments: `start`, `count` (lines),
    /// and optionally `atRRTicks`, for which the answer names the line of the
    /// current position (`currentLine`, -1 before the first write). `count` 0
    /// answers no lines — the totals and the current line only.
    pub fn load_terminal_lines(&mut self, req: dap::Request, sender: Sender<DapMessage>) -> Result<(), Box<dyn Error>> {
        let arg_usize = |name: &str| {
            req.arguments
                .get(name)
                .and_then(serde_json::Value::as_i64)
                .unwrap_or(0)
                .max(0) as usize
        };
        let start = arg_usize("start");
        let count = arg_usize("count");
        let at_ticks = req.arguments.get("atRRTicks").and_then(serde_json::Value::as_i64);
        // Always ask: a live session's reload drops the cached lines.
        self.ensure_terminal_events_loaded()?;
        if self.cached_terminal_lines.is_none() {
            let events = self.cached_terminal_events.as_deref().unwrap_or(&[]);
            self.cached_terminal_lines = Some(CachedTerminalLines::of(events));
        }
        let Some(cached) = self.cached_terminal_lines.as_ref() else {
            return Err("internal error: cached_terminal_lines is None after population".into());
        };
        let answer = cached.window(start, count, at_ticks);
        self.respond_dap(req, &answer, sender)?;
        Ok(())
    }

    /// Populate the terminal-events cache if it is not already filled.
    ///
    /// When the full event cache (`cached_events`) has already been loaded
    /// (e.g. by a prior `ct/event-load` call), the Write events are
    /// extracted from it. Recreator sessions must ask their worker for the
    /// recorded events: their reader is an empty projection, not the producer.
    /// Other sessions retain the direct reader scan for stdout and stderr.
    ///
    /// A live recreator session's event log grows, so `ensure_events_loaded`
    /// reloads it on every call and drops the terminal caches built from the
    /// previous list; the terminal is then rebuilt from the reloaded one.
    fn ensure_terminal_events_loaded(&mut self) -> Result<(), Box<dyn Error>> {
        if self.trace_kind == TraceKind::Recreator {
            // Use the same events and recorded positions as ct/event-load,
            // including registration in event_db for subsequent event jumps.
            // Do not cache an empty terminal when the worker failed to load.
            // A replayed (not live) recording loads once; later calls are
            // no-ops that keep the cached terminal.
            self.ensure_events_loaded()?;
        }

        if self.cached_terminal_events.is_some() {
            return Ok(());
        }

        let write_events: Vec<ProgramEvent> = if let Some(ref all_events) = self.cached_events {
            // Full cache already populated -- extract Write events from it.
            all_events
                .iter()
                .filter(|e| terminal_output_category(e.kind).is_some())
                .cloned()
                .collect()
        } else {
            // Fast path: scan the db event records for Write events only,
            // skipping the expensive full load_events() pipeline.
            self.reader
                .events()
                .iter()
                .enumerate()
                .filter(|(_, record)| terminal_output_category(record.kind).is_some())
                .map(|(i, record)| program_event_of_record(self.reader.as_ref(), record, i))
                .collect()
        };

        self.cached_terminal_events = Some(write_events);
        Ok(())
    }

    fn send_notification(
        &mut self,
        kind: NotificationKind,
        msg: &str,
        is_operation_status: bool,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let notification = Notification::new(kind, msg, is_operation_status);
        let raw_event = self.dap_client.notification_event(notification)?;
        info!("send notification {:?}", raw_event);
        sender.send(raw_event)?;
        Ok(())
    }

    fn serialize<T: Serialize>(&self, value: &T) -> Result<String, Box<dyn Error>> {
        let res = serde_json::to_string(value)?;
        Ok(res)
    }

    /// The DAP frame for `call_record`. `Err` when the replay's current step
    /// is not one the trace records, which `stackTrace` answers as a named
    /// failure rather than a panic.
    /// The caller's last step before `callee` began: the step that made
    /// the call, or the nearest earlier step of the caller when the
    /// recorder kept steps of unrecorded calls in between.  `None` when
    /// none of the 64 steps before the callee's first step belongs to the
    /// caller.
    fn caller_step_before(&self, callee: &DbCall, caller_key: CallKey) -> Option<StepId> {
        let mut step = callee.step_id.0;
        for _ in 0..64 {
            if step <= 0 {
                return None;
            }
            step -= 1;
            if self.reader.step(StepId(step)).is_some_and(|s| s.call_key == caller_key) {
                return Some(StepId(step));
            }
        }
        None
    }

    pub fn produce_stack_frame(&mut self, call_record: &DbCall) -> Result<dap_types::StackFrame, Box<dyn Error>> {
        // for this simplified scenario:
        // step 1: call 1
        // step 2: call 1
        // step 3: call 2
        // step 4: call 2
        // we were returning the function-entry locations: equivalent of steps [3, 1]
        // now with a workaround, we return the correct current frame(call) step(location), but keep
        //   returning the function-entry locations for upper frames(calls), so with DAP
        //   we can at least return the correct current location
        //   the equivalent of [4, 1]
        // eventually: TODO: return the current upper frame location/steps as well:
        //   the equivalent of [4, 2]
        //   how to do it efficiently is a non-trivial question: maybe by iterating through previous steps,
        //   or a new kind of index?
        let call = self.reader.to_call(call_record, &mut self.expr_loader);
        let Some(current_step) = self.reader.step(self.step_id).copied() else {
            return Err(format!(
                "stackTrace: the current step {} is not one the trace records",
                self.step_id.0
            )
            .into());
        };
        let current_call_key = current_step.call_key;
        // P6.3 — pull the column from the DbStep so the source-map
        // translation can use it.  Falls back to column=1 when the
        // trace was not recorded with column-aware mode (or the
        // canonical reader has not yet exposed the column through the
        // FFI — see P6.4).
        let recorded_column = current_step.column.map(|c| c.0).unwrap_or(1);
        let location = if call_record.key == current_call_key {
            self.reader
                .load_location(self.step_id, call_record.key, &mut self.expr_loader)
        } else {
            call.location
        };
        // P3 — Source Map V3 translation.  When the recorded path has
        // a known sourcemap, translate `(line, column)` back to the
        // original source so DAP consumers see the original file +
        // coordinates instead of the minified bundle.  Falls through
        // to the recorded path when no sourcemap is loaded or the
        // segment is sparse.
        let (frame_path, frame_line, frame_column) =
            self.apply_sourcemap_translation(&location.path, location.line, recorded_column);
        Ok(dap_types::StackFrame {
            id: call_record.key.0,
            name: location.function_name,
            source: Some(dap_types::Source {
                name: Some("".to_string()),
                path: Some(frame_path),
                source_reference: None,
                adapter_data: None,
                checksums: None,
                origin: None,
                presentation_hint: None,
                sources: None,
            }),
            line: if frame_line >= 0 { frame_line } else { 0 },
            column: frame_column,
            end_line: None,
            end_column: None,
            instruction_pointer_reference: None,
            module_id: None,
            presentation_hint: None,
            can_restart: None,
        })
    }

    /// The one frame of a stop that no recorded call encloses: the current
    /// step's location (`stack_trace`'s fallback).
    fn frame_at_current_step(&mut self) -> Result<dap_types::StackFrame, Box<dyn Error>> {
        let location = self.replay.load_location(&mut self.expr_loader)?;
        let recorded_column = self
            .reader
            .step(self.step_id)
            .and_then(|step| step.column.map(|c| c.0))
            .unwrap_or(1);
        let (frame_path, frame_line, frame_column) =
            self.apply_sourcemap_translation(&location.path, location.line, recorded_column);
        Ok(dap_types::StackFrame {
            id: 0,
            name: if location.function_name.is_empty() || location.function_name == "<unknown>" {
                "<top level>".to_string()
            } else {
                location.function_name
            },
            source: Some(dap_types::Source {
                name: Some("".to_string()),
                path: Some(frame_path),
                source_reference: None,
                adapter_data: None,
                checksums: None,
                origin: None,
                presentation_hint: None,
                sources: None,
            }),
            line: if frame_line >= 0 { frame_line } else { 0 },
            column: frame_column,
            end_line: None,
            end_column: None,
            instruction_pointer_reference: None,
            module_id: None,
            presentation_hint: None,
            can_restart: None,
        })
    }

    /// Apply Source Map V3 translation to a recorded `(path, line, column)`.
    ///
    /// Returns the original-source coordinates when a sourcemap is
    /// available; otherwise — when the source looks minified —
    /// falls back to the §P4 auto-format path.  When neither route
    /// fires, returns the inputs unchanged.  This is the single point
    /// where DAP `stackTrace` responses pick up translation — keeping
    /// all callers funnelled through here guarantees the §P3
    /// server-side single-source-of-truth contract.
    fn apply_sourcemap_translation(
        &mut self,
        recorded_path: &str,
        recorded_line: i64,
        recorded_column: i64,
    ) -> (String, i64, i64) {
        if recorded_line <= 0 {
            return (recorded_path.to_string(), recorded_line, recorded_column);
        }
        let line_u32 = recorded_line.max(0) as u32;
        let col_u32 = recorded_column.max(1) as u32;

        // P3 — try the sourcemap path first.  When a sibling `.map` or
        // `//# sourceMappingURL=` is loaded the by_path index serves the
        // translation in O(log n) per segment.
        if !self.sourcemap_cache.is_empty()
            && let Some(t) = self.translate_via_sourcemap_for_path(recorded_path, line_u32, col_u32)
        {
            return (t.path, t.line as i64, t.column as i64);
        }

        // P4 — sourcemap-less fallback.  Lazily auto-format the source
        // on its first translation request and project the recorded
        // position through the synthetic line-only map.  Disabled
        // entirely when `CT_AUTOFORMAT={0,off,false,no}`.
        let cache_dir = self.sourcemap_cache_dir.clone();
        if let Some(t) =
            self.sourcemap_cache
                .translate_via_autoformat(recorded_path, line_u32, col_u32, cache_dir.as_deref())
        {
            return (t.path, t.line as i64, t.column as i64);
        }

        (recorded_path.to_string(), recorded_line, recorded_column)
    }

    /// The DAP threads this trace contributes, as `(thread id, name)` pairs.
    ///
    /// This is the one projection of a trace's process list onto DAP
    /// threads. [`Handler::threads`] answers a single-trace `threads`
    /// request with it, and the session layer
    /// ([`crate::session_handler::SessionHandler::thread_list`]) builds the
    /// session-wide list from every trace's descriptors, so the two surfaces
    /// cannot drift apart.
    ///
    /// For multi-process recordings (fork / exec) the recorded processes are
    /// enumerated through [`ReplaySession::list_processes`] — for an rr trace
    /// that is the worker's `GetProcessInfo` query, i.e. `rr ps` — and every
    /// process becomes one DAP thread. DAP has no first-class "process"
    /// concept, so DAP clients use the thread list as the process selector
    /// for multi-process debugging.
    ///
    /// The process the replay worker is replaying is thread
    /// [`REPLAYED_THREAD_ID`] (1): it is the thread `stopped` events name and
    /// the one `stackTrace` answers for, so clients that hard-code thread 1
    /// keep working. Every other recorded process is thread `pid` — stable
    /// across requests, since pids are unique within a trace and rr preserves
    /// them, and within the session's 24-bit inner id budget for every Linux
    /// pid. [`thread_descriptors_from_processes`] has the full mapping,
    /// including the fallback for a worker that does not mark the replayed
    /// process and the remap of a non-replayed pid 1.
    ///
    /// Traces without process metadata (in-process backends, single-process
    /// recordings, an empty `rr ps`, or a worker error) keep the historical
    /// single thread `(1, "<thread 1>")`.
    pub fn collect_thread_descriptors(&mut self) -> Vec<(u32, String)> {
        let live = self.is_live_recreator_session();
        if !live && let Some(cached) = self.cached_thread_descriptors.as_ref() {
            return cached.clone();
        }
        let result = self.replay.list_processes();
        let cacheable = !live && result.is_ok();
        let descriptors = thread_descriptors_from_processes(result);
        if cacheable {
            self.cached_thread_descriptors = Some(descriptors.clone());
        }
        descriptors
    }

    pub fn threads(&mut self, request: dap::Request, sender: Sender<DapMessage>) -> Result<(), Box<dyn Error>> {
        let threads = self
            .collect_thread_descriptors()
            .into_iter()
            .map(|(id, name)| dap_types::Thread {
                id: i64::from(id),
                name,
            })
            .collect();
        self.respond_dap(request, dap_types::ThreadsResponseBody { threads }, sender)?;
        Ok(())
    }

    /// Answer DAP `stackTrace`.
    ///
    /// Only the replayed process has a stack: the frames are read from the
    /// replay's current position, so they are answered for
    /// [`REPLAYED_THREAD_ID`]. Any other thread — another recorded process of
    /// a multi-process trace, which this replay is not executing — gets an
    /// empty frame list. The request's `threadId` may be a session-composed
    /// id (`session_handler::compose_thread_id`); its inner part names the
    /// thread of this trace.
    pub fn stack_trace(
        &mut self,
        request: dap::Request,
        args: dap_types::StackTraceArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        let (_, inner_thread_id) = crate::session_handler::decompose_thread_id(args.thread_id);
        let stack_frames: Vec<dap_types::StackFrame> = if inner_thread_id == REPLAYED_THREAD_ID {
            // Both the Recreator (out-of-process RR worker) and the
            // Emulator (in-process MCR) backends surface the callstack via
            // the `ReplaySession` trait rather than through a
            // pre-materialised DB, so they share the same DAP-frame
            // synthesis path.
            if self.trace_kind == TraceKind::Recreator || self.trace_kind == TraceKind::Emulator {
                // RR / Emulator traces need a stack frame derived from the current location so VS Code can show the locator arrow.
                let current_location = self.replay.load_location(&mut self.expr_loader)?;
                // P3 — translate current location through the sourcemap cache.
                let (cur_path, cur_line, cur_col) =
                    self.apply_sourcemap_translation(&current_location.path, current_location.line, 1);
                let mut stack_frames: Vec<dap_types::StackFrame> = Vec::new();
                stack_frames.push(dap_types::StackFrame {
                    id: 0,
                    name: current_location.function_name.clone(),
                    source: Some(dap_types::Source {
                        name: Some("".to_string()),
                        path: Some(cur_path.clone()),
                        source_reference: None,
                        adapter_data: None,
                        checksums: None,
                        origin: None,
                        presentation_hint: None,
                        sources: None,
                    }),
                    line: if cur_line >= 0 { cur_line } else { 0 },
                    column: cur_col,
                    end_line: None,
                    end_column: None,
                    instruction_pointer_reference: None,
                    module_id: None,
                    presentation_hint: None,
                    can_restart: None,
                });

                let mut callstack_lines = self.replay.load_callstack()?;
                // DAP frames go innermost first. The MCR emulator's unwinder
                // already answers in that order; the rr worker answers the
                // stack from its root (`main` first), so it is turned round.
                if self.trace_kind == TraceKind::Recreator {
                    callstack_lines.reverse();
                }
                for line in callstack_lines.into_iter() {
                    if line.content.kind != CallLineContentKind::Call {
                        continue;
                    }
                    let location = line.content.call.location;
                    if location.path == current_location.path && location.line == current_location.line {
                        continue;
                    }
                    // P3 — translate caller frame paths through sourcemap.
                    let (frame_path, frame_line, frame_col) =
                        self.apply_sourcemap_translation(&location.path, location.line, 1);
                    let next_id = stack_frames.len() as i64;
                    stack_frames.push(dap_types::StackFrame {
                        id: next_id,
                        name: location.function_name,
                        source: Some(dap_types::Source {
                            name: Some("".to_string()),
                            path: Some(frame_path),
                            source_reference: None,
                            adapter_data: None,
                            checksums: None,
                            origin: None,
                            presentation_hint: None,
                            sources: None,
                        }),
                        line: if frame_line >= 0 { frame_line } else { 0 },
                        column: frame_col,
                        end_line: None,
                        end_column: None,
                        instruction_pointer_reference: None,
                        module_id: None,
                        presentation_hint: None,
                        can_restart: None,
                    });
                }

                stack_frames
            } else {
                let callstack = self.calltrace.load_callstack(self.step_id, &*self.reader);
                let mut frames = Vec::with_capacity(callstack.len());
                for (i, call_record) in callstack.iter().enumerate() {
                    // expanded children count not relevant in raw callstack
                    let mut frame = self.produce_stack_frame(call_record)?;
                    // A caller's frame shows where it is: the line that made
                    // the call below it, not its function-entry line.
                    if i > 0
                        && let Some(step) = self.caller_step_before(&callstack[i - 1], call_record.key)
                    {
                        let location = self.reader.load_location(step, call_record.key, &mut self.expr_loader);
                        let column = self.reader.step(step).and_then(|s| s.column).map(|c| c.0).unwrap_or(1);
                        let (path, line, column) =
                            self.apply_sourcemap_translation(&location.path, location.line, column);
                        if let Some(source) = frame.source.as_mut() {
                            source.path = Some(path);
                        }
                        frame.line = if line >= 0 { line } else { 0 };
                        frame.column = column;
                    }
                    frames.push(frame);
                }
                if frames.is_empty() && self.reader.step(self.step_id).is_some() {
                    // A step outside every recorded call (a Nim `static:`
                    // block's trace, code before a trace's first call): one
                    // frame at the step, so a DAP client still draws the
                    // stop (VS Code shows none for an empty stack).
                    vec![self.frame_at_current_step()?]
                } else {
                    frames
                }
            }
        } else {
            vec![]
        };
        let total_frames = Some(stack_frames.len() as i64);
        self.respond_dap(
            request,
            dap_types::StackTraceResponseBody {
                stack_frames,
                total_frames,
            },
            sender,
        )?;
        Ok(())
    }

    pub fn scopes(
        &mut self,
        request: dap::Request,
        arg: dap_types::ScopesArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        if self.trace_kind == TraceKind::Recreator {
            self.respond_dap(request, dap_types::ScopesResponseBody { scopes: vec![] }, sender)?;
            return Ok(());
        }
        if self.trace_kind == TraceKind::Emulator {
            // The Emulator backend has no materialised call/function
            // table to query — instead we synthesise a single "locals"
            // scope rooted at the replay's current location. The
            // `variables` handler resolves `variables_reference ==
            // frame_id` by calling `replay.load_locals()`, so the value
            // chosen here is opaque (we re-use `frame_id` to mirror the
            // materialised path).
            let location = self.replay.load_location(&mut self.expr_loader)?;
            let scope = dap_types::Scope {
                name: if !location.function_name.is_empty() {
                    location.function_name.clone()
                } else {
                    "locals".to_string()
                },
                presentation_hint: Some("locals".to_string()),
                variables_reference: arg.frame_id,
                named_variables: Some(0),
                indexed_variables: Some(0),
                expensive: false,
                source: None,
                line: if location.line >= 0 {
                    Some(location.line)
                } else {
                    Some(0)
                },
                column: Some(1),
                end_line: None,
                end_column: None,
            };
            self.respond_dap(request, dap_types::ScopesResponseBody { scopes: vec![scope] }, sender)?;
            return Ok(());
        }
        // `frameId` is the client's: one no frame has is refused by name, as
        // DAP answers any request it cannot carry out
        // (<https://microsoft.github.io/debug-adapter-protocol/overview#requests>).
        let Some(call) = self.reader.call(CallKey(arg.frame_id)) else {
            return Err(format!("scopes: no frame has frameId {}", arg.frame_id).into());
        };
        let Some(function) = self.reader.function(call.function_id) else {
            return Err(format!(
                "scopes: frame {} names function {}, which the trace does not record",
                arg.frame_id, call.function_id.0
            )
            .into());
        };
        let scope = dap_types::Scope {
            name: function.name.clone(),
            presentation_hint: Some("locals".to_string()),
            variables_reference: arg.frame_id,
            named_variables: Some(0),
            indexed_variables: Some(0),
            expensive: false,
            source: None,
            line: Some(function.line.0),
            column: Some(1),
            end_line: None,
            end_column: None,
        };
        self.respond_dap(request, dap_types::ScopesResponseBody { scopes: vec![scope] }, sender)?;

        Ok(())
    }

    pub fn to_dap_variable(&self, ct_variable: &Variable) -> dap_types::Variable {
        let dap_value_text = ct_variable.value.text_repr();
        dap::new_dap_variable(&ct_variable.expression, &dap_value_text, 0)
    }

    /// §P5 — apply the user-provided rename list to a recorded binding
    /// name.  Returns `(display_name, original_name)` where:
    ///
    /// * `display_name` is the name the UI should show — the renamed
    ///   form when the resolver produced one, the recorded name
    ///   otherwise.
    /// * `original_name` is the recorded minified name, surfaced so the
    ///   UI can render `array (a)` if the user wants to see both.
    ///
    /// `step_id` provides the position context the resolver uses to
    /// derive a `(file, scope_hint)` pair.  The lookup is best-effort:
    /// when the step has no associated path / call, the resolver only
    /// inspects the global-scope user list and the sourcemap names.
    ///
    /// Back-compat wrapper — derives `(file, line, col)` from the
    /// current `step_id` and delegates to
    /// [`Handler::resolve_variable_name_at`].  Existing callers that
    /// don't have an external `(file, line, col)` triple keep working.
    pub(crate) fn resolve_variable_name(&self, recorded_name: &str) -> (String, String) {
        // Cheap fast-paths: if neither a rename list nor a sourcemap
        // is loaded the resolver always returns `None`, so we avoid
        // the (file, line, col) computation entirely.
        if !self.sourcemap_cache.has_rename_list() && self.sourcemap_cache.is_empty() {
            let original = recorded_name.to_string();
            return (original.clone(), original);
        }
        let (file, line, col) = self.current_step_location();
        self.resolve_variable_name_at(recorded_name, &file, line, col)
    }

    /// §P6.4 — derive `(file, line, col)` from the current `step_id`.
    ///
    /// Returns sensible defaults when the step has no recorded
    /// location: empty `file`, `line = 1`, `col = 1` — these keep the
    /// per-position resolver in P5-compatible "no segment lookup
    /// possible" mode without crashing.  Column defaults to `1` when
    /// the recorder ran without column-aware tracing.
    pub(crate) fn current_step_location(&self) -> (String, u32, u32) {
        self.reader
            .step(self.step_id)
            .map(|s| {
                let file = self.reader.path(s.path_id).map(|p| p.to_string()).unwrap_or_default();
                let line = s.line.0 as u32;
                let col = s.column.map(|c| c.0 as u32).unwrap_or(1);
                (file, line, col)
            })
            .unwrap_or_else(|| (String::new(), 1, 1))
    }

    /// §P6.4 — position-aware variant of
    /// [`Handler::resolve_variable_name`].
    ///
    /// Same precedence rules as the back-compat wrapper, but the
    /// `(file, line, col)` triple is supplied by the caller — typically
    /// derived from the surrounding step's recorded location.  The
    /// position flows into [`SourcemapCache::resolve_name_at_position`]
    /// so the per-segment `name_index` branch can recover the original
    /// identifier name from the sourcemap.
    ///
    /// `file` is the recorded path string; `(line, col)` are 1-indexed
    /// generated coordinates.  Passing `file = ""`, `line = 1`,
    /// `col = 1` keeps the resolver in P5-compatible mode (the
    /// per-position lookup degenerates to a "first segment on the
    /// first line" probe, which matches the back-compat contract).
    pub(crate) fn resolve_variable_name_at(
        &self,
        recorded_name: &str,
        file: &str,
        line: u32,
        col: u32,
    ) -> (String, String) {
        let original = recorded_name.to_string();
        // Cheap fast-paths: if neither a rename list nor a sourcemap
        // is loaded the resolver always returns `None`, so we avoid
        // the scope-hint computation entirely.
        if !self.sourcemap_cache.has_rename_list() && self.sourcemap_cache.is_empty() {
            return (original.clone(), original);
        }
        // Compute the scope hint: prefer function scope (from the
        // surrounding call's function name) and fall back to a block
        // scope keyed by the step's line.
        let step_id = self.step_id;
        let scope_hint = self.reader.step(step_id).map(|s| {
            let block = crate::rename_list::Scope::Block(s.line.0 as u32);
            let call_key = self.reader.call_key_for_step(step_id);
            let fn_scope = call_key
                .and_then(|k| self.reader.call(k))
                .and_then(|call| self.reader.function(call.function_id))
                .map(|func| crate::rename_list::Scope::Function(func.name.clone()));
            (fn_scope, block)
        });

        // Try the narrower scope (function) first, then the broader
        // (block).  `resolve_name_at_position` falls back to the global
        // entries on miss internally.
        if let Some((fn_scope, block_scope)) = scope_hint {
            if let Some(fn_s) = &fn_scope
                && let Some(renamed) =
                    self.sourcemap_cache
                        .resolve_name_at_position(file, line, col, Some(fn_s), recorded_name)
            {
                return (renamed, original);
            }
            if let Some(renamed) =
                self.sourcemap_cache
                    .resolve_name_at_position(file, line, col, Some(&block_scope), recorded_name)
            {
                return (renamed, original);
            }
        }
        if let Some(renamed) = self
            .sourcemap_cache
            .resolve_name_at_position(file, line, col, None, recorded_name)
        {
            return (renamed, original);
        }
        (original.clone(), original)
    }

    pub fn variables(
        &mut self,
        request: dap::Request,
        _arg: dap_types::VariablesArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        if self.trace_kind == TraceKind::Recreator {
            self.respond_dap(request, dap_types::VariablesResponseBody { variables: vec![] }, sender)?;
            return Ok(());
        }
        if self.trace_kind == TraceKind::Emulator {
            // Source locals from the replay session — the emulator
            // projects every named register (and, in future, DWARF-derived
            // locals) as a `VariableWithRecord`. The DAP `variables`
            // request carries an opaque `variables_reference`; we ignore
            // it here because the emulator surfaces a single flat scope
            // per frame.
            let locals_with_records = self.replay.load_locals(task::CtLoadLocalsArguments::default())?;
            // §P6.4 — surrounding step position threaded into the
            // per-position resolver, computed once per frame.
            let (file, line, col) = self.current_step_location();
            let dap_variables: Vec<dap_types::Variable> = locals_with_records
                .iter()
                .map(|l| {
                    let ct_val = to_ct_value(&l.value);
                    // §P5/P6.4 — user rename list + per-position
                    // sourcemap segment lookup at render time.
                    let (display, _original) = self.resolve_variable_name_at(&l.expression, &file, line, col);
                    dap::new_dap_variable(&display, &ct_val.text_repr(), 0)
                })
                .collect();
            self.respond_dap(
                request,
                dap_types::VariablesResponseBody {
                    variables: dap_variables,
                },
                sender,
            )?;
            return Ok(());
        }
        // M22 — prefer the SEEKABLE `values.dat` stream (on-demand, bounded
        // decompression) when the trace ships one; fall back to the materialized
        // table for legacy bundles. Owned vec so the closure below can call other
        // `&self.reader` methods without a borrow conflict.
        let vars_slice = self.reader.variables_at_owned(self.step_id).unwrap_or_default();
        // §P6.4 — surrounding step position threaded into the
        // per-position resolver, computed once per frame.
        let (file, line, col) = self.current_step_location();
        let full_value_locals: Vec<Variable> = vars_slice
            .iter()
            .map(|v| {
                let recorded_name = self
                    .reader
                    .variable_name(v.variable_id)
                    .unwrap_or("<unknown>")
                    .to_string();
                // §P5/P6.4 — user rename list + per-position sourcemap
                // segment lookup at render time.
                let (display, _original) = self.resolve_variable_name_at(&recorded_name, &file, line, col);
                Variable {
                    expression: display,
                    value: self.reader.to_ct_value(&v.value),
                    address: NO_ADDRESS,
                    origin_summary: None,
                }
            })
            .collect();

        let dap_variables = full_value_locals.iter().map(|v| self.to_dap_variable(v)).collect();

        self.respond_dap(
            request,
            dap_types::VariablesResponseBody {
                variables: dap_variables,
            },
            sender,
        )?;

        Ok(())
    }

    pub fn respond_to_disconnect(
        &mut self,
        request: dap::Request,
        _arg: dap_types::DisconnectArguments,
        sender: Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        self.respond_dap(request, dap::DisconnectResponseBody {}, sender)?;

        Ok(())
    }
}

/// `primary`, with the message of each cleanup step that failed after it
/// appended, so that a failure while restoring the session is reported
/// alongside the failure that made the restore necessary instead of hiding
/// it (or being hidden by it).
fn error_with_cleanup_failures<const N: usize>(
    primary: Box<dyn Error>,
    cleanup: [Option<Box<dyn Error>>; N],
) -> Box<dyn Error> {
    let failures: Vec<String> = cleanup.into_iter().flatten().map(|e| e.to_string()).collect();
    if failures.is_empty() {
        primary
    } else {
        format!(
            "{primary}; restoring the breakpoints afterwards also failed: {}",
            failures.join("; ")
        )
        .into()
    }
}

/// The events ordered by tick, each paired with the largest recorded index
/// among the events at or before its tick: `last_event_at_or_before` answers
/// from it by binary search. Recorded order is not guaranteed to be tick
/// order, so the running maximum is what keeps the answer "the LAST event (in
/// recorded order) at or before the tick".
pub fn event_tick_index_of(events: &[ProgramEvent]) -> Vec<(i64, usize)> {
    let mut by_tick: Vec<(i64, usize)> = events
        .iter()
        .enumerate()
        .map(|(i, e)| (e.direct_location_rr_ticks, i))
        .collect();
    by_tick.sort();
    let mut latest = 0usize;
    for (k, entry) in by_tick.iter_mut().enumerate() {
        latest = if k == 0 { entry.1 } else { latest.max(entry.1) };
        entry.1 = latest;
    }
    by_tick
}

/// How many rows of a native recording's call tree are kept
/// ([`Handler::native_call_tree`]); the search counts calls past it.
const NATIVE_CALL_TREE_ROWS: usize = 5000;

/// The call-search pattern that names a native recording's own functions:
/// every function its program's binary declares in one of its own sources,
/// matched as LLDB names them (`main::parse_row` for Rust's
/// `parse_row`, a Nim proc with its parameter list).
///
/// A source (the function's declaring file, else its compile unit) is the
/// program's own when it lies under the recording's working directory, or
/// when it is a Nim module of the program (the generated `@m<module>.nim.c`;
/// the runtime's and the libraries' are `@p…`). The binary and the working directory come from
/// [`native_program_binaries`]. A recording whose binary is gone, or that
/// defines no function of its own, has no call tree to give, and says why.
fn own_function_pattern(trace: &Path) -> Result<String, Box<dyn Error>> {
    let (workdir, binaries) = native_program_binaries(trace)?;
    // The first candidate that parses: the recording's own copy of the
    // binary, else the binary where it was recorded.
    let mut last_error = String::from("no candidate binary");
    let mut defined = None;
    for binary in &binaries {
        match std::fs::read(binary)
            .map_err(|e| e.to_string())
            .and_then(|bytes| crate::dwarf_index::defined_functions(&bytes).map_err(|e| e.to_string()))
        {
            Ok(functions) => {
                defined = Some(functions);
                break;
            }
            Err(e) => last_error = format!("{}: {e}", binary.display()),
        }
    }
    let defined = defined.ok_or_else(|| {
        format!("this native recording keeps no call tree, and its program cannot be read to enumerate its calls ({last_error})")
    })?;
    let program = binaries.first().cloned().unwrap_or_default();
    let own = |unit: &Path| {
        (!workdir.as_os_str().is_empty() && unit.starts_with(&workdir))
            || unit
                .file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.starts_with("@m") && name.ends_with(".nim.c"))
    };
    let mut names: Vec<String> = defined
        .into_iter()
        // Where the function is declared, else its compile unit: a Rust
        // crate's unit also holds the library generics it instantiates.
        .filter(|function| own(function.decl_file.as_deref().unwrap_or(&function.unit)))
        .filter_map(|function| call_search_name(&function.name, &function.unit))
        .collect();
    names.sort();
    names.dedup();
    if names.is_empty() {
        return Err(format!(
            "this native recording keeps no call tree, and its program {} defines no function in its own sources",
            program.display()
        )
        .into());
    }
    Ok(own_function_regex(&names))
}

/// A call the native call search found: its function, the stack depth it
/// was entered at, and its nearest caller of the program's own (`parent` of
/// the search's `Call`), by function and stack depth.
struct NativeHit {
    name: String,
    depth: usize,
    caller: Option<(String, usize)>,
}

/// Each found call's depth in the tree of the program's own calls, in the
/// order they were made.
///
/// The search sees calls start, never return, so a call is put under the
/// latest earlier call of its nearest own caller: the same function entered
/// at the same stack depth. Library frames between them (a Rust iterator's
/// adapters between `main` and the `parse_row` it maps) neither deepen the
/// tree nor make one `parse_row` look like the next one's caller. A call with
/// no own caller is a root.
fn native_call_tree_depths(hits: &[NativeHit]) -> Vec<usize> {
    let mut depths: Vec<usize> = Vec::with_capacity(hits.len());
    for (i, hit) in hits.iter().enumerate() {
        let parent = hit
            .caller
            .as_ref()
            .and_then(|(name, depth)| (0..i).rev().find(|&j| hits[j].depth == *depth && &hits[j].name == name));
        depths.push(parent.map_or(0, |j| depths[j] + 1));
    }
    depths
}

/// The name a call search matches for a function the debug info calls `name`,
/// defined in compile unit `unit`; `None` for a function that is not the
/// program's own code.
///
/// The codetracer Nim fork names a proc by its Itanium-mangled path
/// (`_ZN4main8parseRowE6string`), which LLDB shows demangled
/// (`main::parseRow(string)`): the search matches it by module and name, and
/// only a proc of the module the generated `@m<module>.nim.c` holds is the
/// program's. That unit also holds the runtime's C helpers the module calls
/// (`nimFrame`, `popFrame`, `NimMain`), which are not mangled, and the
/// compiler's lifetime hooks (`=destroy`, mangled `eqdestroy_`); a call of
/// either is no call the program's source makes. Other languages' names are
/// taken as they are, but for a Rust closure's, which no search can stop at.
fn call_search_name(name: &str, unit: &Path) -> Option<String> {
    let nim_module = unit
        .file_name()
        .and_then(|file| file.to_str())
        .and_then(|file| file.strip_prefix("@m"))
        .and_then(|file| file.strip_suffix(".nim.c"));
    let Some(module) = nim_module else {
        // A Rust closure (`{closure#0}`) is named by no symbol LLDB can stop
        // at, so a search never finds it: left in, it would be the nearest
        // "own" caller of the calls it makes, and they would have no parent.
        if name.starts_with('{') {
            return None;
        }
        return Some(
            itanium_path(name)
                .and_then(|path| path.last().cloned())
                .unwrap_or_else(|| name.to_string()),
        );
    };
    let path = itanium_path(name)?;
    let (first, last) = (path.first()?, path.last()?);
    const HOOKS: &[&str] = &["eqdestroy_", "eqcopy_", "eqsink_", "eqwasMoved_", "eqdup_", "eqtrace_"];
    // Qualified by its module, as LLDB shows it: a bare `main` would also
    // name the C `main` the compiler wraps the program in.
    (first == module && path.len() > 1 && !HOOKS.contains(&last.as_str())).then(|| format!("{module}::{last}"))
}

/// The components of an Itanium-mangled nested name (`_ZN4main8parseRowE…` is
/// `["main", "parseRow"]`), or `None` for a name that is not one.
fn itanium_path(name: &str) -> Option<Vec<String>> {
    let mut rest = name.strip_prefix("_ZN")?;
    let mut path = Vec::new();
    while !rest.starts_with('E') {
        let digits = rest.len() - rest.trim_start_matches(|c: char| c.is_ascii_digit()).len();
        let len: usize = rest[..digits].parse().ok()?;
        let component = rest.get(digits..digits + len)?;
        path.push(component.to_string());
        rest = &rest[digits + len..];
    }
    (!path.is_empty()).then_some(path)
}

/// The `.ct` container of a native recording, given the path its replay
/// session was opened with: the container itself, or the recording's `rr/`
/// folder (`resolve_replay_trace_path`), whose container lies beside it.
fn recording_container(trace: &Path) -> Option<PathBuf> {
    if trace.is_file() {
        return Some(trace.to_path_buf());
    }
    if !trace.is_dir() {
        return None;
    }
    let in_dir = |dir: &Path| {
        std::fs::read_dir(dir)
            .ok()?
            .flatten()
            .map(|entry| entry.path())
            .find(|path| path.is_file() && path.extension().is_some_and(|ext| ext == "ct"))
    };
    in_dir(trace).or_else(|| trace.parent().and_then(in_dir))
}

/// A native recording's working directory and the binaries that may be its
/// program, best first: the copy rr keeps in its trace folder
/// (`mmap_copy_*_<name>` / `mmap_pack_*_<name>`), then the program where it
/// was recorded. Both come from the recording's `trace_db_metadata.json`
/// (`program`, `workdir`), or else its `meta.dat`, which names the program's
/// source rather than its binary for a program `ct-native-replay` built.
fn native_program_binaries(trace: &Path) -> Result<(PathBuf, Vec<PathBuf>), Box<dyn Error>> {
    let ct = recording_container(trace).ok_or_else(|| format!("no .ct container at {}", trace.display()))?;
    let dir = ct.parent().map(Path::to_path_buf).unwrap_or_default();
    let (program, workdir) = match std::fs::read_to_string(dir.join("trace_db_metadata.json"))
        .ok()
        .and_then(|text| serde_json::from_str::<serde_json::Value>(&text).ok())
    {
        Some(json) => (
            json["program"].as_str().unwrap_or_default().to_string(),
            json["workdir"].as_str().unwrap_or_default().to_string(),
        ),
        None => {
            let meta = CtfsReader::open(&ct)?.read_file("meta.dat")?;
            let meta = crate::ctfs_trace_reader::meta_dat::parse_meta_dat(&meta)
                .map_err(|e| format!("{}: meta.dat: {e}", ct.display()))?;
            (meta.program, meta.workdir)
        }
    };
    let workdir = PathBuf::from(workdir);
    let recorded = workdir.join(&program);
    let mut binaries = Vec::new();
    if let Some(name) = recorded.file_name().and_then(|name| name.to_str()) {
        let suffix = format!("_{name}");
        let mut copies: Vec<PathBuf> = std::fs::read_dir(dir.join("rr"))
            .into_iter()
            .flatten()
            .flatten()
            .map(|entry| entry.path())
            .filter(|path| {
                path.file_name()
                    .and_then(|file| file.to_str())
                    .is_some_and(|file| file.starts_with("mmap_") && file.ends_with(&suffix))
            })
            .collect();
        copies.sort();
        binaries.extend(copies);
    }
    binaries.push(recorded);
    Ok((workdir, binaries))
}

/// The call-search pattern naming exactly `names`, as LLDB names a function:
/// bare (`mean`), under a path (`main::parse_row`), or with a parameter list
/// (`main::mean(seq[float])`). It starts at a word boundary rather than at
/// `^|::`: the search derives LLDB's function-entry filter from the pattern's
/// literal prefixes (`call_search_name_filter`), and an alternation starting
/// with `^` has none, which would put a breakpoint on every function of every
/// module. A name is not matched inside a longer one (`main` not in
/// `__libc_start_main`).
fn own_function_regex(names: &[String]) -> String {
    let alternatives: Vec<String> = names.iter().map(|name| regex::escape(name)).collect();
    format!("\\b({})(\\(.*\\))?$", alternatives.join("|"))
}

/// Make a native call trace's display depths count from its visible root.
///
/// The native replay worker serves the call stack of the current position,
/// outermost first, and stops at the program's entry point (`main`, a test
/// function), leaving out the runtime and libc frames that call it. Each row's
/// `depth` is still that frame's physical depth, so the pane, which indents a
/// row by its `depth`, drew `main` a dozen and more levels in (codetracer-pm
/// `spec/GUI/Core-Panes/Call-Trace-Pane.md`, "Tree Structure" and "Visual
/// Design": the visible root sits at the tree's base inset).
///
/// Only the row's presentation depth moves. The call's own identity,
/// `content.call.depth` and `content.call.location.callstackDepth`, stays
/// physical: activating the row addresses that frame
/// (`spec/GUI/Layout-And-Navigation/Click-Navigation.md` §2.2).
pub fn indent_from_the_visible_root(call_lines: &mut [CallLine]) {
    let Some(root_depth) = call_lines.iter().map(|line| line.depth).min() else {
        return;
    };
    for line in call_lines.iter_mut() {
        line.depth -= root_depth;
    }
}

/// The last event (in recorded order) at or before `at`, from
/// `event_tick_index_of`'s index; `None` when every event is after it.
pub fn last_event_at_or_before(index: &[(i64, usize)], at: i64) -> Option<usize> {
    let upto = index.partition_point(|&(tick, _)| tick <= at);
    if upto == 0 { None } else { Some(index[upto - 1].1) }
}

// ---------------------------------------------------------------------------
// Value Origin Tracking — small free helpers shared by the eager/placeholder
// summary builders. Kept outside `impl Handler` so they can be reused from
// tests + future MCP/CLI surfaces without going through a Handler instance.
// ---------------------------------------------------------------------------

/// Compress an `OriginChain` into its single-row `OriginSummary` (spec
/// §4.1). `is_placeholder` is the value the caller wants set on the
/// summary; pass `false` for eager surfaces.
pub(crate) fn origin_chain_to_summary(chain: &task::OriginChain, is_placeholder: bool) -> task::OriginSummary {
    task::OriginSummary {
        terminator_kind: chain.terminator.kind.into(),
        terminator_expr: chain.terminator.expression.clone(),
        terminator_function: chain.terminator.function.clone(),
        hop_count: chain.hops.len() as u32,
        confidence: chain.confidence,
        is_placeholder,
        placeholder_token: None,
    }
}

/// M21 — free-standing helper that resolves the per-row eager / placeholder
/// summary for `ct/load-flow` annotations.  Lives outside `impl Handler`
/// so the flow hot loop can hold a borrow of `self.reader` without
/// fighting Rust's mutable-borrow analyser inside the per-row body.
///
/// Returns an eager `OriginSummary` when the metadata decoder covers
/// `(variable_id, step_id)`; otherwise a placeholder so the frontend
/// either renders `[?]` (lazy Mode 3) or fills the summary lazily via
/// `ct/originSummary` (Mode 1 / Mode 2).
pub(crate) fn build_flow_eager_or_placeholder(
    reader: &dyn TraceReader,
    decoder: Option<&crate::origin_metadata_indexer::OriginMetadataDecoder>,
    class: crate::eager_origin_mode::EagerModeClass,
    patterns_fingerprint: &str,
    var_name: &str,
    step_id: StepId,
) -> task::OriginSummary {
    if class.flips_eager()
        && let (Some(var_id), Some(decoder)) = (reader.variable_id_for(var_name), decoder)
    {
        let builder = crate::eager_origin_mode::EagerSummaryBuilder::new(Some(decoder), class);
        if let Some(summary) = builder.lookup_eager(var_id, step_id) {
            return summary;
        }
    }
    let token = crate::origin_query::OriginContinuationToken {
        v: crate::origin_query::OriginContinuationToken::CURRENT_VERSION,
        query_variable: var_name.to_string(),
        query_step_id: step_id.0,
        current_step: step_id.0,
        current_frame: -1,
        current_var_name: var_name.to_string(),
        hops_emitted: 0,
        max_hops: task::DEFAULT_ORIGIN_MAX_HOPS,
        patterns_fingerprint: patterns_fingerprint.to_string(),
        source_digests: Vec::new(),
        issued_at: 0,
        replay_resume: None,
    };
    crate::origin_query::placeholder_summary(token)
}

/// Default fallback summary used when a backend does not (yet) support
/// origin queries — the frontend renders an unobtrusive Unknown badge.
pub(crate) fn placeholder_unknown_summary() -> task::OriginSummary {
    task::OriginSummary {
        terminator_kind: task::TerminatorKindWire::UnknownSource,
        terminator_expr: String::new(),
        terminator_function: None,
        hop_count: 0,
        confidence: 0.0,
        is_placeholder: true,
        placeholder_token: None,
    }
}

/// Locate the `.ct` CTFS container under `trace_dir`.
///
/// `trace_dir` is whatever the dispatcher passed to
/// [`Handler::load_sourcemaps`] / [`Handler::load_source_views`].
/// It can be either:
///
/// * The trace directory itself (the dispatcher hands the parent
///   folder) — we probe `<dir>/trace.ct`, then the first `*.ct` we
///   find in the directory.
/// * A `.ct` file directly (the ct-dap-client test harness passes the
///   file path as the trace folder).
///
/// Returns `None` when nothing matching the CTFS magic is found; the
/// caller treats that as "no srcviews, fall through".
/// The DAP output category of an event that is terminal output: the
/// program's stdout (`Write`) or stderr (`WriteStderr`). Every other kind is
/// not terminal output.
fn terminal_output_category(kind: EventLogKind) -> Option<&'static str> {
    match kind {
        EventLogKind::Write => Some("stdout"),
        EventLogKind::WriteStderr => Some("stderr"),
        _ => None,
    }
}

/// Distinguishes the staging files of concurrent [`publish_bundled_source`]
/// calls within one process; the process id distinguishes processes.
static BUNDLED_SOURCE_STAGING_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Put `content` at `dest` so that a concurrent reader of `dest` sees either
/// the previous complete file or the new complete file, never a truncated one.
///
/// The bundled-sources directory is SHARED: its path is a hash of the
/// container path under `std::env::temp_dir()`, so every session that opens
/// the same `.ct` — two handlers in one process, a GUI and an MCP session,
/// parallel tests over one committed fixture — extracts to the same files.
/// `std::fs::write` truncates before it writes, so a session reading the
/// source while another re-extracts it read an empty file, and the
/// value-origin classifier reported the source unavailable
/// (`origin_gdscript_dap_test` failed about 1 run in 30 with parallel tests).
///
/// A file that already holds exactly `content` is left alone, so the common
/// re-open writes nothing. Otherwise the bytes are staged in a sibling file
/// and moved into place with `rename`, which replaces the destination in one
/// step (POSIX `rename(2)`; `MoveFileExW` with `MOVEFILE_REPLACE_EXISTING` on
/// Windows, per <https://doc.rust-lang.org/std/fs/fn.rename.html>).
fn publish_bundled_source(dest: &Path, content: &[u8]) -> std::io::Result<()> {
    if std::fs::read(dest).is_ok_and(|existing| existing == content) {
        return Ok(());
    }
    let file_name = dest
        .file_name()
        .ok_or_else(|| std::io::Error::other(format!("{} names no file", dest.display())))?;
    let seq = BUNDLED_SOURCE_STAGING_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let mut staging_name = std::ffi::OsString::from(".");
    staging_name.push(file_name);
    staging_name.push(format!(".{}.{seq}.staging", std::process::id()));
    let staging = dest.with_file_name(staging_name);
    let published = std::fs::write(&staging, content).and_then(|()| std::fs::rename(&staging, dest));
    if published.is_err() {
        // Best effort: a staging file left behind is never read (it is not a
        // name the read side derives), but it should not accumulate either.
        let _ = std::fs::remove_file(&staging);
    }
    published
}

fn find_ct_container(trace_dir: &Path) -> Option<std::path::PathBuf> {
    // Direct `.ct` file → use as-is.
    if trace_dir.is_file() {
        return Some(trace_dir.to_path_buf());
    }
    if !trace_dir.is_dir() {
        return None;
    }
    let canonical = trace_dir.join("trace.ct");
    if canonical.is_file() {
        return Some(canonical);
    }
    // Fallback: first `*.ct` in the directory.  Several recorders use
    // the recording id or a free-form name; we accept any single `.ct`
    // file so this helper degrades gracefully across recorders.
    let read_dir = std::fs::read_dir(trace_dir).ok()?;
    for entry in read_dir.flatten() {
        let p = entry.path();
        if p.extension().and_then(|s| s.to_str()) == Some("ct") && p.is_file() {
            return Some(p);
        }
    }
    None
}

/// §P6.2 — materialise a srcviews record onto disk.
///
/// Writes both the formatted content and its V3 sourcemap under
/// `<trace_dir>/sourcemap-translate/`:
///
/// * `<sanitised view_name>` — the formatted source bytes;
/// * `<sanitised view_name>.map` — the V3 JSON.
///
/// Returns the absolute path of the formatted-content sidecar on
/// success, or `None` if any write step failed (the helper logs the
/// failure and the caller falls back to surfacing `view_name` verbatim
/// in the cache entry).
fn materialise_source_view(trace_dir: &Path, view_name: &str, content: &[u8], sourcemap_v3: &[u8]) -> Option<String> {
    let cache_root = trace_dir.join("sourcemap-translate");
    if let Err(e) = std::fs::create_dir_all(&cache_root) {
        warn!("srcviews: failed to create cache dir {}: {e}", cache_root.display());
        return None;
    }

    // Flatten any path-traversal segments in view_name (the recorder
    // may have included `.fmt.<ext>` or even a `./` prefix).
    let safe = sanitize_view_name(view_name);
    let content_path = cache_root.join(&safe);
    let map_path = cache_root.join(format!("{}.map", safe));

    if let Err(e) = std::fs::write(&content_path, content) {
        warn!("srcviews: failed to write content to {}: {e}", content_path.display());
        return None;
    }
    if !sourcemap_v3.is_empty()
        && let Err(e) = std::fs::write(&map_path, sourcemap_v3)
    {
        // Map sidecar is a nice-to-have for diagnosability — log but
        // do not fail the whole materialisation if only the map write
        // fails (the in-memory `SourcemapIndex` already holds the
        // parsed map).
        warn!("srcviews: failed to write map to {}: {e}", map_path.display());
    }
    Some(content_path.display().to_string())
}

/// Strip path-traversal segments from a srcviews `view_name`.
///
/// Keeps printable basename characters intact (so legibility is
/// preserved for the typical `<original>.fmt.<ext>` case) while
/// replacing path separators and control characters.
fn sanitize_view_name(name: &str) -> String {
    let trimmed = std::path::Path::new(name)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(name);
    let cleaned: String = trimmed
        .chars()
        .map(|c| match c {
            '/' | '\\' | ':' => '_',
            c if c.is_ascii_control() => '_',
            c => c,
        })
        .collect();
    if cleaned.is_empty() {
        "source".to_string()
    } else {
        cleaned
    }
}

/// DAP thread id of the process the replay worker is replaying — the thread
/// every `stopped` event names and the only thread `stackTrace` returns
/// frames for. It is also the id of the single thread a trace without process
/// metadata contributes, so clients that hard-code thread 1 keep working.
pub const REPLAYED_THREAD_ID: u32 = 1;

/// Name of the single DAP thread a trace without process metadata
/// contributes; see [`REPLAYED_THREAD_ID`].
pub const SINGLE_PROCESS_THREAD_NAME: &str = "<thread 1>";

/// DAP thread id given to a recorded process whose pid is 1 when it is *not*
/// the replayed process, because id 1 belongs to the replayed one. It is the
/// largest inner thread id a session can carry
/// ([`crate::session_handler::INNER_THREAD_MASK`]); no Linux pid reaches it,
/// since `pid_max` is at most 2^22
/// (<https://man7.org/linux/man-pages/man5/proc_sys_kernel.5.html>), so the
/// remap cannot collide with another recorded pid.
pub const NON_REPLAYED_PID_1_THREAD_ID: u32 = (1 << crate::session_handler::TRACE_SLOT_SHIFT) - 1;

/// Project a trace's process list onto `(DAP thread id, name)` pairs — the
/// pure half of [`Handler::collect_thread_descriptors`].
///
/// - The replayed process — the row the worker marks `replayed`, or, for a
///   worker that marks none, the root process (the first row whose parent is
///   not in the recording) — is thread [`REPLAYED_THREAD_ID`].
/// - Every other recorded process is thread `pid`, except pid 1, which is
///   remapped to [`NON_REPLAYED_PID_1_THREAD_ID`].
/// - Names come from [`process_thread_label`].
/// - A list holding only the synthetic `pid == 0` entry
///   [`ReplaySession::list_processes`] returns without process metadata, an
///   empty list, or a query error yields the single legacy thread
///   `(1, "<thread 1>")`, so a trace never contributes zero threads.
///
/// If a worker marks more than one row, the first is used and the conflict
/// is logged; the reply cannot be trusted to name more than one replayed
/// process, and DAP has a single stopped thread.
pub fn thread_descriptors_from_processes(
    processes: Result<Vec<crate::task::ProcessInfo>, Box<dyn Error>>,
) -> Vec<(u32, String)> {
    let single_process = || vec![(REPLAYED_THREAD_ID, SINGLE_PROCESS_THREAD_NAME.to_string())];
    let processes = match processes {
        Ok(processes) if !processes.is_empty() && processes.iter().any(|info| info.pid != 0) => processes,
        Ok(_) => return single_process(),
        Err(e) => {
            warn!("threads: list_processes failed, falling back to single-thread: {e}");
            return single_process();
        }
    };
    let replayed = replayed_process_index(&processes);
    processes
        .iter()
        .enumerate()
        .map(|(index, info)| {
            let id = if index == replayed {
                REPLAYED_THREAD_ID
            } else if info.pid == REPLAYED_THREAD_ID {
                NON_REPLAYED_PID_1_THREAD_ID
            } else {
                info.pid
            };
            (id, process_thread_label(info, &processes))
        })
        .collect()
}

/// Index of the replayed process in a non-empty process list; see
/// [`thread_descriptors_from_processes`].
fn replayed_process_index(processes: &[crate::task::ProcessInfo]) -> usize {
    let mut marked = processes
        .iter()
        .enumerate()
        .filter(|(_, info)| info.replayed)
        .map(|(index, _)| index);
    if let Some(first) = marked.next() {
        let extra: Vec<u32> = marked.map(|index| processes[index].pid).collect();
        if !extra.is_empty() {
            warn!(
                "threads: the worker marked more than one process as replayed; using pid {} and ignoring {extra:?}",
                processes[first].pid
            );
        }
        return first;
    }
    // A worker that predates the `replayed` field: rr, Delve and the MCR
    // worker all follow the recording's root process unless targeted.
    processes
        .iter()
        .position(|info| !processes.iter().any(|parent| parent.pid == info.ppid))
        .unwrap_or(0)
}

/// Human-readable label for a recorded process's DAP thread.
///
/// - An exec'd or root process: the basename of its executable and its pid,
///   e.g. `m12_orchestrator (pid 4071167)`. `rr ps` records the root as
///   `/full/path/m12_orchestrator` and exec'd children as `m12_child_cpp 10`.
/// - A child forked without `exec`, which `rr ps` records as
///   `(forked without exec)`: the executable of the process it was forked
///   from (followed up through forked ancestors), its pid and its parent's,
///   e.g. `m2_parent (pid 4071216, forked from 4071167)`. When no ancestor
///   with an executable is in the recording, the executable part reads
///   `process`.
pub fn process_thread_label(info: &crate::task::ProcessInfo, processes: &[crate::task::ProcessInfo]) -> String {
    if is_forked_without_exec(info) {
        let executable = forked_process_executable(info, processes).unwrap_or_else(|| "process".to_string());
        return format!("{executable} (pid {}, forked from {})", info.pid, info.ppid);
    }
    match executable_basename(&info.command) {
        Some(executable) => format!("{executable} (pid {})", info.pid),
        None => format!("pid {}", info.pid),
    }
}

/// rr's `ps` spelling of a child that forked without exec'ing.
fn is_forked_without_exec(info: &crate::task::ProcessInfo) -> bool {
    info.command.trim_start().starts_with("(forked")
}

/// The basename of a command line's executable, if it names one.
fn executable_basename(command: &str) -> Option<String> {
    let first = command.split_whitespace().next()?;
    Some(first.rsplit('/').next().unwrap_or(first).to_string())
}

/// The executable a forked-without-exec process runs: that of its nearest
/// ancestor that is not itself a bare fork. The walk is bounded by the list
/// length so a malformed (cyclic) parent chain cannot loop.
fn forked_process_executable(
    info: &crate::task::ProcessInfo,
    processes: &[crate::task::ProcessInfo],
) -> Option<String> {
    let mut current = info;
    for _ in 0..processes.len() {
        let parent = processes.iter().find(|candidate| candidate.pid == current.ppid)?;
        if !is_forked_without_exec(parent) {
            return executable_basename(&parent.command);
        }
        current = parent;
    }
    None
}

/// How often a flow walk reports its progress (`ct/flow-progress`).
const FLOW_PROGRESS_INTERVAL: std::time::Duration = std::time::Duration::from_secs(2);

/// How often a flow walk's heartbeat looks at its worker (`FlowHeartbeat`).
const FLOW_HEARTBEAT_INTERVAL: std::time::Duration = std::time::Duration::from_secs(5);

/// How long a flow walk's heartbeat beats at most: past it, a walk still
/// running is left to the front-end's own patience (`FlowHeartbeat`).
const FLOW_HEARTBEAT_CEILING: std::time::Duration = std::time::Duration::from_secs(600);

/// Sends `ct/flow-progress` on a timer while a flow walk runs and its replay
/// worker is working, with the step count the walk last reported.
///
/// The walk reports as its steps complete (`FlowPreloader::report_progress`),
/// so a step that takes long sends nothing while it runs. On a host at load
/// 130 one rr step outlasted the 30 s GPUI gives an engine that sends nothing,
/// and the window gave up on a flow that was still being walked (the native
/// draft `low-level-code-native-steps-by-instruction`, 2026-11-20).
///
/// A beat is a claim that the engine is working, so it is sent only when it
/// is true: each `every`, the heartbeat looks at the worker's process tree
/// (`WorkerCpuWatch`: the worker, its rr, the processes rr traces) and beats
/// only if it used CPU since the last look. A worker that hangs -- alive and
/// asleep -- gets no beats, and the front-end's clock runs out on it as it
/// should. A walk without a worker gets none either (its own reports are all
/// there is), and none is sent after `ceiling`. The heartbeat runs on its own
/// thread until it is dropped.
pub struct FlowHeartbeat {
    steps_walked: std::sync::Arc<std::sync::atomic::AtomicI64>,
    stop: Option<std::sync::mpsc::Sender<()>>,
    #[cfg(not(target_arch = "wasm32"))]
    thread: Option<std::thread::JoinHandle<()>>,
}

impl FlowHeartbeat {
    /// Look at the worker every `every`, and send `ct/flow-progress` on
    /// `sender` when it worked, for at most `ceiling`.
    pub fn start(
        sender: Sender<DapMessage>,
        every: std::time::Duration,
        ceiling: std::time::Duration,
        watch: Option<crate::recreator_session::WorkerCpuWatch>,
    ) -> FlowHeartbeat {
        let steps_walked = std::sync::Arc::new(std::sync::atomic::AtomicI64::new(0));
        let (stop, stopped) = std::sync::mpsc::channel::<()>();
        #[cfg(not(target_arch = "wasm32"))]
        {
            let thread = watch.and_then(|mut watch| {
                let walked = steps_walked.clone();
                let started_ms = crate::wall_clock::monotonic_ms();
                let ceiling_ms = u64::try_from(ceiling.as_millis()).unwrap_or(u64::MAX);
                // The first look has nothing to compare with.
                let _ = watch.advanced();
                std::thread::Builder::new()
                    .name("flow-heartbeat".to_string())
                    .spawn(move || {
                        while let Err(std::sync::mpsc::RecvTimeoutError::Timeout) = stopped.recv_timeout(every) {
                            let elapsed_ms = crate::wall_clock::monotonic_ms().saturating_sub(started_ms);
                            if elapsed_ms > ceiling_ms {
                                break;
                            }
                            if !watch.advanced() {
                                continue;
                            }
                            let progress = crate::flow_preloader::FlowProgress {
                                steps_walked: walked.load(std::sync::atomic::Ordering::Relaxed),
                                elapsed_ms,
                            };
                            if sender.send(flow_progress_event(progress)).is_err() {
                                break;
                            }
                        }
                    })
                    .ok()
            });
            FlowHeartbeat {
                steps_walked,
                stop: Some(stop),
                thread,
            }
        }
        #[cfg(target_arch = "wasm32")]
        {
            // No threads here; the walk's own reports are all there is.
            let _ = (sender, every, ceiling, watch, stopped);
            FlowHeartbeat {
                steps_walked,
                stop: Some(stop),
            }
        }
    }

    /// Where the walk records how many steps it has visited.
    pub fn steps_walked(&self) -> std::sync::Arc<std::sync::atomic::AtomicI64> {
        self.steps_walked.clone()
    }
}

impl Drop for FlowHeartbeat {
    fn drop(&mut self) {
        // Dropping the sender ends the thread's wait at once.
        self.stop.take();
        #[cfg(not(target_arch = "wasm32"))]
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

/// The `ct/flow-progress` event: a flow walk is under way and has visited
/// `stepsWalked` steps in `elapsedMs`. Its `seq` is set by the sending thread.
pub fn flow_progress_event(progress: crate::flow_preloader::FlowProgress) -> DapMessage {
    DapMessage::Event(dap::Event {
        base: dap::ProtocolMessage {
            seq: 0,
            type_: "event".to_string(),
        },
        event: "ct/flow-progress".to_string(),
        body: serde_json::to_value(progress).unwrap_or_default(),
    })
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
#[allow(clippy::expect_used)]
#[allow(clippy::panic)]
mod tests {
    use std::env;
    use std::path::{Path, PathBuf};
    use std::sync::mpsc;

    use super::*;
    // use crate::event_db;
    use crate::ctfs_trace_reader::CTFSTraceReader;
    use crate::task;
    use crate::task::{GlobalCallLineIndex, gen_task_id};
    use crate::trace_processor::TraceProcessor;
    use clap::error::Result;
    // use event_db::{IndexInSingleTable, SingleTableId};
    // use futures::stream::Iter;
    use codetracer_trace_types::{
        CallRecord, FieldTypeRecord, FullValueRecord, FunctionId, FunctionRecord, NONE_VALUE, StepId, StepRecord,
        TraceLowLevelEvent, TraceMetadata, TypeId, TypeKind, TypeRecord, TypeSpecificInfo, ValueRecord, VariableId,
    };
    use codetracer_trace_writer::non_streaming_trace_writer::NonStreamingTraceWriter;
    use codetracer_trace_writer::trace_writer::TraceWriter;

    use task::{TaskKind, TraceSession, Tracepoint, TracepointMode};

    /// A native call stack whose callers above `main` were left out: the rows'
    /// display depths count from `main`, and each call keeps its physical
    /// depth. An empty stack is left alone.
    #[test]
    fn native_callstack_rows_indent_from_the_visible_root() {
        let frame = |name: &str, depth: usize| {
            let mut call = Call {
                raw_name: name.to_string(),
                depth,
                ..Call::default()
            };
            call.location.callstack_depth = depth;
            CallLine::call(call, false, 1, depth)
        };
        let mut lines = vec![frame("main", 17), frame("accumulate", 18), frame("add", 19)];
        indent_from_the_visible_root(&mut lines);
        let shape: Vec<(&str, usize, usize, usize)> = lines
            .iter()
            .map(|line| {
                let call = &line.content.call;
                (
                    call.raw_name.as_str(),
                    line.depth,
                    call.depth,
                    call.location.callstack_depth,
                )
            })
            .collect();
        assert_eq!(
            shape,
            vec![("main", 0, 17, 17), ("accumulate", 1, 18, 18), ("add", 2, 19, 19)]
        );

        let mut empty: Vec<CallLine> = vec![];
        indent_from_the_visible_root(&mut empty);
        assert!(empty.is_empty());
    }

    /// The `(name, index)` that names a recreator session's worker socket.
    fn worker_identity_of(replay: &mut Box<dyn ReplaySession>) -> (String, usize) {
        let session = replay
            .as_any_mut()
            .downcast_ref::<RecreatorReplaySession>()
            .expect("a recreator handler's replay is a RecreatorReplaySession");
        let (name, index) = session.worker_identity();
        (name.to_string(), index)
    }

    /// Re-extracting a bundled source while another session reads it must
    /// never expose a partial file: the bundled-sources directory is shared by
    /// every session over one container. Writers alternate two different
    /// contents so every publish really replaces the file (an identical
    /// content is skipped), and a reader checks each read is one of the two in
    /// full. With `std::fs::write` in place of `publish_bundled_source` the
    /// readers see the truncated, empty file.
    #[test]
    fn publishing_a_bundled_source_never_exposes_a_partial_file() {
        let dir = env::temp_dir().join(format!("ct-publish-bundled-source-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let dest = dir.join("gf_values.gd");
        let a = vec![b'a'; 64 * 1024];
        let b = vec![b'b'; 48 * 1024];
        publish_bundled_source(&dest, &a).unwrap();

        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let writers: Vec<_> = (0..2)
            .map(|w| {
                let (dest, a, b, stop) = (dest.clone(), a.clone(), b.clone(), stop.clone());
                std::thread::spawn(move || {
                    let mut i = w;
                    while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                        publish_bundled_source(&dest, if i % 2 == 0 { &b } else { &a }).unwrap();
                        i += 1;
                    }
                })
            })
            .collect();
        let mut partial = 0usize;
        for _ in 0..2000 {
            let seen = std::fs::read(&dest).unwrap();
            if seen != a && seen != b {
                partial += 1;
            }
        }
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        for w in writers {
            w.join().unwrap();
        }
        let leftovers: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .filter(|n| n != "gf_values.gd")
            .collect();
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!(partial, 0, "a reader saw a partially written bundled source");
        assert!(leftovers.is_empty(), "staging files were left behind: {leftovers:?}");
    }

    /// The `flow` task thread's handler names its own replay `flow`, the name
    /// every `ct/load-flow` worker carries. Before indices were reserved
    /// process-wide, both took index 0 and two workers bound one socket; the
    /// first flow of every rr trace then waited out the replay-query timeout.
    /// Every worker identity a handler creates — its own replay and each flow
    /// replay — must be distinct.
    #[test]
    fn flow_workers_never_reuse_the_handlers_own_worker_identity() {
        let mut handler = Handler::new(
            TraceKind::Recreator,
            RecreatorArgs {
                name: "flow".to_string(),
                ..RecreatorArgs::default()
            },
            Box::new(Db::new(&PathBuf::from(""))),
        );
        let mut identities = vec![worker_identity_of(&mut handler.replay)];
        for _ in 0..3 {
            let mut flow_replay = handler.new_flow_replay("ct/load-flow").expect("flow replay");
            identities.push(worker_identity_of(&mut flow_replay));
        }
        let mut distinct = identities.clone();
        distinct.sort();
        distinct.dedup();
        assert_eq!(
            distinct.len(),
            identities.len(),
            "duplicate replay worker identities: {identities:?}"
        );
        assert!(identities.iter().all(|(name, _)| name == "flow"));
    }

    /// The start geid a launch opens at: unset and blank mean none; an
    /// unsigned integer is the geid; anything else is refused with a message naming the
    /// variable and the value it was given.
    #[test]
    fn start_geid_is_an_unsigned_integer_or_absent() {
        assert_eq!(start_geid_from(None), Ok(None));
        assert_eq!(start_geid_from(Some("")), Ok(None));
        assert_eq!(start_geid_from(Some("  ")), Ok(None));
        assert_eq!(start_geid_from(Some("4990")), Ok(Some(4990)));
        assert_eq!(start_geid_from(Some(" 4990\n")), Ok(Some(4990)));
        // 0 is well formed; whether it is a position is the replay's answer.
        assert_eq!(start_geid_from(Some("0")), Ok(Some(0)));
        for bad in ["-3", "49x", "1e3", "18446744073709551616"] {
            let refusal = start_geid_from(Some(bad)).expect_err(bad);
            assert!(
                refusal.contains(START_GEID_ENV) && refusal.contains(&format!("{bad:?}")),
                "the refusal names the variable and the value: {refusal}"
            );
        }
    }

    /// Terminal output is the program's stdout and stderr, each under its
    /// own DAP output category; no other kind is terminal output.
    #[test]
    fn terminal_output_is_stdout_and_stderr_only() {
        for kind in EventLogKind::ALL {
            let expected = match kind {
                EventLogKind::Write => Some("stdout"),
                EventLogKind::WriteStderr => Some("stderr"),
                _ => None,
            };
            assert_eq!(terminal_output_category(kind), expected, "{}", kind.name());
        }
    }

    #[test]
    fn test_struct_handling() {
        let db = setup_db();
        let handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        let value = handler.reader.to_ct_value(&ValueRecord::Struct {
            field_values: vec![],
            type_id: TypeId(1),
        });
        assert_eq!(value.typ.labels, ["a".to_string()]);
    }
    #[test]
    fn test_handler_new() {
        // Arrange: Create a Db instance and an mpsc channel
        let db = setup_db();

        // Act: Create a new Handler instance
        let handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));

        // Assert: Check that the Handler instance is correctly initialized
        assert_eq!(handler.step_id, StepId(0));
        assert!(!handler.breakpoints.is_empty());
    }

    /// Issue one DAP `source` request against `handler` and return the single
    /// response it produced.
    ///
    /// A helper rather than four copies of the same twenty lines, and a
    /// function rather than a macro because it asserts nothing: every
    /// assertion stays in the test that owns it.
    fn request_source(
        handler: &mut Handler,
        seq: i64,
        path: &str,
        allow_working_tree: Option<bool>,
    ) -> Result<dap::Response, Box<dyn Error>> {
        let (sender, receiver) = mpsc::channel();
        handler.source(
            dap::Request {
                base: dap::ProtocolMessage {
                    seq,
                    type_: "request".to_string(),
                },
                command: "source".to_string(),
                arguments: serde_json::Value::Null,
            },
            crate::dap_ext::SourceArgumentsExt {
                dap: dap_types::SourceArguments {
                    source: Some(dap_types::Source {
                        path: Some(path.to_string()),
                        ..Default::default()
                    }),
                    source_reference: 0,
                },
                allow_working_tree,
            },
            sender,
        )?;
        match receiver.recv()? {
            DapMessage::Response(response) => {
                assert_eq!(response.command, "source");
                Ok(response)
            }
            other => panic!("expected a response, got {other:?}"),
        }
    }

    /// A `Handler` over `setup_db`, with `trace_folder` pointed at a scratch
    /// directory that the caller owns and removes.
    fn handler_over_trace_folder(root: &Path) -> Handler {
        let db = setup_db();
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        handler.set_trace_folder(root);
        handler
    }

    /// CTUI-4 — the DAP `source` arm serves the RECORDING's copy and names the
    /// revision it served.
    ///
    /// Two properties, and the second is the one that matters:
    ///
    ///   1. the trace folder's `files/` payload is preferred over the working
    ///      tree, so a replay host that happens to hold a DIFFERENT build of
    ///      the same path does not silently win. Asserted by writing a payload
    ///      whose text exists nowhere else and by naming a recorded path that
    ///      does not exist on any machine;
    ///   2. the response carries `sourceGeneration`. Without it a client cannot
    ///      distinguish "the revision you asked for" from "the only revision I
    ///      have", and `sdk/source_provider.nim`'s generation refusal — the
    ///      thing that stops a pane rendering the wrong build — has nothing to
    ///      compare against.
    #[test]
    fn source_serves_the_trace_payload_and_names_its_generation() -> Result<(), Box<dyn Error>> {
        let root = env::temp_dir().join(format!("ctui4-source-handler-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        // An absolute recorded path that exists on no machine, so the only way
        // this can succeed is through the payload written below.
        let recorded = "/opt/ctui4/engine/only_in_the_payload.src";
        let payload = root.join("files").join(recorded.trim_start_matches('/'));
        std::fs::create_dir_all(payload.parent().expect("payload has a parent"))?;
        std::fs::write(&payload, "first\nsecond\nthird\n")?;
        let mut handler = handler_over_trace_folder(&root);

        let response = request_source(&mut handler, 1, recorded, None)?;
        assert!(response.success);
        let body: crate::dap_ext::SourceResponseBodyExt = serde_json::from_value(response.body)?;
        assert_eq!(body.dap.content, "first\nsecond\nthird\n");
        assert_eq!(body.source_generation, Some(RECORDED_SOURCE_GENERATION));
        assert_eq!(body.source_origin, Some(crate::dap_ext::SourceOriginKind::Payload));

        // A path with no payload and no file on disk is REFUSED, never answered
        // `content: ""` — an empty string is indistinguishable from an empty
        // file and would render as a blank source pane. The refusal names
        // itself in the body so a client can tell it from an engine that cannot
        // answer `source` at all.
        let response = request_source(&mut handler, 2, "/opt/ctui4/engine/never_recorded.src", None)?;
        assert!(!response.success);
        assert_eq!(
            response.body.get("sourceOrigin").and_then(|v| v.as_str()),
            Some("unavailable")
        );
        assert!(response.body.get("content").is_none());

        let _ = std::fs::remove_dir_all(&root);
        Ok(())
    }

    /// CTUI-4 — the payload wins over the working tree in BOTH layouts this
    /// workspace produces, and the response says so.
    ///
    /// This is the marker experiment, made deterministic. The reviewer's
    /// version of it prepended a marker to a fixture's `files/` payload and
    /// asked whether the marker came back; that cannot distinguish "the payload
    /// was read" from "the working tree happened to hold identical bytes",
    /// which is exactly how the defect it found stayed invisible on
    /// `noir_space_ship` (the working-tree copy and the recorded copy of
    /// `src/main.nr` are byte-identical today). So here BOTH copies exist and
    /// they DIFFER: the payload carries a marker, the file at the recorded
    /// absolute path carries a different one, and the test can only pass by
    /// reading the payload.
    ///
    /// Two layouts, because the workspace has two and the second is the one
    /// that regressed:
    ///
    ///   * `calc`-style — `files/<absolute path with its root stripped>`, which
    ///     is exactly [`crate::expr_loader::bundled_source_path`]'s answer;
    ///   * `noir_space_ship`-style — `files/<project-relative path>`, which it
    ///     is NOT. Before [`crate::expr_loader::resolve_bundled_source`] existed
    ///     this arm fell through to the working tree and reported the fall-through
    ///     as an ordinary success.
    #[test]
    fn source_prefers_the_recordings_copy_in_both_payload_layouts() -> Result<(), Box<dyn Error>> {
        let root = env::temp_dir().join(format!("ctui4-source-layouts-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);

        // The replay host's working tree: real files at the recorded absolute
        // paths, holding a DIFFERENT build from the one that was recorded.
        let worktree = root.join("worktree");
        let noir_recorded = worktree.join("noir_space_ship").join("src").join("main.nr");
        let calc_recorded = worktree.join("calc").join("main.py");
        std::fs::create_dir_all(noir_recorded.parent().expect("has a parent"))?;
        std::fs::create_dir_all(calc_recorded.parent().expect("has a parent"))?;
        std::fs::write(&noir_recorded, "WORKING-TREE-NOIR\nmod shield;\n")?;
        std::fs::write(&calc_recorded, "WORKING-TREE-CALC\nprint(1)\n")?;

        // The recording's copies, one per layout.
        let noir_payload = root.join("files").join("src").join("main.nr");
        std::fs::create_dir_all(noir_payload.parent().expect("has a parent"))?;
        std::fs::write(&noir_payload, "PAYLOAD-NOIR\nmod shield;\n")?;
        let calc_payload = crate::expr_loader::bundled_source_path(&root.join("files"), &calc_recorded, 0);
        std::fs::create_dir_all(calc_payload.parent().expect("has a parent"))?;
        std::fs::write(&calc_payload, "PAYLOAD-CALC\nprint(1)\n")?;

        let mut handler = handler_over_trace_folder(&root);

        // The project-relative layout — the regression this test exists for.
        let response = request_source(&mut handler, 1, &noir_recorded.to_string_lossy(), None)?;
        assert!(response.success);
        let body: crate::dap_ext::SourceResponseBodyExt = serde_json::from_value(response.body)?;
        assert_eq!(body.dap.content, "PAYLOAD-NOIR\nmod shield;\n");
        assert!(!body.dap.content.contains("WORKING-TREE-NOIR"));
        assert_eq!(body.source_origin, Some(crate::dap_ext::SourceOriginKind::Payload));

        // The positive control: the layout the exact mapping already hit.
        let response = request_source(&mut handler, 2, &calc_recorded.to_string_lossy(), None)?;
        assert!(response.success);
        let body: crate::dap_ext::SourceResponseBodyExt = serde_json::from_value(response.body)?;
        assert_eq!(body.dap.content, "PAYLOAD-CALC\nprint(1)\n");
        assert!(!body.dap.content.contains("WORKING-TREE-CALC"));
        assert_eq!(body.source_origin, Some(crate::dap_ext::SourceOriginKind::Payload));

        let _ = std::fs::remove_dir_all(&root);
        Ok(())
    }

    /// CTUI-4 — a working-tree read is LABELLED as one, and a client can
    /// decline it.
    ///
    /// This is the reviewer's demonstration 3 as a regression test: a
    /// `noir_space_ship` session answered `success: true` for
    /// `test-programs/calc/main.py`, a file that is in no way part of that
    /// recording, and said nothing to distinguish that from serving the
    /// recording's own source. Both halves are asserted:
    ///
    ///   * with the default (`allowWorkingTree` absent) the read still happens —
    ///     the desktop has always worked that way — but the response carries
    ///     `sourceOrigin: "working-tree"`, which is what lets the client render
    ///     it as unverified instead of verified;
    ///   * with `allowWorkingTree: false` the path is REFUSED, with
    ///     `sourceOrigin: "unavailable"`, so a client that must not show
    ///     unverifiable text gets the same answer the CTFS provider gives for
    ///     the same question.
    #[test]
    fn source_labels_a_working_tree_read_and_can_refuse_it() -> Result<(), Box<dyn Error>> {
        let root = env::temp_dir().join(format!("ctui4-source-worktree-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);

        // A payload that carries ONE file, so the trace is a real recording
        // with real bundled sources and the foreign path below is genuinely
        // "not part of this recording" rather than "this trace has nothing".
        let recorded = root.join("worktree").join("recorded.src");
        std::fs::create_dir_all(recorded.parent().expect("has a parent"))?;
        std::fs::write(&recorded, "recorded\n")?;
        let payload = crate::expr_loader::bundled_source_path(&root.join("files"), &recorded, 0);
        std::fs::create_dir_all(payload.parent().expect("has a parent"))?;
        std::fs::write(&payload, "recorded\n")?;

        // The foreign file: on this machine, in no recording.
        let foreign = root.join("worktree").join("belongs_to_no_recording.py");
        std::fs::write(&foreign, "print('not part of this trace')\n")?;

        let mut handler = handler_over_trace_folder(&root);

        let response = request_source(&mut handler, 1, &foreign.to_string_lossy(), None)?;
        assert!(response.success);
        let body: crate::dap_ext::SourceResponseBodyExt = serde_json::from_value(response.body)?;
        assert_eq!(body.dap.content, "print('not part of this trace')\n");
        assert_eq!(
            body.source_origin,
            Some(crate::dap_ext::SourceOriginKind::WorkingTree),
            "a read of the replay host's disk must never be reported as the recording's copy"
        );

        let response = request_source(&mut handler, 2, &foreign.to_string_lossy(), Some(false))?;
        assert!(!response.success);
        assert_eq!(
            response.body.get("sourceOrigin").and_then(|v| v.as_str()),
            Some("unavailable")
        );

        // Control: declining the working tree does NOT cost the recording's own
        // file. Without this, the assertion above would also pass if
        // `allowWorkingTree: false` simply broke `source` outright.
        let response = request_source(&mut handler, 3, &recorded.to_string_lossy(), Some(false))?;
        assert!(response.success);
        let body: crate::dap_ext::SourceResponseBodyExt = serde_json::from_value(response.body)?;
        assert_eq!(body.dap.content, "recorded\n");
        assert_eq!(body.source_origin, Some(crate::dap_ext::SourceOriginKind::Payload));

        let _ = std::fs::remove_dir_all(&root);
        Ok(())
    }

    /// A session launched with host reads off (`hostSourceReads: false`)
    /// never reads the working tree, whatever `allowWorkingTree` the request
    /// carries, and its refusal says why; the recording's own copy is still
    /// served, and a symlink planted in the payload is not followed.
    #[test]
    #[cfg(unix)]
    fn source_never_reads_the_working_tree_in_a_session_without_host_reads() -> Result<(), Box<dyn Error>> {
        let root = env::temp_dir().join(format!("hsr-source-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let recorded = root.join("worktree").join("recorded.src");
        std::fs::create_dir_all(recorded.parent().expect("has a parent"))?;
        std::fs::write(&recorded, "host copy\n")?;
        let payload = crate::expr_loader::bundled_source_path(&root.join("files"), &recorded, 0);
        std::fs::create_dir_all(payload.parent().expect("has a parent"))?;
        std::fs::write(&payload, "recorded\n")?;
        let foreign = root.join("worktree").join("listed_host_file.py");
        std::fs::write(&foreign, "print('host only')\n")?;
        // A payload entry that is a symlink to the host file.
        let planted = crate::expr_loader::bundled_source_path(&root.join("files"), &root.join("planted.py"), 0);
        std::os::unix::fs::symlink(&foreign, &planted)?;

        let reader: Arc<dyn TraceReader> = Arc::new(InMemoryTraceReader::new(setup_db()));
        let mut handler = Handler::construct_with_reader_and_source_access(
            TraceKind::Materialized,
            RecreatorArgs::default(),
            reader,
            false,
            SourceAccess {
                host_reads: crate::source_access::HostSourceReads::Refused,
                ..SourceAccess::default()
            },
        );
        handler.set_trace_folder(&root);

        for (seq, allow) in [(1, None), (2, Some(true)), (3, Some(false))] {
            let response = request_source(&mut handler, seq, &foreign.to_string_lossy(), allow)?;
            assert!(
                !response.success,
                "allowWorkingTree {allow:?} read the host: {response:?}"
            );
            assert!(
                response
                    .message
                    .as_deref()
                    .unwrap_or_default()
                    .contains("host source reads are off"),
                "the refusal does not say why: {response:?}"
            );
        }
        let response = request_source(&mut handler, 4, &root.join("planted.py").to_string_lossy(), Some(true))?;
        assert!(!response.success, "a symlink in the payload was followed: {response:?}");

        let response = request_source(&mut handler, 5, &recorded.to_string_lossy(), None)?;
        assert!(response.success);
        let body: crate::dap_ext::SourceResponseBodyExt = serde_json::from_value(response.body)?;
        assert_eq!(body.dap.content, "recorded\n");
        assert_eq!(body.source_origin, Some(crate::dap_ext::SourceOriginKind::Payload));

        let _ = std::fs::remove_dir_all(&root);
        Ok(())
    }

    /// With host reads off, resolving a requested path to the recording's
    /// path ids never resolves anything on this host: an absolute recorded
    /// path that is a symlink to the requested file is matched (stage 5,
    /// reverse canonicalization) only when host reads are on.
    #[test]
    #[cfg(unix)]
    fn path_matching_does_not_resolve_host_paths_without_host_reads() -> Result<(), Box<dyn Error>> {
        let root = env::temp_dir().join(format!("hsr-paths-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("real"))?;
        let real = root.join("real").join("module.py");
        std::fs::write(&real, "x = 1\n")?;
        let link = root.join("link.py");
        std::os::unix::fs::symlink(&real, &link)?;

        let trace = vec![
            TraceLowLevelEvent::Path(link.clone()),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "<top-level>".to_string(),
            }),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(1),
            }),
        ];
        let mut db = Db::new(&root.join("workdir"));
        TraceProcessor::new(&mut db).postprocess(&trace)?;
        let reader = InMemoryTraceReader::new(db);
        let requested = real.to_string_lossy().to_string();
        assert_eq!(
            reader.fuzzy_path_ids_for_under(&requested, crate::source_access::HostSourceReads::Allowed),
            vec![PathId(0)],
            "the control: with host reads the symlinked recorded path is matched"
        );
        assert!(
            reader
                .fuzzy_path_ids_for_under(&requested, crate::source_access::HostSourceReads::Refused)
                .is_empty(),
            "without host reads a host symlink was resolved to match a path"
        );
        let _ = std::fs::remove_dir_all(&root);
        Ok(())
    }

    /// With host reads on, a client may name a host file by ANY spelling that
    /// resolves to it (CodeTracer-MCP-Server.md §2.5): reverse
    /// canonicalization (stage 5) compares the canonical spellings of BOTH
    /// the recorded path and the requested one. Here the recorded path is a
    /// file symlink `link.py -> realdir/module.py` and the client asks for
    /// `aliasdir/module.py` through a directory symlink `aliasdir -> realdir`,
    /// so neither side is canonical and only resolving both makes them meet.
    ///
    /// The fixture root is canonicalized first, so the only non-canonical
    /// components are the ones this test plants: the property fails on every
    /// host, not only where the temp dir itself sits behind a symlink (macOS
    /// `/var -> /private/var`). The filenames differ (`link.py` vs
    /// `module.py`), so the filename-only stage cannot match trivially. With
    /// host reads off nothing is resolved, so the same request yields nothing.
    #[test]
    #[cfg(unix)]
    fn path_matching_canonicalizes_a_non_canonical_requested_path_under_host_reads() -> Result<(), Box<dyn Error>> {
        let root = std::fs::canonicalize(env::temp_dir())?.join(format!(
            "hsr-noncanonical-request-{}-path_matching_canonicalizes",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("realdir"))?;
        let real = root.join("realdir").join("module.py");
        std::fs::write(&real, "x = 1\n")?;
        std::os::unix::fs::symlink(root.join("realdir"), root.join("aliasdir"))?;
        let link = root.join("link.py");
        std::os::unix::fs::symlink(&real, &link)?;

        let trace = vec![
            TraceLowLevelEvent::Path(link.clone()),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "<top-level>".to_string(),
            }),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(1),
            }),
        ];
        let mut db = Db::new(&root.join("workdir"));
        TraceProcessor::new(&mut db).postprocess(&trace)?;
        let reader = InMemoryTraceReader::new(db);
        let requested = root.join("aliasdir").join("module.py").to_string_lossy().to_string();
        let allowed = reader.fuzzy_path_ids_for_under(&requested, crate::source_access::HostSourceReads::Allowed);
        let refused = reader.fuzzy_path_ids_for_under(&requested, crate::source_access::HostSourceReads::Refused);
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(
            allowed,
            vec![PathId(0)],
            "with host reads a non-canonical spelling of the recorded symlink's target is matched"
        );
        assert!(
            refused.is_empty(),
            "without host reads a host symlink was resolved to match a path"
        );
        Ok(())
    }

    /// The requested side of the same rule: with host reads off, the path a
    /// client asks for is never resolved on this host either (stage 4,
    /// canonicalizing the request, is a host stat — Threat-Model C-MCP-12).
    /// The recorded path is canonical and the client asks through a file
    /// symlink `alias.py -> realdir/module.py`, so only resolving the request
    /// matches it; the filenames differ, so the filename-only stage cannot.
    /// The control is the host-reads-on half.
    #[test]
    #[cfg(unix)]
    fn path_matching_does_not_resolve_the_requested_path_without_host_reads() -> Result<(), Box<dyn Error>> {
        let root = std::fs::canonicalize(env::temp_dir())?.join(format!(
            "hsr-request-not-resolved-{}-path_matching_does_not_resolve_the_requested",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("realdir"))?;
        let real = root.join("realdir").join("module.py");
        std::fs::write(&real, "x = 1\n")?;
        let alias = root.join("alias.py");
        std::os::unix::fs::symlink(&real, &alias)?;

        let trace = vec![
            TraceLowLevelEvent::Path(real.clone()),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "<top-level>".to_string(),
            }),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(1),
            }),
        ];
        let mut db = Db::new(&root.join("workdir"));
        TraceProcessor::new(&mut db).postprocess(&trace)?;
        let reader = InMemoryTraceReader::new(db);
        let requested = alias.to_string_lossy().to_string();
        let allowed = reader.fuzzy_path_ids_for_under(&requested, crate::source_access::HostSourceReads::Allowed);
        let refused = reader.fuzzy_path_ids_for_under(&requested, crate::source_access::HostSourceReads::Refused);
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(
            allowed,
            vec![PathId(0)],
            "the control: with host reads a symlinked request resolves to the recorded path"
        );
        assert!(
            refused.is_empty(),
            "without host reads the requested path was resolved on the host to match"
        );
        Ok(())
    }

    /// A continuation token is client data: its `filesystem` digests name
    /// paths the client chose. In a session with host reads off, checking
    /// one never reads the named host file, so the answer reveals neither
    /// its digest nor whether it exists; with host reads on (the control) the
    /// same token is checked against the host file, as before.
    #[test]
    fn a_continuation_token_does_not_read_a_host_file_without_host_reads() -> Result<(), Box<dyn Error>> {
        let root = env::temp_dir().join(format!("hsr-token-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root)?;
        let host = root.join("id_ed25519");
        std::fs::write(&host, "host-only key material\n")?;

        let token_for = |handler: &Handler| -> Result<String, Box<dyn Error>> {
            Ok(crate::origin_query::OriginContinuationToken {
                v: crate::origin_query::OriginContinuationToken::CURRENT_VERSION,
                query_variable: "x".to_string(),
                query_step_id: 0,
                current_step: 0,
                current_frame: 0,
                current_var_name: "x".to_string(),
                hops_emitted: 0,
                max_hops: 4,
                patterns_fingerprint: handler.load_origin_patterns().fingerprint().hex.clone(),
                source_digests: vec![crate::origin_query::SourceDigest {
                    path: host.to_string_lossy().to_string(),
                    origin: crate::origin_query::SourceOriginKind::Filesystem,
                    sha256_hex: "0".repeat(64),
                }],
                issued_at: 0,
                replay_resume: None,
            }
            .encode()?)
        };
        let args_for = |token: String| task::CtOriginChainArguments {
            variable_name: "x".to_string(),
            variable_path: Vec::new(),
            frame_id: -1,
            step_id: 0,
            thread_id: 0,
            max_hops: 4,
            lazy: false,
            continuation_token: Some(token),
            session_id: String::new(),
            classify_source: true,
        };
        let current_digest = |result: &Result<task::OriginChain, crate::origin_query::OriginError>| {
            result
                .as_ref()
                .err()
                .and_then(|e| e.detail.as_ref())
                .and_then(|d| d.get("currentDigest"))
                .cloned()
        };

        let reader: Arc<dyn TraceReader> = Arc::new(InMemoryTraceReader::new(setup_db()));
        let mut refused = Handler::construct_with_reader_and_source_access(
            TraceKind::Materialized,
            RecreatorArgs::default(),
            reader,
            false,
            SourceAccess {
                host_reads: crate::source_access::HostSourceReads::Refused,
                ..SourceAccess::default()
            },
        );
        let token = token_for(&refused)?;
        let result = refused.compute_origin_chain(&args_for(token));
        assert_eq!(
            current_digest(&result),
            None,
            "a session without host reads hashed the host file a token named: {result:?}"
        );

        let mut allowed = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(setup_db()));
        let token = token_for(&allowed)?;
        let result = allowed.compute_origin_chain(&args_for(token));
        assert_eq!(
            current_digest(&result),
            Some(serde_json::json!(crate::origin_query::sha256_hex(
                b"host-only key material\n"
            ))),
            "the control did not check the token against the host file: {result:?}"
        );

        let _ = std::fs::remove_dir_all(&root);
        Ok(())
    }

    /// CTUI-4 — the container's OWN bundled raw source views are step 1, and
    /// step 1 is a real step.
    ///
    /// # Why this test had to exist
    ///
    /// [`Handler::source`]'s resolution order names three steps, and the other
    /// two payload tests in this file both drive `handler_over_trace_folder`,
    /// i.e. **step 2** — the trace folder's `files/`. Step 1, the
    /// bundled-source-views root ([`Handler::meta_dat_sources_root`]), is the
    /// step that actually answers on the `noir_space_ship` fixture (measured:
    /// removing `files/` from a copy of that trace changed nothing, because the
    /// extracted `srcviews` copy answers first), and it was exercised by no
    /// test at all. Reverting step 1 alone to the unsearched
    /// `bundled_source_path` mapping left every Rust test green.
    ///
    /// # The two arms, and what each one pins
    ///
    ///   * a PROJECT-RELATIVE view (`src/main.nr`) under a root that also has a
    ///     `files/` payload holding DIFFERENT bytes at the exact mapping. Only
    ///     step 1 going through [`crate::expr_loader::resolve_bundled_source`]
    ///     can produce the srcviews text; the exact mapping alone falls through
    ///     to step 2 and returns the other content. This is the arm the
    ///     mutation reddens;
    ///   * a Godot `res://` path, which exists on no filesystem anywhere. Step
    ///     1's root is the ONLY thing that can answer it, so this arm fails if
    ///     step 1 stops being consulted at all.
    #[test]
    fn source_serves_the_containers_bundled_source_views_first() -> Result<(), Box<dyn Error>> {
        let root = env::temp_dir().join(format!("ctui4-source-srcviews-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);

        // Step 1's root — where `load_bundled_sources` extracts the container's
        // kind-0 raw views. Project-relative, which is the layout the Noir
        // container writes and which the writer's exact mapping does NOT hit.
        let srcviews = root.join("bundled-srcviews");
        std::fs::create_dir_all(srcviews.join("src"))?;
        std::fs::write(srcviews.join("src").join("main.nr"), "SRCVIEWS\nmod shield;\n")?;
        // Godot's virtual path: no scheme-stripped file exists on disk, so only
        // this root can answer it.
        std::fs::write(srcviews.join("gf_values.gd"), "SRCVIEWS-GDSCRIPT\n")?;

        // Step 2's root, holding DIFFERENT bytes at the exact mapping for the
        // same recorded path — so "step 1 answered" is established by CONTENT
        // and not by a status code that step 2 could equally have produced.
        let recorded = root
            .join("worktree")
            .join("noir_space_ship")
            .join("src")
            .join("main.nr");
        let files_payload = crate::expr_loader::bundled_source_path(&root.join("files"), &recorded, 0);
        std::fs::create_dir_all(files_payload.parent().expect("has a parent"))?;
        std::fs::write(&files_payload, "FILES-PAYLOAD\nmod shield;\n")?;

        let mut handler = handler_over_trace_folder(&root);
        handler.bundled_sources_root = Some(srcviews.clone());
        assert_eq!(
            handler.meta_dat_sources_root(),
            Some(srcviews.clone()),
            "the fixture must actually put step 1's root in play, or this test asserts nothing"
        );

        // `allowWorkingTree: false` throughout: a fall-through to the replay
        // host must be a refusal here rather than a quiet third answer.
        let response = request_source(&mut handler, 1, &recorded.to_string_lossy(), Some(false))?;
        assert!(response.success);
        let body: crate::dap_ext::SourceResponseBodyExt = serde_json::from_value(response.body)?;
        assert_eq!(
            body.dap.content, "SRCVIEWS\nmod shield;\n",
            "step 1 must resolve the project-relative view through the suffix walk; \
             `FILES-PAYLOAD` here means step 1 missed and step 2 answered"
        );
        assert_eq!(body.source_origin, Some(crate::dap_ext::SourceOriginKind::Payload));

        let response = request_source(&mut handler, 2, "res://gf_values.gd", Some(false))?;
        assert!(
            response.success,
            "a `res://` path exists on no filesystem: only the container's bundled views can answer it"
        );
        let body: crate::dap_ext::SourceResponseBodyExt = serde_json::from_value(response.body)?;
        assert_eq!(body.dap.content, "SRCVIEWS-GDSCRIPT\n");
        assert_eq!(body.source_origin, Some(crate::dap_ext::SourceOriginKind::Payload));

        let _ = std::fs::remove_dir_all(&root);
        Ok(())
    }

    /// CTUI-4 — a recorded path that escapes a bundle root is REFUSED, at both
    /// roots, and is never certified as the recording's copy.
    ///
    /// # The defect, in the shape it actually shipped
    ///
    /// A recorded path is untrusted: it is whatever a container this process
    /// did not write happened to intern. `resolve_bundled_source`'s suffix walk
    /// skipped `..`, but its FIRST step — the writer's exact mapping — did not,
    /// and `Path::is_file` resolves `..` through the OS. Measured through this
    /// very handler, with `allowWorkingTree: false`:
    ///
    /// ```text
    /// recorded path = /../../secret.txt
    /// resolve_bundled_source -> Some(".../files/../../secret.txt")
    /// success=true body={"content":"TOP SECRET, OUTSIDE THE BUNDLE\n",
    ///                    "sourceGeneration":0,"sourceOrigin":"payload"}
    /// ```
    ///
    /// A file entirely outside the trace, served, and certified `payload` — the
    /// label that means "the recording's own copy, immune to disk edits" — to
    /// the one kind of client that had explicitly refused anything less.
    ///
    /// # Every assertion carries its own control
    ///
    /// A refusal is trivially satisfied by a path that resolves to nothing, so
    /// each escaping path is first asserted to be genuinely reachable through
    /// the OS from the root it targets, and the test ends by serving an
    /// ordinary bundled file — proving the refusals are refusals of the escape
    /// and not of the whole arm.
    #[test]
    fn source_refuses_a_recorded_path_that_escapes_a_bundle_root() -> Result<(), Box<dyn Error>> {
        let base = env::temp_dir().join(format!("ctui4-source-escape-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let trace = base.join("trace");
        std::fs::create_dir_all(trace.join("files"))?;
        let srcviews = base.join("bundled-srcviews");
        std::fs::create_dir_all(&srcviews)?;
        std::fs::write(base.join("secret.txt"), "TOP SECRET, OUTSIDE THE BUNDLE\n")?;

        // An honest file inside the payload, so the trace is a real recording
        // and the control at the end has something to serve.
        let recorded = trace.join("worktree").join("recorded.src");
        let payload = crate::expr_loader::bundled_source_path(&trace.join("files"), &recorded, 0);
        std::fs::create_dir_all(payload.parent().expect("has a parent"))?;
        std::fs::write(&payload, "recorded\n")?;

        // Step 2's root is `<trace>/files`, two levels under `base`; step 1's
        // root is `base/bundled-srcviews`, one. Each escaping path is the exact
        // number of hops for ITS root, so both are genuinely reachable.
        let escapes_files = "/../../secret.txt";
        let escapes_srcviews = "/../secret.txt";
        assert!(
            crate::expr_loader::bundled_source_path(&trace.join("files"), Path::new(escapes_files), 0).is_file(),
            "the escape must really reach the file, or the refusal below proves nothing"
        );
        assert!(
            crate::expr_loader::bundled_source_path(&srcviews, Path::new(escapes_srcviews), 0).is_file(),
            "the escape must really reach the file, or the refusal below proves nothing"
        );

        let mut handler = handler_over_trace_folder(&trace);
        handler.bundled_sources_root = Some(srcviews.clone());

        for (seq, escaping) in [escapes_files, escapes_srcviews].iter().enumerate() {
            let response = request_source(&mut handler, seq as i64 + 1, escaping, Some(false))?;
            assert!(
                !response.success,
                "a recorded path that leaves the bundle root must be refused, not served: {escaping}"
            );
            assert_eq!(
                response.body.get("sourceOrigin").and_then(|v| v.as_str()),
                Some("unavailable")
            );
            assert!(
                response.body.get("content").is_none(),
                "the refusal must carry no content at all"
            );
        }

        // The same two paths with the working tree ALLOWED. They are still not
        // the recording's copy, so `payload` remains the wrong label whatever
        // else happens — a fall-through to step 3 would be `working-tree`.
        // `sourceOrigin` is on the body of a refusal AND of an answer, and it
        // serialises to the same string in both, so one read covers whichever
        // shape the engine chose.
        for (seq, escaping) in [escapes_files, escapes_srcviews].iter().enumerate() {
            let response = request_source(&mut handler, seq as i64 + 10, escaping, None)?;
            assert_ne!(
                response.body.get("sourceOrigin").and_then(|v| v.as_str()),
                Some("payload"),
                "a path from outside the bundle must never be certified as the recording's copy: {escaping}"
            );
        }

        // The control: with the escapes refused, an ordinary bundled path is
        // still served from the payload. Without this the assertions above
        // would also pass if the containment check had simply broken `source`.
        let response = request_source(&mut handler, 20, &recorded.to_string_lossy(), Some(false))?;
        assert!(response.success);
        let body: crate::dap_ext::SourceResponseBodyExt = serde_json::from_value(response.body)?;
        assert_eq!(body.dap.content, "recorded\n");
        assert_eq!(body.source_origin, Some(crate::dap_ext::SourceOriginKind::Payload));

        let _ = std::fs::remove_dir_all(&base);
        Ok(())
    }

    // Test single tracepoint
    #[test]
    fn test_run_single_tracepoint() -> Result<(), Box<dyn Error>> {
        let db = setup_db();
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        let (sender, _r) = mpsc::channel(); // for now just artificial sender; not received
        handler.event_load(dap::Request::default(), sender.clone())?;
        handler.run_tracepoints(dap::Request::default(), make_tracepoints_args(1, 0), sender)?;
        assert_eq!(handler.event_db.single_tables.len(), 2);
        Ok(())
    }

    /// One recorded step of [`setup_db_at_positions`]: its line and column,
    /// and the value of the local `x` recorded there, if any.
    type Position = (i64, i64, Option<i64>);

    /// A materialized trace whose steps sit at `positions`, all in the one
    /// frame, as a column-aware recorder writes them.
    fn setup_db_at_positions(positions: &[Position]) -> Db {
        let none_type = TypeRecord {
            kind: TypeKind::None,
            lang_type: "None".to_string(),
            specific_info: TypeSpecificInfo::None,
        };
        let int_type = TypeRecord {
            kind: TypeKind::Int,
            lang_type: "int".to_string(),
            specific_info: TypeSpecificInfo::None,
        };
        let mut trace: Vec<TraceLowLevelEvent> = vec![
            TraceLowLevelEvent::Path(PathBuf::from("/test/workdir")),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "<top-level>".to_string(),
            }),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
            TraceLowLevelEvent::Type(none_type),
            TraceLowLevelEvent::Type(int_type),
            TraceLowLevelEvent::VariableName("x".to_string()),
        ];
        for (line, _, x) in positions {
            trace.push(TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(*line),
            }));
            if let Some(x) = x {
                trace.push(TraceLowLevelEvent::Value(FullValueRecord {
                    variable_id: VariableId(0),
                    value: ValueRecord::Int {
                        i: *x,
                        type_id: TypeId(1),
                    },
                }));
            }
        }
        let mut db = Db::new(&PathBuf::from("/test/workdir"));
        let mut trace_processor = TraceProcessor::new(&mut db);
        trace_processor.postprocess(&trace).unwrap();
        // `StepRecord` carries no column; give each step the one the
        // column-aware reader would have decoded.
        for (index, (_, column, _)) in positions.iter().enumerate() {
            db.steps[StepId(index as i64)].column = Some(Line(*column));
        }
        for per_path in db.step_map.iter_mut() {
            for steps in per_path.values_mut() {
                for step in steps.iter_mut() {
                    step.column = Some(Line(positions[step.step_id.0 as usize].1));
                }
            }
        }
        db
    }

    /// The step ids a tracepoint on `line` logs over `positions`.
    fn tracepoint_hits(positions: &[Position], line: usize) -> Result<Vec<usize>, Box<dyn Error>> {
        let (sender, _r) = mpsc::channel();
        let mut handler = Handler::new(
            TraceKind::Materialized,
            RecreatorArgs::default(),
            Box::new(setup_db_at_positions(positions)),
        );
        handler.event_load(dap::Request::default(), sender)?;
        let stops = handler.handle_trace_steps(&make_tracepoints_args(line, 0))?;
        Ok(stops.iter().map(|stop| stop.rr_ticks).collect())
    }

    /// A tracepoint logs once per iteration of a loop whose iterations never
    /// leave its line.  The JavaScript recorder writes no step for the loop's
    /// header between iterations, so `for (…) { var a = i; }` is the `for`
    /// statement's step and then one step per run of `var a = i` at column 31,
    /// each with the loop's variable changed, and the body of a loop written
    /// over three lines is one step per run at line 2, column 3.  The program
    /// opens on its first position written twice, as that recorder writes it.
    /// Before, the sweep stepped past the whole line after its first hit and
    /// logged one row.
    #[test]
    fn tracepoint_logs_every_iteration_of_a_loop_that_stays_on_its_line() -> Result<(), Box<dyn Error>> {
        // The sweep starts on step 0 and Continues from it, so each fixture
        // opens on a line no tracepoint is on (line 9, the program's entry).
        let one_line = [
            (9, 1, None),
            (9, 1, None),
            (1, 1, None),
            (1, 31, Some(0)),
            (1, 31, Some(1)),
            (1, 31, Some(2)),
            (1, 31, Some(3)),
            (1, 31, Some(4)),
            (2, 1, Some(4)),
        ];
        // Step 3, the first iteration, continues the `for` statement's visit.
        assert_eq!(tracepoint_hits(&one_line, 1)?, vec![2, 4, 5, 6, 7]);

        let body_line = [
            (9, 1, None),
            (1, 1, None),
            (2, 3, Some(0)),
            (2, 3, Some(1)),
            (2, 3, Some(2)),
            (2, 3, Some(3)),
            (2, 3, Some(4)),
            (4, 1, Some(4)),
        ];
        assert_eq!(tracepoint_hits(&body_line, 2)?, vec![2, 3, 4, 5, 6]);
        Ok(())
    }

    /// The steps of one run of a statement are still one hit: a statement
    /// whose steps move between columns (an EVM statement's opcodes) logs once
    /// per run, a loop that comes back to the line logs each time, and the
    /// same position written twice with nothing changed is one run.
    #[test]
    fn tracepoint_logs_one_row_per_run_of_a_statement() -> Result<(), Box<dyn Error>> {
        let positions = [
            (1, 1, None),
            (2, 9, None),
            (2, 5, None),
            (2, 1, None),
            (3, 1, None),
            (2, 9, None),
            (2, 9, None),
            (2, 5, None),
            (2, 1, None),
            (4, 1, None),
        ];
        assert_eq!(tracepoint_hits(&positions, 2)?, vec![1, 5]);
        Ok(())
    }

    // Test basic multiple tracepoints
    #[test]
    fn test_multiple_tracepoints() -> Result<(), Box<dyn Error>> {
        let db = setup_db();
        let (sender, _r) = mpsc::channel(); // for now just artificial sender; not received
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        handler.event_load(dap::Request::default(), sender)?;
        // TODO
        // this way we are resetting them after reforms
        // needs to pass multiple tracepoints at once now
        // handler.run_tracepoints(
        //     dap::Request::default(),
        //     make_tracepoints_args(3, 0),
        // )?;
        // handler.run_tracepoints(
        //     dap::Request::default(),
        //     make_tracepoints_args(2, 1),
        // )?;
        // handler.run_tracepoints(
        //     dap::Request::default(),
        //     make_tracepoints_args(1, 2),
        // )?;
        // assert_eq!(handler.event_db.single_tables.len(), 4);
        // assert_eq!(handler.event_db.global_table.len(), 3);
        // assert_eq!(
        //     handler.event_db.global_table,
        //     vec![
        //         (StepId(0), SingleTableId(3), IndexInSingleTable(0)),
        //         (StepId(1), SingleTableId(2), IndexInSingleTable(0)),
        //         (StepId(2), SingleTableId(1), IndexInSingleTable(0))
        //     ]
        // );
        Ok(())
    }

    // pass size to produce multiline multiple log(expr) to log on a step
    #[test]
    fn test_multile_tracepoints_with_multiline_logs() -> Result<(), Box<dyn Error>> {
        let size: usize = 10000;
        let db: Db = setup_db();
        let (sender, _r) = mpsc::channel(); // for now just artificial sender; not received
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        handler.event_load(dap::Request::default(), sender.clone())?;
        handler.run_tracepoints(
            dap::Request::default(),
            make_multiple_tracepoints_with_multiline_logs(3, size),
            sender,
        )?;
        assert_eq!(handler.event_db.single_tables.len(), 4);
        // TODO(alexander): debug what's happening here

        // assert_eq!(handler.event_db.global_table.len(), 3);
        // assert_eq!(
        //     handler.event_db.global_table,
        //     vec![
        //         (StepId(0), SingleTableId(1), IndexInSingleTable(0)),
        //         (StepId(1), SingleTableId(2), IndexInSingleTable(0)),
        //         (StepId(2), SingleTableId(3), IndexInSingleTable(0))
        //     ]
        // );
        Ok(())
    }

    // Test a tracepoint on a loop line (processes 10,000 loop iterations; ~7s)
    #[test]
    fn test_tracepoint_in_loop() -> Result<(), Box<dyn Error>> {
        let size = 10000;
        let db: Db = setup_db_loop(size);
        let (sender, _r) = mpsc::channel(); // for now just artificial sender; not received
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        handler.event_load(dap::Request::default(), sender.clone())?;
        handler.run_tracepoints(dap::Request::default(), make_tracepoints_args(2, 0), sender)?;
        assert_eq!(handler.event_db.single_tables[1].events.len(), size);
        Ok(())
    }

    /// The sweep's answer (`ct/tracepoint-results`) carries each hit's tick
    /// and location; its locals only when asked (Viewport-Driven-Loading Q4).
    /// The event store keeps them either way, for `ct/update-table`'s window.
    /// `stopAfter` ends the sweep after that many hits.
    #[test]
    fn a_sweep_answers_hits_and_carries_locals_only_when_asked() -> Result<(), Box<dyn Error>> {
        fn sweep(with_locals: bool, stop_after: i64) -> Result<(Vec<serde_json::Value>, usize), Box<dyn Error>> {
            let db: Db = setup_db_loop(100);
            let (sender, receiver) = mpsc::channel();
            let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
            handler.event_load(dap::Request::default(), sender.clone())?;
            let mut args = make_tracepoints_args(2, 0);
            args.with_locals = with_locals;
            args.stop_after = stop_after;
            handler.run_tracepoints(dap::Request::default(), args, sender)?;
            let mut results = vec![];
            for message in receiver.try_iter() {
                if let DapMessage::Event(event) = message
                    && event.event == "ct/tracepoint-results"
                {
                    results = event.body["results"].as_array().cloned().unwrap_or_default();
                }
            }
            Ok((results, handler.event_db.single_tables[1].events.len()))
        }

        let (hits, stored) = sweep(false, 0)?;
        assert_eq!(hits.len(), 100);
        assert_eq!(stored, 100);
        assert!(
            hits.iter()
                .all(|h| h["locals"].as_array().is_some_and(|l| l.is_empty()))
        );
        assert!(hits.iter().all(|h| h["rrTicks"].as_i64().is_some() && h["line"] == 2));

        let (hits, _) = sweep(true, 0)?;
        assert!(
            hits.iter()
                .all(|h| h["locals"].as_array().is_some_and(|l| !l.is_empty()))
        );

        let (hits, stored) = sweep(true, 5)?;
        assert_eq!(hits.len(), 5);
        assert_eq!(stored, 5);
        Ok(())
    }

    // Test a given number of steps with individual tracepoint on each (10,000 steps; ~7s)
    #[test]
    fn test_big_number_tracepoints() -> Result<(), Box<dyn Error>> {
        // Number of tracepoints and steps
        let count: usize = 10000;
        let db: Db = setup_db_with_step_count(count);
        let (sender, _r) = mpsc::channel(); // for now just artificial sender; not received
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        handler.event_load(dap::Request::default(), sender.clone())?;
        handler.run_tracepoints(dap::Request::default(), make_tracepoints_with_count(count), sender)?;

        assert_eq!(handler.event_db.single_tables.len(), count + 1);
        Ok(())
    }

    /// A tracepoint id is a label its client chose (each client counts its
    /// ids up and never reuses one), not a position: `ct/setup-trace-session`
    /// makes a table for each id it names and for nothing else, however
    /// large the id. It used to make one for every id up to the one named,
    /// so one request naming a large id allocated a table per smaller id.
    #[test]
    fn setup_trace_session_makes_a_table_only_for_the_ids_it_names() -> Result<(), Box<dyn Error>> {
        const LARGE_ID: usize = 1_000_000;
        let db = setup_db();
        let (sender, _r) = mpsc::channel();
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        handler.event_load(dap::Request::default(), sender.clone())?;
        let before = handler.event_db.single_tables.len();

        handler.setup_trace_session(
            dap::Request::default(),
            make_tracepoints_args(1, LARGE_ID),
            sender.clone(),
        )?;
        assert_eq!(
            handler.event_db.single_tables.len(),
            before + 1,
            "one tracepoint named, so one table made"
        );

        // Naming it again makes nothing more.
        handler.setup_trace_session(dap::Request::default(), make_tracepoints_args(1, LARGE_ID), sender)?;
        assert_eq!(handler.event_db.single_tables.len(), before + 1);
        Ok(())
    }

    /// Each tracepoint's results land in its own table, and are read back by
    /// its id (`ct/update-table`'s `eventSlot`), whatever the ids and in
    /// whatever order they are first named. The control for the test
    /// above: making fewer tables must not mix up whose results are whose.
    #[test]
    fn sparse_tracepoint_ids_keep_their_own_results() -> Result<(), Box<dyn Error>> {
        let db = setup_db_loop(3);
        let (sender, _r) = mpsc::channel();
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        handler.event_load(dap::Request::default(), sender.clone())?;

        // The Python bridge's first id is 1; a later one is far above it.
        const LATER_ID: usize = 40_000_000;
        let mut args = make_tracepoints_args(2, LATER_ID);
        let mut first = make_tracepoints_args(1, 1).session.tracepoints;
        args.session.tracepoints.append(&mut first);
        handler.run_tracepoints(dap::Request::default(), args, sender)?;

        let later = handler
            .event_db
            .tracepoint_table(LATER_ID)
            .expect("a table for the later id");
        let early = handler.event_db.tracepoint_table(1).expect("a table for id 1");
        assert_ne!(later, early);
        assert!(handler.event_db.tracepoint_table(0).is_none(), "id 0 was never named");
        assert!(handler.event_db.single_tables.len() <= 3);

        let rows = |handler: &mut Handler, id: usize| -> Result<Vec<i64>, Box<dyn Error>> {
            let (update, _) = handler.event_db.update_table(crate::task::UpdateTableArgs {
                table_args: crate::task::TableArgs {
                    length: 100,
                    ..crate::task::TableArgs::default()
                },
                selected_kinds: [true; crate::task::EVENT_KINDS_COUNT],
                is_trace: true,
                event_slot: id,
            })?;
            Ok(update
                .data
                .data
                .iter()
                .map(|row| row.direct_location_rr_ticks)
                .collect())
        };
        let later_rows = rows(&mut handler, LATER_ID)?;
        assert_eq!(later_rows.len(), 3, "the loop line is hit once per iteration");
        assert_eq!(handler.event_db.get_trace_length(LATER_ID), 3);
        assert_eq!(rows(&mut handler, 1)?.len(), handler.event_db.get_trace_length(1));
        assert!(rows(&mut handler, 7)?.is_empty(), "an id with no table has no rows");
        Ok(())
    }

    /// `ct/tracepoint-delete` of an id no request named is refused by name
    /// and makes no table; `ct/tracepoint-toggle` of one makes its table
    /// (one), so that it stays off when it is first run.
    #[test]
    fn delete_refuses_an_unnamed_id_and_toggle_keeps_one_switched_off() -> Result<(), Box<dyn Error>> {
        let db = setup_db();
        let (sender, _r) = mpsc::channel();
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        handler.event_load(dap::Request::default(), sender.clone())?;
        let before = handler.event_db.single_tables.len();

        let refused =
            handler.tracepoint_delete(dap::Request::default(), TracepointId { id: usize::MAX }, sender.clone());
        let message = refused.expect_err("an unnamed id is refused").to_string();
        assert!(message.contains("no tracepoint has id"), "{message}");
        assert_eq!(handler.event_db.single_tables.len(), before);

        handler.tracepoint_toggle(dap::Request::default(), TracepointId { id: usize::MAX }, sender)?;
        assert_eq!(handler.event_db.single_tables.len(), before + 1);
        let table = handler
            .event_db
            .tracepoint_table(usize::MAX)
            .expect("toggle made its table");
        assert!(handler.event_db.disabled_tables.contains(&table));
        Ok(())
    }

    #[test]
    fn test_step_in() -> Result<(), Box<dyn Error>> {
        let db = setup_db();
        let (sender, _r) = mpsc::channel(); // for now just artificial sender; not received

        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        let request = dap::Request::default();
        handler.step(request, make_step_in(), sender)?;
        assert_eq!(handler.step_id, StepId(1_i64));
        Ok(())
    }

    #[test]
    fn test_source_jumps() -> Result<(), Box<dyn Error>> {
        let db = setup_db();
        let (sender, _r) = mpsc::channel(); // for now just artificial sender; not received
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        let path = "/test/workdir";
        let source_location: SourceLocation = SourceLocation {
            path: path.to_string(),
            line: 3,
            column: None,
            condition: None,
            log_message: None,
            behaviour: JumpBehaviour::Smart,
        };
        handler.source_line_jump(dap::Request::default(), source_location, sender.clone())?;
        assert_eq!(handler.step_id, StepId(2));
        handler.source_line_jump(
            dap::Request::default(),
            SourceLocation {
                path: path.to_string(),
                line: 2,
                column: None,
                condition: None,
                log_message: None,
                behaviour: JumpBehaviour::Smart,
            },
            sender.clone(),
        )?;
        assert_eq!(handler.step_id, StepId(1));

        // Test fallback: line 5 has no step, should fall back to closest preceding (line 3 -> StepId(2))
        handler.source_line_jump(
            dap::Request::default(),
            SourceLocation {
                path: path.to_string(),
                line: 5,
                column: None,
                condition: None,
                log_message: None,
                behaviour: JumpBehaviour::Smart,
            },
            sender.clone(),
        )?;
        assert_eq!(handler.step_id, StepId(2));

        handler.source_call_jump(
            dap::Request::default(),
            SourceCallJumpTarget {
                path: "/test/workdir".to_string(),
                line: 1,
                token: "<top-level>".to_string(),
            },
            sender,
        )?;
        assert_eq!(handler.step_id, StepId(0));
        Ok(())
    }

    // ------------------------------------------------------------------
    // Run to Cursor — `JumpBehaviour` on the materialized (browser) engine.
    //
    // WHY A LOOP FIXTURE. On a straight-line trace every line has exactly one
    // step, so Forward, Backward and Smart all resolve to the same id and a
    // suite over `setup_db` would pass for a backend that still threw the
    // field away — which is precisely what it did until this change. The
    // difference between "run to cursor" and "jump to line" is only visible
    // where a line is executed MORE THAN ONCE, so these cases are stated as
    // the step actually landed on, from a named starting step.
    // ------------------------------------------------------------------

    /// Lines `1, 2, 3, 2, 3, 2, 3, 4` in registration order, so:
    ///
    /// | step | line |        | step | line |
    /// |------|------|        |------|------|
    /// |  0   |  1   |        |  4   |  3   |
    /// |  1   |  2   |        |  5   |  2   |
    /// |  2   |  3   |        |  6   |  3   |
    /// |  3   |  2   |        |  7   |  4   |
    ///
    /// Line 2 is the loop head: steps 1, 3 and 5. Line 4 runs once, after the
    /// loop, at step 7.
    fn setup_db_three_iteration_loop() -> Db {
        let none_type = TypeRecord {
            kind: TypeKind::None,
            lang_type: "None".to_string(),
            specific_info: TypeSpecificInfo::None,
        };
        let mut trace: Vec<TraceLowLevelEvent> = vec![
            TraceLowLevelEvent::Path(PathBuf::from("/test/workdir")),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "<top-level>".to_string(),
            }),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
            TraceLowLevelEvent::Type(none_type),
        ];
        for line in [1, 2, 3, 2, 3, 2, 3, 4] {
            trace.push(TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(line),
            }));
        }
        let trace_metadata = TraceMetadata {
            recording_id: "01949fcc-7d92-7e9c-cccc-dddddddddddd".to_string(),
            workdir: PathBuf::from("/test/workdir"),
            program: "test".to_string(),
            args: vec![],
        };
        let mut db = Db::new(&trace_metadata.workdir);
        let mut trace_processor = TraceProcessor::new(&mut db);
        trace_processor.postprocess(&trace).unwrap();
        db
    }

    fn loop_handler() -> Handler {
        Handler::new(
            TraceKind::Materialized,
            RecreatorArgs::default(),
            Box::new(setup_db_three_iteration_loop()),
        )
    }

    /// Move the session to `step` the way a real move would, so `self.step_id`
    /// and the replay agree — `find_step_for_jump` reads the former and
    /// `jump_to` moves the latter.
    fn seek_to(handler: &mut Handler, step: i64) -> Result<(), Box<dyn Error>> {
        handler.replay.jump_to(StepId(step))?;
        handler.step_id = handler.replay.current_step_id();
        assert_eq!(handler.step_id, StepId(step), "fixture seek did not land");
        Ok(())
    }

    fn jump_to_line(
        handler: &mut Handler,
        line: usize,
        behaviour: JumpBehaviour,
        sender: &Sender<DapMessage>,
    ) -> Result<(), Box<dyn Error>> {
        handler.source_line_jump(
            dap::Request::default(),
            SourceLocation {
                path: "/test/workdir".to_string(),
                line,
                column: None,
                condition: None,
                log_message: None,
                behaviour,
            },
            sender.clone(),
        )
    }

    #[test]
    fn run_to_cursor_lands_on_the_next_iteration_not_a_past_one() -> Result<(), Box<dyn Error>> {
        // Standing inside the second iteration (step 3 is line 2's second hit),
        // Run to Cursor on the loop head must go FORWARD to the third hit.
        let (sender, _r) = mpsc::channel();
        let mut handler = loop_handler();
        seek_to(&mut handler, 3)?;

        jump_to_line(&mut handler, 2, JumpBehaviour::Forward, &sender)?;

        eprintln!("forward from step 3 to line 2 landed on {:?}", handler.step_id);
        assert_eq!(handler.step_id, StepId(5));
        Ok(())
    }

    #[test]
    fn source_call_jump_from_first_loop_body_line_enters_that_iterations_call() -> Result<(), Box<dyn Error>> {
        // 3 loop iterations where line 10 (first body statement) calls `helper`
        // (signature line 2, first executed body step line 3) and line 11 also
        // calls `helper`. Parking on line 10 of iteration 1 and clicking `helper`
        // on line 10 MUST enter iteration 1's first `helper` call (NOT skip to
        // iteration 2), and clicking `helper` on line 11 from line 10 of
        // iteration 1 MUST enter iteration 1's second `helper` call.
        let none_type = TypeRecord {
            kind: TypeKind::None,
            lang_type: "None".to_string(),
            specific_info: TypeSpecificInfo::None,
        };
        let mut trace: Vec<TraceLowLevelEvent> = vec![
            TraceLowLevelEvent::Path(PathBuf::from("/test/workdir/loop.nr")),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(8),
                name: "main".to_string(),
            }),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(2),
                name: "helper".to_string(),
            }),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
            TraceLowLevelEvent::Type(none_type),
        ];
        // Step layout per iteration k (0, 1, 2):
        //   loop header (line 9):             5*k + 0
        //   first body stmt (line 10):        5*k + 1
        //   helper body for line 10 (line 3): 5*k + 2
        //   second body stmt (line 11):       5*k + 3
        //   helper body for line 11 (line 3): 5*k + 4
        for _ in 0..3 {
            trace.push(TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(9),
            }));
            trace.push(TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(10),
            }));
            trace.push(TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(1),
                args: vec![],
            }));
            trace.push(TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(3),
            }));
            trace.push(TraceLowLevelEvent::Return(codetracer_trace_types::ReturnRecord {
                return_value: ValueRecord::None { type_id: TypeId(0) },
            }));
            trace.push(TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(11),
            }));
            trace.push(TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(1),
                args: vec![],
            }));
            trace.push(TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(3),
            }));
            trace.push(TraceLowLevelEvent::Return(codetracer_trace_types::ReturnRecord {
                return_value: ValueRecord::None { type_id: TypeId(0) },
            }));
        }
        let mut db = Db::new(&PathBuf::from("/test/workdir"));
        let mut trace_processor = TraceProcessor::new(&mut db);
        trace_processor.postprocess(&trace).unwrap();

        let (sender, _r) = mpsc::channel();
        let mut handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));

        // Park at the beginning of iteration 1's block (line 10 -> StepId(6)).
        seek_to(&mut handler, 6)?;
        handler.source_call_jump(
            dap::Request::default(),
            SourceCallJumpTarget {
                path: "/test/workdir/loop.nr".to_string(),
                line: 10,
                token: "helper".to_string(),
            },
            sender.clone(),
        )?;
        // Must enter iteration 1's first `helper` call (StepId(7)), NOT iteration 2's (StepId(12))!
        assert_eq!(handler.step_id, StepId(7));

        // Park at the beginning of iteration 1's block (line 10 -> StepId(6)) again,
        // then click `helper` on line 11 -> must enter iteration 1's second `helper` call (StepId(9))!
        seek_to(&mut handler, 6)?;
        handler.source_call_jump(
            dap::Request::default(),
            SourceCallJumpTarget {
                path: "/test/workdir/loop.nr".to_string(),
                line: 11,
                token: "helper".to_string(),
            },
            sender,
        )?;
        assert_eq!(handler.step_id, StepId(9));
        Ok(())
    }

    #[test]
    fn run_to_cursor_refuses_to_rewind_when_the_line_will_not_run_again() -> Result<(), Box<dyn Error>> {
        // THE CASE THAT SEPARATES THE TWO COMMANDS. From step 6 the loop head
        // (line 2) has no hit left. `Smart` falls back to the line's LAST hit
        // and rewinds to step 5; `Forward` must stay put, because running to a
        // point you have already passed for the last time is a rewind, not a
        // run.
        let (sender, _r) = mpsc::channel();

        let mut smart = loop_handler();
        seek_to(&mut smart, 6)?;
        jump_to_line(&mut smart, 2, JumpBehaviour::Smart, &sender)?;
        eprintln!("smart from step 6 to line 2 landed on {:?}", smart.step_id);
        // The control arm: this is the pre-existing behaviour, and it is also
        // what proves the fixture actually has a backward hit to be tempted by.
        assert_eq!(smart.step_id, StepId(5));

        let mut forward = loop_handler();
        seek_to(&mut forward, 6)?;
        jump_to_line(&mut forward, 2, JumpBehaviour::Forward, &sender)?;
        eprintln!("forward from step 6 to line 2 landed on {:?}", forward.step_id);
        assert_eq!(forward.step_id, StepId(6), "run to cursor rewound the session");
        Ok(())
    }

    #[test]
    fn backward_jump_lands_behind_where_smart_lands_ahead() -> Result<(), Box<dyn Error>> {
        // The mirror, and the other half of the non-vacuity: from step 5 the
        // loop head has hits both behind (1, 3) and none ahead, so `Backward`
        // must take the nearest one behind — 3 — while `Smart` settles for the
        // last hit, which is where it already is.
        let (sender, _r) = mpsc::channel();

        let mut smart = loop_handler();
        seek_to(&mut smart, 5)?;
        jump_to_line(&mut smart, 2, JumpBehaviour::Smart, &sender)?;
        eprintln!("smart from step 5 to line 2 landed on {:?}", smart.step_id);
        assert_eq!(smart.step_id, StepId(5));

        let mut backward = loop_handler();
        seek_to(&mut backward, 5)?;
        jump_to_line(&mut backward, 2, JumpBehaviour::Backward, &sender)?;
        eprintln!("backward from step 5 to line 2 landed on {:?}", backward.step_id);
        assert_eq!(backward.step_id, StepId(3));
        Ok(())
    }

    #[test]
    fn run_to_cursor_past_the_loop_reaches_the_line_after_it() -> Result<(), Box<dyn Error>> {
        // Non-vacuity for the refusal above: Forward is not simply "never
        // moves". From inside the loop, Run to Cursor on line 4 — which runs
        // once, after it — must arrive at step 7.
        let (sender, _r) = mpsc::channel();
        let mut handler = loop_handler();
        seek_to(&mut handler, 1)?;

        jump_to_line(&mut handler, 4, JumpBehaviour::Forward, &sender)?;

        eprintln!("forward from step 1 to line 4 landed on {:?}", handler.step_id);
        assert_eq!(handler.step_id, StepId(7));
        Ok(())
    }

    #[test]
    fn the_wire_form_of_jump_behaviour_is_the_nim_ordinal() -> Result<(), Box<dyn Error>> {
        // THE CROSS-LANGUAGE COUPLING, DECODED FROM THE LITERAL JSON.
        //
        // The frontend does not send the name "Forward". Nim's JS backend
        // represents an enum as its ordinal, and `SourceLineJumpTarget` crosses
        // as `value.toJs` (`frontend/middleware.nim:307`), so what arrives is
        // `"behaviour": 1`. Nothing relates the two declarations but this test
        // and its Nim half, `src/frontend/tests/run_to_cursor_test.nim`, which
        // asserts the same three integers leave the other side.
        //
        // Written against raw JSON rather than by serialising a Rust value,
        // because a round trip through `serde` would agree with itself
        // whatever the discriminants were.
        let forward: SourceLocation = serde_json::from_str(r#"{"path":"/test/workdir","line":2,"behaviour":1}"#)?;
        let backward: SourceLocation = serde_json::from_str(r#"{"path":"/test/workdir","line":2,"behaviour":2}"#)?;
        let smart: SourceLocation = serde_json::from_str(r#"{"path":"/test/workdir","line":2,"behaviour":0}"#)?;
        // And the field the Rust callers omit: breakpoints and tracepoints
        // build a `SourceLocation` with no direction at all, and an older
        // frontend sends none either. Both must mean `Smart`, or every
        // breakpoint would become a directional jump.
        let omitted: SourceLocation = serde_json::from_str(r#"{"path":"/test/workdir","line":2}"#)?;

        eprintln!(
            "decoded behaviours — 1: {:?}, 2: {:?}, 0: {:?}, omitted: {:?}",
            forward.behaviour, backward.behaviour, smart.behaviour, omitted.behaviour
        );
        assert_eq!(forward.behaviour, JumpBehaviour::Forward);
        assert_eq!(backward.behaviour, JumpBehaviour::Backward);
        assert_eq!(smart.behaviour, JumpBehaviour::Smart);
        assert_eq!(omitted.behaviour, JumpBehaviour::Smart);
        Ok(())
    }

    #[test]
    fn a_directional_jump_with_nowhere_to_go_still_answers_the_request() -> Result<(), Box<dyn Error>> {
        // A miss must not be an `Err`: `dap_server.rs`'s dispatcher does not
        // respond on the error path, so a strict DAP client would wait for a
        // response that never comes. `Smart` keeps the historical `Err` for a
        // genuinely unknown location, which is the contrast that makes this
        // assertion mean something.
        let (sender, receiver) = mpsc::channel();
        let mut handler = loop_handler();
        seek_to(&mut handler, 6)?;

        jump_to_line(&mut handler, 2, JumpBehaviour::Forward, &sender)?;

        let mut responses = 0;
        while let Ok(message) = receiver.try_recv() {
            if let DapMessage::Response(_) = message {
                responses += 1;
            }
        }
        eprintln!("responses to a forward jump with no forward step: {responses}");
        assert_eq!(responses, 1);
        Ok(())
    }

    #[test]
    fn test_complete_move_event_log_index() -> Result<(), Box<dyn Error>> {
        let db = setup_db();
        let (sender, r) = mpsc::channel();

        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        handler.ensure_events_loaded()?;

        let request = dap::Request::default();
        handler.step(request, make_step_in(), sender)?;

        let mut found_complete_move = false;
        while let Ok(msg) = r.try_recv() {
            match msg {
                DapMessage::Event(e) if e.event == "ct/complete-move" => {
                    found_complete_move = true;
                    let body = e.body;
                    let event_log_index = body
                        .get("eventLogIndex")
                        .and_then(|v| v.as_i64())
                        .expect("eventLogIndex should be present in complete-move body");
                    assert_eq!(event_log_index, 0);
                }
                _ => {}
            }
        }
        assert!(found_complete_move, "expected a ct/complete-move event");
        Ok(())
    }

    /// The low-level listing of a function whose source no grammar here can
    /// read (`example.small`, which is not even on disk) still lists its
    /// lines: the range is the trace's own — from the function's line (7) to
    /// the last line a step of the call reached (8) — and its LAST line is in
    /// it. Before, such a function — every Noir one among them — listed
    /// nothing. Line 7 is the call site's step, which belongs to the caller,
    /// so the call lists line 8 alone.
    #[test]
    fn test_asm_listing_lines_come_from_the_trace_without_a_grammar() -> Result<(), Box<dyn Error>> {
        let db = setup_db_with_calls();
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        let mut a_key = None;
        for key in 0..8 {
            if let Some(call) = handler.reader.call(CallKey(key))
                && handler.reader.function(call.function_id).map(|f| f.name.as_str()) == Some("a")
            {
                a_key = Some(CallKey(key));
            }
        }
        let a_key = a_key.ok_or("the trace has a call of `a`")?;
        let lines = handler.load_steps_for_call(a_key)?;
        let listed: Vec<i64> = lines.keys().copied().collect();
        assert_eq!(listed, vec![8]);
        for (line, step_id) in lines.iter() {
            let step = handler.reader.step(*step_id).ok_or("a listed step is recorded")?;
            assert_eq!(step.line.0, *line);
            assert_eq!(step.call_key, a_key);
        }
        Ok(())
    }

    #[test]
    fn test_local_calltrace() -> Result<(), Box<dyn Error>> {
        let db = setup_db_with_calls();

        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));

        let calltrace_load_args = CalltraceLoadArgs {
            location: handler
                .reader
                .load_location(StepId(4), CallKey(-1), &mut handler.expr_loader),
            start_call_line_index: GlobalCallLineIndex(0),
            depth: 10,
            height: 10,
            raw_ignore_patterns: "".to_string(),
            auto_collapsing: true,
            optimize_collapse: true,
            render_call_line_index: 0,
            whole_tree: false,
        };
        let _call_lines = handler.load_local_calltrace(calltrace_load_args)?;

        // assert_eq!(parent_key, CallKey(0));
        // assert_eq!(calltrace.location.key, "1".to_string());
        // assert_eq!(calltrace.children.len(), 2);
        // let call_a = &calltrace.children[0];
        // let call_b = &calltrace.children[1];
        // assert_eq!(call_a.location.function_name, "a".to_string());
        // assert_eq!(call_a.location.key, "2".to_string());
        // assert_eq!(call_b.location.function_name, "b".to_string());
        // assert_eq!(call_b.location.key, "3".to_string());

        Ok(())
    }

    /// An rr recording's replay session is opened on its `rr/` folder; its
    /// `trace.ct` lies beside that folder.
    #[test]
    fn a_native_recording_s_container_is_found_beside_its_rr_folder() {
        let dir = tempfile::tempdir().unwrap();
        let rr = dir.path().join("rr");
        std::fs::create_dir(&rr).unwrap();
        let ct = dir.path().join("trace.ct");
        std::fs::write(&ct, b"").unwrap();
        assert_eq!(recording_container(&rr), Some(ct.clone()));
        assert_eq!(recording_container(dir.path()), Some(ct.clone()));
        assert_eq!(recording_container(&ct), Some(ct));
        assert_eq!(recording_container(&dir.path().join("missing")), None);
    }

    /// The Rust fixture's calls as the search finds them: `parse_row` five
    /// times under `main::main`, at stack depths that vary with the iterator
    /// code between them, then `split_by_key` and `mean` under `main::main`,
    /// and a recursive `fib` under the last `mean`.
    #[test]
    fn a_native_call_tree_nests_each_call_under_its_own_caller() {
        let hit = |name: &str, depth: usize, caller: Option<(&str, usize)>| NativeHit {
            name: name.into(),
            depth,
            caller: caller.map(|(n, d)| (n.to_string(), d)),
        };
        let main = Some(("main::main", 17));
        let hits = [
            hit("main::main", 17, None),
            hit("main::parse_row", 26, main),
            hit("main::parse_row", 28, main),
            hit("main::parse_row", 28, main),
            hit("main::split_by_key", 18, main),
            hit("main::mean", 18, main),
            hit("fib", 19, Some(("main::mean", 18))),
            hit("fib", 20, Some(("fib", 19))),
        ];
        assert_eq!(native_call_tree_depths(&hits), [0, 1, 1, 1, 1, 1, 2, 3]);
        assert_eq!(native_call_tree_depths(&[]), Vec::<usize>::new());
    }

    /// A Nim proc is searched by its own name, and only the program module's
    /// procs are the program's; C and Rust names are taken as they are.
    #[test]
    fn a_nim_proc_is_searched_by_its_name_and_module() {
        let main_unit = Path::new("/home/u/.cache/nim/main_d/@mmain.nim.c");
        let name = |n: &str| call_search_name(n, main_unit);
        assert_eq!(name("_ZN4main8parseRowE6string"), Some("main::parseRow".into()));
        assert_eq!(
            name("_ZN4main9summarizeE12OrderedTableI6string3seqI3intEE"),
            Some("main::summarize".into())
        );
        assert_eq!(
            name("_ZN4main4mainE"),
            Some("main::main".into()),
            "the program's `proc main`, not C's"
        );
        assert_eq!(name("_ZN4main10eqdestroy_E3seqI3intE"), None, "a lifetime hook");
        assert_eq!(name("_ZN6system7copyMemE7pointer7pointer"), None, "the runtime's");
        assert_eq!(name("nimFrame"), None, "a C helper");
        assert_eq!(name("NimMain"), None);
        let c_unit = Path::new("/w/main.c");
        assert_eq!(call_search_name("parse_value", c_unit), Some("parse_value".into()));
        assert_eq!(
            call_search_name("parse_row", Path::new("/w/main.rs")),
            Some("parse_row".into())
        );
        assert_eq!(
            call_search_name("{closure#0}", Path::new("/w/main.rs")),
            None,
            "a Rust closure"
        );
        assert_eq!(
            itanium_path("_ZN4main4meanE3seqI3intE"),
            Some(vec!["main".into(), "mean".into()])
        );
        assert_eq!(itanium_path("_ZN4mainE"), Some(vec!["main".into()]));
        assert_eq!(itanium_path("_ZN99tooshortE"), None);
        assert_eq!(itanium_path("mean"), None);
    }

    /// The program of an rr recording is the copy rr keeps in its trace folder
    /// first, then the binary where it was recorded; `trace_db_metadata.json`
    /// names it (`meta.dat` names a built program's source instead).
    #[test]
    fn a_native_recording_s_program_is_its_rr_copy_first() {
        let dir = tempfile::tempdir().unwrap();
        let rr = dir.path().join("rr");
        std::fs::create_dir(&rr).unwrap();
        std::fs::write(dir.path().join("trace.ct"), b"").unwrap();
        std::fs::write(
            dir.path().join("trace_db_metadata.json"),
            r#"{"program": "./main", "workdir": "/w"}"#,
        )
        .unwrap();
        for file in ["mmap_copy_5_main", "mmap_pack_0_libc.so.6", "mmap_copy_7_domain"] {
            std::fs::write(rr.join(file), b"").unwrap();
        }
        let (workdir, binaries) = native_program_binaries(&rr).unwrap();
        assert_eq!(workdir, PathBuf::from("/w"));
        assert_eq!(binaries, vec![rr.join("mmap_copy_5_main"), PathBuf::from("/w/./main")]);
    }

    /// A function name goes into a native call search's pattern as a literal,
    /// matched whole, and the pattern keeps literal prefixes for LLDB's
    /// function-entry filter.
    #[test]
    fn the_call_search_pattern_names_exactly_the_program_s_functions() {
        let names = ["mean", "parse_row", "main", "a.b"].map(String::from);
        let pattern = own_function_regex(&names);
        let re = regex::Regex::new(&pattern).unwrap();
        for name in ["mean", "main::parse_row", "main::mean(seq[float])", "main", "a.b"] {
            assert!(re.is_match(name), "{name} should match {pattern}");
        }
        for name in ["meaning", "parse_rows", "xmean", "__libc_start_main", "axb"] {
            assert!(!re.is_match(name), "{name} should not match {pattern}");
        }
        assert_ne!(
            crate::recreator_session::call_search_name_filter(&pattern).unwrap(),
            ".*",
            "the filter must not stop at every function"
        );
    }

    /// The `ct/load-calltrace-section` arguments the Python bridge sends
    /// (backend-manager `handle_py_calltrace`): no location, no collapsing.
    fn python_bridge_calltrace_args() -> CalltraceLoadArgs {
        CalltraceLoadArgs {
            location: Location::default(),
            start_call_line_index: GlobalCallLineIndex(0),
            depth: 10,
            height: 20,
            raw_ignore_patterns: "".to_string(),
            auto_collapsing: false,
            optimize_collapse: false,
            render_call_line_index: 0,
            whole_tree: true,
        }
    }

    /// A recording with no steps (a JS boundary recording opens as one) has
    /// an empty call tree, and `ct/load-calltrace-section` says so.
    ///
    /// It used to panic in `load_local_calltrace` (`expect()` on the current
    /// step's call), which on the replay-server killed the task thread
    /// without a response: `trace.calltrace()` never returned.
    #[test]
    fn calltrace_section_of_a_trace_with_no_steps_is_empty() -> Result<(), Box<dyn Error>> {
        let db = Db::new(&PathBuf::from("/test/workdir"));
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        assert!(handler.reader.first_step_id().is_none(), "the fixture has no steps");
        let (sender, receiver) = mpsc::channel();

        handler.load_calltrace_section(dap::Request::default(), python_bridge_calltrace_args(), sender)?;

        let mut responses = Vec::new();
        let mut updates = Vec::new();
        while let Ok(message) = receiver.try_recv() {
            match message {
                DapMessage::Response(r) => responses.push(r),
                DapMessage::Event(e) if e.event == "ct/updated-calltrace" => updates.push(e.body),
                _ => {}
            }
        }
        assert_eq!(responses.len(), 1, "exactly one response: {responses:?}");
        assert!(responses[0].success, "{:?}", responses[0]);
        for body in updates.iter().chain(std::iter::once(&responses[0].body)) {
            assert_eq!(body["callLines"], serde_json::json!([]), "{body}");
            assert_eq!(body["totalCallsCount"], 0, "{body}");
        }
        assert_eq!(updates.len(), 1, "one ct/updated-calltrace event");
        Ok(())
    }

    /// The `(function, depth)` of the `height` rows `ct/load-calltrace-section`
    /// serves from `start` on, read from its response.
    fn calltrace_section_rows(handler: &mut Handler, start: usize, height: usize) -> Vec<(String, i64)> {
        let (sender, receiver) = mpsc::channel();
        let args = CalltraceLoadArgs {
            start_call_line_index: GlobalCallLineIndex(start),
            height,
            ..python_bridge_calltrace_args()
        };
        handler
            .load_calltrace_section(dap::Request::default(), args, sender)
            .expect("ct/load-calltrace-section");
        let response = std::iter::from_fn(|| receiver.try_recv().ok())
            .find_map(|message| match message {
                DapMessage::Response(r) => Some(r),
                _ => None,
            })
            .expect("a response");
        response.body["callLines"]
            .as_array()
            .expect("callLines")
            .iter()
            .map(|row| {
                (
                    row["content"]["call"]["rawName"].as_str().unwrap_or("").to_string(),
                    row["depth"].as_i64().expect("a row depth"),
                )
            })
            .collect()
    }

    /// A materialized call trace is the whole call tree, and a row's depth is
    /// its depth in that tree. A section that holds only rows below the root
    /// keeps those depths: only the native call stack, whose callers above
    /// `main` are left out, counts from its visible root
    /// (`indent_from_the_visible_root`). The section is `a` and `b`, the two
    /// calls `start` makes, and ends before the `<end of program>` row, whose
    /// depth 0 would hide a section normalized to its shallowest row.
    #[test]
    fn materialized_calltrace_section_keeps_its_tree_depths() {
        let db = setup_db_with_calls();
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        let whole = calltrace_section_rows(&mut handler, 0, 20);
        let a = whole
            .iter()
            .position(|(name, _)| name == "a")
            .unwrap_or_else(|| panic!("no `a` row: {whole:?}"));
        let callees = whole[a..].iter().take(2).cloned().collect::<Vec<_>>();
        assert_eq!(
            callees,
            vec![("a".to_string(), 2), ("b".to_string(), 2)],
            "`a` and `b` are called from `start`, two levels below the root: {whole:?}"
        );
        assert_eq!(
            calltrace_section_rows(&mut handler, a, 2),
            callees,
            "a section of `a` and `b` keeps their tree depths"
        );
    }

    /// On a trace that has steps, a current position that is not one of them
    /// is refused with an error (a DAP error response), never a panic.
    #[test]
    fn calltrace_at_a_position_that_is_not_a_step_is_an_error() {
        let db = setup_db_with_calls();
        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));
        handler.step_id = StepId(handler.reader.step_count() as i64 + 10);

        let error = handler
            .load_local_calltrace(python_bridge_calltrace_args())
            .expect_err("a position past the last step is refused");
        assert!(
            error.to_string().contains("is not a source step"),
            "unexpected error: {error}"
        );
    }

    /// A collapse or an expansion at a position that is not a step leaves
    /// the tree alone, as the section read there refuses: it re-shapes the
    /// tree for its stop first (`Calltrace::reshape_if_stop_changed`), and
    /// the desktop's smart collapse has no call to shape around there. It
    /// must not panic the task thread.
    #[test]
    fn collapse_at_a_position_that_is_not_a_step_leaves_the_tree_alone() -> Result<(), Box<dyn Error>> {
        let mut handler: Handler = Handler::new(
            TraceKind::Materialized,
            RecreatorArgs::default(),
            Box::new(setup_db_with_calls()),
        );
        // A read at a real stop, with the desktop's shape, so the next
        // request has a shape to re-shape with.
        let args = local_calltrace_args(&mut handler, true);
        let before = listed_calls(&handler.load_local_calltrace(args)?);
        assert!(!before.is_empty(), "control: the read at a real stop lists calls");

        handler.step_id = StepId(handler.reader.step_count() as i64 + 10);
        collapse(&mut handler, CallKey(0))?;
        let (sender, _receiver) = mpsc::channel();
        handler.expand_calls(
            dap::Request::default(),
            CollapseCallsArgs {
                call_key: "0".to_string(),
                non_expanded_kind: CalltraceNonExpandedKind::Children,
                count: 0,
            },
            sender,
        )?;
        Ok(())
    }

    /// The first step recorded inside the call to `function_name` in
    /// `setup_db_with_calls`'s trace, with that call's key.
    fn first_step_in_call_to(handler: &Handler, function_name: &str) -> (StepId, CallKey) {
        for step in 0..handler.reader.step_count() as i64 {
            let Some(key) = handler.reader.call_key_for_step(StepId(step)) else {
                continue;
            };
            let Some(call) = handler.reader.call(key) else {
                continue;
            };
            let name = handler
                .reader
                .function(call.function_id)
                .map(|f| f.name.clone())
                .unwrap_or_default();
            if name == function_name {
                return (StepId(step), key);
            }
        }
        panic!("the fixture records no step inside `{function_name}`");
    }

    fn local_calltrace_args(handler: &mut Handler, auto_collapsing: bool) -> CalltraceLoadArgs {
        CalltraceLoadArgs {
            location: handler
                .reader
                .load_location(handler.step_id, CallKey(-1), &mut handler.expr_loader),
            start_call_line_index: GlobalCallLineIndex(0),
            depth: 10,
            height: 10,
            raw_ignore_patterns: "".to_string(),
            auto_collapsing,
            optimize_collapse: true,
            render_call_line_index: 0,
            whole_tree: false,
        }
    }

    /// Move the session to `step` as a real move does: the replay and
    /// `self.step_id` follow it, then `complete_move` reports the stop.
    fn move_to(handler: &mut Handler, step: StepId) -> Result<(), Box<dyn Error>> {
        let (sender, _receiver) = mpsc::channel();
        seek_to(handler, step.0)?;
        handler.complete_move(false, sender)?;
        Ok(())
    }

    /// `ct/collapse-calls` for `key`, as the front ends send it.
    fn collapse(handler: &mut Handler, key: CallKey) -> Result<(), Box<dyn Error>> {
        // The answer is not read here; the receiver is kept alive so the
        // handler's `respond_dap` has somewhere to send it.
        let (sender, _receiver) = mpsc::channel();
        handler.collapse_calls(
            dap::Request::default(),
            CollapseCallsArgs {
                call_key: key.0.to_string(),
                non_expanded_kind: CalltraceNonExpandedKind::Children,
                count: 0,
            },
            sender,
        )
    }

    /// The keys of the `Call` lines a section lists, each with whether that
    /// call hides its children.
    fn listed_calls(lines: &[CallLine]) -> Vec<(String, bool)> {
        lines
            .iter()
            .filter(|line| line.content.kind == CallLineContentKind::Call)
            .map(|line| (line.content.call.key.clone(), line.content.hidden_children))
            .collect()
    }

    /// A collapse made after a move survives the section read that follows
    /// it (codetracer-pm issue 2026-10-21 "on the native front ends, a
    /// call-trace collapse made after a move is undone by the next section
    /// read").
    ///
    /// The terminal and GPUI do not re-read a section they already hold after
    /// a move, so the first calltrace request at the new stop can be the
    /// collapse itself, with the read right behind it. The tree has to be
    /// re-shaped for the new stop BEFORE that collapse is applied: re-shaping
    /// on the read expands every call again and drops it. Both shapes are
    /// covered — the native front ends' (`auto_collapsing = false`) and the
    /// desktop's smart collapse (`auto_collapsing = true`).
    #[test]
    fn test_collapse_after_a_move_survives_the_next_section_read() -> Result<(), Box<dyn Error>> {
        for auto_collapsing in [false, true] {
            let mut handler = Handler::new(
                TraceKind::Materialized,
                RecreatorArgs::default(),
                Box::new(setup_db_with_calls()),
            );
            let (in_a, a_key) = first_step_in_call_to(&handler, "a");
            let (in_b, b_key) = first_step_in_call_to(&handler, "b");
            let start_key = handler
                .reader
                .call(b_key)
                .map(|c| c.parent_key)
                .expect("b has a parent");
            assert_ne!(a_key, b_key);

            // The pane is read once at a stop in `a` ...
            move_to(&mut handler, in_a)?;
            let args = local_calltrace_args(&mut handler, auto_collapsing);
            let before = listed_calls(&handler.load_local_calltrace(args)?);
            eprintln!("auto_collapsing={auto_collapsing} at a: {before:?}");
            assert!(
                before.contains(&(start_key.0.to_string(), false)),
                "control: `start` lists its children before the collapse: {before:?}"
            );

            // ... then the debugger moves into `b`, and the first calltrace
            // request at the new stop is the collapse of b's parent.
            move_to(&mut handler, in_b)?;
            collapse(&mut handler, start_key)?;
            let args = local_calltrace_args(&mut handler, auto_collapsing);
            let after = listed_calls(&handler.load_local_calltrace(args)?);
            eprintln!("auto_collapsing={auto_collapsing} after the collapse at b: {after:?}");

            assert!(
                after.contains(&(start_key.0.to_string(), true)),
                "auto_collapsing={auto_collapsing}: the collapsed `start` must hide its children: {after:?}"
            );
            for hidden in [a_key, b_key] {
                assert!(
                    !after.iter().any(|(key, _)| *key == hidden.0.to_string()),
                    "auto_collapsing={auto_collapsing}: call {hidden:?} must be hidden under the \
                     collapsed `start`: {after:?}"
                );
            }
        }
        Ok(())
    }

    /// The other half of the contract: a move to a different call still
    /// re-shapes the tree (Call-Trace-Pane.md § Smart Collapsing: "when the
    /// user jumps to a different location"), so a collapse made at an earlier
    /// stop does not outlive the move. With `auto_collapsing = false` the
    /// re-shape expands every call up to the requested depth.
    #[test]
    fn test_a_move_to_another_call_reshapes_the_tree() -> Result<(), Box<dyn Error>> {
        let mut handler = Handler::new(
            TraceKind::Materialized,
            RecreatorArgs::default(),
            Box::new(setup_db_with_calls()),
        );
        let (in_a, _) = first_step_in_call_to(&handler, "a");
        let (in_b, b_key) = first_step_in_call_to(&handler, "b");
        let start_key = handler
            .reader
            .call(b_key)
            .map(|c| c.parent_key)
            .expect("b has a parent");

        move_to(&mut handler, in_a)?;
        let args = local_calltrace_args(&mut handler, false);
        let _ = handler.load_local_calltrace(args)?;
        collapse(&mut handler, start_key)?;
        let args = local_calltrace_args(&mut handler, false);
        let collapsed = listed_calls(&handler.load_local_calltrace(args)?);
        assert!(
            collapsed.contains(&(start_key.0.to_string(), true)),
            "control: the collapse takes effect at its own stop: {collapsed:?}"
        );

        move_to(&mut handler, in_b)?;
        let args = local_calltrace_args(&mut handler, false);
        let reshaped = listed_calls(&handler.load_local_calltrace(args)?);
        assert!(
            reshaped.contains(&(start_key.0.to_string(), false))
                && reshaped.iter().any(|(key, _)| *key == b_key.0.to_string()),
            "a move into `b` re-expands its parent: {reshaped:?}"
        );
        Ok(())
    }

    /// `ct/load-locals` answers for the step the debugger is on — for
    /// JavaScript exactly as for every other language.
    ///
    /// The trace below is deliberately *sparse*: each step records only
    /// the binding its line wrote, which is the shape every JavaScript
    /// recording had before M37 (issue #602). JavaScript used to be
    /// special-cased in `Db::load_locals`, which compensated for that
    /// sparseness by unioning the whole frame's history into a
    /// last-write-wins map — so this test used to assert that step 1
    /// reports `a`, `b` (the call's arguments) and `x` together. That
    /// union attributed values recorded elsewhere in the frame to the
    /// step the user was stopped on; it is gone.
    ///
    /// The contract now is: report what this step recorded, nothing else.
    /// Completeness is the recorder's job — since M37 the JS recorder
    /// emits the full in-scope local set on every step, so a real
    /// recording still shows the parameters and every live binding here.
    /// See `tests/javascript_locals_dap_test.rs` for the end-to-end
    /// counterpart driven by the real recorder.
    #[test]
    fn test_js_load_locals_function_scope() -> Result<(), Box<dyn Error>> {
        let mut tracer = NonStreamingTraceWriter::new("example.js", &[]);
        let path = &PathBuf::from("/test/workdir/example.js");
        tracer.start(path, Line(1));

        let a_arg = tracer.arg("a", NONE_VALUE);
        let b_arg = tracer.arg("b", NONE_VALUE);

        let function_id = tracer.ensure_function_id("test", path, Line(1));
        tracer.register_call(function_id, vec![a_arg, b_arg]);

        tracer.register_step(path, Line(2));
        tracer.register_variable_with_full_value("x", NONE_VALUE);

        tracer.register_step(path, Line(3));
        tracer.register_variable_with_full_value("y", NONE_VALUE);

        let trace_metadata = TraceMetadata {
            recording_id: "01949fcc-7d92-7e9c-aaaa-bbbbbbbbbbbb".to_string(),
            workdir: PathBuf::from("/test/workdir"),
            program: "example.js".to_string(),
            args: vec![],
        };

        let mut db = Db::new(&trace_metadata.workdir);
        let mut trace_processor = TraceProcessor::new(&mut db);
        trace_processor.postprocess(&tracer.events).unwrap();

        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));

        // Read the locals reported at the step the handler is currently on.
        let locals_now = |handler: &mut Handler| -> Vec<String> {
            let (tx, rx) = std::sync::mpsc::channel();
            handler
                .load_locals(dap::Request::default(), task::CtLoadLocalsArguments::default(), tx)
                .expect("load_locals");
            match rx.recv() {
                Ok(DapMessage::Response(resp)) => {
                    let body: task::CtLoadLocalsResponseBody = serde_json::from_value(resp.body).unwrap();
                    let mut names: Vec<String> = body.locals.iter().map(|l| l.expression.clone()).collect();
                    names.sort();
                    names
                }
                other => panic!("Expected CtLoadLocalsResponseBody, got {other:?}"),
            }
        };

        // Step 1 recorded `x` and nothing else.
        handler.step_in(true)?;
        assert_eq!(
            locals_now(&mut handler),
            vec!["x".to_string()],
            "step 1 must report the binding step 1 recorded — `a`/`b` here would mean the \
             frame-history union is back"
        );

        // Step 2 recorded `y` and nothing else. In particular `x`, recorded
        // one step earlier, must not be carried forward by the backend.
        handler.step_in(true)?;
        assert_eq!(
            locals_now(&mut handler),
            vec!["y".to_string()],
            "step 2 must report the binding step 2 recorded, not step 1's"
        );

        Ok(())
    }

    // A manual tool, not a test: it checks a trace the caller names, and with
    // no trace named it has nothing to check. It used to return early and
    // count as passed in every run; it is ignored instead, and run on purpose
    // with `just test-valid-trace <trace-dir>`.
    #[test]
    #[ignore = "manual: run with `just test-valid-trace <trace-dir>` (sets CODETRACER_VALID_TEST_TRACE_DIR)"]
    fn manual_valid_trace() {
        let raw_path = env::var("CODETRACER_VALID_TEST_TRACE_DIR").unwrap_or_default();
        assert!(
            !raw_path.is_empty(),
            "CODETRACER_VALID_TEST_TRACE_DIR is not set: run `just test-valid-trace <trace-dir>`"
        );
        let path = &PathBuf::from(raw_path);
        // (&PathBuf::from("/home/user/codetracer-desktop/src/db-backend/example-trace/")
        let db = load_db_for_trace(path);
        let (sender, _r) = mpsc::channel(); // for now just artificial sender; not received

        let mut handler: Handler = Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db));

        // step-in from 1 to end(maybe also a parameter?)
        // on each step check validity, load locals, load callstack
        // eventually: loading local calltrace? or at least for first real call?
        // eventually: loading flow for new calls?
        // first version loading locals/callstack
        test_step_in_scenario(&mut handler, path, sender);
    }

    fn test_load_flow(handler: &mut Handler, _path: &Path, sender: Sender<DapMessage>) {
        handler
            .load_flow(
                dap::Request::default(),
                CtLoadFlowArguments {
                    flow_mode: FlowMode::Call,
                    location: handler.load_location(handler.step_id),
                },
                sender,
            )
            .unwrap();
    }

    fn test_step_in_scenario(handler: &mut Handler, path: &Path, sender: Sender<DapMessage>) {
        for i in 0..handler.reader.step_count() - 1 {
            // eprintln!("doing step-in {i}");
            handler.step_in(true).unwrap();
            assert_eq!(handler.step_id, StepId(i as i64 + 1));
            test_load_locals(handler, sender.clone());
            // test_load_callstack(handler);
            test_load_flow(handler, path, sender.clone());
        }
    }

    fn test_load_locals(handler: &mut Handler, sender: Sender<DapMessage>) {
        handler
            .load_locals(dap::Request::default(), task::CtLoadLocalsArguments::default(), sender)
            .unwrap();
    }

    // fn test_load_callstack(handler: &mut Handler) {
    //     handler.load_callstack(gen_task(TaskKind::LoadCallstack)).unwrap();
    // }

    fn gen_task(kind: TaskKind) -> Task {
        Task {
            kind,
            id: gen_task_id(kind),
        }
    }
    /// Open the CTFS materialized trace at `path` and return its populated
    /// `Db`. Used by db-backend unit tests that drive the handler against a
    /// pre-recorded `.ct` container. Legacy
    /// `trace.bin`/`trace.json`/`trace_metadata.json` triplets are no longer
    /// supported.
    fn load_db_for_trace(path: &Path) -> Db {
        let ct_path = if path.is_file() && path.extension().is_some_and(|ext| ext == std::ffi::OsStr::new("ct")) {
            path.to_path_buf()
        } else {
            std::fs::read_dir(path)
                .unwrap_or_else(|e| panic!("failed to read trace dir {}: {}", path.display(), e))
                .filter_map(|e| e.ok())
                .map(|e| e.path())
                .find(|p| p.is_file() && p.extension().is_some_and(|ext| ext == "ct"))
                .unwrap_or_else(|| panic!("no *.ct container found in {}", path.display()))
        };

        let reader = CTFSTraceReader::open(&ct_path)
            .unwrap_or_else(|e| panic!("CTFS open failed for {}: {}", ct_path.display(), e));
        // `materialized_db()` rehydrates the value table on the M24c production
        // lazy path (where `db().variables` is empty) so the handler built from
        // this cloned `Db` sees the full per-step values.
        reader.materialized_db()
    }

    fn setup_db() -> Db {
        // TODO: maybe source from a real program trace?
        let none_type = TypeRecord {
            kind: TypeKind::None,
            lang_type: "None".to_string(),
            specific_info: TypeSpecificInfo::None,
        };
        let struct_type = TypeRecord {
            kind: TypeKind::Struct,
            lang_type: "ExampleStruct".to_string(),
            specific_info: TypeSpecificInfo::Struct {
                fields: vec![FieldTypeRecord {
                    name: "a".to_string(),
                    type_id: TypeId(0),
                }],
            },
        };

        let trace: Vec<TraceLowLevelEvent> = vec![
            TraceLowLevelEvent::Path(PathBuf::from("/test/workdir")),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "<top-level>".to_string(),
            }),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
            TraceLowLevelEvent::Type(none_type),
            TraceLowLevelEvent::Type(struct_type),
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(1),
            }),
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(2),
            }),
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(3),
            }),
        ];
        let trace_metadata = TraceMetadata {
            recording_id: "01949fcc-7d92-7e9c-aaaa-bbbbbbbbbbbb".to_string(),
            workdir: PathBuf::from("/test/workdir"),
            program: "test".to_string(),
            args: vec![],
        };
        let mut db = Db::new(&trace_metadata.workdir);
        let mut trace_processor = TraceProcessor::new(&mut db);
        trace_processor.postprocess(&trace).unwrap();

        // eprintln!("{:#?}", db);
        db
    }

    fn setup_db_with_calls() -> Db {
        // TODO: maybe source from a real program trace?
        let mut tracer = NonStreamingTraceWriter::new("example.small", &[]);
        let path = &PathBuf::from("/test/workdir/example.small");
        tracer.start(path, Line(1));
        tracer.register_step(path, Line(1));
        tracer.register_step(path, Line(2));
        tracer.register_step(path, Line(3));

        tracer.register_step(path, Line(4));
        let start_function_id = tracer.ensure_function_id("start", path, Line(4));
        tracer.register_call(start_function_id, vec![]);

        tracer.register_step(path, Line(5));

        tracer.register_step(path, Line(7));
        let a_function_id = tracer.ensure_function_id("a", path, Line(7));
        tracer.register_call(a_function_id, vec![]);
        tracer.register_step(path, Line(8));
        tracer.register_return(NONE_VALUE);

        tracer.register_step(path, Line(6));
        let b_function_id = tracer.ensure_function_id("b", path, Line(10));
        tracer.register_call(b_function_id, vec![]);
        tracer.register_step(path, Line(11));
        tracer.register_return(NONE_VALUE);

        let trace_metadata = TraceMetadata {
            recording_id: "01949fcc-7d92-7e9c-aaaa-bbbbbbbbbbbb".to_string(),
            workdir: PathBuf::from("/test/workdir"),
            program: "example.small".to_string(),
            args: vec![],
        };

        let mut db = Db::new(&trace_metadata.workdir);
        let mut trace_processor = TraceProcessor::new(&mut db);
        trace_processor.postprocess(&tracer.events).unwrap();

        // eprintln!("{:#?}", db);
        db
    }

    fn setup_db_loop(size: usize) -> Db {
        let loop_steps = vec![
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(2),
            }),
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(3),
            }),
        ];
        let mut trace: Vec<TraceLowLevelEvent> = vec![
            TraceLowLevelEvent::Path(PathBuf::from("/test/workdir")),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "<top-level".to_string(),
            }),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
            TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(1),
            }),
        ];
        for _ in 0..size {
            trace.extend(loop_steps.clone())
        }
        let trace_metadata = TraceMetadata {
            recording_id: "01949fcc-7d92-7e9c-aaaa-bbbbbbbbbbbb".to_string(),
            workdir: PathBuf::from("/test/workdir"),
            program: "test".to_string(),
            args: vec![],
        };
        let mut db = Db::new(&trace_metadata.workdir);
        let mut trace_processor = TraceProcessor::new(&mut db);
        trace_processor.postprocess(&trace).unwrap();
        db
    }

    // Alternative Db setup
    fn setup_db_with_step_count(count: usize) -> Db {
        let mut events: Vec<TraceLowLevelEvent> = vec![];
        events.extend(vec![
            TraceLowLevelEvent::Path(PathBuf::from("/test/workdir")),
            TraceLowLevelEvent::Function(FunctionRecord {
                path_id: PathId(0),
                line: Line(1),
                name: "<top-level".to_string(),
            }),
            TraceLowLevelEvent::Call(CallRecord {
                function_id: FunctionId(0),
                args: vec![],
            }),
        ]);
        for i in 0..count {
            events.push(TraceLowLevelEvent::Step(StepRecord {
                path_id: PathId(0),
                line: Line(i as i64 + 1),
            }));
        }
        let trace = events;
        let trace_metadata = TraceMetadata {
            recording_id: "01949fcc-7d92-7e9c-aaaa-bbbbbbbbbbbb".to_string(),
            workdir: PathBuf::from("/test/workdir"),
            program: "test".to_string(),
            args: vec![],
        };
        let mut db = Db::new(&trace_metadata.workdir);
        let mut trace_processor = TraceProcessor::new(&mut db);
        trace_processor.postprocess(&trace).unwrap();

        // eprintln!("{:#?}", db);
        db
    }

    fn make_step_in() -> StepArg {
        StepArg {
            action: Action::StepIn,
            reverse: false,
            repeat: 0,
            complete: true,
            skip_internal: true,
            skip_no_source: false,
        }
    }

    // Individual tracesessions for earch tracepoint
    fn make_tracepoints_args(line: usize, id: usize) -> RunTracepointsArg {
        RunTracepointsArg {
            session: TraceSession {
                tracepoints: vec![Tracepoint {
                    tracepoint_id: id,
                    mode: TracepointMode::TracInlineCode,
                    line,
                    offset: -1,
                    is_changed: true,
                    name: "/test/workdir".to_string(),
                    expression: "log(test)".to_string(),
                    last_render: 0,
                    is_disabled: false,
                    results: vec![],
                    tracepoint_error: "".to_string(),
                    column: None,
                    log_message: None,
                }],
                found: vec![],
                last_count: 0,
                results: HashMap::default(),
                id: 0,
            },
            stop_after: 0,
            with_locals: true,
        }
    }

    // One TraceSession with a Vec<Tracepoint>
    fn make_tracepoints_with_count(count: usize) -> RunTracepointsArg {
        let mut tracepoints: Vec<Tracepoint> = vec![];
        for i in 0..count {
            tracepoints.push(Tracepoint {
                tracepoint_id: i,
                mode: TracepointMode::TracInlineCode,
                line: i + 1,
                offset: -1,
                is_changed: true,
                name: "/test/workdir".to_string(),
                expression: "log(test)".to_string(),
                last_render: 0,
                is_disabled: false,
                results: vec![],
                tracepoint_error: "".to_string(),
                column: None,
                log_message: None,
            });
        }

        RunTracepointsArg {
            session: TraceSession {
                tracepoints,
                found: vec![],
                last_count: 0,
                results: HashMap::default(),
                id: 0,
            },
            stop_after: 0,
            with_locals: true,
        }
    }

    // One TraceSession with a Vec<Tracepoint>
    fn make_multiple_tracepoints_with_multiline_logs(iterations: usize, size: usize) -> RunTracepointsArg {
        let mut tracepoints: Vec<Tracepoint> = vec![];
        let mut expression: String = "".to_string();
        for _ in 0..size {
            expression += "log(asd)\n"
        }
        for i in 0..iterations {
            tracepoints.push(Tracepoint {
                tracepoint_id: i,
                mode: TracepointMode::TracInlineCode,
                line: i + 1,
                offset: -1,
                is_changed: true,
                name: "/test/workdir".to_string(),
                expression: expression.to_string(),
                last_render: 0,
                is_disabled: false,
                results: vec![],
                tracepoint_error: "".to_string(),
                column: None,
                log_message: None,
            });
        }

        RunTracepointsArg {
            session: TraceSession {
                tracepoints,
                found: vec![],
                last_count: 0,
                results: HashMap::default(),
                id: 0,
            },
            stop_after: 0,
            with_locals: true,
        }
    }
}

#[cfg(test)]
mod event_load_search_tests {
    use super::*;
    use crate::chronology::{EventCategory, EventImportance};
    use crate::correlation_markers::MarkerDirection;
    use codetracer_trace_types::EventLogKind;

    fn sample_event() -> ProgramEvent {
        ProgramEvent {
            kind: EventLogKind::TraceLogEvent,
            semantic_kind: "gossipsub".to_string(),
            content: "Published beacon block root 0xdeadbeef".to_string(),
            rr_event_id: 7,
            high_level_path: "beacon_chain/gossip.nim".to_string(),
            high_level_line: 120,
            metadata: r#"{"direction":"send","boundary":"block-gossip"}"#.to_string(),
            bytes: 38,
            stdout: false,
            direct_location_rr_ticks: 4200,
            tracepoint_result_index: -1,
            event_index: 3,
            base64_encoded: false,
            max_rr_ticks: 9000,
            source_generation: 0,
            source_digest: String::new(),
            importance: EventImportance::HighLevel,
            category: EventCategory::P2p,
            schema_id: "p2p".to_string(),
            process_name: "cl_0_nimbus".to_string(),
            span_id: 0,
            duration_ms: 0,
            response_size: 0,
            status_label: "DELIVERED".to_string(),
            status_tone: "success".to_string(),
            fields: vec![
                ("p2p.topic".to_string(), "/eth2/beacon_block".to_string()),
                ("slot".to_string(), "42".to_string()),
            ],
            custom_html: String::new(),
            start_geid: 0,
        }
    }

    #[test]
    fn event_matches_search_covers_message_category_process_marker_and_fields() {
        let ev = sample_event();
        let marker_row = MarkerEventRow {
            event_index: 3,
            marker_id: 1,
            boundary_id: "block-gossip".to_string(),
            direction: MarkerDirection::Send.as_str().to_string(),
            key_text: "block_root".to_string(),
            key_value: "0xCafeBabe".to_string(),
            show_text: Some("summary".to_string()),
            show_value: Some("Slot 42 Proposal".to_string()),
            description: Some("Beacon gossip broadcast".to_string()),
            format: Some("summary:80".to_string()),
            source_path: "beacon_chain/gossip.nim".to_string(),
            source_line: 120,
            step_id: 4200,
        };
        let mtext = marker_search_text(&marker_row);

        // Message (case-insensitive)
        assert!(event_matches_search(&ev, Some(&mtext), "deadbeef"));
        // Category
        assert!(event_matches_search(&ev, Some(&mtext), "p2p"));
        // Process name
        assert!(event_matches_search(&ev, Some(&mtext), "cl_0_nimbus"));
        // Correlation key name & value
        assert!(event_matches_search(&ev, Some(&mtext), "block_root"));
        assert!(event_matches_search(&ev, Some(&mtext), "cafebabe"));
        // Structured field key & value
        assert!(event_matches_search(&ev, Some(&mtext), "p2p.topic"));
        assert!(event_matches_search(&ev, Some(&mtext), "beacon_block"));
        // Status label
        assert!(event_matches_search(&ev, Some(&mtext), "delivered"));
        // Non-matching needle
        assert!(!event_matches_search(&ev, Some(&mtext), "unrelated-token"));
    }

    #[test]
    fn decode_event_log_marker_payload_accepts_milestone_kind() {
        let mut ev = sample_event();
        ev.metadata = r#"{"kind":"milestone","boundary_id":"eth-slot"}"#.to_string();
        ev.content = r#"{"key":"12","show":"Slot 12 · Epoch 0"}"#.to_string();
        let decoded = decode_event_log_marker_payload(&ev, 9);
        assert!(decoded.is_some(), "milestone payload decodes");
        if let Some(decoded) = decoded {
            assert_eq!(decoded.direction, MarkerDirection::Milestone);
            assert_eq!(decoded.boundary_id, "eth-slot");
            assert_eq!(decoded.key_value, "12");
            assert_eq!(decoded.show_value.as_deref(), Some("Slot 12 · Epoch 0"));
        }
    }
}

// TODO:
// * load-locals
//   * convert ValueRecord to Value
//   * optionally more kinds of Values
// * event-load/event jump
// * stepping/line jump
//   * step-in
//   * step-out
//   * next (and same for reverse but back)
// * ?break/continue
// * ?callstack/calltrace
//   * eventually if non-full traces, direct callstack in trace?
//   * fuller calltrace interface? maybe discuss with team?
//   * multiple trees if separate parts recorded?
// * ?filters
//   * eventually ct libs used inside programs?
// * build/MR/try?
// * languages:
//   * python/nim/php/java/perl/lua/javascript/other
//
// * later potentially:
//   * tracepoint?
//     * for now maybe only existing locals/combos of them e.g. a.b
//   * flow
//     * for now extracting just more for names on each line
//     * eventually a mini-lib for branches/loops from rust and logic
//       * reuse from python? or for now have 2 impls?
//   * multi-process:
//     * process/thread id
//     * different calltraces/callstacks based on that
//     * eventually jumps/phases?
// * potentially later in future:
//   * queries: e.g. if variable > 5 and in calltree x
//   * exceptions/signal/return values more special
//   * async?

/// `ct/async-links` / `ct/step-into-async` over recordings built from real
/// thread primitives (`ThreadStart` / `ThreadSwitch` / `ThreadExit`) and real
/// GDScript coroutine markers, through the production `TraceProcessor`,
/// `Handler` and `AsyncLinkIndex`. No mocks.
#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod async_link_tests {
    use std::path::PathBuf;
    use std::sync::mpsc;

    use super::*;
    use crate::async_continuation::{
        AsyncLinkOutcome, TraceFingerprint, cache_path_for, load_cached_links, save_cached_links,
    };
    use crate::trace_processor::TraceProcessor;
    use codetracer_trace_types::{
        CallRecord, EventLogKind, FunctionId, FunctionRecord, RecordEvent, ReturnRecord, StepRecord, ThreadId,
        TraceLowLevelEvent, TypeId, TypeKind, TypeRecord, TypeSpecificInfo, ValueRecord,
    };

    fn none_type() -> TraceLowLevelEvent {
        TraceLowLevelEvent::Type(TypeRecord {
            kind: TypeKind::None,
            lang_type: "None".to_string(),
            specific_info: TypeSpecificInfo::None,
        })
    }

    fn step(line: i64) -> TraceLowLevelEvent {
        TraceLowLevelEvent::Step(StepRecord {
            path_id: PathId(0),
            line: Line(line),
        })
    }

    fn call(function: usize) -> TraceLowLevelEvent {
        TraceLowLevelEvent::Call(CallRecord {
            function_id: FunctionId(function),
            args: vec![],
        })
    }

    fn ret() -> TraceLowLevelEvent {
        TraceLowLevelEvent::Return(ReturnRecord {
            return_value: ValueRecord::None { type_id: TypeId(0) },
        })
    }

    fn function(name: &str, line: i64) -> TraceLowLevelEvent {
        TraceLowLevelEvent::Function(FunctionRecord {
            path_id: PathId(0),
            line: Line(line),
            name: name.to_string(),
        })
    }

    /// `main` spawns two threads that run concurrently (2, 3), joins them,
    /// then spawns two more (4, 5) — a second, SEQUENTIAL fan-out in the same
    /// call — and finally a thread 6 that exits before it ever runs.
    ///
    /// Each thread runs one positioned entry step (L20) before its `worker`
    /// call, because `TraceProcessor` assigns the step preceding a `Call` to the
    /// callee.
    ///
    /// ```text
    /// step     thread  what
    ///  0,1      1      main L2, L3            start(2) @1
    ///  2        1      main L4                start(3) @2
    ///  3,4,5    2      worker L20, L21, L22   exit(2) @5
    ///  6,7,8    3      worker L20, L21, L22   exit(3) @8
    ///  9        1      main L5  (join 1)      start(4) @9
    ///  10       1      main L6                start(5) @10
    ///  11,12    4      worker L20, L21        exit(4) @12
    ///  13,14    5      worker L20, L21        exit(5) @14
    ///  15       1      main L7  (join 2)      start(6) @15, exit(6)
    ///  16       1      main L8
    /// ```
    fn threaded_db() -> Db {
        use TraceLowLevelEvent::{ThreadExit, ThreadStart, ThreadSwitch};
        let t = ThreadId;
        let mut trace = vec![
            TraceLowLevelEvent::Path(PathBuf::from("/w/prog.rs")),
            function("main", 1),
            function("worker", 20),
            none_type(),
            call(0),
            ThreadStart(t(1)),
            step(2),
            step(3),
            ThreadStart(t(2)),
            step(4),
            ThreadStart(t(3)),
        ];
        for (tid, lines) in [(2u64, vec![21, 22]), (3, vec![21, 22])] {
            trace.push(ThreadSwitch(t(tid)));
            trace.push(step(20));
            trace.push(call(1));
            trace.extend(lines.into_iter().map(step));
            trace.push(ret());
            trace.push(ThreadExit(t(tid)));
        }
        trace.extend([
            ThreadSwitch(t(1)),
            step(5),
            ThreadStart(t(4)),
            step(6),
            ThreadStart(t(5)),
        ]);
        for tid in [4u64, 5] {
            trace.extend([
                ThreadSwitch(t(tid)),
                step(20),
                call(1),
                step(21),
                ret(),
                ThreadExit(t(tid)),
            ]);
        }
        trace.extend([
            ThreadSwitch(t(1)),
            step(7),
            ThreadStart(t(6)),
            ThreadExit(t(6)),
            step(8),
        ]);
        let mut db = Db::new(&PathBuf::from("/w"));
        TraceProcessor::new(&mut db).postprocess(&trace).unwrap();
        db
    }

    fn handler(db: Db) -> Handler {
        Handler::new(TraceKind::Materialized, RecreatorArgs::default(), Box::new(db))
    }

    fn seek(handler: &mut Handler, step: i64) {
        handler.replay.jump_to(StepId(step)).unwrap();
        handler.step_id = handler.replay.current_step_id();
    }

    fn request(command: &str) -> dap::Request {
        dap::Request {
            base: dap::ProtocolMessage {
                seq: 1,
                type_: "request".to_string(),
            },
            command: command.to_string(),
            arguments: serde_json::Value::Null,
        }
    }

    fn response_body(receiver: &mpsc::Receiver<DapMessage>, command: &str) -> serde_json::Value {
        while let Ok(message) = receiver.try_recv() {
            if let DapMessage::Response(response) = message
                && response.command == command
            {
                return response.body;
            }
        }
        panic!("no `{command}` response");
    }

    fn step_into_async(handler: &mut Handler, args: serde_json::Value) -> serde_json::Value {
        let (sender, receiver) = mpsc::channel();
        handler
            .step_into_async(request("ct/step-into-async"), args, sender)
            .unwrap();
        response_body(&receiver, "ct/step-into-async")
    }

    #[test]
    fn thread_events_are_not_program_events() {
        let db = threaded_db();
        assert!(
            db.events.iter().all(|e| !e.content.starts_with("ct-async-")),
            "thread primitives leaked into the Event Log list: {:?}",
            db.events
        );
        // 6 starts, 6 switches, 5 exits (the main thread never exits).
        assert_eq!(db.thread_events.len(), 17, "{:?}", db.thread_events);
    }

    #[test]
    fn os_thread_links_and_two_sequential_fan_outs_form_two_groups() {
        let mut handler = handler(threaded_db());
        let index = handler.async_link_index();
        let linked: Vec<(i64, i64, u64)> = index
            .links
            .iter()
            .filter(|l| l.outcome == AsyncLinkOutcome::Linked)
            .map(|l| (l.registration.step_id.0, l.continuation.step_id.0, l.async_thread_id))
            .collect();
        assert_eq!(linked, vec![(1, 3, 2), (2, 6, 3), (9, 11, 4), (10, 13, 5)]);
        let unresolved: Vec<_> = index
            .links
            .iter()
            .filter(|l| l.outcome == AsyncLinkOutcome::Unresolved)
            .map(|l| (l.registration.step_id.0, l.async_thread_id))
            .collect();
        assert_eq!(unresolved, vec![(15, 6)], "thread 6 exited without running");
        assert!(index.summaries.iter().all(|s| s.concurrency_model == "os_thread"));
        assert!(index.summaries.iter().all(|s| s.link_type == "fork"));

        // Two groups — the fan-outs are sequential and must not merge.
        assert_eq!(index.groups.len(), 2, "{:#?}", index.groups);
        let g0 = &index.groups[0];
        let g1 = &index.groups[1];
        assert_eq!(g0.branches.iter().map(|b| b.thread_id).collect::<Vec<_>>(), vec![2, 3]);
        assert_eq!(g1.branches.iter().map(|b| b.thread_id).collect::<Vec<_>>(), vec![4, 5]);
        assert_ne!(g0.id, g1.id);
        assert_eq!(g0.parent_function, "main");
        assert_eq!((g0.fork_step_id, g0.join_step_id), (1, 9));
        assert_eq!((g1.fork_step_id, g1.join_step_id), (9, 15));
        assert_eq!(g0.join_line, 5);
        // Branch ends from the threads' exits (the in-memory reader has no
        // call-run index).
        assert_eq!(
            g0.branches.iter().map(|b| b.end_step_id).collect::<Vec<_>>(),
            vec![5, 8]
        );
        assert_eq!(g0.branches[0].entry_function, "worker");
        assert_eq!(g0.branches[0].call_key_count, 1);
        assert!(!g0.branches[0].call_keys_truncated);
        // Every branch link names its group; nothing else does.
        for g in &index.groups {
            for b in &g.branches {
                let s = index.summaries.iter().find(|s| s.id == b.link_id).unwrap();
                assert_eq!(s.fork_group_id.as_deref(), Some(g.id.as_str()));
            }
        }
        assert_eq!(index.summaries.iter().filter(|s| s.fork_group_id.is_some()).count(), 4);
    }

    #[test]
    fn async_links_response_carries_links_and_groups() {
        let mut handler = handler(threaded_db());
        seek(&mut handler, 1);
        let (sender, receiver) = mpsc::channel();
        handler.async_links(request("ct/async-links"), sender).unwrap();
        let body = response_body(&receiver, "ct/async-links");
        assert_eq!(body["hasAsync"], true);
        assert_eq!(body["links"].as_array().unwrap().len(), 5);
        assert_eq!(body["forkJoinGroups"].as_array().unwrap().len(), 2);
        let branch = &body["forkJoinGroups"][0]["branches"][0];
        assert!(branch["callKeyCount"].is_u64() && branch["callKeysTruncated"].is_boolean());
        assert!(body["links"][0]["forkGroupId"].is_string());
        assert_eq!(body["currentLinksFrom"][0]["registrationStep"], 1);
    }

    #[test]
    fn the_session_reads_the_same_index() {
        let mut handler = handler(threaded_db());
        let index = handler.async_link_index();
        let session = handler
            .replay
            .as_any_mut()
            .downcast_mut::<MaterializedReplaySession>()
            .unwrap();
        assert_eq!(session.continuation_links(), index.paired_links());
        assert!(Arc::ptr_eq(&index, &handler.async_link_index()), "the index is reused");
    }

    #[test]
    fn forward_step_into_async_follows_the_registration_here() {
        let mut handler = handler(threaded_db());
        seek(&mut handler, 1);
        let body = step_into_async(&mut handler, serde_json::json!({"direction": "forward"}));
        assert_eq!(body["status"], "linked", "{body}");
        assert_eq!(body["moved"], true);
        assert_eq!(handler.step_id, StepId(3));
    }

    #[test]
    fn forward_step_into_async_never_moves_backward() {
        // At step 16 every registration of `main` lies behind; the old frame
        // fallback jumped back to an earlier continuation.
        let mut handler = handler(threaded_db());
        seek(&mut handler, 16);
        let body = step_into_async(&mut handler, serde_json::json!({"direction": "forward"}));
        assert_eq!(body["status"], "none", "{body}");
        assert_eq!(body["moved"], false);
        assert_eq!(handler.step_id, StepId(16));
    }

    #[test]
    fn forward_step_into_async_from_a_frame_takes_the_next_registration() {
        // Step 0 registers nothing; the next registration in `main` is the
        // spawn at step 1, whose thread runs at 3.
        let mut handler = handler(threaded_db());
        seek(&mut handler, 0);
        let body = step_into_async(&mut handler, serde_json::json!({"direction": "forward"}));
        assert_eq!(body["moved"], true, "{body}");
        assert_eq!(handler.step_id, StepId(3));
    }

    #[test]
    fn unresolved_step_into_async_stays_put_with_a_reason() {
        let mut handler = handler(threaded_db());
        seek(&mut handler, 15);
        let body = step_into_async(&mut handler, serde_json::json!({"direction": "forward"}));
        assert_eq!(body["status"], "unresolved", "{body}");
        assert_eq!(body["moved"], false);
        assert!(body["reason"].as_str().unwrap().contains("never resumed"));
        assert_eq!(handler.step_id, StepId(15));
    }

    #[test]
    fn reverse_step_into_async_exact_and_frame_fallback() {
        let mut handler = handler(threaded_db());
        seek(&mut handler, 3);
        let body = step_into_async(&mut handler, serde_json::json!({"direction": "reverse"}));
        assert_eq!(body["moved"], true, "{body}");
        assert_eq!(handler.step_id, StepId(1));

        // Inside thread 2's worker, after its first step: back to the spawn.
        seek(&mut handler, 4);
        let body = step_into_async(&mut handler, serde_json::json!({"reverse": true}));
        assert_eq!(body["moved"], true, "{body}");
        assert_eq!(handler.step_id, StepId(1));

        // Reverse never moves forward: at step 0 nothing resumed into `main`.
        seek(&mut handler, 0);
        let body = step_into_async(&mut handler, serde_json::json!({"direction": "reverse"}));
        assert_eq!(body["status"], "none", "{body}");
        assert_eq!(handler.step_id, StepId(0));
    }

    /// A GDScript-style recording whose coroutine context is reused: two
    /// pending suspends (steps 1, 2) share context 0x1 when it resumes at 4.
    fn ambiguous_db() -> Db {
        let marker = |content: &str, metadata: &str| {
            TraceLowLevelEvent::Event(RecordEvent {
                kind: EventLogKind::TraceLogEvent,
                metadata: metadata.to_string(),
                content: content.to_string(),
            })
        };
        let mut trace = vec![
            TraceLowLevelEvent::Path(PathBuf::from("/w/co.gd")),
            function("f", 1),
            none_type(),
            call(0),
        ];
        trace.extend((2..8).map(step));
        trace.extend([
            marker("ct-async-suspend:gdscript-coroutine", "0x1 1"),
            marker("ct-async-suspend:gdscript-coroutine", "0x1 2"),
            marker("ct-async-resume:gdscript-coroutine", "0x1 4"),
        ]);
        let mut db = Db::new(&PathBuf::from("/w"));
        TraceProcessor::new(&mut db).postprocess(&trace).unwrap();
        db
    }

    #[test]
    fn ambiguous_step_into_async_offers_candidates_and_a_chosen_link_moves() {
        let mut handler = handler(ambiguous_db());
        seek(&mut handler, 1);
        let body = step_into_async(&mut handler, serde_json::json!({"direction": "forward"}));
        assert_eq!(body["status"], "ambiguous", "{body}");
        assert_eq!(body["moved"], false);
        let candidates = body["candidates"].as_array().unwrap();
        assert_eq!(candidates.len(), 1);
        assert_eq!(handler.step_id, StepId(1));

        let link_id = candidates[0]["id"].as_u64().unwrap();
        let body = step_into_async(&mut handler, serde_json::json!({"linkId": link_id}));
        assert_eq!(body["moved"], true, "{body}");
        assert_eq!(handler.step_id, StepId(4));

        // Ambiguous links are never fork-join branches.
        assert!(handler.async_link_index().groups.is_empty());
    }

    #[test]
    fn origin_hop_follows_only_a_same_function_await() {
        use crate::expr_loader::ExprLoader;
        // `f` suspends at step 2 and its resumed portion (a second frame of
        // `f`, as GDScript records it) resumes at step 5; `g`'s frame resumes
        // (step 7) a context registered in `f`.
        let marker = |content: &str, metadata: &str| {
            TraceLowLevelEvent::Event(RecordEvent {
                kind: EventLogKind::TraceLogEvent,
                metadata: metadata.to_string(),
                content: content.to_string(),
            })
        };
        // A positioned step precedes every call: TraceProcessor assigns it to
        // the callee as the call's entry step.
        let trace = vec![
            TraceLowLevelEvent::Path(PathBuf::from("/w/co.gd")),
            function("<toplevel>", 1),
            function("f", 2),
            function("g", 10),
            none_type(),
            call(0),
            step(1), // 0  f#1 entry
            call(1),
            step(3), // 1
            step(4), // 2  suspend in f
            ret(),
            step(1), // 3  f#2 entry
            call(1),
            step(5), // 4
            step(6), // 5  resume in f (second frame)
            ret(),
            step(1), // 6  g entry
            call(2),
            step(11), // 7 resume of a context registered in f, inside g
            ret(),
            marker("ct-async-suspend:gdscript-coroutine", "0xa 2"),
            marker("ct-async-resume:gdscript-coroutine", "0xa 5"),
            marker("ct-async-suspend:gdscript-coroutine", "0xb 2"),
            marker("ct-async-resume:gdscript-coroutine", "0xb 7"),
        ];
        let mut db = Db::new(&PathBuf::from("/w"));
        TraceProcessor::new(&mut db).postprocess(&trace).unwrap();
        let mut handler = handler(db);
        let _ = handler.async_link_index();
        let session = handler
            .replay
            .as_any_mut()
            .downcast_mut::<MaterializedReplaySession>()
            .unwrap();
        let mut loader = ExprLoader::new(CoreTrace::default());
        let frame_of = |s: i64| session.reader.call_key_for_step(StepId(s)).unwrap();
        let f_resumed = frame_of(5);
        let g = frame_of(7);
        assert_ne!(frame_of(2), f_resumed, "suspend and resume are two frames");
        assert_ne!(f_resumed, g);
        let hop = session.resolve_async_continuation_origin_hop(f_resumed, StepId(5), &mut loader, None);
        assert_eq!(hop.map(|h| h.0), Some(StepId(2)), "the same coroutine's await is a hop");
        let hop = session.resolve_async_continuation_origin_hop(g, StepId(7), &mut loader, None);
        assert!(
            hop.is_none(),
            "a continuation in another function is not a hop: {hop:?}"
        );
    }

    fn scratch_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("ct-async-index-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("trace.ct"), b"stand-in container").unwrap();
        dir
    }

    #[test]
    fn the_index_uses_a_valid_cache_and_rejects_a_stale_one() {
        let dir = scratch_dir("cache");
        let mut first = handler(threaded_db());
        first.set_trace_folder(&dir);
        let built = first.async_link_index();
        assert!(!built.from_cache);
        assert!(cache_path_for(&dir).is_file(), "the cache is written beside the trace");

        let mut second = handler(threaded_db());
        second.set_trace_folder(&dir);
        let cached = second.async_link_index();
        assert!(cached.from_cache, "a cache for this very trace is used");
        assert_eq!(cached.links, built.links);
        assert_eq!(cached.groups, built.groups);

        // A cache with this trace's header but a step past its end is refused
        // and recomputed — its ids never reach a jump.
        let reader = second.reader.clone();
        let fp = TraceFingerprint::compute(
            reader.step_count(),
            reader.event_count(),
            reader.thread_events().len(),
            &dir,
        );
        let mut bad = built.links.clone();
        bad[0].continuation.step_id = StepId(10_000);
        save_cached_links(&dir, &fp, &bad).unwrap();
        assert!(load_cached_links(&dir, &fp).is_none());
        let mut third = handler(threaded_db());
        third.set_trace_folder(&dir);
        let rebuilt = third.async_link_index();
        assert!(!rebuilt.from_cache);
        assert_eq!(rebuilt.links, built.links);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
