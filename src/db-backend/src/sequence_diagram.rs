//! Streaming, backend-windowed multi-process Sequence Diagram model & index.
//!
//! # Architecture
//!
//! `StreamingSequenceModel` (aliased as `SequenceDiagramIndex`) is an
//! **incremental / streaming state machine** that projects multi-process
//! correlation markers (M25 `MarkerPayload`) and optional chronology spans
//! (`SpanRecord`) into a compact, chronologically ordered sequence diagram
//! served strictly through viewport-sized windows (`ct/sequence-diagram-load`).
//!
//! Both execution modes run through the exact same state machine:
//! - **Live streaming (e.g. MCR live recording):** events arrive incrementally
//!   via [`StreamingSequenceModel::push_marker_event`] and peer progress arrives
//!   via [`StreamingSequenceModel::advance_peer_watermark`]. Matching pairs
//!   transition in-place (`Pending` -> `Delivered`, `Matched` -> `Multicast`) in
//!   O(1), returning a compact [`SequenceDelta`] (`{total_count, mutated_indices}`)
//!   so the frontend only refreshes when a mutation intersects its visible
//!   viewport `[window_start .. window_end]`.
//! - **Full recording replay:** instantiated by feeding every recorded marker
//!   event through the same `push_marker_event` loop followed by
//!   [`StreamingSequenceModel::finalize_stream`].
//!
//! # Strict Backend Windowing Contract
//!
//! `ct/sequence-diagram-load` NEVER dumps an unbounded trace to the UI:
//! - Default slice size: [`DEFAULT_WINDOW_COUNT`] (60 edges).
//! - Hard server-side cap: [`MAX_WINDOW_COUNT`] (200 edges).
//! - Playhead lookup (`current_playhead_index`) uses O(log N) binary search
//!   over timestamps or per-participant tick timelines.

use std::collections::{HashMap, HashSet};
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::chronology::{SPAN_TYPE_GOSSIPSUB, SPAN_TYPE_HTTP, SPAN_TYPE_LIBP2P, SPAN_TYPE_P2P};
use crate::correlation_markers::{MarkerDirection, MarkerPayload};
use crate::ctfs_trace_reader::span_stream::{SPAN_TYPE_WEB_REQUEST, SpanRecord, SpanStatus};
use crate::sequence_diagram_config::{
    FastPostingHint, HeaderCounterConfig, LoadedSequenceDiagramConfig, ParsedSequenceQuery, QueryKindFilter,
    QueryStatusFilter, SequenceDiagramConfig, SlaRuleKind, SlaSeverity, default_header_counters,
};
use crate::session_manifest::TraceEntry;

/// Default number of sequence edges returned by `ct/sequence-diagram-load`
/// when `count` is omitted or zero.
pub const DEFAULT_WINDOW_COUNT: usize = 60;

/// Hard server-side cap on the number of edges a single
/// `ct/sequence-diagram-load` response may return.
pub const MAX_WINDOW_COUNT: usize = 200;

/// Default tail window (1 second) before stream end within which an unpaired
/// send with timestamps is classified as `InFlightAtTraceEnd` instead of
/// `External` / `Undelivered`.
pub const DEFAULT_IN_FLIGHT_TAIL_NS: u64 = 1_000_000_000;

/// Optional per-boundary delivery contract governing how unpaired sends are
/// classified once peer watermarks advance or the stream finalizes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum DeliveryContract {
    /// Expects at least one recorded receiver in the session.
    PointToPoint,
    /// Expects every role listed in `expected_roles` (excluding the sender's
    /// own role) to record a matching `Recv` marker.
    Multicast {
        #[serde(default)]
        expected_roles: Vec<String>,
    },
    /// No receiver is expected to be recorded in this session (e.g. external
    /// endpoint or fire-and-forget telemetry).
    FireAndForget,
}

/// Optional boundary-level delivery configuration (`contract` + `timeout_ns`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BoundaryContractConfig {
    pub contract: DeliveryContract,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_ns: Option<u64>,
}

/// Explicit, tracepoint-driven delivery state of a sequence edge.
///
/// Never relies on fragile raw-socket heuristics: transitions are driven purely
/// by M25 correlation markers, peer watermarks, and optional boundary contracts.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeliveryState {
    /// Live stream: send (or out-of-order recv) seen, awaiting counterpart(s).
    Pending,
    /// Paired 1:1 or satisfied 1:N delivery.
    Delivered,
    /// Explicit delivery contract / expected peer role was NOT satisfied before
    /// deadline or stream end.
    Undelivered,
    /// Send occurred near stream end before peer cutoff / deadline elapsed.
    InFlightAtTraceEnd,
    /// Boundary has no expected recorded receiver in the session (neutral;
    /// never surfaced as a false-positive error alarm).
    External,
}

impl DeliveryState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Delivered => "delivered",
            Self::Undelivered => "undelivered",
            Self::InFlightAtTraceEnd => "in_flight_at_trace_end",
            Self::External => "external",
        }
    }

    pub fn parse_str(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "pending" => Some(Self::Pending),
            "delivered" => Some(Self::Delivered),
            "undelivered" => Some(Self::Undelivered),
            "in_flight_at_trace_end" | "in-flight-at-trace-end" | "inflight" => Some(Self::InFlightAtTraceEnd),
            "external" => Some(Self::External),
            _ => None,
        }
    }
}

/// Structural cardinality kind of a sequence diagram edge.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SequenceEdgeKind {
    /// 1:1 matched send -> single receiver.
    Matched,
    /// 1:N multicast fan-out send -> multiple receivers.
    Multicast,
    /// Unmatched send (or orphan recv / external / pending).
    Unmatched,
    /// Project-configured chronological milestone / divider line spanning all lifelines.
    Milestone,
    /// Paired lifeline activation / computational span (`span_start` -> `span_end`).
    Span,
    /// Compact inline point annotation pinned to a single participant lifeline (`note`).
    Note,
}

impl SequenceEdgeKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Matched => "matched",
            Self::Multicast => "multicast",
            Self::Unmatched => "unmatched",
            Self::Milestone => "milestone",
            Self::Span => "span",
            Self::Note => "note",
        }
    }

    pub fn is_message(self) -> bool {
        matches!(self, Self::Matched | Self::Multicast | Self::Unmatched)
    }
}

/// Relative-to-milestone & duration SLA status evaluated incrementally on spans and messages.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SlaStatus {
    #[default]
    Ok,
    LateStart,
    Slow,
    MissedDeadline,
}

impl SlaStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::LateStart => "late_start",
            Self::Slow => "slow",
            Self::MissedDeadline => "missed_deadline",
        }
    }

    pub fn is_ok(self) -> bool {
        matches!(self, Self::Ok)
    }

    pub fn is_violation(self) -> bool {
        !self.is_ok()
    }

    pub fn is_late(self) -> bool {
        matches!(self, Self::LateStart | Self::MissedDeadline)
    }

    fn priority(self) -> u8 {
        match self {
            Self::Ok => 0,
            Self::Slow => 1,
            Self::LateStart => 2,
            Self::MissedDeadline => 3,
        }
    }
}

fn is_zero_u16(v: &u16) -> bool {
    *v == 0
}

fn is_sla_ok(v: &SlaStatus) -> bool {
    v.is_ok()
}

/// Click-to-jump coordinate for either the sender tail or a receiver arrowhead.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SequenceJumpTarget {
    pub process_id: String,
    pub tick: i64,
    pub step_id: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp_ns: Option<u64>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub source_path: String,
    #[serde(default)]
    pub source_line: usize,
}

/// Column participant (one lifeline) in the sequence diagram.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SequenceParticipant {
    pub index: usize,
    pub process_id: String,
    pub label: String,
    pub language: String,
    pub role: String,
    pub edge_count: usize,
}

/// Distinct protocol/boundary topic with total edge count for filter chips.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SequenceTopicCount {
    pub topic: String,
    pub count: usize,
}

/// One row/arrow/span/milestone/note in the windowed sequence diagram response.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SequenceEdge {
    pub index: usize,
    pub kind: SequenceEdgeKind,
    pub delivery_state: DeliveryState,
    pub topic: String,
    pub label: String,
    pub key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    pub from_participant: usize,
    pub to_participants: Vec<usize>,
    pub source_jump: SequenceJumpTarget,
    pub target_jumps: Vec<SequenceJumpTarget>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latency_us: Option<u64>,
    pub is_future: bool,
    /// For `Span` edges: exact clickable jump coordinate for the activation start cap.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_jump: Option<SequenceJumpTarget>,
    /// For `Span` edges: exact clickable jump coordinate for the activation end cap (`None` while pending).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end_jump: Option<SequenceJumpTarget>,
    /// For `Span` edges: elapsed duration in microseconds once `span_end` arrives.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_us: Option<u64>,
    /// For `Span` edges: nested/overlapping lifeline lane offset (`0`, `1`, `2`, ...).
    #[serde(default, skip_serializing_if = "is_zero_u16")]
    pub depth: u16,
    /// Evaluated SLA timing status (`ok`, `late_start`, `slow`, `missed_deadline`).
    #[serde(default, skip_serializing_if = "is_sla_ok")]
    pub sla_status: SlaStatus,
    /// Severity of the active SLA violation (`warn` | `error`), when violated.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sla_severity: Option<SlaSeverity>,
    /// Signed milliseconds over SLA threshold (e.g. `640` for `+640ms late`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sla_delta_ms: Option<i64>,
    /// Human-readable SLA badge rendered on the activation bar / pill (e.g. `"+640ms late"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sla_badge: Option<String>,
    /// Optional explicit color override from the matching SLA rule.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sla_color: Option<String>,
}

/// Incrementally tracked header anomaly/milestone counter with O(log N) prev/next quick-jump indices.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SequenceHeaderCounter {
    pub id: String,
    pub label: String,
    pub query: String,
    pub count: usize,
    pub severity: SlaSeverity,
    pub show_stepper: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_match_pos: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prev_index: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_index: Option<usize>,
}

/// Incremental input event fed into [`StreamingSequenceModel::push_marker_event`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SequenceMarkerInput {
    pub recording_id: String,
    pub step_id: i64,
    pub tick: i64,
    pub timestamp_ns: Option<u64>,
    pub source_path: String,
    pub source_line: usize,
    pub payload: MarkerPayload,
}

impl SequenceMarkerInput {
    pub fn new(
        recording_id: impl Into<String>,
        step_id: i64,
        tick: i64,
        timestamp_ns: Option<u64>,
        source_path: impl Into<String>,
        source_line: usize,
        payload: MarkerPayload,
    ) -> Self {
        Self {
            recording_id: recording_id.into(),
            step_id,
            tick,
            timestamp_ns,
            source_path: source_path.into(),
            source_line,
            payload,
        }
    }
}

/// Lightweight delta emitted by incremental streaming operations so the UI
/// only re-fetches or patches when a mutation intersects its visible viewport.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SequenceDelta {
    pub total_count: usize,
    pub mutated_indices: Vec<usize>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub added_participants: Vec<usize>,
}

impl SequenceDelta {
    /// Returns true if any mutated edge index falls within `[window_start, window_end)`.
    pub fn intersects_window(&self, window_start: usize, window_end: usize) -> bool {
        self.mutated_indices
            .iter()
            .any(|&idx| idx >= window_start && idx < window_end)
    }
}

/// Active debugger playhead reference for O(log N) playhead anchoring and
/// past/future edge dimming.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct PlayheadRef {
    pub process_id: Option<String>,
    pub tick: Option<i64>,
    pub step_id: Option<i64>,
    pub timestamp_ns: Option<u64>,
}

/// DAP request arguments for `ct/sequence-diagram-load`.
///
/// Accepts both `camelCase` and `snake_case` field names so TypeScript/Nim
/// frontend callers and Rust/CLI callers share one clean schema.
#[derive(Debug, Default, Clone, Deserialize)]
#[serde(default)]
pub struct SequenceDiagramLoadArgs {
    #[serde(alias = "startIndex", alias = "start_index")]
    pub start_index: Option<usize>,
    pub count: Option<usize>,
    #[serde(alias = "anchorToCurrentStep", alias = "anchor_to_current_step")]
    pub anchor_to_current_step: Option<bool>,
    #[serde(alias = "topicFilter", alias = "topic_filter")]
    pub topic_filter: Option<Vec<String>>,
    #[serde(alias = "participantFilter", alias = "participant_filter")]
    pub participant_filter: Option<Vec<String>>,
    #[serde(alias = "deliveryStateFilter", alias = "delivery_state_filter")]
    pub delivery_state_filter: Option<Vec<String>>,
    pub search: Option<String>,
    /// Alias for `search` supporting structured query tokens (`status:late`, `duration>500ms`).
    pub query: Option<String>,
    /// Optional named `.codetracer/sequence-diagrams/<name>.toml` config preset to activate.
    #[serde(alias = "configName", alias = "config_name")]
    pub config: Option<String>,
    /// Optional cursor row index for computing `prev_index`/`next_index` on header counters.
    #[serde(alias = "cursorIndex", alias = "cursor_index")]
    pub cursor_index: Option<usize>,
    #[serde(alias = "activeProcessId", alias = "active_process_id")]
    pub active_process_id: Option<String>,
    #[serde(alias = "activeTick", alias = "active_tick")]
    pub active_tick: Option<i64>,
    #[serde(alias = "activeStepId", alias = "active_step_id")]
    pub active_step_id: Option<i64>,
    #[serde(alias = "activeTimestampNs", alias = "active_timestamp_ns")]
    pub active_timestamp_ns: Option<u64>,
}

/// Windowed DAP response body for `ct/sequence-diagram-load`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SequenceDiagramLoadResponse {
    pub participants: Vec<SequenceParticipant>,
    pub topics: Vec<SequenceTopicCount>,
    pub total_count: usize,
    pub start_index: usize,
    pub has_more_before: bool,
    pub has_more_after: bool,
    pub current_playhead_index: Option<usize>,
    pub is_live: bool,
    pub edges: Vec<SequenceEdge>,
    /// Incrementally maintained header quick-jump counters (with O(log N) prev/next indices).
    #[serde(default)]
    pub header_counters: Vec<SequenceHeaderCounter>,
    /// Available named presets discovered in `.codetracer/sequence-diagrams/*.toml`.
    #[serde(default)]
    pub available_configs: Vec<String>,
    /// Currently active config slug (if any).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_config: Option<String>,
    /// Optional description of the active config preset.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_config_description: Option<String>,
}

/// DAP request arguments for `ct/sequence-diagram-stats`.
#[derive(Debug, Default, Clone, Deserialize)]
#[serde(default)]
pub struct SequenceDiagramStatsArgs {
    #[serde(alias = "configName", alias = "config_name")]
    pub config: Option<String>,
    #[serde(alias = "topicFilter", alias = "topic_filter")]
    pub topic_filter: Option<Vec<String>>,
    pub search: Option<String>,
    pub query: Option<String>,
}

/// Per-boundary duration/latency percentiles and anomaly counts for `ct/sequence-diagram-stats`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SequenceBoundaryStats {
    pub boundary: String,
    pub count: usize,
    pub span_count: usize,
    pub message_count: usize,
    pub undelivered_count: usize,
    pub sla_violation_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub p50_us: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub p95_us: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_us: Option<u64>,
}

/// Summary statistics response for `ct/sequence-diagram-stats`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SequenceDiagramStatsResponse {
    pub total_edges: usize,
    pub message_count: usize,
    pub span_count: usize,
    pub milestone_count: usize,
    pub note_count: usize,
    pub undelivered_count: usize,
    pub sla_violation_count: usize,
    pub late_start_count: usize,
    pub slow_count: usize,
    pub missed_deadline_count: usize,
    pub header_counters: Vec<SequenceHeaderCounter>,
    pub available_configs: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_config: Option<String>,
    pub boundary_stats: Vec<SequenceBoundaryStats>,
}

/// DAP request arguments for `ct/sequence-diagram-jump-match`.
#[derive(Debug, Default, Clone, Deserialize)]
#[serde(default)]
pub struct SequenceDiagramJumpMatchArgs {
    #[serde(alias = "counterId", alias = "counter_id")]
    pub counter_id: Option<String>,
    pub query: Option<String>,
    #[serde(alias = "fromIndex", alias = "from_index")]
    pub from_index: Option<usize>,
    pub direction: Option<String>,
    #[serde(alias = "configName", alias = "config_name")]
    pub config: Option<String>,
}

/// Quick-jump step response for `ct/sequence-diagram-jump-match`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SequenceDiagramJumpMatchResponse {
    pub found: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_index: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub match_pos: Option<usize>,
    pub total_matches: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub edge: Option<SequenceEdge>,
    pub header_counters: Vec<SequenceHeaderCounter>,
}

#[derive(Debug, Clone)]
struct InternalEdgeMeta {
    has_send: bool,
    sort_ts_ns: Option<u64>,
    order_seq: u64,
    received_roles: Vec<String>,
    span_lane: Option<(usize, u16)>,
}

#[derive(Debug, Clone)]
struct CounterPostingList {
    config: HeaderCounterConfig,
    parsed: ParsedSequenceQuery,
    matches: Vec<usize>,
}

/// Incremental, streaming multi-process sequence diagram index.
///
/// Serves both live-streaming recordings (in-place O(1) transitions + watermark
/// timeout checks + O(1) SLA & counter maintenance) and full post-mortem traces
/// (`from_marker_events` / `finalize_stream`) through the exact same state machine.
#[derive(Debug, Clone)]
pub struct StreamingSequenceModel {
    participants: Vec<SequenceParticipant>,
    participant_by_id: HashMap<String, usize>,
    edges: Vec<SequenceEdge>,
    edge_meta: Vec<InternalEdgeMeta>,
    /// Active `(boundary_id, key_value)` -> edge index for O(1) incremental message pairing.
    by_key: HashMap<(String, String), usize>,
    /// Open lifeline spans keyed by `(recording_id, boundary_id, key_value)` for O(1) span pairing.
    open_spans: HashMap<(String, String, String), Vec<usize>>,
    /// Out-of-order `SpanEnd` markers awaiting their `SpanStart`.
    orphan_span_ends: HashMap<(String, String, String), Vec<usize>>,
    /// Per-participant active span lane occupancy for nested/overlapping lifeline bars.
    active_span_lanes: Vec<Vec<Option<usize>>>,
    /// Compact list of edge indices currently in `DeliveryState::Pending` so
    /// watermark updates never scan all N edges.
    pending_indices: Vec<usize>,
    topic_counts: HashMap<String, usize>,
    edges_by_topic: HashMap<String, Vec<usize>>,
    edges_by_participant: Vec<Vec<usize>>,
    /// Per-participant `(tick, edge_index)` timeline for O(log N) playhead lookup.
    participant_timelines: Vec<Vec<(i64, usize)>>,
    participant_timeline_sorted: Vec<bool>,
    contracts: HashMap<String, BoundaryContractConfig>,
    peer_watermarks: HashMap<String, u64>,
    global_watermark_ns: u64,
    in_flight_tail_ns: u64,
    has_any_timestamps: bool,
    last_pushed_ts: Option<u64>,
    last_pushed_tick: i64,
    needs_resort: bool,
    next_order_seq: u64,
    finalized: bool,
    /// Latest timestamp per milestone `boundary_id` (O(1) incremental SLA lookup).
    last_milestone_ts: HashMap<String, u64>,
    /// Chronological milestone timestamps per `boundary_id` (for end-deadline anchor lookup).
    milestone_timestamps: HashMap<String, Vec<u64>>,
    /// Active named config preset & O(1) boundary-indexed SLA rules.
    active_config_id: Option<String>,
    active_config: Option<SequenceDiagramConfig>,
    available_configs: Vec<String>,
    rules_by_boundary: HashMap<String, Vec<usize>>,
    include_boundary_set: HashSet<String>,
    /// Incrementally maintained header counter posting lists (O(1) append, O(log N) stepping).
    counter_postings: Vec<CounterPostingList>,
    /// Built-in incremental fast posting lists for structured search.
    undelivered_indices: Vec<usize>,
    late_indices: Vec<usize>,
    slow_indices: Vec<usize>,
    milestone_indices: Vec<usize>,
    span_indices: Vec<usize>,
    note_indices: Vec<usize>,
}

