//! M24 — `SessionHandler`: thin multiplexer over per-trace
//! single-trace `Handler`s.
//!
//! Spec reference: Value-Origin-Tracking GUI doc § 14.1 + M24 milestone.
//!
//! ## Routing model
//!
//! A multi-trace debugging session presents a **flat thread list** to
//! the DAP client. Each `[[trace]]` entry in `session.toml` contributes
//! its own threads, prefixed by the entry's `default_thread_prefix`
//! (`fe:thread-1`, `be:thread-1`, ...). Under the hood, the
//! `SessionHandler` resolves the per-thread DAP request to the
//! correct trace's single-trace [`crate::dap_handler::Handler`].
//!
//! The composed thread id is encoded as:
//!
//! ```text
//! composed_thread_id = (trace_slot << 24) | inner_thread_id
//! ```
//!
//! The high 8 bits identify the trace slot (manifest order) and the
//! low 24 bits carry the inner thread id as returned by the trace's
//! own `Handler::threads` response. This shape gives us:
//!
//! - **Backwards compat**: trace slot 0 with inner thread id 1 maps to
//!   composed id 1 — exactly what single-trace clients see today. The
//!   M24 `test_session_handler_single_trace_backcompat` verifies this.
//! - **Ample headroom**: 24 bits = 16 M inner threads per trace, and
//!   8 bits = 256 simultaneous traces per session. The spec § 14.1
//!   example pairs at most a handful of traces, so we are nowhere
//!   close to the budget.
//!
//! The encoding is bidirectional: `decompose_thread_id` extracts the
//! slot + inner id from any composed id so DAP requests can be
//! dispatched without lookups.
//!
//! ## What is NOT here
//!
//! The single-trace `Handler` code is unchanged — the M24 deliverables
//! explicitly call this out as a constraint. `SessionHandler` only
//! provides routing primitives and the `ct/listProcesses` payload;
//! every DAP request whose semantics are unchanged still flows through
//! the existing `Handler` methods on the routed trace.

use std::collections::HashMap;

use crate::correlation_index::{MarkerEventView, PairIndex};

use crate::dap_handler::Handler;
use crate::sequence_diagram::{StreamingSequenceModel, load_topology_languages, participant_from_trace_entry};
use crate::sequence_diagram_config::{
    LoadedSequenceDiagramConfig, discover_sequence_diagram_configs, find_sequence_diagram_config,
};
use crate::session_manifest::{RecordingId, SessionManifest, TraceEntry};

/// Trace slot — the position of a `[[trace]]` entry in the manifest.
/// `u8` because we encode it in the high 8 bits of the composed
/// thread id.
pub type TraceSlot = u8;

/// Maximum number of traces a single session can host before the
/// composed-id encoding wraps. Kept as a `const` so tests can pin the
/// budget against accidental shrinkage.
pub const MAX_TRACES_PER_SESSION: usize = 256;

/// Bit shift used to pack the trace slot into the high bits of the
/// composed thread id. Kept distinct so the encoder + decoder stay in
/// sync if the budget is widened later.
pub const TRACE_SLOT_SHIFT: u32 = 24;

/// Mask covering the inner-thread bits. `((1 << TRACE_SLOT_SHIFT) - 1)`.
pub const INNER_THREAD_MASK: u64 = (1u64 << TRACE_SLOT_SHIFT) - 1;

/// Compose a session-wide thread id from a trace slot + inner thread id.
///
/// Returns `None` when either component exceeds its budget, which is
/// the M24 boundary: rather than silently corrupt routing, we surface
/// the limit to the caller and the DAP server returns an error.
pub fn compose_thread_id(slot: TraceSlot, inner: u32) -> Option<i64> {
    if u64::from(inner) > INNER_THREAD_MASK {
        return None;
    }
    let composed = (u64::from(slot) << TRACE_SLOT_SHIFT) | u64::from(inner);
    i64::try_from(composed).ok()
}

/// Decompose a session-wide thread id back into `(slot, inner)`.
/// The decomposition is total — every i64 maps to some `(slot,
/// inner)` pair; the caller validates `slot` against the session's
/// trace count.
pub fn decompose_thread_id(composed: i64) -> (TraceSlot, u32) {
    // Negative thread ids should never appear in practice; clamping to 0
    // keeps the decoder total and matches the legacy `id == 1`
    // behaviour for the backwards-compat path (where the renderer
    // sometimes sends 0).
    let composed_u = composed.max(0) as u64;
    let inner = (composed_u & INNER_THREAD_MASK) as u32;
    let slot_u = composed_u >> TRACE_SLOT_SHIFT;
    let slot = if slot_u > u64::from(TraceSlot::MAX) {
        TraceSlot::MAX
    } else {
        slot_u as TraceSlot
    };
    (slot, inner)
}