/// Public alias matching the cached-index terminology.
pub type SequenceDiagramIndex = StreamingSequenceModel;

impl Default for StreamingSequenceModel {
    fn default() -> Self {
        Self::new(Vec::new(), HashMap::new())
    }
}

fn build_counter_postings(configs: Vec<HeaderCounterConfig>) -> Vec<CounterPostingList> {
    configs
        .into_iter()
        .map(|config| {
            let parsed = ParsedSequenceQuery::parse(&config.query);
            CounterPostingList {
                config,
                parsed,
                matches: Vec::new(),
            }
        })
        .collect()
}

fn index_rules_by_boundary(cfg: Option<&SequenceDiagramConfig>) -> HashMap<String, Vec<usize>> {
    let mut map: HashMap<String, Vec<usize>> = HashMap::new();
    if let Some(c) = cfg {
        for (idx, rule) in c.rules.iter().enumerate() {
            map.entry(rule.boundary.to_ascii_lowercase()).or_default().push(idx);
        }
    }
    map
}

impl StreamingSequenceModel {
    /// Create a new streaming sequence model with pre-registered participants
    /// (e.g. from `SessionManifest`) and optional boundary delivery contracts.
    pub fn new(mut participants: Vec<SequenceParticipant>, contracts: HashMap<String, BoundaryContractConfig>) -> Self {
        let mut participant_by_id = HashMap::with_capacity(participants.len());
        let mut edges_by_participant = Vec::with_capacity(participants.len());
        let mut participant_timelines = Vec::with_capacity(participants.len());
        let mut participant_timeline_sorted = Vec::with_capacity(participants.len());
        let mut active_span_lanes = Vec::with_capacity(participants.len());
        for (idx, p) in participants.iter_mut().enumerate() {
            p.index = idx;
            p.edge_count = 0;
            participant_by_id.insert(p.process_id.clone(), idx);
            edges_by_participant.push(Vec::new());
            participant_timelines.push(Vec::new());
            participant_timeline_sorted.push(true);
            active_span_lanes.push(Vec::new());
        }
        Self {
            participants,
            participant_by_id,
            edges: Vec::new(),
            edge_meta: Vec::new(),
            by_key: HashMap::new(),
            open_spans: HashMap::new(),
            orphan_span_ends: HashMap::new(),
            active_span_lanes,
            pending_indices: Vec::new(),
            topic_counts: HashMap::new(),
            edges_by_topic: HashMap::new(),
            edges_by_participant,
            participant_timelines,
            participant_timeline_sorted,
            contracts,
            peer_watermarks: HashMap::new(),
            global_watermark_ns: 0,
            in_flight_tail_ns: DEFAULT_IN_FLIGHT_TAIL_NS,
            has_any_timestamps: false,
            last_pushed_ts: None,
            last_pushed_tick: i64::MIN,
            needs_resort: false,
            next_order_seq: 0,
            finalized: false,
            last_milestone_ts: HashMap::new(),
            milestone_timestamps: HashMap::new(),
            active_config_id: None,
            active_config: None,
            available_configs: Vec::new(),
            rules_by_boundary: HashMap::new(),
            include_boundary_set: HashSet::new(),
            counter_postings: build_counter_postings(default_header_counters()),
            undelivered_indices: Vec::new(),
            late_indices: Vec::new(),
            slow_indices: Vec::new(),
            milestone_indices: Vec::new(),
            span_indices: Vec::new(),
            note_indices: Vec::new(),
        }
    }

    /// Create a new streaming sequence model pre-configured with a named
    /// `.codetracer/sequence-diagrams/<name>.toml` preset so SLA rules and
    /// header counters evaluate incrementally in O(1) during live ingestion.
    pub fn with_config(
        participants: Vec<SequenceParticipant>,
        contracts: HashMap<String, BoundaryContractConfig>,
        loaded: &LoadedSequenceDiagramConfig,
    ) -> Self {
        let mut model = Self::new(participants, contracts);
        model.apply_config(Some(loaded));
        model
    }

    /// Set the list of available config preset slugs exposed in `ct/sequence-diagram-load`.
    pub fn set_available_configs(&mut self, configs: Vec<String>) {
        self.available_configs = configs;
    }

    /// Return the currently active config slug (if any).
    pub fn active_config_id(&self) -> Option<&str> {
        self.active_config_id.as_deref()
    }

    /// Apply (or clear when `None`) a named `.codetracer/sequence-diagrams/<name>.toml`
    /// preset, re-ordering lifelines if configured, re-evaluating SLA rules, and
    /// rebuilding incremental counter posting lists in a single linear pass.
    pub fn apply_config(&mut self, loaded: Option<&LoadedSequenceDiagramConfig>) {
        match loaded {
            Some(cfg) => {
                self.active_config_id = Some(cfg.id.clone());
                self.active_config = Some(cfg.config.clone());
                self.rules_by_boundary = index_rules_by_boundary(Some(&cfg.config));
                self.include_boundary_set = cfg
                    .config
                    .include_boundaries
                    .iter()
                    .map(|b| b.to_ascii_lowercase())
                    .collect();
                let counters = if cfg.config.header_counters.is_empty() {
                    default_header_counters()
                } else {
                    cfg.config.header_counters.clone()
                };
                self.counter_postings = build_counter_postings(counters);
                if !cfg.config.lifeline_order.is_empty() {
                    let order = cfg.config.lifeline_order.clone();
                    self.reorder_participants(&order);
                }
            }
            None => {
                self.active_config_id = None;
                self.active_config = None;
                self.rules_by_boundary.clear();
                self.include_boundary_set.clear();
                self.counter_postings = build_counter_postings(default_header_counters());
            }
        }
        self.reevaluate_sla_and_rebuild_postings();
    }

    fn reorder_participants(&mut self, desired_order: &[String]) {
        if self.participants.len() <= 1 || desired_order.is_empty() {
            return;
        }
        let mut perm: Vec<usize> = Vec::with_capacity(self.participants.len());
        let mut used = vec![false; self.participants.len()];
        for wanted in desired_order {
            let needle = wanted.trim();
            if needle.is_empty() {
                continue;
            }
            for (idx, p) in self.participants.iter().enumerate() {
                if !used[idx]
                    && (p.role.eq_ignore_ascii_case(needle)
                        || p.process_id.eq_ignore_ascii_case(needle)
                        || p.label.eq_ignore_ascii_case(needle))
                {
                    used[idx] = true;
                    perm.push(idx);
                }
            }
        }
        for (idx, was_used) in used.iter().enumerate() {
            if !*was_used {
                perm.push(idx);
            }
        }
        let is_identity = perm.iter().enumerate().all(|(new_i, &old_i)| new_i == old_i);
        if is_identity {
            return;
        }

        let mut old_to_new = vec![0usize; self.participants.len()];
        for (new_idx, &old_idx) in perm.iter().enumerate() {
            old_to_new[old_idx] = new_idx;
        }

        let old_participants = std::mem::take(&mut self.participants);
        let old_edges_by_p = std::mem::take(&mut self.edges_by_participant);
        let old_timelines = std::mem::take(&mut self.participant_timelines);
        let old_sorted = std::mem::take(&mut self.participant_timeline_sorted);
        let old_lanes = std::mem::take(&mut self.active_span_lanes);

        let mut opt_p: Vec<Option<SequenceParticipant>> = old_participants.into_iter().map(Some).collect();
        let mut opt_ep: Vec<Option<Vec<usize>>> = old_edges_by_p.into_iter().map(Some).collect();
        let mut opt_tl: Vec<Option<Vec<(i64, usize)>>> = old_timelines.into_iter().map(Some).collect();
        let mut opt_ln: Vec<Option<Vec<Option<usize>>>> = old_lanes.into_iter().map(Some).collect();

        self.participant_by_id.clear();
        for (new_idx, &old_idx) in perm.iter().enumerate() {
            if let Some(mut p) = opt_p[old_idx].take() {
                p.index = new_idx;
                self.participant_by_id.insert(p.process_id.clone(), new_idx);
                self.participants.push(p);
            }
            self.edges_by_participant
                .push(opt_ep[old_idx].take().unwrap_or_default());
            self.participant_timelines
                .push(opt_tl[old_idx].take().unwrap_or_default());
            self.participant_timeline_sorted.push(old_sorted[old_idx]);
            self.active_span_lanes.push(opt_ln[old_idx].take().unwrap_or_default());
        }

        for edge in &mut self.edges {
            if edge.from_participant < old_to_new.len() {
                edge.from_participant = old_to_new[edge.from_participant];
            }
            for tp in &mut edge.to_participants {
                if *tp < old_to_new.len() {
                    *tp = old_to_new[*tp];
                }
            }
        }
        for meta in &mut self.edge_meta {
            if let Some((p_idx, lane)) = meta.span_lane
                && p_idx < old_to_new.len()
            {
                meta.span_lane = Some((old_to_new[p_idx], lane));
            }
        }
    }

    /// Construct a finalized sequence model from a full batch of marker inputs
    /// by feeding every event through the exact same incremental
    /// [`Self::push_marker_event`] loop followed by [`Self::finalize_stream`].
    pub fn from_marker_events(
        participants: Vec<SequenceParticipant>,
        contracts: HashMap<String, BoundaryContractConfig>,
        inputs: impl IntoIterator<Item = SequenceMarkerInput>,
    ) -> Self {
        let mut model = Self::new(participants, contracts);
        for input in inputs {
            model.push_marker_event(input);
        }
        model.finalize_stream();
        model
    }

    /// Override the tail window used when classifying unpaired sends near
    /// stream end as `InFlightAtTraceEnd`.
    pub fn set_in_flight_tail_ns(&mut self, tail_ns: u64) {
        self.in_flight_tail_ns = tail_ns;
    }

    /// Attach or update a boundary delivery contract dynamically.
    pub fn set_boundary_contract(&mut self, boundary_id: impl Into<String>, config: BoundaryContractConfig) {
        self.contracts.insert(boundary_id.into(), config);
    }

    /// Ensure a participant exists in the model, returning its column index.
    pub fn register_participant(
        &mut self,
        process_id: impl Into<String>,
        label: impl Into<String>,
        language: impl Into<String>,
        role: impl Into<String>,
    ) -> usize {
        let pid = process_id.into();
        if let Some(&idx) = self.participant_by_id.get(&pid) {
            return idx;
        }
        let idx = self.participants.len();
        self.participants.push(SequenceParticipant {
            index: idx,
            process_id: pid.clone(),
            label: label.into(),
            language: language.into(),
            role: role.into(),
            edge_count: 0,
        });
        self.participant_by_id.insert(pid, idx);
        self.edges_by_participant.push(Vec::new());
        self.participant_timelines.push(Vec::new());
        self.participant_timeline_sorted.push(true);
        self.active_span_lanes.push(Vec::new());
        idx
    }

    fn ensure_participant(&mut self, recording_id: &str) -> (usize, bool) {
        if let Some(&idx) = self.participant_by_id.get(recording_id) {
            return (idx, false);
        }
        let (label, language) = infer_label_and_language(recording_id, recording_id, None);
        let idx = self.register_participant(recording_id, label, language, recording_id);
        (idx, true)
    }

    /// Total number of sequence edges currently indexed.
    pub fn total_edge_count(&self) -> usize {
        self.edges.len()
    }

    /// Number of participants (lifelines) currently tracked.
    pub fn participant_count(&self) -> usize {
        self.participants.len()
    }

    /// Whether the stream has been finalized (false while live recording).
    pub fn is_finalized(&self) -> bool {
        self.finalized
    }

    /// Read-only access to the underlying participants slice.
    pub fn participants(&self) -> &[SequenceParticipant] {
        &self.participants
    }

    /// Read-only access to the underlying edges slice.
    pub fn edges(&self) -> &[SequenceEdge] {
        &self.edges
    }

    fn record_watermark(&mut self, recording_id: &str, ts_ns: Option<u64>) {
        if let Some(ts) = ts_ns {
            self.has_any_timestamps = true;
            let entry = self.peer_watermarks.entry(recording_id.to_string()).or_insert(0);
            if ts > *entry {
                *entry = ts;
            }
            if ts > self.global_watermark_ns {
                self.global_watermark_ns = ts;
            }
        }
    }

    fn push_participant_edge_index(&mut self, p_idx: usize, edge_idx: usize, tick: i64) {
        if let Some(list) = self.edges_by_participant.get_mut(p_idx)
            && list.last().copied() != Some(edge_idx)
        {
            list.push(edge_idx);
        }
        if let Some(timeline) = self.participant_timelines.get_mut(p_idx) {
            if let Some(&(prev_tick, _)) = timeline.last()
                && tick < prev_tick
                && let Some(sorted) = self.participant_timeline_sorted.get_mut(p_idx)
            {
                *sorted = false;
            }
            timeline.push((tick, edge_idx));
        }
    }

    fn evaluate_live_delivery_state(&self, topic: &str, sender_role: &str, meta: &InternalEdgeMeta) -> DeliveryState {
        if !meta.has_send {
            return DeliveryState::Pending;
        }
        match self.contracts.get(topic).map(|c| &c.contract) {
            Some(DeliveryContract::FireAndForget) => {
                if meta.received_roles.is_empty() {
                    DeliveryState::External
                } else {
                    DeliveryState::Delivered
                }
            }
            Some(DeliveryContract::Multicast { expected_roles }) => {
                if expected_roles.is_empty() {
                    if meta.received_roles.is_empty() {
                        DeliveryState::Pending
                    } else {
                        DeliveryState::Delivered
                    }
                } else {
                    let all_satisfied = expected_roles
                        .iter()
                        .filter(|role| role.as_str() != sender_role)
                        .all(|role| meta.received_roles.iter().any(|r| r == role));
                    if all_satisfied {
                        DeliveryState::Delivered
                    } else {
                        DeliveryState::Pending
                    }
                }
            }
            Some(DeliveryContract::PointToPoint) | None => {
                if meta.received_roles.is_empty() {
                    DeliveryState::Pending
                } else {
                    DeliveryState::Delivered
                }
            }
        }
    }

    fn track_pending(&mut self, idx: usize, state: DeliveryState) {
        if state == DeliveryState::Pending {
            self.pending_indices.push(idx);
        }
    }

    fn allocate_span_lane(&mut self, p_idx: usize, edge_idx: usize) -> u16 {
        if let Some(lanes) = self.active_span_lanes.get_mut(p_idx) {
            for (lane_idx, slot) in lanes.iter_mut().enumerate() {
                if slot.is_none() {
                    *slot = Some(edge_idx);
                    return lane_idx as u16;
                }
            }
            let lane_idx = lanes.len();
            lanes.push(Some(edge_idx));
            return lane_idx as u16;
        }
        0
    }

    fn release_span_lane(&mut self, p_idx: usize, edge_idx: usize) {
        if let Some(lanes) = self.active_span_lanes.get_mut(p_idx) {
            for slot in lanes.iter_mut() {
                if *slot == Some(edge_idx) {
                    *slot = None;
                }
            }
        }
    }

    fn record_milestone_ts(&mut self, boundary_id: &str, ts_ns: Option<u64>) {
        if let Some(ts) = ts_ns {
            let key = boundary_id.to_ascii_lowercase();
            let entry = self.last_milestone_ts.entry(key.clone()).or_insert(0);
            if ts >= *entry {
                *entry = ts;
            }
            let list = self.milestone_timestamps.entry(key).or_default();
            if list.last().copied().is_none_or(|last| ts >= last) {
                list.push(ts);
            } else {
                let pos = list.partition_point(|&v| v <= ts);
                list.insert(pos, ts);
            }
        }
    }

    fn milestone_ts_at_or_before(&self, milestone_boundary: &str, target_ts: u64) -> Option<u64> {
        let key = milestone_boundary.to_ascii_lowercase();
        if let Some(&latest) = self.last_milestone_ts.get(&key)
            && latest <= target_ts
        {
            return Some(latest);
        }
        let list = self.milestone_timestamps.get(&key)?;
        if list.is_empty() {
            return None;
        }
        let pos = list.partition_point(|&ts| ts <= target_ts);
        if pos == 0 { None } else { Some(list[pos - 1]) }
    }

    fn evaluate_sla_for_edge(&mut self, idx: usize) {
        let Some(cfg) = self.active_config.as_ref() else {
            return;
        };
        let topic_lower = self.edges[idx].topic.to_ascii_lowercase();
        let Some(rule_indices) = self.rules_by_boundary.get(&topic_lower) else {
            return;
        };
        if rule_indices.is_empty() {
            return;
        }

        let edge_kind = self.edges[idx].kind;
        let start_ts = self.edges[idx]
            .start_jump
            .as_ref()
            .and_then(|j| j.timestamp_ns)
            .or(self.edges[idx].source_jump.timestamp_ns);
        let end_ts = match edge_kind {
            SequenceEdgeKind::Span => self.edges[idx].end_jump.as_ref().and_then(|j| j.timestamp_ns),
            _ => self.edges[idx].target_jumps.iter().filter_map(|j| j.timestamp_ns).min(),
        };
        let duration_us = self.edges[idx].duration_us.or(self.edges[idx].latency_us);

        let mut best: Option<(SlaStatus, SlaSeverity, i64, String, Option<String>)> = None;

        for &r_idx in rule_indices {
            let Some(rule) = cfg.rules.get(r_idx) else {
                continue;
            };
            let kind_ok = match rule.kind {
                SlaRuleKind::Any => edge_kind == SequenceEdgeKind::Span || edge_kind.is_message(),
                SlaRuleKind::Span => edge_kind == SequenceEdgeKind::Span,
                SlaRuleKind::Message => edge_kind.is_message(),
            };
            if !kind_ok {
                continue;
            }

            // 1. Check relative-to-milestone start deadline (`start_deadline_after`)
            if let (Some(dl), Some(s_ts)) = (&rule.start_deadline_after, start_ts)
                && let Some(ms_ts) = self.milestone_ts_at_or_before(&dl.milestone, s_ts)
            {
                let offset_ms = (s_ts - ms_ts) / 1_000_000;
                if offset_ms > dl.max_ms {
                    let delta_ms = (offset_ms - dl.max_ms) as i64;
                    let badge = format_sla_badge(SlaStatus::LateStart, delta_ms, rule.label.as_deref());
                    consider_sla_candidate(
                        &mut best,
                        SlaStatus::LateStart,
                        rule.severity,
                        delta_ms,
                        badge,
                        rule.color.clone(),
                    );
                }
            }

            // 2. Check relative-to-milestone end deadline (`end_deadline_after`)
            if let (Some(dl), Some(e_ts)) = (&rule.end_deadline_after, end_ts) {
                let anchor_ts = start_ts.unwrap_or(e_ts);
                if let Some(ms_ts) = self.milestone_ts_at_or_before(&dl.milestone, anchor_ts)
                    && e_ts >= ms_ts
                {
                    let offset_ms = (e_ts - ms_ts) / 1_000_000;
                    if offset_ms > dl.max_ms {
                        let delta_ms = (offset_ms - dl.max_ms) as i64;
                        let badge = format_sla_badge(SlaStatus::MissedDeadline, delta_ms, rule.label.as_deref());
                        consider_sla_candidate(
                            &mut best,
                            SlaStatus::MissedDeadline,
                            rule.severity,
                            delta_ms,
                            badge,
                            rule.color.clone(),
                        );
                    }
                }
            }

            // 3. Check duration / latency budget (`max_duration_ms`)
            if let (Some(max_ms), Some(dur_us)) = (rule.max_duration_ms, duration_us) {
                let budget_us = max_ms.saturating_mul(1_000);
                if dur_us > budget_us {
                    let delta_ms = ((dur_us / 1_000).saturating_sub(max_ms)).max(1) as i64;
                    let badge = format_sla_badge(SlaStatus::Slow, delta_ms, rule.label.as_deref());
                    consider_sla_candidate(
                        &mut best,
                        SlaStatus::Slow,
                        rule.severity,
                        delta_ms,
                        badge,
                        rule.color.clone(),
                    );
                }
            }
        }

        let edge = &mut self.edges[idx];
        if let Some((status, severity, delta_ms, badge, color)) = best {
            edge.sla_status = status;
            edge.sla_severity = Some(severity);
            edge.sla_delta_ms = Some(delta_ms);
            edge.sla_badge = Some(badge);
            edge.sla_color = color;
        } else {
            edge.sla_status = SlaStatus::Ok;
            edge.sla_severity = None;
            edge.sla_delta_ms = None;
            edge.sla_badge = None;
            edge.sla_color = None;
        }
    }

    fn sync_edge_postings(&mut self, idx: usize) {
        let edge = &self.edges[idx];
        let is_undelivered = edge.delivery_state == DeliveryState::Undelivered;
        let is_late = edge.sla_status.is_late();
        let is_slow = edge.sla_status == SlaStatus::Slow;
        let is_milestone = edge.kind == SequenceEdgeKind::Milestone;
        let is_span = edge.kind == SequenceEdgeKind::Span;
        let is_note = edge.kind == SequenceEdgeKind::Note;

        update_sorted_posting(&mut self.undelivered_indices, idx, is_undelivered);
        update_sorted_posting(&mut self.late_indices, idx, is_late);
        update_sorted_posting(&mut self.slow_indices, idx, is_slow);
        update_sorted_posting(&mut self.milestone_indices, idx, is_milestone);
        update_sorted_posting(&mut self.span_indices, idx, is_span);
        update_sorted_posting(&mut self.note_indices, idx, is_note);

        let include_ok = self.include_boundary_set.is_empty()
            || self.include_boundary_set.contains(&edge.topic.to_ascii_lowercase());
        for counter in &mut self.counter_postings {
            let matches = include_ok && edge_matches_parsed_query(edge, &self.participants, &counter.parsed);
            update_sorted_posting(&mut counter.matches, idx, matches);
        }
    }

    fn reevaluate_sla_and_rebuild_postings(&mut self) {
        self.last_milestone_ts.clear();
        self.milestone_timestamps.clear();
        self.undelivered_indices.clear();
        self.late_indices.clear();
        self.slow_indices.clear();
        self.milestone_indices.clear();
        self.span_indices.clear();
        self.note_indices.clear();
        for c in &mut self.counter_postings {
            c.matches.clear();
        }

        let len = self.edges.len();
        for idx in 0..len {
            if self.edges[idx].kind == SequenceEdgeKind::Milestone {
                let topic = self.edges[idx].topic.clone();
                let ts = self.edges[idx].source_jump.timestamp_ns;
                self.record_milestone_ts(&topic, ts);
            }
            if self.active_config.is_some() {
                self.evaluate_sla_for_edge(idx);
            } else {
                let edge = &mut self.edges[idx];
                edge.sla_status = SlaStatus::Ok;
                edge.sla_severity = None;
                edge.sla_delta_ms = None;
                edge.sla_badge = None;
                edge.sla_color = None;
            }
            self.sync_edge_postings(idx);
        }
    }

    fn record_push_ordering(&mut self, ts_ns: Option<u64>, tick: i64) {
        if let Some(ts) = ts_ns {
            if let Some(prev_ts) = self.last_pushed_ts
                && ts < prev_ts
            {
                self.needs_resort = true;
            }
            self.last_pushed_ts = Some(self.last_pushed_ts.map_or(ts, |prev| prev.max(ts)));
        } else {
            if tick < self.last_pushed_tick {
                self.needs_resort = true;
            }
            if tick > self.last_pushed_tick {
                self.last_pushed_tick = tick;
            }
        }
    }

    /// Incrementally ingest one M25 correlation marker firing.
    ///
    /// - O(1) amortized for normal `Send` -> `Recv` -> `Recv` fan-out.
    /// - O(1) amortized for `SpanStart` -> `SpanEnd` lifeline activation pairing.
    /// - Handles out-of-order `Recv`-before-`Send` and `SpanEnd`-before-`SpanStart`.
    /// - Evaluates configured SLA rules and updates header counter posting lists in O(1).
    /// - Returns a compact [`SequenceDelta`] naming every mutated edge index.
    pub fn push_marker_event(&mut self, input: SequenceMarkerInput) -> SequenceDelta {
        let (p_idx, added_p) = self.ensure_participant(&input.recording_id);
        let added_participants = if added_p { vec![p_idx] } else { Vec::new() };
        self.record_watermark(&input.recording_id, input.timestamp_ns);

        let topic = input.payload.boundary_id.clone();
        let key_value = input.payload.key_value.clone();
        let label = format_edge_label(&input.payload);
        let detail = format_edge_detail(&input.payload, &input.source_path, input.source_line);
        let jump = SequenceJumpTarget {
            process_id: input.recording_id.clone(),
            tick: input.tick,
            step_id: input.step_id,
            timestamp_ns: input.timestamp_ns,
            source_path: input.source_path,
            source_line: input.source_line,
        };
        let participant_role = self.participants[p_idx].role.clone();

        let map_key = (topic.clone(), key_value.clone());

        match input.payload.direction {
            MarkerDirection::Send => {
                // Case 1: Out-of-order Recv(s) already created a pending edge for this key.
                if let Some(&existing_idx) = self.by_key.get(&map_key)
                    && !self.edge_meta[existing_idx].has_send
                {
                    let edge = &mut self.edges[existing_idx];
                    let meta = &mut self.edge_meta[existing_idx];
                    meta.has_send = true;
                    if let Some(send_ts) = input.timestamp_ns {
                        meta.sort_ts_ns = Some(meta.sort_ts_ns.map_or(send_ts, |prev| prev.min(send_ts)));
                    }
                    edge.from_participant = p_idx;
                    edge.source_jump = jump;
                    if !label.is_empty() {
                        edge.label = label;
                    }
                    if edge.detail.is_none() {
                        edge.detail = detail;
                    }
                    // Compute latency against first receiver with timestamp >= send_ts.
                    edge.latency_us = compute_edge_latency_us(edge.source_jump.timestamp_ns, &edge.target_jumps);
                    edge.kind = match edge.target_jumps.len() {
                        0 => SequenceEdgeKind::Unmatched,
                        1 => SequenceEdgeKind::Matched,
                        _ => SequenceEdgeKind::Multicast,
                    };
                    let new_state =
                        self.evaluate_live_delivery_state(&topic, &participant_role, &self.edge_meta[existing_idx]);
                    self.edges[existing_idx].delivery_state = new_state;
                    if !self.edges[existing_idx].to_participants.contains(&p_idx) {
                        self.participants[p_idx].edge_count += 1;
                    }
                    self.push_participant_edge_index(p_idx, existing_idx, input.tick);
                    self.evaluate_sla_for_edge(existing_idx);
                    self.sync_edge_postings(existing_idx);
                    // Out-of-order send may have an earlier timestamp than the
                    // edge's current position.
                    self.needs_resort = true;
                    return SequenceDelta {
                        total_count: self.edges.len(),
                        mutated_indices: vec![existing_idx],
                        added_participants,
                    };
                }

                // Case 2: Normal Send (or multi-sender key -> distinct edge).
                let idx = self.edges.len();
                let order_seq = self.next_order_seq;
                self.next_order_seq += 1;
                self.record_push_ordering(input.timestamp_ns, input.tick);

                let meta = InternalEdgeMeta {
                    has_send: true,
                    sort_ts_ns: input.timestamp_ns,
                    order_seq,
                    received_roles: Vec::new(),
                    span_lane: None,
                };
                let delivery_state = self.evaluate_live_delivery_state(&topic, &participant_role, &meta);

                let edge = SequenceEdge {
                    index: idx,
                    kind: SequenceEdgeKind::Unmatched,
                    delivery_state,
                    topic: topic.clone(),
                    label,
                    key: key_value,
                    detail,
                    from_participant: p_idx,
                    to_participants: Vec::new(),
                    source_jump: jump,
                    target_jumps: Vec::new(),
                    latency_us: None,
                    is_future: false,
                    start_jump: None,
                    end_jump: None,
                    duration_us: None,
                    depth: 0,
                    sla_status: SlaStatus::Ok,
                    sla_severity: None,
                    sla_delta_ms: None,
                    sla_badge: None,
                    sla_color: None,
                };

                self.edges.push(edge);
                self.edge_meta.push(meta);
                self.by_key.entry(map_key).or_insert(idx);
                self.participants[p_idx].edge_count += 1;
                *self.topic_counts.entry(topic.clone()).or_insert(0) += 1;
                self.edges_by_topic.entry(topic).or_default().push(idx);
                self.push_participant_edge_index(p_idx, idx, input.tick);
                self.track_pending(idx, delivery_state);
                self.evaluate_sla_for_edge(idx);
                self.sync_edge_postings(idx);

                SequenceDelta {
                    total_count: self.edges.len(),
                    mutated_indices: vec![idx],
                    added_participants,
                }
            }
            MarkerDirection::Recv => {
                // Case 1: Matching Send (or earlier out-of-order Recv) exists.
                if let Some(&existing_idx) = self.by_key.get(&map_key) {
                    // Deduplicate identical (process_id, step_id) recv firings.
                    if self.edges[existing_idx]
                        .target_jumps
                        .iter()
                        .any(|t| t.process_id == jump.process_id && t.step_id == jump.step_id)
                    {
                        return SequenceDelta {
                            total_count: self.edges.len(),
                            mutated_indices: Vec::new(),
                            added_participants,
                        };
                    }

                    let already_participant = self.edges[existing_idx].from_participant == p_idx
                        || self.edges[existing_idx].to_participants.contains(&p_idx);

                    self.edges[existing_idx].to_participants.push(p_idx);
                    self.edges[existing_idx].target_jumps.push(jump);

                    if !self.edge_meta[existing_idx]
                        .received_roles
                        .iter()
                        .any(|r| r == &participant_role)
                    {
                        self.edge_meta[existing_idx].received_roles.push(participant_role);
                    }

                    if self.edge_meta[existing_idx].has_send {
                        let recv_count = self.edges[existing_idx].target_jumps.len();
                        self.edges[existing_idx].kind = if recv_count == 1 {
                            SequenceEdgeKind::Matched
                        } else {
                            SequenceEdgeKind::Multicast
                        };
                        self.edges[existing_idx].latency_us = compute_edge_latency_us(
                            self.edges[existing_idx].source_jump.timestamp_ns,
                            &self.edges[existing_idx].target_jumps,
                        );
                        let sender_role = self.participants[self.edges[existing_idx].from_participant]
                            .role
                            .clone();
                        let new_state =
                            self.evaluate_live_delivery_state(&topic, &sender_role, &self.edge_meta[existing_idx]);
                        self.edges[existing_idx].delivery_state = new_state;
                    } else if let Some(recv_ts) = input.timestamp_ns {
                        let meta = &mut self.edge_meta[existing_idx];
                        meta.sort_ts_ns = Some(meta.sort_ts_ns.map_or(recv_ts, |prev| prev.min(recv_ts)));
                    }

                    if !already_participant {
                        self.participants[p_idx].edge_count += 1;
                    }
                    self.push_participant_edge_index(p_idx, existing_idx, input.tick);
                    self.evaluate_sla_for_edge(existing_idx);
                    self.sync_edge_postings(existing_idx);

                    return SequenceDelta {
                        total_count: self.edges.len(),
                        mutated_indices: vec![existing_idx],
                        added_participants,
                    };
                }

                // Case 2: Out-of-order Recv arrives before Send.
                let idx = self.edges.len();
                let order_seq = self.next_order_seq;
                self.next_order_seq += 1;
                self.record_push_ordering(input.timestamp_ns, input.tick);

                let meta = InternalEdgeMeta {
                    has_send: false,
                    sort_ts_ns: input.timestamp_ns,
                    order_seq,
                    received_roles: vec![participant_role],
                    span_lane: None,
                };
                let edge = SequenceEdge {
                    index: idx,
                    kind: SequenceEdgeKind::Unmatched,
                    delivery_state: DeliveryState::Pending,
                    topic: topic.clone(),
                    label,
                    key: key_value,
                    detail,
                    from_participant: p_idx,
                    to_participants: vec![p_idx],
                    source_jump: jump.clone(),
                    target_jumps: vec![jump],
                    latency_us: None,
                    is_future: false,
                    start_jump: None,
                    end_jump: None,
                    duration_us: None,
                    depth: 0,
                    sla_status: SlaStatus::Ok,
                    sla_severity: None,
                    sla_delta_ms: None,
                    sla_badge: None,
                    sla_color: None,
                };

                self.edges.push(edge);
                self.edge_meta.push(meta);
                self.by_key.insert(map_key, idx);
                self.participants[p_idx].edge_count += 1;
                *self.topic_counts.entry(topic.clone()).or_insert(0) += 1;
                self.edges_by_topic.entry(topic).or_default().push(idx);
                self.push_participant_edge_index(p_idx, idx, input.tick);
                self.track_pending(idx, DeliveryState::Pending);
                self.sync_edge_postings(idx);

                SequenceDelta {
                    total_count: self.edges.len(),
                    mutated_indices: vec![idx],
                    added_participants,
                }
            }
            MarkerDirection::Milestone => {
                // Project-configured horizontal divider line spanning all lifelines.
                // Updates `last_milestone_ts[boundary_id]` for O(1) relative-to-milestone SLA checks.
                let idx = self.edges.len();
                let order_seq = self.next_order_seq;
                self.next_order_seq += 1;
                self.record_push_ordering(input.timestamp_ns, input.tick);
                self.record_milestone_ts(&topic, input.timestamp_ns);

                let meta = InternalEdgeMeta {
                    has_send: true,
                    sort_ts_ns: input.timestamp_ns,
                    order_seq,
                    received_roles: Vec::new(),
                    span_lane: None,
                };
                let edge = SequenceEdge {
                    index: idx,
                    kind: SequenceEdgeKind::Milestone,
                    delivery_state: DeliveryState::Delivered,
                    topic: topic.clone(),
                    label,
                    key: key_value,
                    detail,
                    from_participant: p_idx,
                    to_participants: Vec::new(),
                    source_jump: jump,
                    target_jumps: Vec::new(),
                    latency_us: None,
                    is_future: false,
                    start_jump: None,
                    end_jump: None,
                    duration_us: None,
                    depth: 0,
                    sla_status: SlaStatus::Ok,
                    sla_severity: None,
                    sla_delta_ms: None,
                    sla_badge: None,
                    sla_color: None,
                };

                self.edges.push(edge);
                self.edge_meta.push(meta);
                self.participants[p_idx].edge_count += 1;
                *self.topic_counts.entry(topic.clone()).or_insert(0) += 1;
                self.edges_by_topic.entry(topic).or_default().push(idx);
                self.push_participant_edge_index(p_idx, idx, input.tick);
                self.sync_edge_postings(idx);

                SequenceDelta {
                    total_count: self.edges.len(),
                    mutated_indices: vec![idx],
                    added_participants,
                }
            }
            MarkerDirection::SpanStart => {
                let span_key = (input.recording_id.clone(), topic.clone(), key_value.clone());

                // Case 1: Out-of-order SpanEnd arrived earlier for this (recording, boundary, key).
                if let Some(existing_idx) = self.orphan_span_ends.get_mut(&span_key).and_then(|stack| stack.pop()) {
                    let edge = &mut self.edges[existing_idx];
                    let meta = &mut self.edge_meta[existing_idx];
                    meta.has_send = true;
                    if let Some(start_ts) = input.timestamp_ns {
                        meta.sort_ts_ns = Some(meta.sort_ts_ns.map_or(start_ts, |prev| prev.min(start_ts)));
                    }
                    edge.source_jump = jump.clone();
                    edge.start_jump = Some(jump);
                    if !label.is_empty() {
                        edge.label = label;
                    }
                    if edge.detail.is_none() {
                        edge.detail = detail;
                    }
                    if let (Some(s_ts), Some(e_ts)) = (
                        edge.start_jump.as_ref().and_then(|j| j.timestamp_ns),
                        edge.end_jump.as_ref().and_then(|j| j.timestamp_ns),
                    ) && e_ts >= s_ts
                    {
                        edge.duration_us = Some((e_ts - s_ts) / 1_000);
                    }
                    edge.delivery_state = DeliveryState::Delivered;
                    self.push_participant_edge_index(p_idx, existing_idx, input.tick);
                    self.evaluate_sla_for_edge(existing_idx);
                    self.sync_edge_postings(existing_idx);
                    self.needs_resort = true;
                    return SequenceDelta {
                        total_count: self.edges.len(),
                        mutated_indices: vec![existing_idx],
                        added_participants,
                    };
                }

                // Case 2: Normal SpanStart -> allocate lifeline lane depth and open pending Span.
                let idx = self.edges.len();
                let order_seq = self.next_order_seq;
                self.next_order_seq += 1;
                self.record_push_ordering(input.timestamp_ns, input.tick);

                let depth = self.allocate_span_lane(p_idx, idx);
                let meta = InternalEdgeMeta {
                    has_send: true,
                    sort_ts_ns: input.timestamp_ns,
                    order_seq,
                    received_roles: Vec::new(),
                    span_lane: Some((p_idx, depth)),
                };
                let edge = SequenceEdge {
                    index: idx,
                    kind: SequenceEdgeKind::Span,
                    delivery_state: DeliveryState::Pending,
                    topic: topic.clone(),
                    label,
                    key: key_value,
                    detail,
                    from_participant: p_idx,
                    to_participants: Vec::new(),
                    source_jump: jump.clone(),
                    target_jumps: Vec::new(),
                    latency_us: None,
                    is_future: false,
                    start_jump: Some(jump),
                    end_jump: None,
                    duration_us: None,
                    depth,
                    sla_status: SlaStatus::Ok,
                    sla_severity: None,
                    sla_delta_ms: None,
                    sla_badge: None,
                    sla_color: None,
                };

                self.edges.push(edge);
                self.edge_meta.push(meta);
                self.open_spans.entry(span_key).or_default().push(idx);
                self.participants[p_idx].edge_count += 1;
                *self.topic_counts.entry(topic.clone()).or_insert(0) += 1;
                self.edges_by_topic.entry(topic).or_default().push(idx);
                self.push_participant_edge_index(p_idx, idx, input.tick);
                self.track_pending(idx, DeliveryState::Pending);
                self.evaluate_sla_for_edge(idx);
                self.sync_edge_postings(idx);

                SequenceDelta {
                    total_count: self.edges.len(),
                    mutated_indices: vec![idx],
                    added_participants,
                }
            }
            MarkerDirection::SpanEnd => {
                let span_key = (input.recording_id.clone(), topic.clone(), key_value.clone());

                // Case 1: Matching open SpanStart exists -> complete Span in-place in O(1)!
                if let Some(existing_idx) = self.open_spans.get_mut(&span_key).and_then(|stack| stack.pop()) {
                    self.release_span_lane(p_idx, existing_idx);
                    let start_ts = self.edges[existing_idx]
                        .start_jump
                        .as_ref()
                        .and_then(|j| j.timestamp_ns);
                    let duration_us = match (start_ts, jump.timestamp_ns) {
                        (Some(s), Some(e)) if e >= s => Some((e - s) / 1_000),
                        _ => None,
                    };
                    let edge = &mut self.edges[existing_idx];
                    edge.end_jump = Some(jump);
                    edge.duration_us = duration_us;
                    edge.delivery_state = DeliveryState::Delivered;
                    self.evaluate_sla_for_edge(existing_idx);
                    self.sync_edge_postings(existing_idx);

                    return SequenceDelta {
                        total_count: self.edges.len(),
                        mutated_indices: vec![existing_idx],
                        added_participants,
                    };
                }

                // Case 2: Out-of-order SpanEnd arrives before SpanStart.
                let idx = self.edges.len();
                let order_seq = self.next_order_seq;
                self.next_order_seq += 1;
                self.record_push_ordering(input.timestamp_ns, input.tick);

                let meta = InternalEdgeMeta {
                    has_send: false,
                    sort_ts_ns: input.timestamp_ns,
                    order_seq,
                    received_roles: Vec::new(),
                    span_lane: None,
                };
                let edge = SequenceEdge {
                    index: idx,
                    kind: SequenceEdgeKind::Span,
                    delivery_state: DeliveryState::Pending,
                    topic: topic.clone(),
                    label,
                    key: key_value,
                    detail,
                    from_participant: p_idx,
                    to_participants: Vec::new(),
                    source_jump: jump.clone(),
                    target_jumps: Vec::new(),
                    latency_us: None,
                    is_future: false,
                    start_jump: None,
                    end_jump: Some(jump),
                    duration_us: None,
                    depth: 0,
                    sla_status: SlaStatus::Ok,
                    sla_severity: None,
                    sla_delta_ms: None,
                    sla_badge: None,
                    sla_color: None,
                };

                self.edges.push(edge);
                self.edge_meta.push(meta);
                self.orphan_span_ends.entry(span_key).or_default().push(idx);
                self.participants[p_idx].edge_count += 1;
                *self.topic_counts.entry(topic.clone()).or_insert(0) += 1;
                self.edges_by_topic.entry(topic).or_default().push(idx);
                self.push_participant_edge_index(p_idx, idx, input.tick);
                self.track_pending(idx, DeliveryState::Pending);
                self.sync_edge_postings(idx);

                SequenceDelta {
                    total_count: self.edges.len(),
                    mutated_indices: vec![idx],
                    added_participants,
                }
            }
            MarkerDirection::Note => {
                // Compact inline point annotation pinned to one participant lifeline.
                let idx = self.edges.len();
                let order_seq = self.next_order_seq;
                self.next_order_seq += 1;
                self.record_push_ordering(input.timestamp_ns, input.tick);

                let meta = InternalEdgeMeta {
                    has_send: true,
                    sort_ts_ns: input.timestamp_ns,
                    order_seq,
                    received_roles: Vec::new(),
                    span_lane: None,
                };
                let edge = SequenceEdge {
                    index: idx,
                    kind: SequenceEdgeKind::Note,
                    delivery_state: DeliveryState::Delivered,
                    topic: topic.clone(),
                    label,
                    key: key_value,
                    detail,
                    from_participant: p_idx,
                    to_participants: Vec::new(),
                    source_jump: jump,
                    target_jumps: Vec::new(),
                    latency_us: None,
                    is_future: false,
                    start_jump: None,
                    end_jump: None,
                    duration_us: None,
                    depth: 0,
                    sla_status: SlaStatus::Ok,
                    sla_severity: None,
                    sla_delta_ms: None,
                    sla_badge: None,
                    sla_color: None,
                };

                self.edges.push(edge);
                self.edge_meta.push(meta);
                self.participants[p_idx].edge_count += 1;
                *self.topic_counts.entry(topic.clone()).or_insert(0) += 1;
                self.edges_by_topic.entry(topic).or_default().push(idx);
                self.push_participant_edge_index(p_idx, idx, input.tick);
                self.sync_edge_postings(idx);

                SequenceDelta {
                    total_count: self.edges.len(),
                    mutated_indices: vec![idx],
                    added_participants,
                }
            }
        }
    }