/// Per-slot snapshot for the `ct/listProcesses` response. The
/// frontend renders one process-tree row per entry.
///
/// M29 — `Serialize` / `Deserialize` derives + `camelCase` rename so
/// the Nim `SessionVM.processTree` reader can ingest the JSON wire
/// shape without additional translation. `defaultThreadPrefix`
/// becomes `defaultThreadPrefix` on the wire, etc.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all(serialize = "camelCase", deserialize = "camelCase"))]
pub struct ProcessListEntry {
    pub recording_id: String,
    pub role: String,
    pub default_thread_prefix: String,
    pub thread_count: u32,
    pub thread_ids: Vec<i64>,
}

/// Per-slot pairing of a trace manifest entry with its loaded
/// [`Handler`]. Kept separate from the manifest's [`TraceEntry`] so
/// the manifest stays a pure data type and tests can construct
/// session handlers with synthetic handlers without touching disk.
pub struct LoadedTrace {
    pub entry: TraceEntry,
    pub handler: Handler,
}

/// Multi-trace DAP session handler.
///
/// Owns one [`Handler`] per trace and exposes routing primitives the
/// DAP server uses to dispatch requests. The `SessionHandler` itself
/// does not implement the DAP commands — that work lives on
/// [`Handler`] and stays untouched per the M24 deliverables.
pub struct SessionHandler {
    /// Loaded traces in manifest order. Index = trace slot.
    traces: Vec<LoadedTrace>,
    /// Lookup table from `RecordingId` to slot index, built at
    /// construction time. Used by `slot_for_recording_id`.
    by_recording_id: HashMap<RecordingId, TraceSlot>,
    /// Original manifest. Retained so the `ct/listProcesses` response
    /// can surface manifest-level metadata (correlation mode, etc.).
    manifest: SessionManifest,
    /// Cached streaming sequence diagram index spanning every trace in this
    /// session. Built lazily on the first `ct/sequence-diagram-load` request
    /// and reused across viewport scrolls, filters, and playhead moves.
    sequence_diagram_cache: Option<StreamingSequenceModel>,
    /// Discovered `.codetracer/sequence-diagrams/*.toml` named configs for this session.
    sequence_diagram_configs: Option<Vec<LoadedSequenceDiagramConfig>>,
}

impl SessionHandler {
    /// Build a `SessionHandler` from a fully parsed manifest and a
    /// vector of loaded handlers, one per manifest entry in order.
    pub fn new(manifest: SessionManifest, handlers: Vec<Handler>) -> Result<Self, SessionHandlerError> {
        if handlers.len() != manifest.traces.len() {
            return Err(SessionHandlerError::HandlerCountMismatch {
                manifest_traces: manifest.traces.len(),
                handlers_supplied: handlers.len(),
            });
        }
        if handlers.len() > MAX_TRACES_PER_SESSION {
            return Err(SessionHandlerError::TooManyTraces { traces: handlers.len() });
        }
        let mut traces: Vec<LoadedTrace> = Vec::with_capacity(handlers.len());
        let mut by_recording_id: HashMap<RecordingId, TraceSlot> = HashMap::new();
        for (slot, (entry, handler)) in manifest.traces.iter().zip(handlers).enumerate() {
            // Slot fits in TraceSlot because of the MAX_TRACES check.
            let slot = slot as TraceSlot;
            by_recording_id.insert(entry.recording_id.clone(), slot);
            traces.push(LoadedTrace {
                entry: entry.clone(),
                handler,
            });
        }
        Ok(SessionHandler {
            traces,
            by_recording_id,
            manifest,
            sequence_diagram_cache: None,
            sequence_diagram_configs: None,
        })
    }

    /// Number of traces in the session.
    pub fn trace_count(&self) -> usize {
        self.traces.len()
    }

    /// Return the manifest the session was built from.
    pub fn manifest(&self) -> &SessionManifest {
        &self.manifest
    }