    /// Incrementally project an optional chronology span (P2P / HTTP / Tx) into
    /// the sequence diagram when it represents an interaction not already
    /// paired via M25 correlation markers.
    pub fn push_chronology_span(&mut self, recording_id: &str, span: &SpanRecord) -> SequenceDelta {
        let span_type = span.span_type.trim().to_ascii_lowercase();
        let topic = match span_type.as_str() {
            SPAN_TYPE_WEB_REQUEST | SPAN_TYPE_HTTP => "http".to_string(),
            SPAN_TYPE_P2P | SPAN_TYPE_GOSSIPSUB | SPAN_TYPE_LIBP2P => span_type,
            "tx" | "on-chain-tx" | "blockchain-tx" | "evm-tx" => "tx".to_string(),
            _ => {
                return SequenceDelta {
                    total_count: self.edges.len(),
                    mutated_indices: Vec::new(),
                    added_participants: Vec::new(),
                };
            }
        };

        let key = format!("span:{}", span.span_id);
        if self.by_key.contains_key(&(topic.clone(), key.clone())) {
            return SequenceDelta {
                total_count: self.edges.len(),
                mutated_indices: Vec::new(),
                added_participants: Vec::new(),
            };
        }

        let (p_idx, added_p) = self.ensure_participant(recording_id);
        let added_participants = if added_p { vec![p_idx] } else { Vec::new() };
        let ts_ns = if span.start_wall_ns > 0 {
            Some(span.start_wall_ns)
        } else {
            None
        };
        self.record_watermark(recording_id, ts_ns);

        let latency_us = if span.end_wall_ns > span.start_wall_ns {
            Some((span.end_wall_ns - span.start_wall_ns) / 1000)
        } else {
            None
        };
        let label = if !span.label.is_empty() {
            span.label.clone()
        } else {
            format!("{} #{}", topic, span.span_id)
        };
        let delivery_state = match span.status {
            SpanStatus::Error => DeliveryState::Undelivered,
            _ => DeliveryState::External,
        };
        let tick = span.start_step as i64;
        let idx = self.edges.len();
        let order_seq = self.next_order_seq;
        self.next_order_seq += 1;

        if let Some(ts) = ts_ns {
            if let Some(prev_ts) = self.last_pushed_ts
                && ts < prev_ts
            {
                self.needs_resort = true;
            }
            self.last_pushed_ts = Some(self.last_pushed_ts.map_or(ts, |prev| prev.max(ts)));
        }

        let jump = SequenceJumpTarget {
            process_id: recording_id.to_string(),
            tick,
            step_id: tick,
            timestamp_ns: ts_ns,
            source_path: String::new(),
            source_line: 0,
        };

        let detail = if span.metadata.is_empty() {
            None
        } else {
            Some(
                span.metadata
                    .iter()
                    .map(|(k, v)| format!("{k}={v}"))
                    .collect::<Vec<_>>()
                    .join(" · "),
            )
        };

        self.edges.push(SequenceEdge {
            index: idx,
            kind: SequenceEdgeKind::Unmatched,
            delivery_state,
            topic: topic.clone(),
            label,
            key: key.clone(),
            detail,
            from_participant: p_idx,
            to_participants: Vec::new(),
            source_jump: jump,
            target_jumps: Vec::new(),
            latency_us,
            is_future: false,
            start_jump: None,
            end_jump: None,
            duration_us: None,
            depth: 0,
            sla_status: SlaStatus::Ok,
            sla_severity: None,
            sla_delta_ms: None,
            sla_badge: None,
            sla_color: None,
        });
        self.edge_meta.push(InternalEdgeMeta {
            has_send: true,
            sort_ts_ns: ts_ns,
            order_seq,
            received_roles: Vec::new(),
            span_lane: None,
        });
        self.by_key.insert((topic.clone(), key), idx);
        self.participants[p_idx].edge_count += 1;
        *self.topic_counts.entry(topic.clone()).or_insert(0) += 1;
        self.edges_by_topic.entry(topic).or_default().push(idx);
        self.push_participant_edge_index(p_idx, idx, tick);
        self.evaluate_sla_for_edge(idx);
        self.sync_edge_postings(idx);

        SequenceDelta {
            total_count: self.edges.len(),
            mutated_indices: vec![idx],
            added_participants,
        }
    }

    /// Advance the observed timestamp watermark for `recording_id` during live
    /// streaming.
    ///
    /// Inspects ONLY currently `Pending` edges (O(pending), never O(N)). Any
    /// pending edge whose boundary has a [`BoundaryContractConfig`] with a
    /// `timeout_ns` whose deadline has elapsed on the expected peer(s)
    /// transitions to [`DeliveryState::Undelivered`] in-place.
    pub fn advance_peer_watermark(&mut self, recording_id: &str, ts_ns: u64) -> SequenceDelta {
        self.record_watermark(recording_id, Some(ts_ns));
        let mut mutated = Vec::new();
        let mut still_pending = Vec::with_capacity(self.pending_indices.len());

        let pending = std::mem::take(&mut self.pending_indices);
        for idx in pending {
            if self.edges[idx].delivery_state != DeliveryState::Pending {
                continue;
            }
            let Some(send_ts) = self.edges[idx].source_jump.timestamp_ns else {
                still_pending.push(idx);
                continue;
            };
            let topic = self.edges[idx].topic.as_str();
            let Some(cfg) = self.contracts.get(topic) else {
                still_pending.push(idx);
                continue;
            };
            let Some(timeout_ns) = cfg.timeout_ns else {
                still_pending.push(idx);
                continue;
            };
            let deadline = send_ts.saturating_add(timeout_ns);
            let sender_pid = self.edges[idx].source_jump.process_id.as_str();
            let sender_role = self.participants[self.edges[idx].from_participant].role.as_str();

            let expired = match &cfg.contract {
                DeliveryContract::FireAndForget => false,
                DeliveryContract::PointToPoint => {
                    // Expired once any other recorded peer (or global clock if single peer)
                    // has progressed past `send_ts + timeout_ns` without delivering.
                    let other_peer_past = self
                        .peer_watermarks
                        .iter()
                        .any(|(pid, &wm)| pid != sender_pid && wm >= deadline);
                    other_peer_past || (self.participants.len() <= 1 && self.global_watermark_ns >= deadline)
                }
                DeliveryContract::Multicast { expected_roles } => {
                    let missing_roles: Vec<&String> = expected_roles
                        .iter()
                        .filter(|role| {
                            role.as_str() != sender_role
                                && !self.edge_meta[idx].received_roles.iter().any(|r| r == *role)
                        })
                        .collect();
                    if missing_roles.is_empty() {
                        false
                    } else {
                        // Expired once every missing expected role's peer has passed deadline.
                        missing_roles.iter().all(|role| self.role_watermark(role) >= deadline)
                    }
                }
            };

            if expired && self.edge_meta[idx].has_send {
                self.edges[idx].delivery_state = DeliveryState::Undelivered;
                self.annotate_missing_roles_detail(idx);
                self.sync_edge_postings(idx);
                mutated.push(idx);
            } else {
                still_pending.push(idx);
            }
        }
        self.pending_indices = still_pending;

        SequenceDelta {
            total_count: self.edges.len(),
            mutated_indices: mutated,
            added_participants: Vec::new(),
        }
    }

    fn role_watermark(&self, role: &str) -> u64 {
        self.participants
            .iter()
            .filter(|p| p.role == role || p.process_id == role)
            .filter_map(|p| self.peer_watermarks.get(&p.process_id).copied())
            .max()
            .unwrap_or(0)
    }

    fn max_other_peer_watermark(&self, sender_pid: &str) -> u64 {
        self.peer_watermarks
            .iter()
            .filter(|(pid, _)| pid.as_str() != sender_pid)
            .map(|(_, &wm)| wm)
            .max()
            .unwrap_or(self.global_watermark_ns)
    }

    fn annotate_missing_roles_detail(&mut self, idx: usize) {
        let topic = self.edges[idx].topic.as_str();
        let Some(cfg) = self.contracts.get(topic) else {
            return;
        };
        if let DeliveryContract::Multicast { expected_roles } = &cfg.contract {
            let sender_role = self.participants[self.edges[idx].from_participant].role.as_str();
            let missing: Vec<&str> = expected_roles
                .iter()
                .filter(|role| {
                    role.as_str() != sender_role && !self.edge_meta[idx].received_roles.iter().any(|r| r == *role)
                })
                .map(String::as_str)
                .collect();
            if !missing.is_empty() {
                let note = format!("missing receivers: {}", missing.join(", "));
                self.edges[idx].detail = Some(match &self.edges[idx].detail {
                    Some(existing) if !existing.is_empty() => format!("{existing} | {note}"),
                    _ => note,
                });
            }
        }
    }

    /// Finalize the stream (called when a live recording stops or after
    /// feeding a complete recorded session).
    ///
    /// Resolves every remaining `Pending` edge into `Delivered`, `Undelivered`,
    /// `InFlightAtTraceEnd`, or `External` (never blindly raising false-positive
    /// `Undelivered` alarms for boundaries without a declared contract!), and
    /// restores strict chronological order if any cross-trace events arrived
    /// out of order.
    pub fn finalize_stream(&mut self) -> SequenceDelta {
        self.finalized = true;
        let mut mutated = Vec::new();
        let pending = std::mem::take(&mut self.pending_indices);

        for idx in pending {
            if self.edges[idx].delivery_state != DeliveryState::Pending {
                continue;
            }
            let new_state = if self.edges[idx].kind == SequenceEdgeKind::Span {
                // An open lifeline activation span whose `span_end` had not occurred
                // before recording stopped is still in flight at trace end.
                DeliveryState::InFlightAtTraceEnd
            } else if !self.edge_meta[idx].has_send {
                // Orphan Recv with no matching recorded Send: external ingress.
                DeliveryState::External
            } else {
                let topic = self.edges[idx].topic.clone();
                let sender_pid = self.edges[idx].source_jump.process_id.clone();
                let sender_role = self.participants[self.edges[idx].from_participant].role.clone();
                let send_ts = self.edges[idx].source_jump.timestamp_ns;
                let has_any_recv = !self.edges[idx].target_jumps.is_empty();

                match self.contracts.get(&topic).cloned() {
                    Some(BoundaryContractConfig {
                        contract: DeliveryContract::FireAndForget,
                        ..
                    }) => {
                        if has_any_recv {
                            DeliveryState::Delivered
                        } else {
                            DeliveryState::External
                        }
                    }
                    Some(BoundaryContractConfig {
                        contract: DeliveryContract::PointToPoint,
                        timeout_ns,
                    }) => {
                        if has_any_recv {
                            DeliveryState::Delivered
                        } else if let (Some(ts), Some(timeout)) = (send_ts, timeout_ns)
                            && self.max_other_peer_watermark(&sender_pid) < ts.saturating_add(timeout)
                        {
                            DeliveryState::InFlightAtTraceEnd
                        } else if let Some(ts) = send_ts
                            && timeout_ns.is_none()
                            && self.global_watermark_ns.saturating_sub(ts) <= self.in_flight_tail_ns
                            && self.global_watermark_ns > 0
                        {
                            DeliveryState::InFlightAtTraceEnd
                        } else {
                            DeliveryState::Undelivered
                        }
                    }
                    Some(BoundaryContractConfig {
                        contract: DeliveryContract::Multicast { expected_roles },
                        timeout_ns,
                    }) => {
                        let missing: Vec<String> = expected_roles
                            .into_iter()
                            .filter(|role| {
                                role != &sender_role && !self.edge_meta[idx].received_roles.iter().any(|r| r == role)
                            })
                            .collect();
                        if missing.is_empty() && (has_any_recv || self.participants.len() <= 1) {
                            DeliveryState::Delivered
                        } else if let (Some(ts), Some(timeout)) = (send_ts, timeout_ns)
                            && missing
                                .iter()
                                .any(|role| self.role_watermark(role) < ts.saturating_add(timeout))
                        {
                            DeliveryState::InFlightAtTraceEnd
                        } else {
                            DeliveryState::Undelivered
                        }
                    }
                    None => {
                        // Safe default for existing M25 markers without an explicit contract:
                        // paired => Delivered, unpaired near stream end => InFlightAtTraceEnd,
                        // otherwise neutral External (never a false-positive error!).
                        if has_any_recv {
                            DeliveryState::Delivered
                        } else if let Some(ts) = send_ts
                            && self.global_watermark_ns > 0
                            && self.global_watermark_ns.saturating_sub(ts) <= self.in_flight_tail_ns
                        {
                            DeliveryState::InFlightAtTraceEnd
                        } else {
                            DeliveryState::External
                        }
                    }
                }
            };

            self.edges[idx].delivery_state = new_state;
            if new_state == DeliveryState::Undelivered {
                self.annotate_missing_roles_detail(idx);
            }
            self.sync_edge_postings(idx);
            mutated.push(idx);
        }

        if self.needs_resort && self.edges.len() > 1 {
            self.resort_chronologically_and_rebuild_indices();
            // After a full chronological re-order, conservatively report full refresh.
            mutated = (0..self.edges.len()).collect();
        } else {
            // Ensure any per-participant timeline that saw out-of-order ticks is sorted
            // for O(log N) playhead binary search.
            for (p_idx, sorted) in self.participant_timeline_sorted.iter_mut().enumerate() {
                if !*sorted {
                    self.participant_timelines[p_idx].sort_unstable_by_key(|&(tick, edge_idx)| (tick, edge_idx));
                    *sorted = true;
                }
            }
        }

        SequenceDelta {
            total_count: self.edges.len(),
            mutated_indices: mutated,
            added_participants: Vec::new(),
        }
    }

    fn resort_chronologically_and_rebuild_indices(&mut self) {
        let len = self.edges.len();
        let mut order: Vec<usize> = (0..len).collect();
        let use_ts = self.has_any_timestamps;

        order.sort_by(|&a, &b| {
            let ma = &self.edge_meta[a];
            let mb = &self.edge_meta[b];
            let ea = &self.edges[a];
            let eb = &self.edges[b];
            if use_ts {
                ma.sort_ts_ns
                    .unwrap_or(u64::MAX)
                    .cmp(&mb.sort_ts_ns.unwrap_or(u64::MAX))
                    .then_with(|| ea.source_jump.tick.cmp(&eb.source_jump.tick))
                    .then_with(|| ma.order_seq.cmp(&mb.order_seq))
            } else {
                ea.source_jump
                    .tick
                    .cmp(&eb.source_jump.tick)
                    .then_with(|| ea.source_jump.step_id.cmp(&eb.source_jump.step_id))
                    .then_with(|| ma.order_seq.cmp(&mb.order_seq))
            }
        });

        let old_edges = std::mem::take(&mut self.edges);
        let old_meta = std::mem::take(&mut self.edge_meta);
        let mut old_edges_opt: Vec<Option<SequenceEdge>> = old_edges.into_iter().map(Some).collect();
        let mut old_meta_opt: Vec<Option<InternalEdgeMeta>> = old_meta.into_iter().map(Some).collect();

        self.edges = Vec::with_capacity(len);
        self.edge_meta = Vec::with_capacity(len);
        self.by_key.clear();
        self.open_spans.clear();
        self.orphan_span_ends.clear();
        self.edges_by_topic.clear();
        for list in &mut self.edges_by_participant {
            list.clear();
        }
        for tl in &mut self.participant_timelines {
            tl.clear();
        }
        for sorted in &mut self.participant_timeline_sorted {
            *sorted = true;
        }
        for lanes in &mut self.active_span_lanes {
            lanes.clear();
        }

        for (new_idx, old_idx) in order.into_iter().enumerate() {
            let Some(mut edge) = old_edges_opt[old_idx].take() else {
                continue;
            };
            let Some(meta) = old_meta_opt[old_idx].take() else {
                continue;
            };
            edge.index = new_idx;
            if edge.kind.is_message() {
                let map_key = (edge.topic.clone(), edge.key.clone());
                self.by_key.entry(map_key).or_insert(new_idx);
            }
            self.edges_by_topic.entry(edge.topic.clone()).or_default().push(new_idx);

            let from_p = edge.from_participant;
            let from_tick = edge.source_jump.tick;
            self.push_participant_edge_index(from_p, new_idx, from_tick);

            let targets: Vec<(usize, i64)> = edge
                .to_participants
                .iter()
                .copied()
                .zip(edge.target_jumps.iter().map(|t| t.tick))
                .collect();
            for (to_p, to_tick) in targets {
                self.push_participant_edge_index(to_p, new_idx, to_tick);
            }

            self.edges.push(edge);
            self.edge_meta.push(meta);
        }

        for (p_idx, sorted) in self.participant_timeline_sorted.iter_mut().enumerate() {
            if !*sorted {
                self.participant_timelines[p_idx].sort_unstable_by_key(|&(tick, edge_idx)| (tick, edge_idx));
                *sorted = true;
            }
        }
        self.needs_resort = false;
        self.reevaluate_sla_and_rebuild_postings();
    }

    /// O(log N) playhead lookup mapping the active debugger coordinate
    /// `(process_id, tick / step_id, timestamp_ns)` to the nearest edge index
    /// at or before the playhead.
    pub fn playhead_index(&self, playhead: &PlayheadRef) -> Option<usize> {
        if self.edges.is_empty() {
            return None;
        }

        // Fast path 1: explicit timestamp binary search when timestamps are ordered.
        if let Some(target_ts) = playhead.timestamp_ns
            && self.has_any_timestamps
            && !self.needs_resort
        {
            let pos = self
                .edge_meta
                .partition_point(|m| m.sort_ts_ns.is_some_and(|ts| ts <= target_ts));
            if pos == 0 {
                return Some(0);
            }
            return Some((pos - 1).min(self.edges.len() - 1));
        }

        // Fast path 2: per-participant sorted tick timeline O(log N_p) binary search.
        let target_tick = playhead.tick.or(playhead.step_id)?;
        if let Some(pid) = playhead.process_id.as_deref()
            && let Some(&p_idx) = self.participant_by_id.get(pid)
            && let Some(timeline) = self.participant_timelines.get(p_idx)
            && !timeline.is_empty()
        {
            if self.participant_timeline_sorted.get(p_idx).copied().unwrap_or(false) {
                let pos = timeline.partition_point(|&(tick, _)| tick <= target_tick);
                let chosen = if pos == 0 { timeline[0].1 } else { timeline[pos - 1].1 };
                return Some(chosen);
            } else {
                // Fallback linear scan if live stream had unsorted ticks on this peer.
                let mut best: Option<(i64, usize)> = None;
                for &(tick, edge_idx) in timeline {
                    if tick <= target_tick && best.is_none_or(|(bt, _)| tick >= bt) {
                        best = Some((tick, edge_idx));
                    }
                }
                return best.map(|(_, idx)| idx).or_else(|| Some(timeline[0].1));
            }
        }

        // Fast path 3: global tick binary search (single-clock / monotonic traces).
        if !self.needs_resort && !self.has_any_timestamps {
            let pos = self.edges.partition_point(|e| e.source_jump.tick <= target_tick);
            if pos == 0 {
                return Some(0);
            }
            return Some((pos - 1).min(self.edges.len() - 1));
        }

        None
    }

    /// Compute all active header counters with O(log N) binary-search `prev_index`
    /// and `next_index` relative to `cursor_index`.
    pub fn header_counters_at(&self, cursor_index: Option<usize>) -> Vec<SequenceHeaderCounter> {
        let mut out = Vec::with_capacity(self.counter_postings.len());
        for c in &self.counter_postings {
            let count = c.matches.len();
            let (current_match_pos, prev_index, next_index) = compute_counter_nav(&c.matches, cursor_index);
            out.push(SequenceHeaderCounter {
                id: c.config.id.clone(),
                label: c.config.label.clone(),
                query: c.config.query.clone(),
                count,
                severity: c.config.severity,
                show_stepper: c.config.show_stepper,
                current_match_pos,
                prev_index,
                next_index,
            });
        }
        out
    }

    /// Execute an O(log N) quick-jump step (`ct/sequence-diagram-jump-match`)
    /// on a configured/built-in `counter_id` (or an ad-hoc structured `query`).
    pub fn jump_match(&self, args: &SequenceDiagramJumpMatchArgs) -> SequenceDiagramJumpMatchResponse {
        let forward = !args
            .direction
            .as_deref()
            .is_some_and(|d| d.trim().eq_ignore_ascii_case("prev") || d.trim().eq_ignore_ascii_case("backward"));

        let owned_matches: Vec<usize>;
        let matches: &[usize] = if let Some(cid) = args.counter_id.as_deref().map(str::trim).filter(|s| !s.is_empty())
            && let Some(posting) = self
                .counter_postings
                .iter()
                .find(|c| c.config.id.eq_ignore_ascii_case(cid))
        {
            &posting.matches
        } else if let Some(raw_q) = args.query.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            let parsed = ParsedSequenceQuery::parse(raw_q);
            if let Some(hint) = parsed.fast_posting_hint()
                && self.include_boundary_set.is_empty()
                && let Some(slice) = self.fast_posting_slice(&hint)
            {
                slice
            } else {
                owned_matches = (0..self.edges.len())
                    .filter(|&idx| {
                        self.edge_passes_config_boundaries(&self.edges[idx])
                            && edge_matches_parsed_query(&self.edges[idx], &self.participants, &parsed)
                    })
                    .collect();
                &owned_matches
            }
        } else {
            &[]
        };

        if matches.is_empty() {
            return SequenceDiagramJumpMatchResponse {
                found: false,
                target_index: None,
                match_pos: None,
                total_matches: 0,
                edge: None,
                header_counters: self.header_counters_at(args.from_index),
            };
        }

        let (target_pos, target_idx) = step_in_sorted_matches(matches, args.from_index, forward);
        let edge = self.edges.get(target_idx).cloned();
        SequenceDiagramJumpMatchResponse {
            found: true,
            target_index: Some(target_idx),
            match_pos: Some(target_pos),
            total_matches: matches.len(),
            edge,
            header_counters: self.header_counters_at(Some(target_idx)),
        }
    }

    /// Compute summary statistics (`ct/sequence-diagram-stats`), including
    /// per-boundary `p50` / `p95` / `max` durations in microseconds.
    pub fn stats(&self, args: &SequenceDiagramStatsArgs) -> SequenceDiagramStatsResponse {
        let topic_set: HashSet<String> = args
            .topic_filter
            .as_deref()
            .unwrap_or(&[])
            .iter()
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .collect();
        let merged_q = merge_search_and_query(args.search.as_deref(), args.query.as_deref());
        let parsed_q = merged_q.as_deref().map(ParsedSequenceQuery::parse);

        let mut total_edges = 0usize;
        let mut message_count = 0usize;
        let mut span_count = 0usize;
        let mut milestone_count = 0usize;
        let mut note_count = 0usize;
        let mut undelivered_count = 0usize;
        let mut sla_violation_count = 0usize;
        let mut late_start_count = 0usize;
        let mut slow_count = 0usize;
        let mut missed_deadline_count = 0usize;

        struct BoundaryAccum {
            count: usize,
            span_count: usize,
            message_count: usize,
            undelivered_count: usize,
            sla_violation_count: usize,
            durations_us: Vec<u64>,
        }
        let mut by_boundary: HashMap<String, BoundaryAccum> = HashMap::new();

        for edge in &self.edges {
            if !self.edge_passes_config_boundaries(edge) {
                continue;
            }
            if !topic_set.is_empty() && !topic_set.contains(&edge.topic.to_ascii_lowercase()) {
                continue;
            }
            if let Some(ref pq) = parsed_q
                && !pq.is_empty()
                && !edge_matches_parsed_query(edge, &self.participants, pq)
            {
                continue;
            }

            total_edges += 1;
            match edge.kind {
                SequenceEdgeKind::Span => span_count += 1,
                SequenceEdgeKind::Milestone => milestone_count += 1,
                SequenceEdgeKind::Note => note_count += 1,
                SequenceEdgeKind::Matched | SequenceEdgeKind::Multicast | SequenceEdgeKind::Unmatched => {
                    message_count += 1;
                }
            }
            if edge.delivery_state == DeliveryState::Undelivered {
                undelivered_count += 1;
            }
            if edge.sla_status.is_violation() {
                sla_violation_count += 1;
                match edge.sla_status {
                    SlaStatus::LateStart => late_start_count += 1,
                    SlaStatus::Slow => slow_count += 1,
                    SlaStatus::MissedDeadline => missed_deadline_count += 1,
                    SlaStatus::Ok => {}
                }
            }

            let acc = by_boundary.entry(edge.topic.clone()).or_insert_with(|| BoundaryAccum {
                count: 0,
                span_count: 0,
                message_count: 0,
                undelivered_count: 0,
                sla_violation_count: 0,
                durations_us: Vec::new(),
            });
            acc.count += 1;
            if edge.kind == SequenceEdgeKind::Span {
                acc.span_count += 1;
            } else if edge.kind.is_message() {
                acc.message_count += 1;
            }
            if edge.delivery_state == DeliveryState::Undelivered {
                acc.undelivered_count += 1;
            }
            if edge.sla_status.is_violation() {
                acc.sla_violation_count += 1;
            }
            if let Some(dur) = edge.duration_us.or(edge.latency_us) {
                acc.durations_us.push(dur);
            }
        }

        let mut boundary_stats: Vec<SequenceBoundaryStats> = by_boundary
            .into_iter()
            .map(|(boundary, mut acc)| {
                acc.durations_us.sort_unstable();
                let p50_us = percentile_sorted(&acc.durations_us, 50);
                let p95_us = percentile_sorted(&acc.durations_us, 95);
                let max_us = acc.durations_us.last().copied();
                SequenceBoundaryStats {
                    boundary,
                    count: acc.count,
                    span_count: acc.span_count,
                    message_count: acc.message_count,
                    undelivered_count: acc.undelivered_count,
                    sla_violation_count: acc.sla_violation_count,
                    p50_us,
                    p95_us,
                    max_us,
                }
            })
            .collect();
        boundary_stats.sort_by(|a, b| b.count.cmp(&a.count).then_with(|| a.boundary.cmp(&b.boundary)));

        SequenceDiagramStatsResponse {
            total_edges,
            message_count,
            span_count,
            milestone_count,
            note_count,
            undelivered_count,
            sla_violation_count,
            late_start_count,
            slow_count,
            missed_deadline_count,
            header_counters: self.header_counters_at(None),
            available_configs: self.available_configs.clone(),
            active_config: self.active_config_id.clone(),
            boundary_stats,
        }
    }

    fn edge_passes_config_boundaries(&self, edge: &SequenceEdge) -> bool {
        self.include_boundary_set.is_empty() || self.include_boundary_set.contains(&edge.topic.to_ascii_lowercase())
    }

    fn fast_posting_slice(&self, hint: &FastPostingHint) -> Option<&[usize]> {
        match hint {
            FastPostingHint::Undelivered => Some(&self.undelivered_indices),
            FastPostingHint::Late => Some(&self.late_indices),
            FastPostingHint::Slow => Some(&self.slow_indices),
            FastPostingHint::Milestones => Some(&self.milestone_indices),
            FastPostingHint::Spans => Some(&self.span_indices),
            FastPostingHint::Notes => Some(&self.note_indices),
            FastPostingHint::Topic(t) => self
                .edges_by_topic
                .get(t)
                .or_else(|| {
                    self.edges_by_topic
                        .iter()
                        .find(|(k, _)| k.eq_ignore_ascii_case(t))
                        .map(|(_, v)| v)
                })
                .map(Vec::as_slice),
        }
    }

    /// Execute a strictly windowed `ct/sequence-diagram-load` query.
    ///
    /// Guarantees:
    /// - `count` is clamped server-side to `1..=MAX_WINDOW_COUNT` (default `DEFAULT_WINDOW_COUNT`).
    /// - Never materializes or clones more than `count` edges.
    /// - Single-topic, single-participant, and structured anomaly/kind queries hit
    ///   incremental inverted posting lists in O(count) without scanning all N edges.
    /// - Header quick-jump counters compute `prev_index`/`next_index` via O(log N) binary search.
    pub fn query(
        &self,
        args: &SequenceDiagramLoadArgs,
        default_playhead: Option<&PlayheadRef>,
    ) -> SequenceDiagramLoadResponse {
        let requested_count = match args.count {
            Some(0) | None => DEFAULT_WINDOW_COUNT,
            Some(n) => n.min(MAX_WINDOW_COUNT),
        };

        let effective_playhead = PlayheadRef {
            process_id: args
                .active_process_id
                .clone()
                .or_else(|| default_playhead.and_then(|p| p.process_id.clone())),
            tick: args.active_tick.or_else(|| default_playhead.and_then(|p| p.tick)),
            step_id: args.active_step_id.or_else(|| default_playhead.and_then(|p| p.step_id)),
            timestamp_ns: args
                .active_timestamp_ns
                .or_else(|| default_playhead.and_then(|p| p.timestamp_ns)),
        };
        let has_playhead = effective_playhead.process_id.is_some()
            || effective_playhead.tick.is_some()
            || effective_playhead.step_id.is_some()
            || effective_playhead.timestamp_ns.is_some();
        let raw_playhead_idx = if has_playhead {
            self.playhead_index(&effective_playhead)
        } else {
            None
        };

        let topic_filters: Vec<String> = args
            .topic_filter
            .as_deref()
            .unwrap_or(&[])
            .iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();

        let participant_filter_indices: Vec<usize> = args
            .participant_filter
            .as_deref()
            .unwrap_or(&[])
            .iter()
            .filter_map(|raw| {
                let needle = raw.trim();
                if needle.is_empty() {
                    return None;
                }
                if let Some(&idx) = self.participant_by_id.get(needle) {
                    return Some(idx);
                }
                self.participants
                    .iter()
                    .find(|p| p.role.eq_ignore_ascii_case(needle) || p.label.eq_ignore_ascii_case(needle))
                    .map(|p| p.index)
            })
            .collect();
        let participant_filter_requested = args
            .participant_filter
            .as_deref()
            .is_some_and(|list| list.iter().any(|s| !s.trim().is_empty()));

        let state_filters: Vec<DeliveryState> = args
            .delivery_state_filter
            .as_deref()
            .unwrap_or(&[])
            .iter()
            .filter_map(|s| DeliveryState::parse_str(s))
            .collect();
        let state_filter_requested = args
            .delivery_state_filter
            .as_deref()
            .is_some_and(|list| list.iter().any(|s| !s.trim().is_empty()));

        let merged_search = merge_search_and_query(args.search.as_deref(), args.query.as_deref());
        let parsed_query = merged_search
            .as_deref()
            .map(ParsedSequenceQuery::parse)
            .filter(|q| !q.is_empty());

        let has_config_boundary_filter = !self.include_boundary_set.is_empty();
        let no_filters = topic_filters.is_empty()
            && !participant_filter_requested
            && !state_filter_requested
            && parsed_query.is_none()
            && !has_config_boundary_filter;

        let mut topics: Vec<SequenceTopicCount> = self
            .topic_counts
            .iter()
            .filter(|(topic, _)| {
                self.include_boundary_set.is_empty() || self.include_boundary_set.contains(&topic.to_ascii_lowercase())
            })
            .map(|(topic, &count)| SequenceTopicCount {
                topic: topic.clone(),
                count,
            })
            .collect();
        topics.sort_by(|a, b| b.count.cmp(&a.count).then_with(|| a.topic.cmp(&b.topic)));

        let active_config_description = self.active_config.as_ref().and_then(|c| c.description.clone());

        // Fast path A: unfiltered query — direct O(count) slice!
        if no_filters {
            let total_count = self.edges.len();
            let start_index = compute_window_start(
                args.start_index.unwrap_or(0),
                requested_count,
                total_count,
                args.anchor_to_current_step.unwrap_or(false),
                raw_playhead_idx,
            );
            let end_index = (start_index + requested_count).min(total_count);
            let edges: Vec<SequenceEdge> = self.edges[start_index..end_index]
                .iter()
                .map(|edge| {
                    let mut cloned = edge.clone();
                    cloned.is_future = raw_playhead_idx.is_some_and(|p| cloned.index > p);
                    cloned
                })
                .collect();
            let cursor = args.cursor_index.or(raw_playhead_idx).or(Some(start_index));
            return SequenceDiagramLoadResponse {
                participants: self.participants.clone(),
                topics,
                total_count,
                start_index,
                has_more_before: start_index > 0,
                has_more_after: end_index < total_count,
                current_playhead_index: raw_playhead_idx,
                is_live: !self.finalized,
                edges,
                header_counters: self.header_counters_at(cursor),
                available_configs: self.available_configs.clone(),
                active_config: self.active_config_id.clone(),
                active_config_description,
            };
        }

        // Fast path B: single topic filter with no other filters — O(count) slice over posting list!
        if topic_filters.len() == 1
            && !participant_filter_requested
            && !state_filter_requested
            && parsed_query.is_none()
            && (!has_config_boundary_filter
                || self
                    .include_boundary_set
                    .contains(&topic_filters[0].to_ascii_lowercase()))
        {
            let posting = self
                .edges_by_topic
                .get(&topic_filters[0])
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            return self.slice_from_index_list(posting, args, requested_count, raw_playhead_idx, topics);
        }

        // Fast path C: single participant filter with no other filters — O(count) slice over posting list!
        if participant_filter_requested
            && participant_filter_indices.len() == 1
            && topic_filters.is_empty()
            && !state_filter_requested
            && parsed_query.is_none()
            && !has_config_boundary_filter
        {
            let posting = self
                .edges_by_participant
                .get(participant_filter_indices[0])
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            return self.slice_from_index_list(posting, args, requested_count, raw_playhead_idx, topics);
        }

        // Fast path D: structured single-criterion query backed by an incremental posting list!
        if topic_filters.is_empty()
            && !participant_filter_requested
            && !state_filter_requested
            && let Some(ref pq) = parsed_query
        {
            // Check exact match against any configured counter posting list first (handles config boundaries too!)
            if let Some(raw_q) = merged_search.as_deref()
                && let Some(counter) = self
                    .counter_postings
                    .iter()
                    .find(|c| c.config.query.trim().eq_ignore_ascii_case(raw_q))
            {
                return self.slice_from_index_list(&counter.matches, args, requested_count, raw_playhead_idx, topics);
            }
            if !has_config_boundary_filter && let Some(hint) = pq.fast_posting_hint() {
                let posting = self.fast_posting_slice(&hint).unwrap_or(&[]);
                return self.slice_from_index_list(posting, args, requested_count, raw_playhead_idx, topics);
            }
        }

        // General filtered path: pick the narrowest candidate source to scan.
        if (participant_filter_requested && participant_filter_indices.is_empty())
            || (state_filter_requested && state_filters.is_empty())
        {
            return SequenceDiagramLoadResponse {
                participants: self.participants.clone(),
                topics,
                total_count: 0,
                start_index: 0,
                has_more_before: false,
                has_more_after: false,
                current_playhead_index: None,
                is_live: !self.finalized,
                edges: Vec::new(),
                header_counters: self.header_counters_at(args.cursor_index.or(raw_playhead_idx)),
                available_configs: self.available_configs.clone(),
                active_config: self.active_config_id.clone(),
                active_config_description,
            };
        }

        let topic_set: HashSet<&str> = topic_filters.iter().map(String::as_str).collect();
        let participant_set: HashSet<usize> = participant_filter_indices.iter().copied().collect();

        // Pick narrowest candidate posting list when available
        let candidate_slice: Option<&[usize]> = if topic_filters.len() == 1 {
            Some(
                self.edges_by_topic
                    .get(&topic_filters[0])
                    .map(Vec::as_slice)
                    .unwrap_or(&[]),
            )
        } else if participant_filter_indices.len() == 1 {
            Some(self.edges_by_participant[participant_filter_indices[0]].as_slice())
        } else if let Some(ref pq) = parsed_query {
            if pq.statuses.contains(&QueryStatusFilter::Undelivered) {
                Some(&self.undelivered_indices)
            } else if pq.statuses.contains(&QueryStatusFilter::Late)
                || pq.statuses.contains(&QueryStatusFilter::LateStart)
                || pq.statuses.contains(&QueryStatusFilter::MissedDeadline)
            {
                Some(&self.late_indices)
            } else if pq.statuses.contains(&QueryStatusFilter::Slow) {
                Some(&self.slow_indices)
            } else if pq.kinds.contains(&QueryKindFilter::Milestone) {
                Some(&self.milestone_indices)
            } else if pq.kinds.contains(&QueryKindFilter::Span) {
                Some(&self.span_indices)
            } else if pq.kinds.contains(&QueryKindFilter::Note) {
                Some(&self.note_indices)
            } else {
                None
            }
        } else {
            None
        };

        let matched_indices: Vec<usize> = match candidate_slice {
            Some(slice) => slice
                .iter()
                .copied()
                .filter(|&idx| {
                    self.edge_matches_filters(
                        &self.edges[idx],
                        &topic_set,
                        &participant_set,
                        &state_filters,
                        parsed_query.as_ref(),
                    )
                })
                .collect(),
            None => (0..self.edges.len())
                .filter(|&idx| {
                    self.edge_matches_filters(
                        &self.edges[idx],
                        &topic_set,
                        &participant_set,
                        &state_filters,
                        parsed_query.as_ref(),
                    )
                })
                .collect(),
        };

        self.slice_from_index_list(&matched_indices, args, requested_count, raw_playhead_idx, topics)
    }

    fn edge_matches_filters(
        &self,
        edge: &SequenceEdge,
        topic_set: &HashSet<&str>,
        participant_set: &HashSet<usize>,
        state_filters: &[DeliveryState],
        parsed_query: Option<&ParsedSequenceQuery>,
    ) -> bool {
        if !self.edge_passes_config_boundaries(edge) {
            return false;
        }
        if !topic_set.is_empty() && !topic_set.contains(edge.topic.as_str()) {
            return false;
        }
        if !participant_set.is_empty() {
            let involves_sender = participant_set.contains(&edge.from_participant);
            let involves_receiver = edge.to_participants.iter().any(|p| participant_set.contains(p));
            if !involves_sender && !involves_receiver {
                return false;
            }
        }
        if !state_filters.is_empty() && !state_filters.contains(&edge.delivery_state) {
            return false;
        }
        if let Some(pq) = parsed_query
            && !edge_matches_parsed_query(edge, &self.participants, pq)
        {
            return false;
        }
        true
    }

    fn slice_from_index_list(
        &self,
        indices: &[usize],
        args: &SequenceDiagramLoadArgs,
        requested_count: usize,
        raw_playhead_idx: Option<usize>,
        topics: Vec<SequenceTopicCount>,
    ) -> SequenceDiagramLoadResponse {
        let total_count = indices.len();
        let filtered_playhead = raw_playhead_idx.and_then(|raw_p| {
            if indices.is_empty() {
                None
            } else {
                let pos = indices.partition_point(|&orig| orig <= raw_p);
                if pos == 0 {
                    Some(0)
                } else {
                    Some((pos - 1).min(total_count - 1))
                }
            }
        });

        let start_index = compute_window_start(
            args.start_index.unwrap_or(0),
            requested_count,
            total_count,
            args.anchor_to_current_step.unwrap_or(false),
            filtered_playhead,
        );
        let end_index = (start_index + requested_count).min(total_count);
        let edges: Vec<SequenceEdge> = indices[start_index..end_index]
            .iter()
            .enumerate()
            .map(|(offset, &orig_idx)| {
                let mut cloned = self.edges[orig_idx].clone();
                let filtered_idx = start_index + offset;
                cloned.index = filtered_idx;
                cloned.is_future = raw_playhead_idx.is_some_and(|p| orig_idx > p);
                cloned
            })
            .collect();

        let cursor = args
            .cursor_index
            .or(raw_playhead_idx)
            .or_else(|| indices.get(start_index).copied());
        SequenceDiagramLoadResponse {
            participants: self.participants.clone(),
            topics,
            total_count,
            start_index,
            has_more_before: start_index > 0,
            has_more_after: end_index < total_count,
            current_playhead_index: filtered_playhead,
            is_live: !self.finalized,
            edges,
            header_counters: self.header_counters_at(cursor),
            available_configs: self.available_configs.clone(),
            active_config: self.active_config_id.clone(),
            active_config_description: self.active_config.as_ref().and_then(|c| c.description.clone()),
        }
    }
}