    /// Borrow the per-slot loaded-trace snapshot.
    pub fn trace(&self, slot: TraceSlot) -> Option<&LoadedTrace> {
        self.traces.get(slot as usize)
    }

    /// Mutably borrow the [`Handler`] for a slot. The lookup is direct
    /// (vector index) — no hashing — so the hot DAP dispatch path
    /// stays branchless beyond a bounds check.
    pub fn handler_for_slot_mut(&mut self, slot: TraceSlot) -> Option<&mut Handler> {
        self.traces.get_mut(slot as usize).map(|loaded| &mut loaded.handler)
    }

    /// Mutably borrow the [`Handler`] for a composed thread id.
    ///
    /// Used by the DAP request dispatcher to route requests to the
    /// owning trace. Returns `None` when the high bits of the thread
    /// id name a slot that does not exist; the caller surfaces this
    /// as a DAP error.
    pub fn handler_for_thread_id_mut(&mut self, composed: i64) -> Option<&mut Handler> {
        let (slot, _) = decompose_thread_id(composed);
        self.handler_for_slot_mut(slot)
    }

    /// Look up the slot index that owns a given recording-id. Used
    /// internally by the `ct/listProcesses` response builder.
    pub fn slot_for_recording_id(&self, id: &RecordingId) -> Option<TraceSlot> {
        self.by_recording_id.get(id).copied()
    }

    /// M25 (spec §3.3) — build the pair index over every loaded
    /// trace's marker firings. Walks each trace's
    /// `event_db.firings_by_source_location` table, decodes the
    /// marker payload from every firing's `ProgramEvent.metadata`
    /// slot, and buckets the results by `(boundary_id, direction)`.
    ///
    /// Derived view — no internal cache. Spec §3.3 mandates that the
    /// index is "lazily re-derived on next read", which means callers
    /// can simply call this method again whenever the underlying
    /// tracepoint cache has changed.
    ///
    /// The session-wide perspective is important: a Send marker in
    /// trace A pairs with a Recv marker in trace B by their shared
    /// `(boundary_id, key_value)` — without the cross-trace walk
    /// here the pair index would only ever cover intra-trace markers
    /// and the M29 cross-process origin chain would lose its
    /// substrate.
    /// Takes `&mut self` because each trace's event log is loaded
    /// lazily — see [`Handler::correlation_markers`], which owns the
    /// per-trace collection and the reason both marker sources matter.
    pub fn pair_index(&mut self) -> PairIndex {
        let mut events: Vec<MarkerEventView> = Vec::new();
        for loaded in &mut self.traces {
            let recording_id = loaded.entry.recording_id.0.clone();
            events.extend(loaded.handler.correlation_markers(&recording_id));
        }
        PairIndex::build(&events)
    }

    /// Invalidate the cached sequence diagram index (e.g. if a live session
    /// receives new recorded events).
    pub fn invalidate_sequence_diagram_cache(&mut self) {
        self.sequence_diagram_cache = None;
        self.sequence_diagram_configs = None;
    }

    fn ensure_sequence_diagram_configs(&mut self) -> &[LoadedSequenceDiagramConfig] {
        if self.sequence_diagram_configs.is_none() {
            let mut roots: Vec<&std::path::Path> = vec![self.manifest.base_dir.as_path()];
            if let Some(parent) = self.manifest.base_dir.parent() {
                roots.push(parent);
            }
            self.sequence_diagram_configs = Some(discover_sequence_diagram_configs(&roots));
        }
        self.sequence_diagram_configs.as_deref().unwrap_or(&[])
    }

    /// Return the session-wide [`StreamingSequenceModel`], building and caching
    /// it lazily on first access.
    pub fn sequence_diagram_model(&mut self) -> &StreamingSequenceModel {
        self.sequence_diagram_model_with_config(None)
    }

    /// Return the session-wide [`StreamingSequenceModel`] with an optional named
    /// `.codetracer/sequence-diagrams/<name>.toml` preset applied.
    ///
    /// - `config_name == None`: preserves the currently active config on the cached model.
    /// - `config_name == Some("")` or `Some("default")`: clears the active config.
    /// - `config_name == Some(name)`: activates the matching discovered config.
    pub fn sequence_diagram_model_with_config(&mut self, config_name: Option<&str>) -> &StreamingSequenceModel {
        let configs = self.ensure_sequence_diagram_configs().to_vec();
        let available_ids: Vec<String> = configs.iter().map(|c| c.id.clone()).collect();
        let any_live = self.traces.iter().any(|loaded| loaded.handler.is_live_session());
        let prev_active_id = self
            .sequence_diagram_cache
            .as_ref()
            .and_then(|m| m.active_config_id().map(str::to_string));

        if any_live || self.sequence_diagram_cache.is_none() {
            let topo_langs = load_topology_languages(&self.manifest.base_dir);
            let participants = self
                .traces
                .iter()
                .enumerate()
                .map(|(idx, loaded)| participant_from_trace_entry(idx, &loaded.entry, &topo_langs))
                .collect();
            let mut model = StreamingSequenceModel::new(participants, HashMap::new());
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
            for loaded in &mut self.traces {
                let recording_id = loaded.entry.recording_id.0.clone();
                for marker in loaded.handler.sequence_marker_inputs(&recording_id) {
                    model.push_marker_event(marker);
                }
                if !loaded.handler.chronology_spans.is_empty() {
                    let spans = loaded.handler.chronology_spans.clone();
                    for span in &spans {
                        model.push_chronology_span(&recording_id, span);
                    }
                }
            }
            if !any_live {
                model.finalize_stream();
            }
            self.sequence_diagram_cache = Some(model);
        } else if let Some(sel) = config_name {
            let desired = find_sequence_diagram_config(&configs, sel);
            let desired_id = desired.map(|c| c.id.as_str());
            if let Some(model) = self.sequence_diagram_cache.as_mut() {
                model.set_available_configs(available_ids);
                if model.active_config_id() != desired_id {
                    model.apply_config(desired);
                }
            }
        }
        self.sequence_diagram_cache
            .get_or_insert_with(StreamingSequenceModel::default)
    }

    /// Ask every loaded trace for the DAP threads it contributes
    /// ([`Handler::collect_thread_descriptors`]), in slot order.
    ///
    /// Takes `&mut self` because the per-trace query goes through
    /// `ReplaySession::list_processes`, which may talk to a replay worker.
    /// The result is collected up front so the pure aggregators below can
    /// read it while borrowing the session immutably.
    fn collect_inner_threads(&mut self) -> Vec<Vec<(u32, String)>> {
        let is_multi_trace = self.traces.len() > 1;
        self.traces
            .iter_mut()
            .enumerate()
            .map(|(slot_idx, loaded)| {
                // In multi-trace sessions, avoid eagerly spawning idle secondary
                // native (rr/mcr) replay workers just to build the initial
                // process list before the user switches to those traces. Once a
                // secondary trace's worker is started, subsequent queries fetch
                // and cache its full recorded process list.
                if is_multi_trace && slot_idx > 0 && loaded.handler.replay.has_unstarted_worker() {
                    vec![(crate::dap_handler::REPLAYED_THREAD_ID, "<thread 1>".to_string())]
                } else {
                    loaded.handler.collect_thread_descriptors()
                }
            })
            .collect()
    }

    /// The session-wide DAP thread list, built from each trace's own
    /// thread descriptors — the production input to
    /// [`SessionHandler::aggregated_thread_list`]. This is what the DAP
    /// `threads` request returns for a session.
    pub fn thread_list(&mut self) -> Result<Vec<AggregatedThread>, SessionHandlerError> {
        let per_slot = self.collect_inner_threads();
        self.aggregated_thread_list(|slot| threads_of_slot(&per_slot, slot))
    }

    /// The `ct/listProcesses` payload, built from each trace's own thread
    /// descriptors — the production input to
    /// [`SessionHandler::list_processes`].
    pub fn process_list(&mut self) -> Result<Vec<ProcessListEntry>, SessionHandlerError> {
        let per_slot = self.collect_inner_threads();
        self.list_processes(|slot| threads_of_slot(&per_slot, slot))
    }