fn merge_search_and_query(search: Option<&str>, query: Option<&str>) -> Option<String> {
    let s = search.map(str::trim).filter(|v| !v.is_empty());
    let q = query.map(str::trim).filter(|v| !v.is_empty());
    match (s, q) {
        (Some(a), Some(b)) if a.eq_ignore_ascii_case(b) => Some(a.to_string()),
        (Some(a), Some(b)) => Some(format!("{a} {b}")),
        (Some(a), None) => Some(a.to_string()),
        (None, Some(b)) => Some(b.to_string()),
        (None, None) => None,
    }
}

fn update_sorted_posting(list: &mut Vec<usize>, idx: usize, include: bool) {
    if let Some(&last) = list.last() {
        if idx > last {
            if include {
                list.push(idx);
            }
            return;
        }
        if idx == last {
            if !include {
                list.pop();
            }
            return;
        }
    } else {
        if include {
            list.push(idx);
        }
        return;
    }
    match list.binary_search(&idx) {
        Ok(pos) => {
            if !include {
                list.remove(pos);
            }
        }
        Err(pos) => {
            if include {
                list.insert(pos, idx);
            }
        }
    }
}

fn compute_counter_nav(matches: &[usize], cursor: Option<usize>) -> (Option<usize>, Option<usize>, Option<usize>) {
    if matches.is_empty() {
        return (None, None, None);
    }
    let Some(cur) = cursor else {
        return (None, matches.last().copied(), matches.first().copied());
    };
    let pos_le = matches.partition_point(|&m| m <= cur);
    let current_match_pos = if pos_le > 0 && matches[pos_le - 1] == cur {
        Some(pos_le - 1)
    } else {
        None
    };

    let pos_lt = matches.partition_point(|&m| m < cur);
    let prev_index = if pos_lt > 0 {
        Some(matches[pos_lt - 1])
    } else {
        matches.last().copied()
    };

    let next_index = if pos_le < matches.len() {
        Some(matches[pos_le])
    } else {
        matches.first().copied()
    };

    (current_match_pos, prev_index, next_index)
}

fn step_in_sorted_matches(matches: &[usize], from_index: Option<usize>, forward: bool) -> (usize, usize) {
    let Some(cur) = from_index else {
        return if forward {
            (0, matches[0])
        } else {
            let last = matches.len() - 1;
            (last, matches[last])
        };
    };
    if forward {
        let pos = matches.partition_point(|&m| m <= cur);
        if pos < matches.len() {
            (pos, matches[pos])
        } else {
            (0, matches[0])
        }
    } else {
        let pos = matches.partition_point(|&m| m < cur);
        if pos > 0 {
            (pos - 1, matches[pos - 1])
        } else {
            let last = matches.len() - 1;
            (last, matches[last])
        }
    }
}

fn format_sla_badge(status: SlaStatus, delta_ms: i64, custom_label: Option<&str>) -> String {
    let default_suffix = match status {
        SlaStatus::LateStart => "late",
        SlaStatus::Slow => "slow",
        SlaStatus::MissedDeadline => "missed",
        SlaStatus::Ok => "ok",
    };
    match custom_label.map(str::trim).filter(|s| !s.is_empty()) {
        Some(lbl) => {
            let lower = lbl.to_ascii_lowercase();
            if lower == "late start" || lower == "late" {
                format!("+{delta_ms}ms late")
            } else if lower == "slow" {
                format!("+{delta_ms}ms slow")
            } else if lower == "missed deadline" || lower == "missed" {
                format!("+{delta_ms}ms missed")
            } else {
                format!("{lbl} +{delta_ms}ms")
            }
        }
        None => format!("+{delta_ms}ms {default_suffix}"),
    }
}

fn consider_sla_candidate(
    best: &mut Option<(SlaStatus, SlaSeverity, i64, String, Option<String>)>,
    status: SlaStatus,
    severity: SlaSeverity,
    delta_ms: i64,
    badge: String,
    color: Option<String>,
) {
    let replace = match best {
        None => true,
        Some((cur_status, cur_sev, cur_delta, _, _)) => {
            (severity, status.priority(), delta_ms) > (*cur_sev, cur_status.priority(), *cur_delta)
        }
    };
    if replace {
        *best = Some((status, severity, delta_ms, badge, color));
    }
}

fn edge_matches_parsed_query(
    edge: &SequenceEdge,
    participants: &[SequenceParticipant],
    pq: &ParsedSequenceQuery,
) -> bool {
    for &st in &pq.statuses {
        let ok = match st {
            QueryStatusFilter::Late => edge.sla_status.is_late(),
            QueryStatusFilter::LateStart => edge.sla_status == SlaStatus::LateStart,
            QueryStatusFilter::Slow => edge.sla_status == SlaStatus::Slow,
            QueryStatusFilter::MissedDeadline => edge.sla_status == SlaStatus::MissedDeadline,
            QueryStatusFilter::Anomaly => {
                edge.sla_status.is_violation() || edge.delivery_state == DeliveryState::Undelivered
            }
            QueryStatusFilter::Ok => edge.sla_status.is_ok() && edge.delivery_state != DeliveryState::Undelivered,
            QueryStatusFilter::Undelivered => edge.delivery_state == DeliveryState::Undelivered,
            QueryStatusFilter::Pending => edge.delivery_state == DeliveryState::Pending,
            QueryStatusFilter::Delivered => edge.delivery_state == DeliveryState::Delivered,
            QueryStatusFilter::InFlight => edge.delivery_state == DeliveryState::InFlightAtTraceEnd,
            QueryStatusFilter::External => edge.delivery_state == DeliveryState::External,
        };
        if !ok {
            return false;
        }
    }

    for &k in &pq.kinds {
        let ok = match k {
            QueryKindFilter::Span => edge.kind == SequenceEdgeKind::Span,
            QueryKindFilter::Message => edge.kind.is_message(),
            QueryKindFilter::Matched => edge.kind == SequenceEdgeKind::Matched,
            QueryKindFilter::Multicast => edge.kind == SequenceEdgeKind::Multicast,
            QueryKindFilter::Unmatched => edge.kind == SequenceEdgeKind::Unmatched,
            QueryKindFilter::Milestone => edge.kind == SequenceEdgeKind::Milestone,
            QueryKindFilter::Note => edge.kind == SequenceEdgeKind::Note,
        };
        if !ok {
            return false;
        }
    }

    for t in &pq.topics {
        if !edge.topic.to_ascii_lowercase().contains(t.as_str()) {
            return false;
        }
    }

    for needle in &pq.participants {
        let sender_match = participants.get(edge.from_participant).is_some_and(|p| {
            p.label.to_ascii_lowercase().contains(needle.as_str())
                || p.role.to_ascii_lowercase().contains(needle.as_str())
                || p.process_id.to_ascii_lowercase().contains(needle.as_str())
        });
        let recv_match = edge.to_participants.iter().any(|&p_idx| {
            participants.get(p_idx).is_some_and(|p| {
                p.label.to_ascii_lowercase().contains(needle.as_str())
                    || p.role.to_ascii_lowercase().contains(needle.as_str())
                    || p.process_id.to_ascii_lowercase().contains(needle.as_str())
            })
        });
        if !sender_match && !recv_match {
            return false;
        }
    }

    let eff_duration_us = edge.duration_us.or(edge.latency_us);
    for dur in &pq.durations {
        if !dur.matches_us(eff_duration_us) {
            return false;
        }
    }

    for needle in &pq.text_terms {
        let matches_text = edge.topic.to_ascii_lowercase().contains(needle.as_str())
            || edge.label.to_ascii_lowercase().contains(needle.as_str())
            || edge.key.to_ascii_lowercase().contains(needle.as_str())
            || edge
                .detail
                .as_deref()
                .is_some_and(|d| d.to_ascii_lowercase().contains(needle.as_str()))
            || edge
                .sla_badge
                .as_deref()
                .is_some_and(|b| b.to_ascii_lowercase().contains(needle.as_str()))
            || participants.get(edge.from_participant).is_some_and(|p| {
                p.label.to_ascii_lowercase().contains(needle.as_str())
                    || p.role.to_ascii_lowercase().contains(needle.as_str())
                    || p.process_id.to_ascii_lowercase().contains(needle.as_str())
            })
            || edge.to_participants.iter().any(|&p_idx| {
                participants.get(p_idx).is_some_and(|p| {
                    p.label.to_ascii_lowercase().contains(needle.as_str())
                        || p.role.to_ascii_lowercase().contains(needle.as_str())
                        || p.process_id.to_ascii_lowercase().contains(needle.as_str())
                })
            });
        if !matches_text {
            return false;
        }
    }

    true
}

fn percentile_sorted(sorted: &[u64], pct: usize) -> Option<u64> {
    if sorted.is_empty() {
        return None;
    }
    let idx = ((sorted.len() - 1) * pct) / 100;
    sorted.get(idx).copied()
}

fn compute_window_start(
    requested_start: usize,
    count: usize,
    total_count: usize,
    anchor_to_playhead: bool,
    playhead_index: Option<usize>,
) -> usize {
    if total_count == 0 {
        return 0;
    }
    if anchor_to_playhead && let Some(p) = playhead_index {
        let half = count / 2;
        let centered = p.saturating_sub(half);
        let max_start = total_count.saturating_sub(count);
        return centered.min(max_start);
    }
    requested_start.min(total_count)
}

fn compute_edge_latency_us(send_ts: Option<u64>, targets: &[SequenceJumpTarget]) -> Option<u64> {
    let send = send_ts?;
    targets
        .iter()
        .filter_map(|t| t.timestamp_ns)
        .filter(|&recv| recv >= send)
        .map(|recv| (recv - send) / 1_000)
        .min()
}

fn format_edge_label(payload: &MarkerPayload) -> String {
    if let Some(show) = payload.show_value.as_deref()
        && !show.trim().is_empty()
    {
        return show.trim().to_string();
    }
    if let Some(desc) = payload.description.as_deref()
        && !desc.trim().is_empty()
    {
        return desc.trim().to_string();
    }
    if !payload.key_value.trim().is_empty() {
        return payload.key_value.trim().to_string();
    }
    payload.boundary_id.clone()
}

fn format_edge_detail(payload: &MarkerPayload, source_path: &str, source_line: usize) -> Option<String> {
    let mut parts: Vec<String> = Vec::new();
    if let Some(desc) = payload.description.as_deref()
        && !desc.trim().is_empty()
        && payload.show_value.as_deref() != Some(desc)
    {
        parts.push(desc.trim().to_string());
    }
    if !payload.key_text.is_empty() && !payload.key_value.is_empty() {
        parts.push(format!("{}={}", payload.key_text, payload.key_value));
    }
    if !source_path.is_empty() {
        let base = Path::new(source_path)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(source_path);
        if source_line > 0 {
            parts.push(format!("{base}:{source_line}"));
        } else {
            parts.push(base.to_string());
        }
    }
    if parts.is_empty() {
        None
    } else {
        Some(parts.join(" · "))
    }
}