    /// Build the aggregated thread list returned by the DAP `threads`
    /// request. Each trace's threads are prefixed with the manifest's
    /// `default_thread_prefix` so the user sees a flat list with
    /// clear ownership markers.
    ///
    /// `inner_threads_provider` is a closure that, given a trace
    /// slot, returns the trace's own list of `(inner_thread_id,
    /// inner_name)` pairs. This shape keeps the function pure —
    /// callers can either drive it against live `Handler::threads`
    /// responses or against test fixtures.
    pub fn aggregated_thread_list<F>(
        &self,
        mut inner_threads_provider: F,
    ) -> Result<Vec<AggregatedThread>, SessionHandlerError>
    where
        F: FnMut(TraceSlot) -> Result<Vec<(u32, String)>, SessionHandlerError>,
    {
        let mut out: Vec<AggregatedThread> = Vec::new();
        for (slot_idx, loaded) in self.traces.iter().enumerate() {
            let slot = slot_idx as TraceSlot;
            let inner_threads = inner_threads_provider(slot)?;
            for (inner_id, inner_name) in inner_threads {
                let composed = compose_thread_id(slot, inner_id)
                    .ok_or(SessionHandlerError::ThreadIdOverflow { slot, inner: inner_id })?;
                let name = if loaded.entry.default_thread_prefix.is_empty() {
                    inner_name
                } else {
                    format!("{}:{}", loaded.entry.default_thread_prefix, inner_name)
                };
                out.push(AggregatedThread {
                    composed_thread_id: composed,
                    name,
                    slot,
                    inner_thread_id: inner_id,
                });
            }
        }
        Ok(out)
    }

    /// Build the `ct/listProcesses` response payload. Each entry
    /// carries the manifest role, thread count, and composed thread
    /// ids so the frontend can wire the process tree without needing
    /// a second `threads` round-trip.
    pub fn list_processes<F>(&self, mut inner_threads_provider: F) -> Result<Vec<ProcessListEntry>, SessionHandlerError>
    where
        F: FnMut(TraceSlot) -> Result<Vec<(u32, String)>, SessionHandlerError>,
    {
        let mut out: Vec<ProcessListEntry> = Vec::with_capacity(self.traces.len());
        for (slot_idx, loaded) in self.traces.iter().enumerate() {
            let slot = slot_idx as TraceSlot;
            let inner_threads = inner_threads_provider(slot)?;
            let mut thread_ids: Vec<i64> = Vec::with_capacity(inner_threads.len());
            for (inner_id, _) in &inner_threads {
                let composed = compose_thread_id(slot, *inner_id)
                    .ok_or(SessionHandlerError::ThreadIdOverflow { slot, inner: *inner_id })?;
                thread_ids.push(composed);
            }
            out.push(ProcessListEntry {
                recording_id: loaded.entry.recording_id.0.clone(),
                role: loaded.entry.role.clone(),
                default_thread_prefix: loaded.entry.default_thread_prefix.clone(),
                thread_count: u32::try_from(inner_threads.len()).unwrap_or(u32::MAX),
                thread_ids,
            });
        }
        Ok(out)
    }
}

/// The inner threads of `slot` out of a per-slot snapshot taken by
/// `SessionHandler::collect_inner_threads`.
fn threads_of_slot(
    per_slot: &[Vec<(u32, String)>],
    slot: TraceSlot,
) -> Result<Vec<(u32, String)>, SessionHandlerError> {
    per_slot
        .get(slot as usize)
        .cloned()
        .ok_or(SessionHandlerError::UnknownSlot { slot })
}

/// One row of the aggregated thread list. Equivalent to
/// [`crate::dap_types::Thread`] but enriched with the routing
/// metadata so internal consumers don't lose the slot association.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AggregatedThread {
    pub composed_thread_id: i64,
    pub name: String,
    pub slot: TraceSlot,
    pub inner_thread_id: u32,
}

#[derive(Debug)]
pub enum SessionHandlerError {
    HandlerCountMismatch {
        manifest_traces: usize,
        handlers_supplied: usize,
    },
    TooManyTraces {
        traces: usize,
    },
    ThreadIdOverflow {
        slot: TraceSlot,
        inner: u32,
    },
    UnknownSlot {
        slot: TraceSlot,
    },
    InnerThreadsProvider(String),
}

impl std::fmt::Display for SessionHandlerError {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        match self {
            SessionHandlerError::HandlerCountMismatch {
                manifest_traces,
                handlers_supplied,
            } => write!(
                f,
                "session handler: manifest has {manifest_traces} trace(s) but {handlers_supplied} handler(s) were supplied"
            ),
            SessionHandlerError::TooManyTraces { traces } => write!(
                f,
                "session handler: {traces} traces exceeds the per-session budget of {MAX_TRACES_PER_SESSION}"
            ),
            SessionHandlerError::ThreadIdOverflow { slot, inner } => write!(
                f,
                "session handler: composed thread id overflowed for slot={slot}, inner={inner}"
            ),
            SessionHandlerError::UnknownSlot { slot } => {
                write!(f, "session handler: thread id references unknown trace slot {slot}")
            }
            SessionHandlerError::InnerThreadsProvider(detail) => {
                write!(f, "session handler: inner-threads provider failed: {detail}")
            }
        }
    }
}