/// Extract a wall-clock timestamp (nanoseconds since day start) from common
/// client/service log lines (`HH:MM:SS.mmm`, `HH:MM:SS.mm`, `HH:MM:SS.uuuuuu`).
///
/// Recognizes formats emitted by Nimbus (`2026-12-07 23:51:26.236+02:00`),
/// Prysm (`[2026-12-07 23:51:28.41]`), Lighthouse (`Dec 07 23:51:39.001`),
/// Lodestar (`Dec-07 23:51:26.123`), Geth (`[12-07|23:51:26.213]`), and
/// ISO-8601 (`2026-12-07T23:51:26.236Z`).
pub fn extract_log_timestamp_ns(content: &str) -> Option<u64> {
    let bytes = content.as_bytes();
    if bytes.len() < 8 {
        return None;
    }
    // Scan only the prefix of a log line where timestamps appear.
    let limit = bytes.len().min(96);
    let mut i = 0;
    while i + 8 <= limit {
        if bytes[i].is_ascii_digit()
            && bytes[i + 1].is_ascii_digit()
            && bytes[i + 2] == b':'
            && bytes[i + 3].is_ascii_digit()
            && bytes[i + 4].is_ascii_digit()
            && bytes[i + 5] == b':'
            && bytes[i + 6].is_ascii_digit()
            && bytes[i + 7].is_ascii_digit()
        {
            let prev_ok = i == 0 || !bytes[i - 1].is_ascii_digit();
            if prev_ok {
                let hh = parse_two_digits(bytes[i], bytes[i + 1]);
                let mm = parse_two_digits(bytes[i + 3], bytes[i + 4]);
                let ss = parse_two_digits(bytes[i + 6], bytes[i + 7]);
                if hh < 24 && mm < 60 && ss < 60 {
                    let mut frac_ns: u64 = 0;
                    if i + 8 < bytes.len() && bytes[i + 8] == b'.' {
                        let mut scale: u64 = 100_000_000;
                        let mut j = i + 9;
                        while j < bytes.len() && bytes[j].is_ascii_digit() && scale > 0 {
                            frac_ns += u64::from(bytes[j] - b'0') * scale;
                            scale /= 10;
                            j += 1;
                        }
                    }
                    let total_secs = u64::from(hh) * 3600 + u64::from(mm) * 60 + u64::from(ss);
                    return Some(total_secs * 1_000_000_000 + frac_ns);
                }
            }
        }
        i += 1;
    }
    None
}

fn parse_two_digits(hi: u8, lo: u8) -> u32 {
    u32::from(hi - b'0') * 10 + u32::from(lo - b'0')
}

/// Optional helper: read participant languages from a sibling `topology.json`
/// beside `session.toml` when present (e.g. multi-client testnet sessions).
pub fn load_topology_languages(base_dir: &Path) -> HashMap<String, String> {
    let mut map = HashMap::new();
    let path = base_dir.join("topology.json");
    let Ok(raw) = std::fs::read_to_string(&path) else {
        return map;
    };
    let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return map;
    };
    let Some(procs) = val.get("processes").and_then(|v| v.as_array()) else {
        return map;
    };
    for p in procs {
        let Some(role) = p.get("role").and_then(|v| v.as_str()) else {
            continue;
        };
        let Some(lang) = p.get("language").and_then(|v| v.as_str()) else {
            continue;
        };
        if !role.is_empty() && !lang.is_empty() {
            map.insert(role.to_string(), canonical_language_name(lang));
        }
    }
    map
}

fn canonical_language_name(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "nim" => "Nim".to_string(),
        "go" | "golang" => "Go".to_string(),
        "rust" | "rs" => "Rust".to_string(),
        "typescript" | "ts" => "TypeScript".to_string(),
        "javascript" | "js" => "JavaScript".to_string(),
        "python" | "py" => "Python".to_string(),
        "c" => "C".to_string(),
        "c++" | "cpp" => "C++".to_string(),
        "ruby" | "rb" => "Ruby".to_string(),
        "wasm" | "webassembly" => "WASM".to_string(),
        "evm" | "solidity" => "EVM".to_string(),
        "noir" => "Noir".to_string(),
        "" => "Unknown".to_string(),
        other => {
            let mut chars = other.chars();
            match chars.next() {
                Some(first) => format!("{}{}", first.to_ascii_uppercase(), chars.as_str()),
                None => "Unknown".to_string(),
            }
        }
    }
}

/// Build participant metadata (`SequenceParticipant`) from a `SessionManifest`
/// `TraceEntry` plus optional `topology.json` language hints.
pub fn participant_from_trace_entry(
    index: usize,
    entry: &TraceEntry,
    topology_languages: &HashMap<String, String>,
) -> SequenceParticipant {
    let dir_name = entry
        .path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(&entry.default_thread_prefix);
    let hint = topology_languages
        .get(&entry.default_thread_prefix)
        .or_else(|| topology_languages.get(dir_name))
        .or_else(|| topology_languages.get(&entry.role))
        .map(String::as_str);
    let (label, language) = infer_label_and_language(&entry.role, &entry.default_thread_prefix, hint);
    SequenceParticipant {
        index,
        process_id: entry.recording_id.0.clone(),
        label,
        language,
        role: entry.role.clone(),
        edge_count: 0,
    }
}

fn infer_label_and_language(role: &str, prefix: &str, language_hint: Option<&str>) -> (String, String) {
    let combined = format!("{} {}", role, prefix).to_ascii_lowercase();
    let inferred_lang = if let Some(hint) = language_hint {
        canonical_language_name(hint)
    } else if combined.contains("nimbus") {
        "Nim".to_string()
    } else if combined.contains("prysm") || combined.contains("geth") {
        "Go".to_string()
    } else if combined.contains("lighthouse") || combined.contains("reth") || combined.contains("rust") {
        "Rust".to_string()
    } else if combined.contains("lodestar") || combined.contains("typescript") {
        "TypeScript".to_string()
    } else if combined.contains("frontend-js") || combined.contains("javascript") {
        "JavaScript".to_string()
    } else if combined.contains("wasm") {
        "WASM".to_string()
    } else if combined.contains("on-chain") || combined.contains("evm") {
        "EVM".to_string()
    } else if combined.contains("python") || combined.contains(".py") {
        "Python".to_string()
    } else {
        "Process".to_string()
    };

    let label = if !prefix.is_empty() && prefix != role {
        format_human_label(role, prefix)
    } else {
        format_human_label(role, role)
    };
    (label, inferred_lang)
}