impl std::error::Error for SessionHandlerError {}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests {
    use super::*;
    use crate::db::Db;
    use crate::recreator_session::RecreatorArgs;
    use crate::session_manifest::{CorrelationConfig, RecordingId, SessionManifest, TraceEntry};
    use crate::task::TraceKind;
    use std::path::PathBuf;

    /// Build a minimal in-memory `Handler` so the session-handler
    /// routing tests can run without touching disk. The handler does
    /// not need any trace data — the tests below assert only on the
    /// routing surface, not on DAP request execution.
    fn make_synthetic_handler(name: &str) -> Handler {
        let args = RecreatorArgs {
            name: name.to_string(),
            ..RecreatorArgs::default()
        };
        Handler::new_reading_host(TraceKind::Materialized, args, Box::new(Db::new(&PathBuf::from(""))))
    }

    fn make_two_trace_manifest() -> SessionManifest {
        SessionManifest {
            version: 1,
            traces: vec![
                TraceEntry {
                    recording_id: RecordingId("rec-A".to_string()),
                    path: PathBuf::from("a.ct"),
                    role: "frontend".to_string(),
                    default_thread_prefix: "fe".to_string(),
                },
                TraceEntry {
                    recording_id: RecordingId("rec-B".to_string()),
                    path: PathBuf::from("b.ct"),
                    role: "backend".to_string(),
                    default_thread_prefix: "be".to_string(),
                },
            ],
            correlation: CorrelationConfig::default(),
            base_dir: PathBuf::from("."),
        }
    }

    /// M24 verification: a DAP request whose composed `threadId` is
    /// owned by trace B routes to trace B's `Handler` and does not
    /// touch trace A.
    #[test]
    fn test_session_handler_routes_dap_request_to_owning_trace() {
        let manifest = make_two_trace_manifest();
        let handler_a = make_synthetic_handler("trace-A");
        let handler_b = make_synthetic_handler("trace-B");
        let mut session = SessionHandler::new(manifest, vec![handler_a, handler_b]).unwrap();

        // Compose a thread id owned by slot 1 (trace B).
        let thread_id_b = compose_thread_id(1, 1).unwrap();
        let routed = session.handler_for_thread_id_mut(thread_id_b).unwrap();
        assert_eq!(routed.ct_rr_args.name, "trace-B");

        // Compose a thread id owned by slot 0 (trace A).
        let thread_id_a = compose_thread_id(0, 1).unwrap();
        let routed = session.handler_for_thread_id_mut(thread_id_a).unwrap();
        assert_eq!(routed.ct_rr_args.name, "trace-A");
    }

    /// M24 verification: `threads` aggregates across traces and
    /// applies each trace's manifest prefix.
    #[test]
    fn test_dap_thread_list_aggregates_across_traces_with_prefixes() {
        let manifest = make_two_trace_manifest();
        let handler_a = make_synthetic_handler("trace-A");
        let handler_b = make_synthetic_handler("trace-B");
        let session = SessionHandler::new(manifest, vec![handler_a, handler_b]).unwrap();

        let inner_lookup = |slot: TraceSlot| -> Result<Vec<(u32, String)>, SessionHandlerError> {
            match slot {
                0 => Ok(vec![(1, "thread-1".to_string())]),
                1 => Ok(vec![(1, "thread-1".to_string()), (2, "thread-2".to_string())]),
                other => Err(SessionHandlerError::UnknownSlot { slot: other }),
            }
        };
        let aggregated = session.aggregated_thread_list(inner_lookup).unwrap();
        assert_eq!(aggregated.len(), 3);
        assert_eq!(aggregated[0].name, "fe:thread-1");
        assert_eq!(aggregated[0].slot, 0);
        assert_eq!(aggregated[0].composed_thread_id, compose_thread_id(0, 1).unwrap());
        assert_eq!(aggregated[1].name, "be:thread-1");
        assert_eq!(aggregated[1].slot, 1);
        assert_eq!(aggregated[1].composed_thread_id, compose_thread_id(1, 1).unwrap());
        assert_eq!(aggregated[2].name, "be:thread-2");
        assert_eq!(aggregated[2].composed_thread_id, compose_thread_id(1, 2).unwrap());
    }

    /// M24 verification: `ct/listProcesses` returns every manifest
    /// trace with its role + thread count.
    #[test]
    fn test_ct_list_processes_returns_manifest_roles() {
        let manifest = make_two_trace_manifest();
        let handler_a = make_synthetic_handler("trace-A");
        let handler_b = make_synthetic_handler("trace-B");
        let session = SessionHandler::new(manifest, vec![handler_a, handler_b]).unwrap();
        let inner_lookup = |slot: TraceSlot| -> Result<Vec<(u32, String)>, SessionHandlerError> {
            match slot {
                0 => Ok(vec![(1, "thread-1".to_string())]),
                1 => Ok(vec![(1, "thread-1".to_string()), (2, "thread-2".to_string())]),
                other => Err(SessionHandlerError::UnknownSlot { slot: other }),
            }
        };
        let processes = session.list_processes(inner_lookup).unwrap();
        assert_eq!(processes.len(), 2);

        assert_eq!(processes[0].recording_id, "rec-A");
        assert_eq!(processes[0].role, "frontend");
        assert_eq!(processes[0].default_thread_prefix, "fe");
        assert_eq!(processes[0].thread_count, 1);
        assert_eq!(processes[0].thread_ids, vec![compose_thread_id(0, 1).unwrap()]);

        assert_eq!(processes[1].recording_id, "rec-B");
        assert_eq!(processes[1].role, "backend");
        assert_eq!(processes[1].default_thread_prefix, "be");
        assert_eq!(processes[1].thread_count, 2);
        assert_eq!(
            processes[1].thread_ids,
            vec![compose_thread_id(1, 1).unwrap(), compose_thread_id(1, 2).unwrap()]
        );
    }

    /// M24 verification: a single `.ct` produces a single-trace
    /// `SessionHandler`; the composed thread id for the default
    /// thread is identical to the legacy id (1), so every existing
    /// single-trace DAP test routes unchanged through it.
    #[test]
    fn test_session_handler_single_trace_backcompat() {
        let manifest = SessionManifest::single_trace(PathBuf::from("/tmp/example.ct"));
        let handler = make_synthetic_handler("single");
        let mut session = SessionHandler::new(manifest, vec![handler]).unwrap();
        assert_eq!(session.trace_count(), 1);

        // The legacy single-trace handler returns thread id 1 — the
        // composed id with slot=0 + inner=1 must equal 1 so the
        // backwards-compat surface matches byte-for-byte.
        let composed = compose_thread_id(0, 1).unwrap();
        assert_eq!(composed, 1);

        let routed = session.handler_for_thread_id_mut(composed).unwrap();
        assert_eq!(routed.ct_rr_args.name, "single");

        // No prefix → no prefix in the aggregated name; matches what a
        // single-trace client would see today.
        let aggregated = session
            .aggregated_thread_list(|_| Ok(vec![(1, "<thread 1>".to_string())]))
            .unwrap();
        assert_eq!(aggregated.len(), 1);
        assert_eq!(aggregated[0].name, "<thread 1>");
        assert_eq!(aggregated[0].composed_thread_id, 1);
    }

    #[test]
    fn compose_decompose_round_trip() {
        for slot in [0u8, 1, 2, 50, 255] {
            for inner in [0u32, 1, 7, 1024, 0x00FF_FFFF] {
                let composed = compose_thread_id(slot, inner).unwrap();
                let (got_slot, got_inner) = decompose_thread_id(composed);
                assert_eq!(got_slot, slot);
                assert_eq!(got_inner, inner);
            }
        }
    }

    #[test]
    fn compose_thread_id_rejects_overflowed_inner() {
        // 25 bits — exceeds the 24-bit budget by one.
        assert!(compose_thread_id(0, 1u32 << 24).is_none());
    }

    #[test]
    fn handler_count_mismatch_is_reported() {
        let manifest = make_two_trace_manifest();
        match SessionHandler::new(manifest, vec![make_synthetic_handler("only-one")]) {
            Ok(_) => panic!("expected HandlerCountMismatch"),
            Err(SessionHandlerError::HandlerCountMismatch { .. }) => {}
            Err(other) => panic!("unexpected error: {other}"),
        }
    }
}