fn format_human_label(role: &str, fallback: &str) -> String {
    let src = if !role.trim().is_empty() { role } else { fallback };
    let lower = src.to_ascii_lowercase();
    if lower == "nimbus-cl" {
        return "Nimbus".to_string();
    }
    if lower == "prysm-cl" {
        return "Prysm".to_string();
    }
    if lower == "lighthouse-cl" {
        return "Lighthouse".to_string();
    }
    if lower == "lodestar-cl" {
        return "Lodestar".to_string();
    }
    if let Some(rest) = lower.strip_prefix("geth-el-") {
        return format!("Geth EL-{rest}");
    }
    if let Some(rest) = lower.strip_prefix("reth-el-") {
        return format!("Reth EL-{rest}");
    }
    src.split(['-', '_'])
        .filter(|part| !part.is_empty())
        .map(|part| {
            let mut chars = part.chars();
            match chars.next() {
                Some(c) => format!("{}{}", c.to_ascii_uppercase(), chars.as_str()),
                None => String::new(),
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

// ---------------------------------------------------------------------------
// Unit tests + 100k-edge scale & windowing benchmark + real 6-client Eth trace
// ---------------------------------------------------------------------------

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests {
    use super::*;

    fn make_payload(
        marker_id: usize,
        boundary: &str,
        direction: MarkerDirection,
        key: &str,
        show: Option<&str>,
    ) -> MarkerPayload {
        MarkerPayload {
            marker_id,
            boundary_id: boundary.to_string(),
            direction,
            key_text: "key".to_string(),
            key_value: key.to_string(),
            show_text: show.map(|_| "val".to_string()),
            show_value: show.map(String::from),
            description: Some(format!("{boundary}_{key}")),
            format: Some("text".to_string()),
        }
    }

    fn make_participants(specs: &[(&str, &str, &str, &str)]) -> Vec<SequenceParticipant> {
        specs
            .iter()
            .enumerate()
            .map(|(i, &(id, label, lang, role))| SequenceParticipant {
                index: i,
                process_id: id.to_string(),
                label: label.to_string(),
                language: lang.to_string(),
                role: role.to_string(),
                edge_count: 0,
            })
            .collect()
    }

    #[test]
    fn live_streaming_transitions_pending_to_delivered_to_multicast_and_delta_intersection() {
        let participants = make_participants(&[
            ("p0", "Nimbus", "Nim", "nimbus-cl"),
            ("p1", "Prysm", "Go", "prysm-cl"),
            ("p2", "Lighthouse", "Rust", "lighthouse-cl"),
        ]);
        let mut model = StreamingSequenceModel::new(participants, HashMap::new());
        assert!(!model.is_finalized());

        // 1) Push Send -> Pending + Unmatched
        let d1 = model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            100,
            100,
            Some(1_000_000_000),
            "gossip.nim",
            42,
            make_payload(1, "block-gossip", MarkerDirection::Send, "0xblk1", Some("slot=1")),
        ));
        assert_eq!(d1.total_count, 1);
        assert_eq!(d1.mutated_indices, vec![0]);
        assert!(d1.intersects_window(0, 10));
        assert!(!d1.intersects_window(10, 20));
        assert_eq!(model.edges()[0].kind, SequenceEdgeKind::Unmatched);
        assert_eq!(model.edges()[0].delivery_state, DeliveryState::Pending);

        // 2) Push 1st Recv -> Delivered + Matched in-place
        let d2 = model.push_marker_event(SequenceMarkerInput::new(
            "p1",
            200,
            200,
            Some(1_002_500_000),
            "sync.go",
            88,
            make_payload(2, "block-gossip", MarkerDirection::Recv, "0xblk1", Some("slot=1")),
        ));
        assert_eq!(d2.total_count, 1);
        assert_eq!(d2.mutated_indices, vec![0]);
        assert_eq!(model.edges()[0].kind, SequenceEdgeKind::Matched);
        assert_eq!(model.edges()[0].delivery_state, DeliveryState::Delivered);
        assert_eq!(model.edges()[0].latency_us, Some(2_500));
        assert_eq!(model.edges()[0].to_participants, vec![1]);

        // 3) Push 2nd Recv -> Multicast in-place (1:N fan-out)
        let d3 = model.push_marker_event(SequenceMarkerInput::new(
            "p2",
            300,
            300,
            Some(1_004_000_000),
            "network.rs",
            120,
            make_payload(3, "block-gossip", MarkerDirection::Recv, "0xblk1", Some("slot=1")),
        ));
        assert_eq!(d3.total_count, 1);
        assert_eq!(d3.mutated_indices, vec![0]);
        assert_eq!(model.edges()[0].kind, SequenceEdgeKind::Multicast);
        assert_eq!(model.edges()[0].delivery_state, DeliveryState::Delivered);
        assert_eq!(model.edges()[0].to_participants, vec![1, 2]);
        assert_eq!(model.edges()[0].target_jumps.len(), 2);
        assert_eq!(model.edges()[0].latency_us, Some(2_500));
    }

    #[test]
    fn live_streaming_handles_out_of_order_recv_before_send() {
        let participants =
            make_participants(&[("p0", "Nimbus", "Nim", "nimbus-cl"), ("p1", "Geth", "Go", "geth-el-0")]);
        let mut model = StreamingSequenceModel::new(participants, HashMap::new());

        // Recv arrives first!
        let d1 = model.push_marker_event(SequenceMarkerInput::new(
            "p1",
            50,
            50,
            Some(2_005_000_000),
            "engine.go",
            10,
            make_payload(10, "engine-new-payload", MarkerDirection::Recv, "0xh1", Some("blk#1")),
        ));
        assert_eq!(d1.total_count, 1);
        assert_eq!(d1.mutated_indices, vec![0]);
        assert_eq!(model.edges()[0].delivery_state, DeliveryState::Pending);
        assert_eq!(model.edges()[0].kind, SequenceEdgeKind::Unmatched);

        // Matching Send arrives later with earlier timestamp.
        let d2 = model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            40,
            40,
            Some(2_000_000_000),
            "engine.nim",
            22,
            make_payload(11, "engine-new-payload", MarkerDirection::Send, "0xh1", Some("blk#1")),
        ));
        assert_eq!(d2.total_count, 1);
        assert_eq!(d2.mutated_indices, vec![0]);
        assert_eq!(model.edges()[0].kind, SequenceEdgeKind::Matched);
        assert_eq!(model.edges()[0].delivery_state, DeliveryState::Delivered);
        assert_eq!(model.edges()[0].from_participant, 0);
        assert_eq!(model.edges()[0].to_participants, vec![1]);
        assert_eq!(model.edges()[0].latency_us, Some(5_000));
    }

    #[test]
    fn watermark_timeout_and_finalize_respect_delivery_contracts_without_false_positives() {
        let participants = make_participants(&[
            ("p0", "Nimbus", "Nim", "nimbus-cl"),
            ("p1", "Prysm", "Go", "prysm-cl"),
            ("p2", "Geth", "Go", "geth-el-0"),
        ]);
        let mut contracts = HashMap::new();
        contracts.insert(
            "engine-fcu".to_string(),
            BoundaryContractConfig {
                contract: DeliveryContract::PointToPoint,
                timeout_ns: Some(500_000_000), // 500ms
            },
        );
        contracts.insert(
            "telemetry-metric".to_string(),
            BoundaryContractConfig {
                contract: DeliveryContract::FireAndForget,
                timeout_ns: None,
            },
        );
        contracts.insert(
            "block-gossip".to_string(),
            BoundaryContractConfig {
                contract: DeliveryContract::Multicast {
                    expected_roles: vec!["nimbus-cl".to_string(), "prysm-cl".to_string()],
                },
                timeout_ns: Some(1_000_000_000),
            },
        );

        let mut model = StreamingSequenceModel::new(participants, contracts);
        model.set_in_flight_tail_ns(500_000_000);

        // Edge 0: PointToPoint contract — will expire when peer watermark passes 1.5s
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            10,
            10,
            Some(1_000_000_000),
            "fcu.nim",
            1,
            make_payload(1, "engine-fcu", MarkerDirection::Send, "k_timeout", None),
        ));
        // Edge 1: FireAndForget — immediately External (neutral, never Undelivered)
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            20,
            20,
            Some(1_100_000_000),
            "metrics.nim",
            2,
            make_payload(2, "telemetry-metric", MarkerDirection::Send, "k_ext", None),
        ));
        assert_eq!(model.edges()[1].delivery_state, DeliveryState::External);

        // Edge 2: No explicit contract — neutral External after finalize (no false alarm!)
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            30,
            30,
            Some(1_200_000_000),
            "custom.nim",
            3,
            make_payload(3, "uncontracted-topic", MarkerDirection::Send, "k_neutral", None),
        ));

        // Edge 3: PointToPoint sent right before stream end -> InFlightAtTraceEnd
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            40,
            40,
            Some(2_900_000_000),
            "fcu.nim",
            4,
            make_payload(4, "engine-fcu", MarkerDirection::Send, "k_inflight", None),
        ));

        // Advance peer p2 watermark to 2.0s -> Edge 0 expires to Undelivered!
        let wm_delta = model.advance_peer_watermark("p2", 2_000_000_000);
        assert_eq!(wm_delta.mutated_indices, vec![0]);
        assert_eq!(model.edges()[0].delivery_state, DeliveryState::Undelivered);
        assert_eq!(model.edges()[3].delivery_state, DeliveryState::Pending);

        // Finalize stream at global watermark ~2.9s (p2 at 2.0s < 2.9s + 0.5s)
        model.finalize_stream();
        assert!(model.is_finalized());
        assert_eq!(model.edges()[0].delivery_state, DeliveryState::Undelivered);
        assert_eq!(model.edges()[1].delivery_state, DeliveryState::External);
        assert_eq!(model.edges()[2].delivery_state, DeliveryState::External);
        assert_eq!(model.edges()[3].delivery_state, DeliveryState::InFlightAtTraceEnd);
    }

    #[test]
    fn filtering_playhead_anchoring_and_hard_server_cap() {
        let participants = make_participants(&[
            ("p0", "Nimbus", "Nim", "nimbus-cl"),
            ("p1", "Prysm", "Go", "prysm-cl"),
            ("p2", "Geth", "Go", "geth-el-0"),
        ]);
        let mut inputs = Vec::new();
        for i in 0..300usize {
            let topic = if i % 3 == 0 {
                "block-gossip"
            } else if i % 3 == 1 {
                "engine-new-payload"
            } else {
                "attestation-gossip"
            };
            let key = format!("k-{i:04}");
            let ts = 1_000_000_000 + (i as u64) * 10_000_000;
            inputs.push(SequenceMarkerInput::new(
                "p0",
                (i * 10) as i64,
                (i * 10) as i64,
                Some(ts),
                "a.nim",
                i,
                make_payload(i * 2, topic, MarkerDirection::Send, &key, Some(&format!("msg-{i}"))),
            ));
            let recv_pid = if topic == "engine-new-payload" { "p2" } else { "p1" };
            inputs.push(SequenceMarkerInput::new(
                recv_pid,
                (i * 10 + 2) as i64,
                (i * 10 + 2) as i64,
                Some(ts + 1_000_000),
                "b.go",
                i,
                make_payload(i * 2 + 1, topic, MarkerDirection::Recv, &key, Some(&format!("msg-{i}"))),
            ));
        }

        let model = StreamingSequenceModel::from_marker_events(participants, HashMap::new(), inputs);
        assert_eq!(model.total_edge_count(), 300);

        // Hard server cap: asking for 5000 edges returns at most MAX_WINDOW_COUNT (200).
        let capped = model.query(
            &SequenceDiagramLoadArgs {
                start_index: Some(0),
                count: Some(5000),
                ..Default::default()
            },
            None,
        );
        assert_eq!(capped.total_count, 300);
        assert_eq!(capped.edges.len(), MAX_WINDOW_COUNT);
        assert!(!capped.has_more_before);
        assert!(capped.has_more_after);

        // Topic filter: 100 engine-new-payload edges
        let by_topic = model.query(
            &SequenceDiagramLoadArgs {
                topic_filter: Some(vec!["engine-new-payload".to_string()]),
                count: Some(25),
                ..Default::default()
            },
            None,
        );
        assert_eq!(by_topic.total_count, 100);
        assert_eq!(by_topic.edges.len(), 25);
        assert!(by_topic.edges.iter().all(|e| e.topic == "engine-new-payload"));

        // Participant filter: p2 (Geth) only receives engine-new-payload (100 edges)
        let by_part = model.query(
            &SequenceDiagramLoadArgs {
                participant_filter: Some(vec!["geth-el-0".to_string()]),
                count: Some(40),
                ..Default::default()
            },
            None,
        );
        assert_eq!(by_part.total_count, 100);
        assert_eq!(by_part.edges.len(), 40);

        // Search filter: exact message key
        let by_search = model.query(
            &SequenceDiagramLoadArgs {
                search: Some("msg-142".to_string()),
                ..Default::default()
            },
            None,
        );
        assert_eq!(by_search.total_count, 1);
        assert_eq!(by_search.edges[0].label, "msg-142");

        // anchor_to_current_step centers window around playhead & marks future edges
        let anchored = model.query(
            &SequenceDiagramLoadArgs {
                count: Some(40),
                anchor_to_current_step: Some(true),
                active_process_id: Some("p0".to_string()),
                active_tick: Some(1500), // edge 150
                ..Default::default()
            },
            None,
        );
        assert_eq!(anchored.current_playhead_index, Some(150));
        assert_eq!(anchored.start_index, 130);
        assert_eq!(anchored.edges.len(), 40);
        assert!(anchored.has_more_before);
        assert!(anchored.has_more_after);
        for e in &anchored.edges {
            assert_eq!(e.is_future, e.index > 150);
        }
    }

    #[test]
    fn dap_load_args_accept_both_camel_and_snake_case_and_chronology_spans() {
        let camel: SequenceDiagramLoadArgs = serde_json::from_value(serde_json::json!({
            "startIndex": 5,
            "count": 25,
            "anchorToCurrentStep": true,
            "topicFilter": ["http"],
            "participantFilter": ["backend"],
            "search": "/api/settle",
            "activeProcessId": "be-1",
            "activeTick": 42
        }))
        .expect("parse camelCase args");
        assert_eq!(camel.start_index, Some(5));
        assert_eq!(camel.count, Some(25));
        assert_eq!(camel.anchor_to_current_step, Some(true));
        assert_eq!(camel.topic_filter.as_deref(), Some(&["http".to_string()][..]));

        let snake: SequenceDiagramLoadArgs = serde_json::from_value(serde_json::json!({
            "start_index": 3,
            "count": 999,
            "anchor_to_current_step": false,
            "topic_filter": ["tx"],
            "participant_filter": ["on-chain"],
            "active_process_id": "evm-1",
            "active_step_id": 99
        }))
        .expect("parse snake_case args");
        assert_eq!(snake.start_index, Some(3));
        assert_eq!(snake.count, Some(999));
        assert_eq!(snake.active_step_id, Some(99));

        // Verify push_chronology_span projects HTTP & Tx spans cleanly
        let mut model = StreamingSequenceModel::new(
            make_participants(&[("be-1", "Backend", "Rust", "backend")]),
            HashMap::new(),
        );
        let span = SpanRecord {
            span_id: 7,
            parent_span_id: 0,
            is_open: false,
            is_external: false,
            status: SpanStatus::Ok,
            start_wall_ns: 5_000_000_000,
            end_wall_ns: 5_003_200_000,
            process_ord: 0,
            thread_id: 1,
            start_step: 42,
            end_step: 50,
            external_recording: String::new(),
            external_path: String::new(),
            span_type: SPAN_TYPE_WEB_REQUEST.to_string(),
            label: "POST /api/settle".to_string(),
            contiguous_on_one_thread: true,
            shares_timeline: true,
            concurrent_with_siblings: false,
            metadata: vec![("status".to_string(), "200".to_string())],
        };
        let delta = model.push_chronology_span("be-1", &span);
        assert_eq!(delta.total_count, 1);
        assert_eq!(delta.mutated_indices, vec![0]);
        model.finalize_stream();

        let resp = model.query(&camel, None);
        assert_eq!(resp.total_count, 1);
        assert_eq!(resp.edges[0].topic, "http");
        assert_eq!(resp.edges[0].label, "POST /api/settle");
        assert_eq!(resp.edges[0].latency_us, Some(3_200));
        assert_eq!(resp.edges[0].delivery_state, DeliveryState::External);
    }

    #[test]
    fn milestone_markers_emit_chronological_dividers_with_source_jump() {
        let mut model = StreamingSequenceModel::new(
            make_participants(&[
                ("cl-nimbus", "Nimbus", "Nim", "nimbus-cl"),
                ("cl-prysm", "Prysm", "Go", "prysm-cl"),
            ]),
            HashMap::new(),
        );

        model.push_marker_event(SequenceMarkerInput::new(
            "cl-nimbus",
            10,
            10,
            Some(1_000_000),
            "slot_clock.nim",
            42,
            make_payload(
                100,
                "eth-slot",
                MarkerDirection::Milestone,
                "1",
                Some("Slot 1 · Epoch 0"),
            ),
        ));
        model.push_marker_event(SequenceMarkerInput::new(
            "cl-nimbus",
            20,
            20,
            Some(2_000_000),
            "gossip.nim",
            88,
            make_payload(101, "block-gossip", MarkerDirection::Send, "0xblk1", Some("Block #1")),
        ));
        model.push_marker_event(SequenceMarkerInput::new(
            "cl-prysm",
            25,
            25,
            Some(2_100_000),
            "gossip.go",
            91,
            make_payload(102, "block-gossip", MarkerDirection::Recv, "0xblk1", Some("Block #1")),
        ));
        // Push an earlier milestone out-of-order to verify finalize_stream resorts cleanly.
        model.push_marker_event(SequenceMarkerInput::new(
            "cl-nimbus",
            5,
            5,
            Some(500_000),
            "slot_clock.nim",
            42,
            make_payload(
                103,
                "eth-slot",
                MarkerDirection::Milestone,
                "0",
                Some("Slot 0 · Epoch 0"),
            ),
        ));
        model.finalize_stream();

        let resp = model.query(&SequenceDiagramLoadArgs::default(), None);
        assert_eq!(resp.total_count, 3);

        assert_eq!(resp.edges[0].kind, SequenceEdgeKind::Milestone);
        assert_eq!(resp.edges[0].label, "Slot 0 · Epoch 0");
        assert_eq!(resp.edges[0].source_jump.process_id, "cl-nimbus");
        assert_eq!(resp.edges[0].source_jump.tick, 5);
        assert!(resp.edges[0].to_participants.is_empty());

        assert_eq!(resp.edges[1].kind, SequenceEdgeKind::Milestone);
        assert_eq!(resp.edges[1].label, "Slot 1 · Epoch 0");
        assert_eq!(resp.edges[1].source_jump.tick, 10);

        assert_eq!(resp.edges[2].kind, SequenceEdgeKind::Matched);
        assert_eq!(resp.edges[2].label, "Block #1");
        assert_eq!(resp.edges[2].to_participants, vec![1]);

        let json = serde_json::to_value(&resp.edges[0]).expect("serialize milestone edge");
        assert_eq!(json["kind"], "milestone");
    }

    #[test]
    fn lifeline_activation_spans_nested_depths_pending_and_notes() {
        let participants =
            make_participants(&[("p0", "Nimbus", "Nim", "nimbus-cl"), ("p1", "Geth", "Go", "geth-el-0")]);
        let mut model = StreamingSequenceModel::new(participants, HashMap::new());

        // 1. Start outer span -> depth 0, Pending while live
        let d_start1 = model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            100,
            100,
            Some(1_000_000_000),
            "validator.nim",
            10,
            make_payload(
                1,
                "produce-block",
                MarkerDirection::SpanStart,
                "slot-1",
                Some("Produce #1"),
            ),
        ));
        assert_eq!(d_start1.mutated_indices, vec![0]);
        assert_eq!(model.edges()[0].kind, SequenceEdgeKind::Span);
        assert_eq!(model.edges()[0].delivery_state, DeliveryState::Pending);
        assert_eq!(model.edges()[0].depth, 0);
        assert_eq!(model.edges()[0].start_jump.as_ref().map(|j| j.tick), Some(100));
        assert!(model.edges()[0].end_jump.is_none());

        // 2. Start nested/overlapping span on same lifeline -> depth 1!
        let d_start2 = model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            110,
            110,
            Some(1_050_000_000),
            "engine_client.nim",
            22,
            make_payload(
                2,
                "engine-new-payload",
                MarkerDirection::SpanStart,
                "slot-1",
                Some("NewPayload"),
            ),
        ));
        assert_eq!(d_start2.mutated_indices, vec![1]);
        assert_eq!(model.edges()[1].depth, 1);

        // 3. Inline point note pinned to p0
        let d_note = model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            115,
            115,
            Some(1_075_000_000),
            "validator.nim",
            30,
            make_payload(
                3,
                "builder-note",
                MarkerDirection::Note,
                "",
                Some("Local payload built"),
            ),
        ));
        assert_eq!(d_note.mutated_indices, vec![2]);
        assert_eq!(model.edges()[2].kind, SequenceEdgeKind::Note);
        assert_eq!(model.edges()[2].source_jump.tick, 115);

        // 4. End nested span -> Delivered, duration_us = 100_000 (100ms), end_jump tick 130
        let d_end2 = model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            130,
            130,
            Some(1_150_000_000),
            "engine_client.nim",
            45,
            make_payload(4, "engine-new-payload", MarkerDirection::SpanEnd, "slot-1", None),
        ));
        assert_eq!(d_end2.mutated_indices, vec![1]);
        assert_eq!(model.edges()[1].delivery_state, DeliveryState::Delivered);
        assert_eq!(model.edges()[1].duration_us, Some(100_000));
        assert_eq!(model.edges()[1].end_jump.as_ref().map(|j| j.tick), Some(130));

        // 5. End outer span -> Delivered, duration_us = 250_000 (250ms), frees lane 0
        let d_end1 = model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            150,
            150,
            Some(1_250_000_000),
            "validator.nim",
            60,
            make_payload(5, "produce-block", MarkerDirection::SpanEnd, "slot-1", None),
        ));
        assert_eq!(d_end1.mutated_indices, vec![0]);
        assert_eq!(model.edges()[0].delivery_state, DeliveryState::Delivered);
        assert_eq!(model.edges()[0].duration_us, Some(250_000));
        assert_eq!(model.edges()[0].end_jump.as_ref().map(|j| j.tick), Some(150));

        // 6. Start a subsequent span on p0 -> reuses freed lane 0, and stays InFlightAtTraceEnd on finalize
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            200,
            200,
            Some(2_000_000_000),
            "validator.nim",
            10,
            make_payload(
                6,
                "produce-block",
                MarkerDirection::SpanStart,
                "slot-2",
                Some("Produce #2"),
            ),
        ));
        assert_eq!(model.edges()[3].depth, 0);
        assert_eq!(model.edges()[3].delivery_state, DeliveryState::Pending);

        model.finalize_stream();
        assert_eq!(model.edges()[3].delivery_state, DeliveryState::InFlightAtTraceEnd);
    }

    #[test]
    fn incremental_sla_rules_header_counters_structured_search_and_stats() {
        use crate::sequence_diagram_config::{LoadedSequenceDiagramConfig, parse_sequence_diagram_config};

        let cfg_toml = r##"
name = "Eth Validator SLA"
description = "Slot-relative SLA timing"
lifeline_order = ["geth-el-0", "nimbus-cl"]

[[rules]]
boundary = "produce-block"
kind = "span"
max_duration_ms = 500
start_deadline_after = { milestone = "eth-slot", max_ms = 200 }
end_deadline_after = { milestone = "eth-slot", max_ms = 4000 }
severity = "error"
color = "#ef4444"
label = "LATE START"

[[rules]]
boundary = "attest-duty"
kind = "span"
max_duration_ms = 300
severity = "warn"
label = "SLOW"

[[header_counters]]
id = "late"
label = "Late Starts"
query = "status:late"
severity = "error"
show_stepper = true

[[header_counters]]
id = "slow-spans"
label = "Slow >300ms"
query = "kind:span duration>300ms"
severity = "warn"
show_stepper = true

[[header_counters]]
id = "slots"
label = "Slots"
query = "kind:milestone"
severity = "info"
show_stepper = true
"##;
        let parsed_cfg = parse_sequence_diagram_config(cfg_toml, "eth-sla").expect("parse cfg");
        let loaded = LoadedSequenceDiagramConfig {
            id: "eth-sla".to_string(),
            path: std::path::PathBuf::from("eth-sla.toml"),
            config: parsed_cfg,
        };

        let participants =
            make_participants(&[("p0", "Nimbus", "Nim", "nimbus-cl"), ("p1", "Geth", "Go", "geth-el-0")]);
        let mut model = StreamingSequenceModel::with_config(participants, HashMap::new(), &loaded);
        model.set_available_configs(vec!["eth-sla".to_string()]);

        // lifeline_order placed Geth (0) before Nimbus (1)
        assert_eq!(model.participants()[0].role, "geth-el-0");
        assert_eq!(model.participants()[1].role, "nimbus-cl");

        // Row 0: Slot 1 milestone at t = 10.000s
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            10,
            10,
            Some(10_000_000_000),
            "slot.nim",
            1,
            make_payload(1, "eth-slot", MarkerDirection::Milestone, "1", Some("Slot 1")),
        ));

        // Row 1: produce-block starts at +840ms after slot 1 -> +640ms late!
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            20,
            20,
            Some(10_840_000_000),
            "val.nim",
            10,
            make_payload(
                2,
                "produce-block",
                MarkerDirection::SpanStart,
                "s1",
                Some("Produce Slot 1"),
            ),
        ));
        assert_eq!(model.edges()[1].sla_status, SlaStatus::LateStart);
        assert_eq!(model.edges()[1].sla_delta_ms, Some(640));
        assert_eq!(model.edges()[1].sla_badge.as_deref(), Some("+640ms late"));
        // End within budget (100ms duration) -> LateStart still preserved!
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            30,
            30,
            Some(10_940_000_000),
            "val.nim",
            20,
            make_payload(3, "produce-block", MarkerDirection::SpanEnd, "s1", None),
        ));
        assert_eq!(model.edges()[1].sla_status, SlaStatus::LateStart);
        assert_eq!(model.edges()[1].duration_us, Some(100_000));

        // Row 2: attest-duty starts on time, runs 620ms -> Slow (+320ms slow)
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            40,
            40,
            Some(11_000_000_000),
            "att.nim",
            10,
            make_payload(
                4,
                "attest-duty",
                MarkerDirection::SpanStart,
                "a1",
                Some("Attest Slot 1"),
            ),
        ));
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            50,
            50,
            Some(11_620_000_000),
            "att.nim",
            20,
            make_payload(5, "attest-duty", MarkerDirection::SpanEnd, "a1", None),
        ));
        assert_eq!(model.edges()[2].sla_status, SlaStatus::Slow);
        assert_eq!(model.edges()[2].sla_delta_ms, Some(320));
        assert_eq!(model.edges()[2].sla_badge.as_deref(), Some("+320ms slow"));

        // Row 3: Slot 2 milestone at t = 20.000s
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            60,
            60,
            Some(20_000_000_000),
            "slot.nim",
            1,
            make_payload(6, "eth-slot", MarkerDirection::Milestone, "2", Some("Slot 2")),
        ));

        // Row 4: produce-block starts on time (+50ms), ends at +4500ms -> MissedDeadline (+500ms)!
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            70,
            70,
            Some(20_050_000_000),
            "val.nim",
            10,
            make_payload(
                7,
                "produce-block",
                MarkerDirection::SpanStart,
                "s2",
                Some("Produce Slot 2"),
            ),
        ));
        assert_eq!(model.edges()[4].sla_status, SlaStatus::Ok);
        model.push_marker_event(SequenceMarkerInput::new(
            "p0",
            80,
            80,
            Some(24_500_000_000),
            "val.nim",
            20,
            make_payload(8, "produce-block", MarkerDirection::SpanEnd, "s2", None),
        ));
        assert_eq!(model.edges()[4].sla_status, SlaStatus::MissedDeadline);
        assert_eq!(model.edges()[4].sla_delta_ms, Some(500));

        model.finalize_stream();

        // Check header counters + O(log N) prev/next stepping
        let resp = model.query(
            &SequenceDiagramLoadArgs {
                cursor_index: Some(1),
                ..Default::default()
            },
            None,
        );
        assert_eq!(resp.available_configs, vec!["eth-sla"]);
        assert_eq!(resp.active_config.as_deref(), Some("eth-sla"));
        assert_eq!(resp.header_counters.len(), 3);
        // "late" matches rows 1 (LateStart) and 4 (MissedDeadline)
        assert_eq!(resp.header_counters[0].id, "late");
        assert_eq!(resp.header_counters[0].count, 2);
        assert_eq!(resp.header_counters[0].current_match_pos, Some(0));
        assert_eq!(resp.header_counters[0].next_index, Some(4));
        assert_eq!(resp.header_counters[0].prev_index, Some(4));
        // "slow-spans" matches rows 2 (620ms) and 4 (4450ms)
        assert_eq!(resp.header_counters[1].id, "slow-spans");
        assert_eq!(resp.header_counters[1].count, 2);
        // "slots" matches rows 0 and 3
        assert_eq!(resp.header_counters[2].id, "slots");
        assert_eq!(resp.header_counters[2].count, 2);

        // Structured search query: `kind:span duration>500ms`
        let slow_q = model.query(
            &SequenceDiagramLoadArgs {
                query: Some("kind:span duration>500ms".to_string()),
                ..Default::default()
            },
            None,
        );
        assert_eq!(slow_q.total_count, 2);

        // Quick-jump match stepping via `jump_match`
        let jmp1 = model.jump_match(&SequenceDiagramJumpMatchArgs {
            counter_id: Some("late".to_string()),
            from_index: Some(0),
            direction: Some("next".to_string()),
            ..Default::default()
        });
        assert!(jmp1.found);
        assert_eq!(jmp1.target_index, Some(1));
        assert_eq!(jmp1.match_pos, Some(0));
        let jmp2 = model.jump_match(&SequenceDiagramJumpMatchArgs {
            counter_id: Some("late".to_string()),
            from_index: Some(1),
            direction: Some("next".to_string()),
            ..Default::default()
        });
        assert_eq!(jmp2.target_index, Some(4));
        assert_eq!(jmp2.match_pos, Some(1));

        // Summary stats with per-boundary p50/p95/max
        let st = model.stats(&SequenceDiagramStatsArgs::default());
        assert_eq!(st.total_edges, 5);
        assert_eq!(st.span_count, 3);
        assert_eq!(st.milestone_count, 2);
        assert_eq!(st.sla_violation_count, 3);
        assert_eq!(st.late_start_count, 1);
        assert_eq!(st.slow_count, 1);
        assert_eq!(st.missed_deadline_count, 1);
        let prod_stats = st
            .boundary_stats
            .iter()
            .find(|b| b.boundary == "produce-block")
            .expect("produce-block stats");
        assert_eq!(prod_stats.span_count, 2);
        assert_eq!(prod_stats.p50_us, Some(100_000));
        assert_eq!(prod_stats.max_us, Some(4_450_000));
    }
}
