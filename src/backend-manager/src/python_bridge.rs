//! Python bridge: translates simplified Python navigation requests into
//! multi-step DAP interactions with the backend.
//!
//! The Python client sends `ct/py-navigate` requests with a `method` field
//! (e.g., `"step_over"`) and the daemon translates them into the following
//! DAP interaction sequence:
//!
//! 1. Send the corresponding DAP navigation command (e.g., `next`) to the backend.
//! 2. Wait for the backend to emit a `stopped` (or `terminated`) event.
//! 3. Send a `stackTrace` request to the backend.
//! 4. Wait for the `stackTrace` response.
//! 5. Extract the location (path, line, column, ticks) from the top stack frame.
//! 6. Return a simplified response to the Python client.
//!
//! This module contains the data structures and helpers; the actual integration
//! with the daemon's dispatch and routing logic lives in `backend_manager.rs`.

use std::collections::HashMap;

use crate::session::SessionKey;
use crate::session_api::{MemberRoute, MultiProcessSession, OverlayMarker};
use serde_json::Value;

// ---------------------------------------------------------------------------
// BreakpointState — per-trace breakpoint and watchpoint tracking
// ---------------------------------------------------------------------------

/// A tracepoint entry tracked by the daemon.
///
/// Stored per trace in [`BreakpointState`] until the client calls
/// `ct/py-run-tracepoints`, at which point all entries are converted
/// into a `RunTracepointsArg` DAP command.
#[derive(Debug, Clone)]
pub struct TracepointEntry {
    /// Source file where the tracepoint is set.
    pub source_path: String,
    /// Line number within `source_path`.
    pub line: i64,
    /// Expression to evaluate at each hit (e.g., `"log(x, y)"`).
    pub expression: String,
}

/// Per-trace breakpoint, watchpoint, and tracepoint state tracked by the daemon.
///
/// Needed because the DAP `setBreakpoints` command is per-file: each call
/// sends ALL breakpoints for a given source file.  The daemon must maintain
/// a mapping of breakpoint IDs to (file, line) pairs so that it can
/// reconstruct the full breakpoint list for each file when adding or
/// removing individual breakpoints.
///
/// Similarly, `setDataBreakpoints` replaces all data breakpoints each time,
/// so the daemon tracks watchpoints in the same structure.
///
/// Tracepoints are managed purely daemon-side: added/removed individually,
/// then sent to the backend as a batch via `ct/run-tracepoints`.
#[derive(Debug, Default)]
pub struct BreakpointState {
    /// Next breakpoint ID to assign (monotonically increasing, starting at 1).
    next_bp_id: i64,
    /// Next watchpoint ID to assign (monotonically increasing, starting at 1).
    next_wp_id: i64,
    /// Next tracepoint ID to assign (monotonically increasing, starting at 1).
    next_tp_id: i64,
    /// Active breakpoints: maps breakpoint_id -> (source_path, line).
    breakpoints: HashMap<i64, (String, i64)>,
    /// Active watchpoints: maps watchpoint_id -> expression.
    watchpoints: HashMap<i64, String>,
    /// Active tracepoints: maps tracepoint_id -> entry.
    tracepoints: HashMap<i64, TracepointEntry>,
}

impl BreakpointState {
    /// Adds a breakpoint at the given source location.
    ///
    /// Returns `(bp_id, all_breakpoint_lines_for_the_affected_file,
    /// index_of_the_new_line)`.  The caller must send a `setBreakpoints`
    /// DAP command to the backend with the full list of lines for the
    /// affected file, and can then read the fate of THIS breakpoint out
    /// of the backend's response at `index_of_the_new_line`:
    /// `setBreakpoints` answers with one `Breakpoint` per requested line,
    /// in the order the lines were sent, and each carries its own
    /// `verified` flag.  A line the backend could not bind — most often
    /// because the source path is not one the trace recorded — comes back
    /// `verified: false` with a `message` saying why.
    ///
    /// The index is returned rather than left for the caller to work out,
    /// because it depends on `breakpoints_for_file`'s ordering — an
    /// ordering the caller has no business knowing, and one that was
    /// nondeterministic until this needed it.
    pub fn add_breakpoint(&mut self, source_path: &str, line: i64) -> (i64, Vec<i64>, usize) {
        self.next_bp_id += 1;
        let bp_id = self.next_bp_id;
        self.breakpoints
            .insert(bp_id, (source_path.to_string(), line));
        let lines = self.breakpoints_for_file(source_path);
        // `breakpoints_for_file` orders by ascending breakpoint id and ids
        // are monotonic, so the entry just inserted is always the last.
        let index = lines.len() - 1;
        (bp_id, lines, index)
    }

    /// Drops a breakpoint from the daemon's table WITHOUT deriving a new
    /// line list for the backend.
    ///
    /// This rolls back an `add_breakpoint` the backend refused to bind.
    /// No follow-up `setBreakpoints` is needed: the backend applied the
    /// request it was sent and simply did not register the offending
    /// line, so dropping that same line here leaves the two tables
    /// agreeing.  `remove_breakpoint` is the wrong tool for this — it
    /// exists to answer "what should I now tell the backend?", and the
    /// answer here is "nothing".
    ///
    /// Returns whether the id was known.
    pub fn forget_breakpoint(&mut self, bp_id: i64) -> bool {
        self.breakpoints.remove(&bp_id).is_some()
    }

    /// Removes a breakpoint by its ID.
    ///
    /// Returns `Some((source_path, remaining_lines_for_file))` if the
    /// breakpoint existed, or `None` if the ID was unknown.
    pub fn remove_breakpoint(&mut self, bp_id: i64) -> Option<(String, Vec<i64>)> {
        if let Some((source_path, _line)) = self.breakpoints.remove(&bp_id) {
            let remaining = self.breakpoints_for_file(&source_path);
            Some((source_path, remaining))
        } else {
            None
        }
    }

    /// Returns all breakpoint lines for a given source file, ordered by
    /// ascending breakpoint id.
    ///
    /// The order is part of the contract, not an accident.  The caller
    /// sends this list to the backend as the `setBreakpoints`
    /// `breakpoints` array and reads the per-line `verified` flags back
    /// out of the response *positionally* — raw `HashMap::values`
    /// iteration would make which answer belongs to which breakpoint a
    /// coin flip, and a wrong pairing would report one breakpoint's
    /// failure against another breakpoint's id.
    pub fn breakpoints_for_file(&self, source_path: &str) -> Vec<i64> {
        let mut entries: Vec<(i64, i64)> = self
            .breakpoints
            .iter()
            .filter(|(_, (f, _))| f == source_path)
            .map(|(id, (_, line))| (*id, *line))
            .collect();
        entries.sort_by_key(|(id, _)| *id);
        entries.into_iter().map(|(_, line)| line).collect()
    }

    /// Adds a watchpoint on the given expression.
    ///
    /// Returns `(wp_id, all_active_expressions, index)`, where `index`
    /// is this watchpoint's position in the `setDataBreakpoints`
    /// `breakpoints` array the caller is about to send — and therefore
    /// the position of its own `verified` verdict in the response.
    ///
    /// Same contract as [`Self::add_breakpoint`], for the same reason:
    /// the index depends on [`Self::all_watchpoint_expressions`]'s
    /// ordering, which the caller has no business knowing, and which was
    /// nondeterministic until this needed it.
    pub fn add_watchpoint(&mut self, expression: &str) -> (i64, Vec<String>, usize) {
        self.next_wp_id += 1;
        let wp_id = self.next_wp_id;
        self.watchpoints.insert(wp_id, expression.to_string());
        let all = self.all_watchpoint_expressions();
        // `all_watchpoint_expressions` orders by ascending watchpoint id
        // and ids are monotonic, so the entry just inserted is last.
        let index = all.len() - 1;
        (wp_id, all, index)
    }

    /// Drops a watchpoint from the daemon's table WITHOUT deriving a new
    /// expression list for the backend.
    ///
    /// The watchpoint counterpart of [`Self::forget_breakpoint`], and it
    /// rolls back an `add_watchpoint` the backend refused.  No follow-up
    /// `setDataBreakpoints` is needed: the backend applied (or rejected)
    /// the request it was sent, and dropping the offending expression
    /// here leaves the two tables agreeing.
    ///
    /// Returns whether the id was known.
    pub fn forget_watchpoint(&mut self, wp_id: i64) -> bool {
        self.watchpoints.remove(&wp_id).is_some()
    }

    /// The expression a watchpoint id is watching, if the id is known.
    ///
    /// Read BEFORE [`Self::remove_watchpoint`] so the removal has
    /// something to restore if the backend refuses the re-send.
    pub fn watchpoint_expression(&self, wp_id: i64) -> Option<String> {
        self.watchpoints.get(&wp_id).cloned()
    }

    /// Puts a watchpoint back after the backend refused the
    /// `setDataBreakpoints` re-send that was meant to remove it.
    ///
    /// The inverse of [`Self::remove_watchpoint`], and the reason
    /// [`PendingPyRequestKind::RemoveWatchpoint`] carries the
    /// expression: without it the daemon's table would claim the
    /// watchpoint is gone while the replay engine still has it, and the
    /// next add for this trace would re-send a set missing an entry the
    /// engine is still watching.
    ///
    /// Restores under the SAME id, so a client that was told the
    /// removal failed can retry with the id it already holds.
    pub fn restore_watchpoint(&mut self, wp_id: i64, expression: &str) {
        self.watchpoints.insert(wp_id, expression.to_string());
    }

    /// Removes a watchpoint by its ID.
    ///
    /// Returns `Some(remaining_expressions)` if the watchpoint existed,
    /// or `None` if the ID was unknown.
    pub fn remove_watchpoint(&mut self, wp_id: i64) -> Option<Vec<String>> {
        if self.watchpoints.remove(&wp_id).is_some() {
            Some(self.all_watchpoint_expressions())
        } else {
            None
        }
    }

    /// Returns all active watchpoint expressions, ordered by ascending
    /// watchpoint id.
    ///
    /// The order is part of the contract, not an accident — the same
    /// contract [`Self::breakpoints_for_file`] documents.  The caller
    /// sends this list as the `setDataBreakpoints` `breakpoints` array
    /// and reads the per-entry `verified` flags back out *positionally*;
    /// raw `HashMap::values` iteration made which answer belongs to
    /// which watchpoint a coin flip, so a refusal could be reported
    /// against another watchpoint's id.  It also made the `id` in the
    /// response shuffle between otherwise identical calls: both the
    /// real backend (`db_backend`'s `Handler::set_data_breakpoints`)
    /// and the daemon's mock number the ACCEPTED entries 1, 2, 3… in
    /// request order, so the numbering is only stable if the request
    /// order is.
    pub fn all_watchpoint_expressions(&self) -> Vec<String> {
        let mut entries: Vec<(i64, &String)> =
            self.watchpoints.iter().map(|(id, e)| (*id, e)).collect();
        entries.sort_by_key(|(id, _)| *id);
        entries.into_iter().map(|(_, e)| e.clone()).collect()
    }

    /// Adds a tracepoint at the given source location with the given expression.
    ///
    /// Returns `(tp_id, &TracepointEntry)`.
    pub fn add_tracepoint(
        &mut self,
        source_path: &str,
        line: i64,
        expression: &str,
    ) -> (i64, &TracepointEntry) {
        self.next_tp_id += 1;
        let tp_id = self.next_tp_id;
        self.tracepoints.insert(
            tp_id,
            TracepointEntry {
                source_path: source_path.to_string(),
                line,
                expression: expression.to_string(),
            },
        );
        (tp_id, &self.tracepoints[&tp_id])
    }

    /// Removes a tracepoint by its ID.
    ///
    /// Returns `true` if the tracepoint existed, `false` otherwise.
    pub fn remove_tracepoint(&mut self, tp_id: i64) -> bool {
        self.tracepoints.remove(&tp_id).is_some()
    }

    /// Returns all active tracepoints as `(tp_id, &TracepointEntry)` pairs.
    pub fn all_tracepoints(&self) -> Vec<(i64, &TracepointEntry)> {
        self.tracepoints.iter().map(|(&id, e)| (id, e)).collect()
    }

    /// Removes all breakpoints, watchpoints, and tracepoints, resetting
    /// the state to empty.
    ///
    /// Called when a trace session is reused (e.g. a new `ct/open-trace`
    /// arrives for an already-loaded trace) so that stale breakpoints from
    /// the previous script execution do not accumulate.
    pub fn clear_all(&mut self) {
        self.breakpoints.clear();
        self.watchpoints.clear();
        self.tracepoints.clear();
        // Keep next_bp_id / next_wp_id / next_tp_id as-is: monotonically
        // increasing IDs should never be reused, even after a clear, to
        // avoid confusion with stale IDs held by a previous script.
    }
}

// ---------------------------------------------------------------------------
// PyBridgeState
// ---------------------------------------------------------------------------

/// State for tracking active Python bridge navigation operations and
/// synchronous request-response operations (locals, evaluate, stack trace).
///
/// The daemon holds one `PyBridgeState` instance in its `DaemonState`.
/// Each `ct/py-navigate` request creates a [`PendingPyNavigation`] that
/// progresses through a state machine as DAP messages flow back from
/// the backend.
///
/// Simpler request-response operations (`ct/py-locals`, `ct/py-evaluate`,
/// `ct/py-stack-trace`) create a [`PendingPyRequest`] that is resolved
/// when the backend returns a response with the matching `request_seq`.
#[derive(Debug, Default)]
pub struct PyBridgeState {
    /// Pending navigation operations waiting for completion.
    pub pending_navigations: Vec<PendingPyNavigation>,
    /// Pending simple request-response operations (locals, evaluate,
    /// stack trace) waiting for the backend's response.
    pub pending_requests: Vec<PendingPyRequest>,
    /// Counter for generating unique DAP seq numbers for bridge-initiated
    /// requests (e.g., `stackTrace`).  Starts at 1,000,000 to avoid
    /// conflicts with client-originated seq numbers.
    pub next_seq: i64,
    /// Per-trace breakpoint and watchpoint state.
    ///
    /// Keyed by the canonical trace path (same key used by the session
    /// manager).  Created lazily on first breakpoint/watchpoint operation.
    /// Keyed by session, not by trace path: two sessions of one trace
    /// (one per host-read setting) have separate backends, so separate
    /// breakpoint tables.
    pub breakpoint_states: HashMap<SessionKey, BreakpointState>,
    /// Active multi-process sessions opened via `ct/py-open-session`.
    pub multi_sessions: HashMap<SessionKey, MultiProcessSession>,
    /// Reverse routing table from each member trace's `SessionKey` back to its
    /// owning multi-process `SessionHandler` backend and composed DAP thread id.
    pub member_routes: HashMap<SessionKey, MemberRoute>,
    /// Purely in-memory correlation markers registered via
    /// `ct/py-apply-marker-patch` and `ct/py-add-correlation-marker`.
    pub overlay_markers: HashMap<SessionKey, Vec<OverlayMarker>>,
    /// Last known `rrTicks` per trace/session key (used as the anchor step for
    /// `ct/load-history` when the caller omits explicit ticks).
    pub last_ticks: HashMap<SessionKey, i64>,
    /// Monotonic counter for synthetic in-memory marker IDs.
    pub next_marker_id: u64,
}

impl PyBridgeState {
    pub fn new() -> Self {
        Self {
            pending_navigations: Vec::new(),
            pending_requests: Vec::new(),
            next_seq: 1_000_000,
            breakpoint_states: HashMap::new(),
            multi_sessions: HashMap::new(),
            member_routes: HashMap::new(),
            overlay_markers: HashMap::new(),
            last_ticks: HashMap::new(),
            next_marker_id: 1,
        }
    }

    /// Returns the next unique seq number for bridge-initiated DAP requests.
    pub fn next_seq(&mut self) -> i64 {
        let seq = self.next_seq;
        self.next_seq += 1;
        seq
    }

    /// Allocates the next unique in-memory correlation marker identifier.
    pub fn next_marker_id(&mut self, prefix: &str) -> String {
        let id = self.next_marker_id;
        self.next_marker_id += 1;
        format!("{prefix}-{id}")
    }

    /// Returns the breakpoint state for the given session, creating it if
    /// it does not already exist.
    pub fn breakpoint_state_mut(&mut self, session: &SessionKey) -> &mut BreakpointState {
        self.breakpoint_states.entry(session.clone()).or_default()
    }
}

// ---------------------------------------------------------------------------
// PendingPyNavigation
// ---------------------------------------------------------------------------

/// A pending Python navigation request waiting for DAP completion.
///
/// Tracks the multi-step DAP interaction from the initial navigation
/// command through to the `stackTrace` response that provides the
/// final location.
#[derive(Debug)]
pub struct PendingPyNavigation {
    /// The backend ID handling this trace.
    pub backend_id: usize,
    /// The client that sent the Python request.
    pub client_id: u64,
    /// The seq number of the original Python client request.
    pub original_seq: i64,
    /// Current state of the multi-step DAP interaction.
    pub state: PendingPyNavState,
    /// The seq number of the `stackTrace` request sent to the backend
    /// (populated when transitioning to `AwaitingStackTrace`).
    pub stack_trace_seq: Option<i64>,
    /// The seq number of the DAP navigation command (e.g., `next`, `stepIn`)
    /// sent to the backend.  Used to silently consume the backend's response
    /// to this command so it is not broadcast to clients.
    pub nav_command_seq: Option<i64>,
    /// RR ticks value captured from the `ct/complete-move` event.
    ///
    /// The standard DAP `stackTrace` response does not include ticks
    /// information.  However, the CodeTracer backend emits a
    /// `ct/complete-move` event (between the `stopped` event and the
    /// `stackTrace` response) that contains `rrTicks` in its
    /// `body.location` field.  We capture it here so it can be injected
    /// into the final `ct/py-navigate` response.
    pub rr_ticks: Option<i64>,
    /// Whether the trace has reached its end, captured from `ct/notification`
    /// events.
    ///
    /// The CodeTracer backend emits `ct/notification` events with text
    /// containing "End of record" or "Limit of record" when the trace
    /// replay reaches its boundary.  We capture this here so it can be
    /// injected as `endOfTrace: true` in the final response.
    pub end_of_trace: bool,
    /// Why the navigation did not reach its target although the backend
    /// answered the command successfully (see
    /// [`navigation_not_reached_reason`]).  The backend still reports a
    /// stop where the replay stands, so the location is read as usual and
    /// then answered as this error instead.
    pub not_reached: Option<String>,
    /// DAP thread id to pass on the follow-up `stackTrace` request (1 for
    /// single-trace sessions, or the composed `(slot << 24) | inner` thread id
    /// for multi-process session members).
    pub thread_id: i64,
    /// Optional session key whose `last_ticks` should be updated when the
    /// navigation finishes.
    pub trace_session: Option<SessionKey>,
}

// ---------------------------------------------------------------------------
// PendingPyNavState
// ---------------------------------------------------------------------------

/// State machine for a pending Python navigation.
///
/// Transitions: `AwaitingStopped` -> `AwaitingStackTrace` -> (completed).
#[derive(Debug, PartialEq)]
pub enum PendingPyNavState {
    /// Waiting for a `stopped` event from the backend after sending
    /// the navigation DAP command.
    AwaitingStopped,
    /// Waiting for the `stackTrace` response after the stopped event.
    AwaitingStackTrace,
}

// ---------------------------------------------------------------------------
// PendingPyRequest (simple request-response operations)
// ---------------------------------------------------------------------------

/// The kind of a pending Python bridge request.
///
/// Unlike navigation (`ct/py-navigate`), these are synchronous
/// single-request / single-response operations — there is no state
/// machine, just a matching `request_seq` to wait for.
#[derive(Debug, PartialEq)]
pub enum PendingPyRequestKind {
    /// `ct/py-locals` -> backend `ct/load-locals`.
    Locals,
    /// `ct/py-evaluate` -> backend `evaluate`.
    Evaluate,
    /// `ct/py-stack-trace` -> backend `stackTrace`.
    StackTrace,
    /// `ct/py-flow` -> backend `ct/load-flow`.
    Flow,
    /// `ct/py-calltrace` -> backend `ct/load-calltrace-section`.
    Calltrace,
    /// `ct/py-search-calltrace` -> backend `ct/search-calltrace`.
    SearchCalltrace,
    /// `ct/py-events` -> backend `ct/event-load`.
    Events,
    /// `ct/py-terminal` -> backend `ct/load-terminal`.
    Terminal,
    /// `ct/py-read-source` -> backend DAP `source`.
    ReadSource,
    /// `ct/py-processes` -> backend `ct/list-processes`.
    Processes,
    /// `ct/py-select-process` -> backend `ct/select-replay`.
    SelectProcess,
    /// `ct/py-run-tracepoints` -> backend `ct/run-tracepoints`.
    ///
    /// The backend does not send a DAP response; instead it emits a
    /// `ct/tracepoint-results` event.  The event interception in
    /// `backend_manager.rs` resolves this pending request.
    RunTracepoints,
    /// `ct/py-origin-chain` -> backend `ct/originChain`.
    ///
    /// Powers the `Trace.value_origin(...)` Python binding and the
    /// `get_value_origin` MCP tool (M8 of the Value Origin Tracking
    /// milestones). The backend's `OriginChain` body is forwarded
    /// verbatim — no normalisation — because the spec §4.1 wire shape
    /// is the public contract.
    OriginChain,
    /// `ct/py-resolve-variable-step` -> backend `ct/load-history`.
    ///
    /// Powers the `resolve_variable_step` MCP helper tool: given a
    /// variable name, returns the latest step at which that variable
    /// was assigned. Implemented by reusing the existing history-walk
    /// path the materialised DB backend already exposes; the formatter
    /// extracts the most recent assignment hit.
    ResolveVariableStep,
    /// `ct/sequence-diagram-load` forwarded for a Python `Session` client.
    SequenceDiagramLoad,
    /// `ct/event-load` forwarded for a Python `Trace.chronology()` client.
    EventLoad,
    /// `ct/load-history` forwarded and formatted for `Trace.value_history()`.
    LoadHistory {
        variable_name: String,
        start: usize,
    },
    /// `ct/py-branch-coverage` backed by `ct/load-step-lines`.
    BranchCoverage {
        path: String,
        function: Option<String>,
        source_text: Option<String>,
    },
    /// `ct/py-add-breakpoint` -> backend `setBreakpoints`.
    ///
    /// This request WAITS for the backend, rather than firing and
    /// forgetting, because the backend's answer carries the only
    /// evidence that the breakpoint actually bound.  `setBreakpoints`
    /// always succeeds at the request level; it reports a breakpoint it
    /// could not place as `verified: false` with a `message` — for
    /// instance when `source.path` is not one of the paths the trace
    /// recorded.  Consuming that silently made `Trace.add_breakpoint()`
    /// hand back an id for a breakpoint that existed nowhere but here,
    /// after which `continue_forward()` ran to the end of the trace and
    /// raised `StopIteration` with nothing to say why.
    ///
    /// The variant carries the context needed to interpret the answer,
    /// because `setBreakpoints` replaces the whole per-file set and so
    /// answers with one `Breakpoint` per line, not one per request:
    ///
    /// * `index` — where in that array THIS breakpoint's answer sits.
    /// * `bp_id` — the id to hand back to the client on success.
    /// * `session` — key of the [`BreakpointState`] to roll back on
    ///   failure, so a refused breakpoint does not linger in the
    ///   daemon's table and get re-sent with every later add.
    AddBreakpoint {
        session: SessionKey,
        bp_id: i64,
        index: usize,
    },
    /// `ct/py-add-watchpoint` -> backend `setDataBreakpoints`.
    ///
    /// The exact twin of [`Self::AddBreakpoint`], and it exists for the
    /// same reason: `setDataBreakpoints` reports a watchpoint it could
    /// not place per-entry, as `verified: false`, and the request-level
    /// `success` says nothing about whether anything was watched.
    ///
    /// HISTORY, because it explains the shape of this variant: the
    /// replay backend used to have **no** `setDataBreakpoints` arm in
    /// its DAP dispatch at all.  The command fell through to
    /// `dap_command_to_step_action` and came back as the free-text
    /// `command setDataBreakpoints not supported here`.  While this
    /// request fired and forgot, that refusal was dropped and
    /// `Trace.add_watchpoint()` handed back a positive id for a
    /// watchpoint no component anywhere had accepted.  The only
    /// implementation of `setDataBreakpoints` in the tree was the
    /// daemon's own mock backend, which answered `verified: true`
    /// unconditionally — a test double more capable than the component
    /// it stood in for, which is why no test could have caught it.
    ///
    /// Both halves are fixed now: the backend implements
    /// `setDataBreakpoints` (value-change watchpoints, see the
    /// `ct-data-breakpoints` crate) and the mock defers to the same
    /// admission rules.  A refusal that arrives here today is a real
    /// per-entry verdict — the expression is not a plain identifier,
    /// names nothing this recording captured, asked for a read, and so
    /// on — carrying a code from that crate's closed set.
    ///
    /// Fields mirror [`Self::AddBreakpoint`]: `index` is where this
    /// watchpoint's verdict sits in the backend's per-entry array,
    /// `wp_id` is the id to hand back on success, and `session` keys
    /// the [`BreakpointState`] to roll back on refusal.
    AddWatchpoint {
        session: SessionKey,
        wp_id: i64,
        index: usize,
    },
    /// The `setDataBreakpoints` re-sent after `ct/py-remove-watchpoint`,
    /// WAITED ON rather than fired and forgotten.
    ///
    /// The removal path used to sit on
    /// [`UnobservedReason::SetPointsResyncAfterRemoval`], justified by
    /// the fact that no watchpoint ever bound, so none could fail to be
    /// removed.  That justification expired the moment the backend
    /// implemented `setDataBreakpoints`: a refused re-send now leaves a
    /// live watchpoint in the replay engine while the client has
    /// already been told `removed: true`, and the next
    /// `continue_forward()` stops somewhere the caller has no reason to
    /// expect.
    ///
    /// So the removal waits.  On refusal the daemon restores the
    /// watchpoint to its own table — `expression` is kept for exactly
    /// that — so the two tables still agree, and answers the client
    /// `success: false` rather than a `removed: true` that is not true.
    RemoveWatchpoint {
        session: SessionKey,
        wp_id: i64,
        expression: String,
    },
    /// A backend response this daemon deliberately does not look at.
    ///
    /// The variant carries the REASON rather than being a bare
    /// `FireAndForget`, because a bare one is an unanswerable question:
    /// it records that nobody looked without recording why that was
    /// safe.  Both defects fixed in this module — `ct/py-add-breakpoint`
    /// and `ct/py-add-watchpoint` — were sitting on that bare variant,
    /// and were indistinguishable from the genuinely-safe uses beside
    /// them.  Adding a case to [`UnobservedReason`] is meant to be
    /// uncomfortable.
    Unobserved(UnobservedReason),
}

/// Why a particular backend response is deliberately not inspected.
///
/// Every variant is a claim that must be true: that nothing the client
/// was already told depends on the answer.  If you cannot write that
/// sentence for a new call site, it does not belong here — it needs a
/// `PendingPyRequestKind` of its own that waits, like
/// [`PendingPyRequestKind::AddBreakpoint`] does.
#[derive(Debug, PartialEq)]
pub enum UnobservedReason {
    /// The `setBreakpoints` re-sent after `ct/py-remove-breakpoint`.
    ///
    /// It re-states a set the backend has already accepted, minus one
    /// entry, so there is no new verdict to read — the entries that
    /// remain are the ones that already bound.
    ///
    /// KNOWN RESIDUAL RISK, stated rather than hidden: if the backend
    /// refuses the re-send outright, the removed breakpoint stays live
    /// in the replay engine while the client has already been told
    /// `removed: true`.  Fixing it properly means giving the removal
    /// path the same waiting treatment as the add path — which is
    /// exactly what [`PendingPyRequestKind::RemoveWatchpoint`] now does
    /// for watchpoints, and is the model to copy here.
    ///
    /// WATCHPOINTS NO LONGER USE THIS VARIANT.  They used to, and the
    /// excuse was that "a watchpoint that was never set cannot fail to
    /// be removed either" — true only while the backend refused every
    /// `setDataBreakpoints`.  The moment watchpoints began actually
    /// binding, that excuse expired and the removal path became a live
    /// lie, so it was given a waiting variant of its own.  A reason
    /// here is a claim about the world; when the world changes the
    /// claim has to be rechecked.
    SetPointsResyncAfterRemoval,
    /// The `setBreakpoints`-to-empty and `ct/run-to-entry` sent when
    /// `ct/open-trace` re-attaches to a session that is already loaded.
    ///
    /// KNOWN RESIDUAL RISK, stated rather than hidden: the cached-session
    /// reply asserts `cached: true` and the caller assumes the replay
    /// position was reset to the entry point.  Neither reset is observed,
    /// so a backend that refused them would leave the caller stepping
    /// from wherever the previous script stopped.
    OpenTraceCachedSessionReset,
    /// The answer to a `ct/run-tracepoints` whose `ct/tracepoint-results`
    /// event has already been turned into the `ct/py-run-tracepoints`
    /// response.
    ///
    /// The replay server sends that event and then answers the request, so
    /// by the time the answer arrives the client has its results, and the
    /// answer (an empty success) carries nothing it was not already told.
    /// Waiting for it here keeps it from matching no pending request and
    /// being broadcast to every client. A run that is refused answers
    /// `success: false` with no event, and that answer still reaches the
    /// `RunTracepoints` entry itself, which passes it on to the client as
    /// an error ([`format_run_tracepoints_answer`]).
    RunTracepointsAnswer,
}

/// A pending synchronous Python bridge request waiting for a backend
/// response.
///
/// When the daemon receives `ct/py-locals`, `ct/py-evaluate`, or
/// `ct/py-stack-trace` from a Python client, it translates the request
/// into the corresponding DAP command and forwards it to the backend.
/// A `PendingPyRequest` is registered so that when the backend response
/// arrives, the daemon can format it and send it back to the Python
/// client.
#[derive(Debug)]
pub struct PendingPyRequest {
    /// The kind of operation.
    pub kind: PendingPyRequestKind,
    /// The client that sent the Python request.
    pub client_id: u64,
    /// The seq number of the original Python client request.
    pub original_seq: i64,
    /// The seq number of the DAP request sent to the backend.
    pub backend_seq: i64,
    /// The command name to use in the response (e.g., `"ct/py-locals"`).
    pub response_command: String,
    /// The expression being evaluated (only used for `Evaluate` requests).
    ///
    /// When the daemon handles `ct/py-evaluate`, the backend does not support
    /// the standard DAP `evaluate` command, so the expression is sent via
    /// `ct/load-locals` with `watchExpressions`.  The backend returns ALL
    /// locals, not just the requested expression.  This field stores the
    /// original expression so that the response formatter can search for
    /// the matching local variable by name instead of blindly taking the
    /// first entry.
    pub expression: String,
}

/// Formats a backend `setBreakpoints` response into the `ct/py-add-breakpoint`
/// response body, for the ONE breakpoint the client asked about.
///
/// `setBreakpoints` is a whole-file replace: the request carries every
/// line for the source and the response carries one `Breakpoint` per
/// line, in the same order.  `index` selects the entry belonging to the
/// breakpoint just added; `bp_id` is the daemon-side id to hand back if
/// it bound.
///
/// The per-line `verified` flag is the point of this function.  The
/// request-level `success` is `true` even when nothing bound — the
/// backend answers "I processed your request", and then says per
/// breakpoint whether it could place it.  A breakpoint on a path the
/// trace never recorded comes back `verified: false` with a `message`
/// like `` can't add a breakpoint: can't find path `…` in trace ``, and
/// that message is exactly what the caller needs to tell a typo apart
/// from a missing recording, so it is forwarded rather than replaced.
///
/// Returns `(success, body_or_error)`:
/// - On success: `(true, json!({"breakpointId": bp_id}))`
/// - On failure: `(false, json!({"message": "..."}))`
pub fn format_add_breakpoint_response(
    backend_response: &Value,
    index: usize,
    bp_id: i64,
) -> (bool, Value) {
    // Request-level failure: the backend could not process the command at
    // all, so there are no per-breakpoint verdicts to read.
    if !backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("backend rejected setBreakpoints");
        return (false, serde_json::json!({"message": message}));
    }

    let entry = backend_response
        .get("body")
        .and_then(|b| b.get("breakpoints"))
        .and_then(Value::as_array)
        .and_then(|bps| bps.get(index));

    let Some(entry) = entry else {
        // The backend answered, but not about this breakpoint.  Reporting
        // success here would recreate the very silence this handler
        // exists to end, so it is a failure that says what was missing.
        return (
            false,
            serde_json::json!({
                "message": format!(
                    "backend's setBreakpoints response carried no verdict for \
                     this breakpoint (wanted entry {index}); response: \
                     {backend_response}"
                )
            }),
        );
    };

    if entry
        .get("verified")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        return (true, serde_json::json!({"breakpointId": bp_id}));
    }

    // Unbound.  Prefer the backend's own explanation; fall back to naming
    // the coordinates when it did not supply one.
    let message = entry
        .get("message")
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or_else(|| {
            let line = entry.get("line").and_then(Value::as_i64).unwrap_or(0);
            let path = entry
                .get("source")
                .and_then(|s| s.get("path"))
                .and_then(Value::as_str)
                .unwrap_or("<unknown>");
            format!("backend did not bind a breakpoint at {path}:{line}")
        });
    (false, serde_json::json!({"message": message}))
}

/// Reads the backend's `setDataBreakpoints` answer for ONE watchpoint
/// and says whether that watchpoint is actually being watched.
///
/// The watchpoint twin of [`format_add_breakpoint_response`], and the
/// same three-way read: a request-level refusal, a response that carries
/// no verdict for this entry, and a per-entry `verified: false` are all
/// failures, and all three carry the backend's own words forward.
///
/// Both arms fire in practice.  The per-entry arm is the common one now
/// that the backend implements `setDataBreakpoints`: a watchpoint is
/// refused because the expression is not a plain identifier, or names
/// nothing this recording captured, or asked for a read — each with a
/// code from `ct_data_breakpoints`'s closed set, which this function
/// forwards beside the prose.  The request-level arm remains for a
/// backend that refuses the command outright.
///
/// Returns `(success, body_or_error)`: on success the `ct/py-add-watchpoint`
/// body, otherwise a `{"message": ...}` object.
pub fn format_add_watchpoint_response(
    backend_response: &Value,
    index: usize,
    wp_id: i64,
) -> (bool, Value) {
    if !backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("backend rejected setDataBreakpoints");
        return (false, serde_json::json!({"message": message}));
    }

    let entry = backend_response
        .get("body")
        .and_then(|b| b.get("breakpoints"))
        .and_then(Value::as_array)
        .and_then(|bps| bps.get(index));

    let Some(entry) = entry else {
        return (
            false,
            serde_json::json!({
                "message": format!(
                    "backend's setDataBreakpoints response carried no verdict \
                     for this watchpoint (wanted entry {index}); response: \
                     {backend_response}"
                )
            }),
        );
    };

    if entry
        .get("verified")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        return (true, serde_json::json!({"watchpointId": wp_id}));
    }

    let message = entry
        .get("message")
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or_else(|| {
            let data_id = entry
                .get("dataId")
                .and_then(Value::as_str)
                .unwrap_or("<unknown>");
            format!("backend did not set a watchpoint on {data_id}")
        });
    // Forward the CLOSED-SET refusal alongside the prose when the
    // backend supplied one (see `ct_data_breakpoints::DataBreakpointRefusal`).
    //
    // The message alone would make a caller parse English to tell "you
    // named something this recording never captured" from "this kind of
    // watchpoint is not possible over a recording at all" — two
    // refusals with completely different fixes.  The whole point of
    // the closed set is that nobody has to.
    let mut body = serde_json::json!({"message": message});
    if let Some(code) = entry.get("refusalCode") {
        body["refusalCode"] = code.clone();
    }
    if let Some(token) = entry.get("refusal") {
        body["refusal"] = token.clone();
    }
    (false, body)
}

/// Formats a backend `ct/load-locals` response into the simplified
/// `ct/py-locals` response body.
///
/// The real backend (replay-server) returns locals as `body.locals`, an
/// array of `{expression, value, address}` objects where `expression`
/// is the variable name and `value` is a CodeTracer `Value` object
/// containing `i` (the string representation) and `typ` (with
/// `langType`).
///
/// The mock backend (used in daemon integration tests) returns locals
/// as `body.variables` with a simpler `{name, value, type, children}`
/// schema where `value` is already a plain string.
///
/// This function normalises each entry into the simplified
/// `{name, value, type}` schema expected by the Python client,
/// handling both formats:
/// - `name`  = backend's `expression` (or `name` for mock)
/// - `value` = backend's `value.i` (or plain `value` for mock)
/// - `type`  = backend's `value.typ.langType` (or plain `type` for mock)
/// - `children` = preserved from the original if present
///
/// Returns `(success, body_or_error)`:
/// - On success: `(true, json!({"variables": [...]}))`
/// - On failure: `(false, json!({"message": "..."}))`
pub fn format_locals_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("load-locals failed");
        return (false, serde_json::json!({"message": message}));
    }

    // The real backend uses `body.locals`; the mock uses `body.variables`.
    // Try `locals` first, fall back to `variables`.
    let locals_raw = backend_response
        .get("body")
        .and_then(|b| b.get("locals").or_else(|| b.get("variables")));

    let variables: Vec<Value> = match locals_raw.and_then(Value::as_array) {
        Some(arr) => arr.iter().map(normalise_variable).collect(),
        None => Vec::new(),
    };

    (true, serde_json::json!({"variables": variables}))
}

/// Extracts the string representation from a CodeTracer Value JSON object.
///
/// The Value struct (defined in `replay-server/src/value.rs`) stores typed data
/// in different fields depending on `kind` (a `TypeKind` enum serialized as u8):
///   - Int (7):     `i` field (string)
///   - Float (8):   `f` field (string)
///   - String (9):  `text` field
///   - CString (10): `cText` field (camelCase from `c_text`)
///   - Char (11):   `c` field
///   - Bool (12):   `b` field (JSON bool)
///   - Raw (16):    `r` field
///
/// If `val_obj` is a plain JSON string (mock format), returns that directly.
pub fn extract_value_str(val_obj: Option<&Value>) -> String {
    let v = match val_obj {
        Some(v) if v.is_object() => v,
        // Plain string value (mock format).
        Some(v) => return v.as_str().unwrap_or("").to_string(),
        None => return String::new(),
    };

    let kind = v.get("kind").and_then(Value::as_u64).unwrap_or(u64::MAX);
    match kind {
        7 => str_field(v, "i"),      // Int
        8 => str_field(v, "f"),      // Float
        9 => str_field(v, "text"),   // String
        10 => str_field(v, "cText"), // CString
        11 => str_field(v, "c"),     // Char
        12 => {
            // Bool: the `b` field is a JSON bool, not a string.
            match v.get("b").and_then(Value::as_bool) {
                Some(true) => "true".to_string(),
                _ => "false".to_string(),
            }
        }
        16 => str_field(v, "r"), // Raw
        _ => {
            // Unknown or composite kind (e.g., Seq=1, Struct=2, Tuple=3,
            // Variant=4, Table=5, Set=6, EnumVal=13, Pointer=14, Error=15):
            // try common value fields as fallback.
            for field in &["i", "f", "text", "r"] {
                let s = str_field(v, field);
                if !s.is_empty() {
                    return s;
                }
            }
            // If no simple field found, return a compact JSON representation
            // of the value object.  This ensures that composite types
            // (sequences, structs, tuples, etc.) produce a non-empty string
            // rather than silently returning "".
            serde_json::to_string(v).unwrap_or_default()
        }
    }
}

/// Helper: extracts a string field from a JSON object, returning "" if absent.
fn str_field(v: &Value, field: &str) -> String {
    v.get(field)
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string()
}

/// Normalises a single variable entry from either the real backend
/// format (`{expression, value: {kind, i, f, ..., typ: {langType}}, address}`)
/// or the simplified mock format (`{name, value, type, children}`).
///
/// Returns a JSON object with `{name, value, type}` and optionally
/// `children` (recursively normalised).
fn normalise_variable(local: &Value) -> Value {
    // Normalise name: real backend uses `expression`, mock uses `name`.
    let name = local
        .get("expression")
        .or_else(|| local.get("name"))
        .and_then(Value::as_str)
        .unwrap_or("");

    // The real backend's `value` is a complex CodeTracer Value object
    // with typed fields (`i`, `f`, `b`, `text`, etc.) and `typ.langType`.
    // The mock's `value` is a plain string.
    let val_obj = local.get("value");
    let value_str = extract_value_str(val_obj);
    let type_str = val_obj
        .and_then(|v| v.get("typ"))
        .and_then(|t| t.get("langType"))
        .and_then(Value::as_str)
        // Fall back to `type` if the value is already simplified (mock format).
        .or_else(|| local.get("type").and_then(Value::as_str))
        .unwrap_or("");

    // Preserve children if present (used by the depth-limit feature).
    // Recursively normalise each child variable.
    let mut result = serde_json::json!({
        "name": name,
        "value": value_str,
        "type": type_str,
    });

    if let Some(children_arr) = local.get("children").and_then(Value::as_array) {
        let normalised_children: Vec<Value> = children_arr.iter().map(normalise_variable).collect();
        result["children"] = serde_json::json!(normalised_children);
    }

    result
}

/// Formats a backend `ct/load-locals` response into the simplified
/// `ct/py-evaluate` response.
///
/// Since the backend does not support the standard DAP `evaluate`
/// command, expression evaluation is implemented by sending a
/// `ct/load-locals` request with the expression in `watchExpressions`.
/// The backend returns all locals (and possibly watch results), and
/// this function searches for the local whose name matches `expression`.
///
/// The `expression` parameter is the original expression string from
/// the `ct/py-evaluate` request.  The function searches the locals
/// array for an entry whose `expression` (or `name`) field matches.
/// If no match is found it falls back to the first entry, which
/// preserves backward compatibility with mock backends that prepend
/// watch results to the front of the list.
///
/// Watch expressions that could not be resolved are marked with an
/// empty value string; this function treats those as evaluation
/// failures.
///
/// Returns `(success, body_or_error)`:
/// - On success: `(true, json!({"result": "...", "type": "..."}))`
/// - On failure: `(false, json!({"message": "..."}))`
pub fn format_evaluate_response(backend_response: &Value, expression: &str) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("evaluation failed");
        return (false, serde_json::json!({"message": message}));
    }

    // The response is from ct/load-locals, which returns body.locals
    // (real backend) or body.variables (mock).
    let locals_raw = backend_response
        .get("body")
        .and_then(|b| b.get("locals").or_else(|| b.get("variables")));

    // Search for the local matching the requested expression by name.
    // The real backend uses `expression` as the field name; the mock
    // backend uses `name`.  Try an exact match first, then fall back
    // to the first entry for backward compatibility (e.g., mock
    // backends that prepend watch results).
    let matching_local = locals_raw.and_then(Value::as_array).and_then(|arr| {
        if expression.is_empty() {
            // No expression specified — take the first entry.
            return arr.first();
        }
        arr.iter()
            .find(|local| {
                let name = local
                    .get("expression")
                    .or_else(|| local.get("name"))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                name == expression
            })
            // Fall back to first local if no match found (e.g., mock
            // backend that already prepends the watch result).
            .or_else(|| arr.first())
    });

    match matching_local {
        Some(local) => {
            // Check for the watch-error sentinel: the mock backend
            // marks unresolvable expressions with `_watch_error: true`
            // and an empty value string.
            let is_watch_error = local
                .get("_watch_error")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            if is_watch_error {
                let expr_name = local
                    .get("name")
                    .or_else(|| local.get("expression"))
                    .and_then(Value::as_str)
                    .unwrap_or("unknown");
                return (
                    false,
                    serde_json::json!({"message": format!("cannot evaluate: {expr_name}")}),
                );
            }

            // Extract the string representation.  The real backend
            // uses a complex CodeTracer Value object with typed fields
            // (`i`, `f`, `b`, `text`, etc.) and `typ.langType`.
            // The mock uses plain strings.
            let val_obj = local.get("value");
            let result_str = extract_value_str(val_obj);
            let type_str = val_obj
                .and_then(|v| v.get("typ"))
                .and_then(|t| t.get("langType"))
                .and_then(Value::as_str)
                .or_else(|| local.get("type").and_then(Value::as_str))
                .unwrap_or("");

            (
                true,
                serde_json::json!({"result": result_str, "type": type_str}),
            )
        }
        None => {
            // No locals found — the expression could not be resolved.
            (
                false,
                serde_json::json!({"message": "no variables found at current location"}),
            )
        }
    }
}

/// Formats a backend `stackTrace` response into the simplified
/// `ct/py-stack-trace` response body.
///
/// Extracts the `stackFrames` array and converts each frame into
/// `{id, name, location: {path, line, column}}`.
///
/// Returns `(success, body)`.
pub fn format_stack_trace_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("stackTrace failed");
        return (false, serde_json::json!({"message": message}));
    }

    let body = backend_response.get("body").unwrap_or(&Value::Null);
    let frames_raw = body.get("stackFrames").and_then(Value::as_array);

    let frames: Vec<Value> = match frames_raw {
        Some(arr) => arr
            .iter()
            .map(|frame| {
                let id = frame.get("id").and_then(Value::as_i64).unwrap_or(0);
                let name = frame.get("name").and_then(Value::as_str).unwrap_or("");
                let path = frame
                    .get("source")
                    .and_then(|s| s.get("path"))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let line = frame.get("line").and_then(Value::as_i64).unwrap_or(0);
                let column = frame.get("column").and_then(Value::as_i64).unwrap_or(0);

                serde_json::json!({
                    "id": id,
                    "name": name,
                    "location": {
                        "path": path,
                        "line": line,
                        "column": column,
                    }
                })
            })
            .collect(),
        None => Vec::new(),
    };

    (true, serde_json::json!({"frames": frames}))
}

/// Formats a backend `ct/load-flow` response into the simplified
/// `ct/py-flow` response body.
///
/// The backend returns flow/omniscience data containing:
/// - `steps`: array of execution steps, each with `line`, `ticks`, `loopId`,
///   `iteration`, `beforeValues` (dict), and `afterValues` (dict).
/// - `loops`: array of detected loops, each with `id`, `startLine`,
///   `endLine`, and `iterationCount`.
///
/// This function passes through the steps and loops arrays directly,
/// preserving the backend's field names for the Python client to parse.
///
/// Returns `(success, body_or_error)`:
/// - On success: `(true, json!({"steps": [...], "loops": [...]}))`
/// - On failure: `(false, json!({"message": "..."}))`
pub fn format_flow_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("load-flow failed");
        return (false, serde_json::json!({"message": message}));
    }

    let body = backend_response.get("body").unwrap_or(&Value::Null);

    let steps = body
        .get("steps")
        .cloned()
        .unwrap_or_else(|| serde_json::json!([]));

    let loops = body
        .get("loops")
        .cloned()
        .unwrap_or_else(|| serde_json::json!([]));

    (true, serde_json::json!({"steps": steps, "loops": loops}))
}

/// Formats a backend `ct/load-calltrace-section` response into the simplified
/// `ct/py-calltrace` response body.
///
/// Extracts the `calls` array from the response body and passes it through.
/// Each call has `id`, `name`, `location`, `returnValue`, `childrenCount`,
/// and `depth`.
///
/// Returns `(success, body_or_error)`:
/// - On success: `(true, json!({"calls": [...]}))`
/// - On failure: `(false, json!({"message": "..."}))`
pub fn format_calltrace_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("load-calltrace-section failed");
        return (false, serde_json::json!({"message": message}));
    }

    let calls = backend_response
        .get("body")
        .and_then(|b| b.get("calls"))
        .cloned()
        .unwrap_or_else(|| serde_json::json!([]));

    (true, serde_json::json!({"calls": calls}))
}

/// Formats a backend `ct/search-calltrace` response into the simplified
/// `ct/py-search-calltrace` response body.
///
/// Same format as `format_calltrace_response` — extracts the `calls` array.
///
/// Returns `(success, body_or_error)`:
/// - On success: `(true, json!({"calls": [...]}))`
/// - On failure: `(false, json!({"message": "..."}))`
pub fn format_search_calltrace_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("search-calltrace failed");
        return (false, serde_json::json!({"message": message}));
    }

    let calls = backend_response
        .get("body")
        .and_then(|b| b.get("calls"))
        .cloned()
        .unwrap_or_else(|| serde_json::json!([]));

    (true, serde_json::json!({"calls": calls}))
}

/// Formats a backend `ct/event-load` response into the simplified
/// `ct/py-events` response body.
///
/// Extracts the `events` array from the response body. Each event has
/// `id`, `type`, `ticks`, `content`, and `location`.
///
/// Returns `(success, body_or_error)`:
/// - On success: `(true, json!({"events": [...]}))`
/// - On failure: `(false, json!({"message": "..."}))`
pub fn format_events_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("event-load failed");
        return (false, serde_json::json!({"message": message}));
    }

    let events = backend_response
        .get("body")
        .and_then(|b| b.get("events"))
        .cloned()
        .unwrap_or_else(|| serde_json::json!([]));

    (true, serde_json::json!({"events": events}))
}

/// Formats a backend `ct/load-terminal` response into the simplified
/// `ct/py-terminal` response body.
///
/// Extracts the `output` string from the response body.
///
/// Returns `(success, body_or_error)`:
/// - On success: `(true, json!({"output": "..."}))`
/// - On failure: `(false, json!({"message": "..."}))`
pub fn format_terminal_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("load-terminal failed");
        return (false, serde_json::json!({"message": message}));
    }

    let output = backend_response
        .get("body")
        .and_then(|b| b.get("output"))
        .and_then(Value::as_str)
        .unwrap_or("");

    (true, serde_json::json!({"output": output}))
}

/// Formats a backend DAP `source` response into the simplified
/// `ct/py-read-source` response body.
///
/// Extracts the `content` string from the response body.
///
/// Returns `(success, body_or_error)`:
/// - On success: `(true, json!({"content": "..."}))`
/// - On failure: `(false, json!({"message": "..."}))`
pub fn format_read_source_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("read-source failed");
        return (false, serde_json::json!({"message": message}));
    }

    let content = backend_response
        .get("body")
        .and_then(|b| b.get("content"))
        .and_then(Value::as_str)
        .unwrap_or("");

    // Where the backend found the text (`payload`, the recording's own copy;
    // `working-tree`, the recorded path on the replay host), passed through
    // when the backend names it so a client can tell the two apart.
    let mut body = serde_json::json!({"content": content});
    if let Some(origin) = backend_response
        .get("body")
        .and_then(|b| b.get("sourceOrigin"))
        .cloned()
    {
        body["sourceOrigin"] = origin;
    }
    (true, body)
}

/// Formats the backend's answer to `ct/run-tracepoints` when it reaches the
/// pending `ct/py-run-tracepoints` itself, that is, when no
/// `ct/tracepoint-results` event came before it.
///
/// A sweep that succeeds sends its results event first and is answered
/// from that event; its answer then reaches only the
/// [`UnobservedReason::RunTracepointsAnswer`] entry. So an answer that gets
/// here is always an error for the Python client: either the backend refused
/// the sweep (its `message` is passed on), or it reported success without
/// the results it owes, which the client cannot be answered with either.
/// Answering is what matters: before this, the answer was consumed and the
/// client waited for ever.
///
/// Returns `(false, json!({"message": "..."}))`.
pub fn format_run_tracepoints_answer(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let message = if success {
        "the backend answered ct/run-tracepoints without sending its \
         ct/tracepoint-results event, so there are no results to return"
            .to_string()
    } else {
        match backend_response.get("message").and_then(Value::as_str) {
            Some(reason) => format!("ct/run-tracepoints failed: {reason}"),
            None => "ct/run-tracepoints failed, and the backend gave no reason".to_string(),
        }
    };
    (false, serde_json::json!({ "message": message }))
}

/// Formats a backend `ct/list-processes` response into the simplified
/// `ct/py-processes` response body.
///
/// Extracts the `processes` array from the response body.  Each process
/// has `id`, `name`, and `command`.
///
/// Returns `(success, body_or_error)`:
/// - On success: `(true, json!({"processes": [...]}))`
/// - On failure: `(false, json!({"message": "..."}))`
pub fn format_processes_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("list-processes failed");
        return (false, serde_json::json!({"message": message}));
    }

    let processes = backend_response
        .get("body")
        .and_then(|b| b.get("processes"))
        .cloned()
        .unwrap_or_else(|| serde_json::json!([]));

    (true, serde_json::json!({"processes": processes}))
}

/// Formats a backend `ct/select-replay` response into the simplified
/// `ct/py-select-process` response body.
///
/// This is a simple success pass-through — the response body is empty
/// on success.
///
/// Returns `(success, body_or_error)`:
/// - On success: `(true, json!({}))`
/// - On failure: `(false, json!({"message": "..."}))`
pub fn format_select_process_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("select-replay failed");
        return (false, serde_json::json!({"message": message}));
    }

    (true, serde_json::json!({}))
}

/// Forward a backend `ct/originChain` response body verbatim to the
/// Python client (M8 of the Value Origin Tracking milestones).
///
/// The wire shape defined in `db_backend::task::OriginChain` (spec §4.1)
/// is the public contract surfaced through the `Trace.value_origin(...)`
/// Python binding and the standalone `get_value_origin` MCP tool, so we
/// deliberately do NOT re-shape any fields here — only the success /
/// error envelope.
pub fn format_origin_chain_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("originChain failed");
        return (false, serde_json::json!({"message": message}));
    }

    let body = backend_response
        .get("body")
        .cloned()
        .unwrap_or_else(|| serde_json::json!({}));
    (true, body)
}

/// Format a backend `ct/load-history` response into the
/// `ct/py-resolve-variable-step` response body.
///
/// Walks the `updates` array and returns the most recent assignment hit
/// — the latest step at which any update touched the queried variable.
/// If no matching update is found, returns success=false so the caller
/// surfaces `TraceError`.
///
/// The wire shape mirrors `task::HistoryUpdate` (most recent update
/// last); the formatter scans from the tail.
pub fn format_resolve_variable_step_response(
    backend_response: &Value,
    variable_name: &str,
) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("load-history failed");
        return (false, serde_json::json!({"message": message}));
    }

    let body = backend_response.get("body").unwrap_or(&Value::Null);

    let updates = body
        .get("updates")
        .or_else(|| body.get("history"))
        .or_else(|| body.get("steps"))
        .and_then(Value::as_array);

    // Walk in reverse to find the latest assignment to `variable_name`.
    if let Some(updates) = updates {
        for update in updates.iter().rev() {
            let name = update
                .get("expression")
                .or_else(|| update.get("name"))
                .or_else(|| update.get("variable"))
                .and_then(Value::as_str)
                .unwrap_or("");
            if name == variable_name {
                let location = update.get("location").cloned().unwrap_or(Value::Null);
                let step_id = update
                    .get("stepId")
                    .or_else(|| update.get("step"))
                    .or_else(|| update.get("rrTicks"))
                    .or_else(|| update.get("location").and_then(|loc| loc.get("rrTicks")))
                    .and_then(Value::as_i64)
                    .unwrap_or(0);
                return (
                    true,
                    serde_json::json!({
                        "stepId": step_id,
                        "variable": variable_name,
                        "location": location,
                    }),
                );
            }
        }
    }

    (
        false,
        serde_json::json!({
            "message": format!(
                "no assignment recorded for variable {variable_name:?}"
            ),
        }),
    )
}

/// Forward a backend `ct/sequence-diagram-load` response verbatim to the Python
/// `Session.sequence_diagram()` caller.
pub fn format_sequence_diagram_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("ct/sequence-diagram-load failed");
        return (false, serde_json::json!({"message": message}));
    }
    let body = backend_response
        .get("body")
        .cloned()
        .unwrap_or_else(|| serde_json::json!({}));
    (true, body)
}

/// Forward a backend `ct/event-load` response to the Python `Trace.chronology()`
/// caller, preserving `events`, `total`, `unfilteredTotal`, `markers`, etc.
pub fn format_event_load_response(backend_response: &Value) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("ct/event-load failed");
        return (false, serde_json::json!({"message": message}));
    }
    let mut body = backend_response
        .get("body")
        .cloned()
        .unwrap_or_else(|| serde_json::json!({}));
    if let Some(obj) = body.as_object_mut()
        && let Some(total) = obj.get("total").cloned()
        && !obj.contains_key("totalCount")
    {
        obj.insert("totalCount".to_string(), total);
    }
    (true, body)
}

/// Format a backend `ct/load-history` (`HistoryUpdate`) response for Python's
/// `Trace.value_history()`.
///
/// Translates `results` into `history` entries carrying `variable`, `value`,
/// `ticks`, `stepId`, `location`, `originSummary`, and `index`, and converts
/// non-materialized backend refusals (MCR/RR/Recreator) into the structured
/// `RefusalError` payload (`refusal: "backendLacksValueHistory"`, `refusalCode: "6206"`).
pub fn format_load_history_response(
    backend_response: &Value,
    variable_name: &str,
    requested_start: usize,
) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("ct/load-history failed");
        let lower = message.to_ascii_lowercase();
        let lacks_history = lower.contains("not available for mcr")
            || lower.contains("not supported")
            || lower.contains("backendlacksvaluehistory")
            || lower.contains("6206")
            || lower.contains("no per-step")
            || lower.contains("needs a record of past values");
        if lacks_history {
            return (
                false,
                serde_json::json!({
                    "message": message,
                    "refusal": "backendLacksValueHistory",
                    "refusalCode": "6206",
                    "hint": format!(
                        "This recording backend lacks a per-step value table; use \
                         trace.add_tracepoint(path, 'log({variable_name})', anchor=...) + \
                         trace.run_tracepoints(limit=60) instead."
                    ),
                }),
            );
        }
        return (false, serde_json::json!({"message": message}));
    }

    let body = backend_response.get("body").unwrap_or(&Value::Null);
    let expr = body
        .get("expression")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or(variable_name);
    let start = body
        .get("start")
        .and_then(Value::as_u64)
        .map(|v| v as usize)
        .unwrap_or(requested_start);
    let raw_results = body
        .get("results")
        .or_else(|| body.get("history"))
        .or_else(|| body.get("entries"))
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let total = body
        .get("total")
        .or_else(|| body.get("totalCount"))
        .and_then(Value::as_u64)
        .map(|v| v as usize)
        .unwrap_or(start + raw_results.len());

    let history: Vec<Value> = raw_results
        .iter()
        .enumerate()
        .map(|(idx, entry)| {
            let loc = entry.get("location").cloned().unwrap_or(Value::Null);
            let ticks = entry
                .get("ticks")
                .or_else(|| entry.get("rrTicks"))
                .or_else(|| loc.get("rrTicks"))
                .and_then(Value::as_i64)
                .unwrap_or(0);
            let step_id = entry
                .get("stepId")
                .or_else(|| entry.get("step_id"))
                .and_then(Value::as_i64)
                .unwrap_or(ticks);
            let val = entry.get("value").cloned().unwrap_or(Value::Null);
            let origin = entry
                .get("originSummary")
                .or_else(|| entry.get("origin_summary"))
                .cloned()
                .unwrap_or(Value::Null);
            serde_json::json!({
                "variable": entry.get("variable").and_then(Value::as_str).unwrap_or(expr),
                "value": val,
                "ticks": ticks,
                "stepId": step_id,
                "location": loc,
                "originSummary": origin,
                "index": start + idx,
            })
        })
        .collect();

    let has_more = (start + history.len()) < total;
    (
        true,
        serde_json::json!({
            "variable": expr,
            "expression": expr,
            "history": history,
            "results": raw_results,
            "total": total,
            "totalCount": total,
            "start": start,
            "hasMore": has_more,
        }),
    )
}

/// Format a backend `ct/load-step-lines` response into `BranchCoverage` for
/// `ct/py-branch-coverage`. Non-materialized backend errors become structured
/// `RefusalError` payloads (`backendLacksBranchCoverage`).
pub fn format_branch_coverage_response(
    backend_response: &Value,
    requested_path: &str,
    requested_function: Option<&str>,
    source_text: Option<&str>,
) -> (bool, Value) {
    let success = backend_response
        .get("success")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if !success {
        let message = backend_response
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("ct/load-step-lines failed");
        return (
            false,
            serde_json::json!({
                "message": message,
                "refusal": "backendLacksBranchCoverage",
                "refusalCode": "backend_lacks_branch_coverage",
                "hint": "Branch coverage requires a materialized trace with per-step line tables; for native RR/MCR traces use trace.add_tracepoint() + trace.run_tracepoints().",
            }),
        );
    }
    let body = backend_response.get("body").unwrap_or(&Value::Null);
    let results = body
        .get("results")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    let cov = crate::session_api::compute_branch_coverage(
        requested_path,
        requested_function,
        results,
        source_text,
    );
    (true, cov)
}

// ---------------------------------------------------------------------------
// Method mapping
// ---------------------------------------------------------------------------

/// Maps Python navigation method names to their corresponding DAP commands.
///
/// Returns `(dap_command, is_custom)` where `is_custom` indicates whether
/// the command uses a CodeTracer extension (`ct/*`) rather than standard DAP.
///
/// # Supported methods
///
/// | Python method       | DAP command         | Custom? |
/// |---------------------|---------------------|---------|
/// | `step_over`         | `next`              | no      |
/// | `step_in`           | `stepIn`            | no      |
/// | `step_out`          | `stepOut`           | no      |
/// | `step_back`         | `stepBack`          | no      |
/// | `reverse_step_in`   | `ct/reverseStepIn`  | yes     |
/// | `reverse_step_out`  | `ct/reverseStepOut` | yes     |
/// | `continue_forward`  | `continue`          | no      |
/// | `continue_reverse`  | `reverseContinue`   | no      |
/// | `goto_ticks`        | `ct/goto-ticks`     | yes     |
/// | `goto_step`         | `ct/goto-ticks`     | yes     |
/// | `goto_geid`         | `ct/seek-to-geid`   | yes     |
///
/// Returns `None` for unrecognized method names.
pub fn method_to_dap_command(method: &str) -> Option<(&str, bool)> {
    match method {
        "step_over" => Some(("next", false)),
        "step_in" => Some(("stepIn", false)),
        "step_out" => Some(("stepOut", false)),
        "step_back" => Some(("stepBack", false)),
        "reverse_step_in" => Some(("ct/reverseStepIn", true)),
        "reverse_step_out" => Some(("ct/reverseStepOut", true)),
        "continue_forward" => Some(("continue", false)),
        "continue_reverse" => Some(("reverseContinue", false)),
        "goto_ticks" | "goto_step" => Some(("ct/goto-ticks", true)),
        "goto_geid" => Some(("ct/seek-to-geid", true)),
        _ => None,
    }
}

/// Builds the arguments of the DAP request a `ct/py-navigate` method sends.
///
/// `args` are the `ct/py-navigate` request's arguments:
///
/// - `goto_ticks`: `{"threadId": 1, "ticks": <ticks>}`, a missing `ticks`
///   being 0 (the start of the trace), as it always was;
/// - `goto_step`: `{"threadId": 1, "ticks": <stepId>}` (or `ticks` if present);
/// - `goto_geid`: exactly `{"geid": <geid>}` (db-backend's
///   `SeekToGeidArguments`).  A missing geid, or one that is not a positive
///   integer, is an error: defaulting it would land the script on an event
///   it did not ask for (geid 0 names no event at all);
/// - every other method: `{"threadId": 1}`.
pub fn navigation_dap_arguments(method: &str, args: Option<&Value>) -> Result<Value, String> {
    match method {
        "goto_ticks" => {
            let ticks = args
                .and_then(|a| a.get("ticks"))
                .and_then(Value::as_i64)
                .unwrap_or(0);
            Ok(serde_json::json!({"threadId": 1, "ticks": ticks}))
        }
        "goto_step" => {
            let step = args
                .and_then(|a| a.get("stepId").or_else(|| a.get("ticks")))
                .and_then(Value::as_i64)
                .unwrap_or(0);
            Ok(serde_json::json!({"threadId": 1, "ticks": step}))
        }
        "goto_geid" => match args.and_then(|a| a.get("geid")).and_then(Value::as_u64) {
            Some(geid) if geid > 0 => Ok(serde_json::json!({ "geid": geid })),
            _ => Err(format!(
                "goto_geid needs 'geid', a positive integer; got {}",
                args.and_then(|a| a.get("geid"))
                    .map_or_else(|| "none".to_string(), Value::to_string)
            )),
        },
        _ => Ok(serde_json::json!({"threadId": 1})),
    }
}

/// Why a navigation command the backend answered with `success: true` still
/// did not reach its target, or `None` when it did.
///
/// `ct/seek-to-geid` answers `false` when the replay did not restore the geid
/// without refusing it by error (db-backend's `seek_to_geid` returns the
/// replay's boolean; a replay server without the restore packet answers an
/// empty reply, which reads as `false`).  db-backend still completes the move
/// where the replay stands, so without this check `goto_geid` would hand the
/// script a location the caller never asked for.  Other commands' bodies
/// carry no such verdict.
pub fn navigation_not_reached_reason(dap_command: &str, response: &Value) -> Option<String> {
    if dap_command == "ct/seek-to-geid" && response.get("body") == Some(&Value::Bool(false)) {
        return Some(
            "backend error for ct/seek-to-geid: the replay did not reach the geid \
             (it answered false without a reason)"
                .to_string(),
        );
    }
    None
}

/// Extracts a location object (path, line, column, ticks, endOfTrace) from
/// a DAP `stackTrace` response.
///
/// The `stackTrace` response body contains a `stackFrames` array; we use
/// the top frame (index 0) to extract:
/// - `source.path` -> `path`
/// - `line` -> `line`
/// - `column` -> `column`
/// - `ticks` -> `ticks` (CodeTracer extension)
/// - `endOfTrace` -> `endOfTrace` (CodeTracer extension)
///
/// If the response is malformed or has no frames, returns a fallback
/// location with empty/zero values.
pub fn extract_location_from_stack_trace(msg: &Value) -> Value {
    let body = msg.get("body").unwrap_or(&Value::Null);
    let frames = body.get("stackFrames").and_then(Value::as_array);

    if let Some(frames) = frames
        && let Some(top_frame) = frames.first()
    {
        let path = top_frame
            .get("source")
            .and_then(|s| s.get("path"))
            .and_then(Value::as_str)
            .unwrap_or("");
        let line = top_frame.get("line").and_then(Value::as_i64).unwrap_or(0);
        let column = top_frame.get("column").and_then(Value::as_i64).unwrap_or(0);
        let ticks = top_frame.get("ticks").and_then(Value::as_i64).unwrap_or(0);
        let end_of_trace = top_frame
            .get("endOfTrace")
            .and_then(Value::as_bool)
            .unwrap_or(false);

        return serde_json::json!({
            "path": path,
            "line": line,
            "column": column,
            "ticks": ticks,
            "endOfTrace": end_of_trace,
        });
    }

    // Fallback: empty location when the response is missing or malformed.
    serde_json::json!({
        "path": "",
        "line": 0,
        "column": 0,
        "ticks": 0,
        "endOfTrace": false,
    })
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::HostSourceReads;
    use serde_json::json;

    /// The watchpoint list the daemon sends as the `setDataBreakpoints`
    /// `breakpoints` array must be ordered by ascending watchpoint id.
    ///
    /// This is not a style preference.  The daemon reads the per-entry
    /// `verified` verdicts back out of the response POSITIONALLY, so an
    /// unordered list pairs one watchpoint's answer with another
    /// watchpoint's id — it would report the wrong expression as
    /// unwatchable, or accept an id the backend refused.  It also makes
    /// the id assigned by position shuffle between otherwise identical
    /// calls.
    ///
    /// `all_watchpoint_expressions` iterated a `HashMap` before this,
    /// which is why eight entries are used: `HashMap` iteration would
    /// have to land on the insertion order by chance, 1 in 8! ≈ 1 in
    /// 40320, for this to pass by accident.
    #[test]
    fn test_all_watchpoint_expressions_are_ordered_by_watchpoint_id() {
        let mut state = BreakpointState::default();

        let names = [
            "zeta", "yankee", "xray", "whiskey", "victor", "uniform", "tango", "sierra",
        ];
        let mut ids = Vec::new();
        for name in names {
            let (wp_id, all, index) = state.add_watchpoint(name);
            ids.push(wp_id);
            assert_eq!(
                all[index], name,
                "add_watchpoint's index must name the slot this watchpoint's \
                 own verdict occupies in the backend's answer; it pointed at \
                 {:?} instead of {name:?} in {all:?}",
                all[index]
            );
        }

        assert_eq!(
            state.all_watchpoint_expressions(),
            names.iter().map(|n| n.to_string()).collect::<Vec<_>>(),
            "watchpoints must come back in ascending-id (= insertion) order",
        );

        // And the order must survive a removal from the middle: the
        // surviving entries keep their relative positions, so a verdict
        // read positionally still lands on the watchpoint that asked.
        state.remove_watchpoint(ids[3]);
        assert_eq!(
            state.all_watchpoint_expressions(),
            vec![
                "zeta".to_string(),
                "yankee".to_string(),
                "xray".to_string(),
                "victor".to_string(),
                "uniform".to_string(),
                "tango".to_string(),
                "sierra".to_string(),
            ],
        );
    }

    /// A backend that refuses `setDataBreakpoints` outright must be
    /// reported as a failure carrying the backend's own sentence.
    ///
    /// This arm is no longer the one that fires in practice.  HISTORY:
    /// it used to be the ONLY arm that could fire, because the real
    /// replay backend had no `setDataBreakpoints` handler in its DAP
    /// dispatch at all — the command fell through to
    /// `dap_command_to_step_action`, which failed, and the request came
    /// back `success: false` with the free-text
    /// `command setDataBreakpoints not supported here`.  The fixture
    /// below is that historical response, kept verbatim.
    ///
    /// Today the backend dispatches the command (see
    /// `db_backend::dap_handler::set_data_breakpoints`) and answers a
    /// refusable watchpoint PER ENTRY, as `verified: false` with a code
    /// from `ct_data_breakpoints`'s closed set — including the two
    /// cases that used to look like a whole-request refusal: an
    /// expression that is not a plain variable name
    /// (`expressionNotAWatchableVariable`) and a backend with no
    /// per-step value table, i.e. MCR/recreator
    /// (`backendLacksValueHistory`).  So
    /// `test_format_add_watchpoint_response_reads_the_per_entry_verdict`
    /// is the arm that covers the live path.
    ///
    /// This test is kept as a DEFENSIVE test rather than deleted.  The
    /// daemon talks to whatever is on the other end of the socket: an
    /// older backend build, a backend whose dispatch is compiled
    /// without this feature, or a genuinely malformed request will
    /// still produce a request-level `success: false`, and the only
    /// thing that then distinguishes "your expression was wrong" from
    /// "this backend cannot watch anything" is the backend's own
    /// sentence.  Swallowing it, or replacing it with a message of the
    /// daemon's invention, is how the original defect stayed invisible,
    /// so the sentence must reach the caller verbatim.
    #[test]
    fn test_format_add_watchpoint_response_forwards_a_request_level_refusal() {
        let refusal = json!({
            "type": "response",
            "request_seq": 7,
            "success": false,
            "command": "setDataBreakpoints",
            "message": "command setDataBreakpoints not supported here",
            "body": {},
        });

        let (success, body) = format_add_watchpoint_response(&refusal, 0, 1);
        assert!(
            !success,
            "a refused setDataBreakpoints must not be answered as a set watchpoint",
        );
        assert_eq!(
            body.get("message").and_then(Value::as_str),
            Some("command setDataBreakpoints not supported here"),
        );
    }

    /// A request-level success whose per-entry verdict is
    /// `verified: false` is still a failure, and still carries the
    /// backend's reason.
    #[test]
    fn test_format_add_watchpoint_response_reads_the_per_entry_verdict() {
        let answer = json!({
            "success": true,
            "body": {"breakpoints": [
                {"id": 1, "verified": true,  "dataId": "counter"},
                {"id": 2, "verified": false, "dataId": "nope", "message": "no such data"},
            ]},
        });

        let (ok, body) = format_add_watchpoint_response(&answer, 0, 11);
        assert!(ok);
        assert_eq!(body.get("watchpointId").and_then(Value::as_i64), Some(11));

        let (bad, body) = format_add_watchpoint_response(&answer, 1, 12);
        assert!(!bad);
        assert_eq!(
            body.get("message").and_then(Value::as_str),
            Some("no such data"),
        );
    }

    /// STRICT — a per-entry refusal must carry its CLOSED-SET code
    /// through to the caller, not just the prose.
    ///
    /// The backend answers with `refusalCode` / `refusal` from
    /// `ct_data_breakpoints::DataBreakpointRefusal`.  Dropping them here
    /// would leave `Trace.add_watchpoint`'s caller parsing English to
    /// tell "you named something this recording never captured" (retry
    /// with a different name) from "a recording cannot watch reads at
    /// all" (stop asking) — two refusals whose fixes have nothing in
    /// common.  Distinguishing them WITHOUT string matching is the
    /// entire point of the closed set.
    #[test]
    fn test_format_add_watchpoint_response_forwards_the_closed_set_refusal_code() {
        let answer = json!({
            "success": true,
            "body": {"breakpoints": [
                {
                    "verified": false,
                    "dataId": "counter",
                    "message": "a recording samples what each variable held at each step",
                    "refusalCode": 6203,
                    "refusal": "accessTypeNotRecorded",
                },
            ]},
        });

        let (ok, body) = format_add_watchpoint_response(&answer, 0, 7);
        assert!(!ok);
        assert_eq!(
            body.get("refusalCode").and_then(Value::as_u64),
            Some(6203),
            "the numeric code must survive the formatter; body: {body}"
        );
        assert_eq!(
            body.get("refusal").and_then(Value::as_str),
            Some("accessTypeNotRecorded"),
            "the stable token must survive too, so a log line names the reason; body: {body}"
        );
        assert!(
            body.get("message").and_then(Value::as_str).is_some(),
            "and the human-readable sentence is still there for people; body: {body}"
        );
        assert!(
            body.get("watchpointId").is_none(),
            "a refused watchpoint must not hand back an id; body: {body}"
        );
    }

    /// STRICT — a backend that supplies no refusal code (an older build,
    /// or one that refuses at the request level) must still round-trip.
    /// The code is additive: its ABSENCE must not become an absent
    /// message, which would put the caller back to a silent failure.
    #[test]
    fn test_format_add_watchpoint_response_survives_a_refusal_without_a_code() {
        let answer = json!({
            "success": true,
            "body": {"breakpoints": [
                {"verified": false, "dataId": "counter", "message": "no reason given"},
            ]},
        });
        let (ok, body) = format_add_watchpoint_response(&answer, 0, 7);
        assert!(!ok);
        assert_eq!(
            body.get("message").and_then(Value::as_str),
            Some("no reason given")
        );
        assert!(body.get("refusalCode").is_none());
        assert!(body.get("refusal").is_none());
    }

    /// A response that carries no verdict for this watchpoint at all is
    /// a failure that says what was missing — reporting success there
    /// would recreate the exact silence this formatter exists to end.
    #[test]
    fn test_format_add_watchpoint_response_refuses_a_missing_verdict() {
        let answer = json!({"success": true, "body": {"breakpoints": []}});
        let (ok, body) = format_add_watchpoint_response(&answer, 0, 3);
        assert!(!ok);
        assert!(
            body.get("message")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .contains("no verdict"),
            "got: {body}",
        );
    }

    /// Rolling back a refused watchpoint drops it from the daemon's own
    /// table, so it is not re-sent with the next add for this trace.
    #[test]
    fn test_forget_watchpoint_rolls_back_a_refused_add() {
        let mut state = BreakpointState::default();
        let (wp1, _, _) = state.add_watchpoint("counter");
        let (_wp2, _, _) = state.add_watchpoint("total");

        assert!(state.forget_watchpoint(wp1));
        assert_eq!(
            state.all_watchpoint_expressions(),
            vec!["total".to_string()],
        );
        assert!(
            !state.forget_watchpoint(wp1),
            "forgetting an unknown id must say so rather than report success",
        );
    }

    #[test]
    fn test_method_to_dap_command_known_methods() {
        assert_eq!(method_to_dap_command("step_over"), Some(("next", false)));
        assert_eq!(method_to_dap_command("step_in"), Some(("stepIn", false)));
        assert_eq!(method_to_dap_command("step_out"), Some(("stepOut", false)));
        assert_eq!(
            method_to_dap_command("step_back"),
            Some(("stepBack", false))
        );
        assert_eq!(
            method_to_dap_command("reverse_step_in"),
            Some(("ct/reverseStepIn", true))
        );
        assert_eq!(
            method_to_dap_command("reverse_step_out"),
            Some(("ct/reverseStepOut", true))
        );
        assert_eq!(
            method_to_dap_command("continue_forward"),
            Some(("continue", false))
        );
        assert_eq!(
            method_to_dap_command("continue_reverse"),
            Some(("reverseContinue", false))
        );
        assert_eq!(
            method_to_dap_command("goto_ticks"),
            Some(("ct/goto-ticks", true))
        );
        assert_eq!(
            method_to_dap_command("goto_geid"),
            Some(("ct/seek-to-geid", true))
        );
    }

    /// `goto_geid` sends the caller's geid, and only it, to `ct/seek-to-geid`.
    #[test]
    fn test_navigation_dap_arguments_goto_geid_carries_the_geid() {
        let args = json!({"tracePath": "/t", "method": "goto_geid", "geid": 5741});
        assert_eq!(
            navigation_dap_arguments("goto_geid", Some(&args)),
            Ok(json!({"geid": 5741}))
        );
        let big = json!({"geid": u64::MAX});
        assert_eq!(
            navigation_dap_arguments("goto_geid", Some(&big)),
            Ok(json!({"geid": u64::MAX}))
        );
    }

    /// A geid that is missing, zero, negative, fractional or not a number is
    /// refused by name, never defaulted.
    #[test]
    fn test_navigation_dap_arguments_goto_geid_refuses_a_missing_or_invalid_geid() {
        for args in [
            None,
            Some(json!({"tracePath": "/t"})),
            Some(json!({"geid": 0})),
            Some(json!({"geid": -3})),
            Some(json!({"geid": 1.5})),
            Some(json!({"geid": "12"})),
            Some(json!({"geid": null})),
        ] {
            let err = navigation_dap_arguments("goto_geid", args.as_ref())
                .expect_err("an invalid geid is refused");
            assert!(err.contains("goto_geid needs 'geid'"), "{err}");
        }
    }

    #[test]
    fn test_navigation_dap_arguments_other_methods() {
        assert_eq!(
            navigation_dap_arguments("goto_ticks", Some(&json!({"ticks": 42}))),
            Ok(json!({"threadId": 1, "ticks": 42}))
        );
        assert_eq!(
            navigation_dap_arguments("goto_ticks", None),
            Ok(json!({"threadId": 1, "ticks": 0}))
        );
        assert_eq!(
            navigation_dap_arguments("step_over", Some(&json!({"geid": 9}))),
            Ok(json!({"threadId": 1}))
        );
    }

    #[test]
    fn test_navigation_not_reached_reason() {
        let refused = json!({"type": "response", "success": true, "body": false});
        let reason = navigation_not_reached_reason("ct/seek-to-geid", &refused)
            .expect("a seek answered false did not reach its geid");
        assert!(reason.contains("ct/seek-to-geid"), "{reason}");
        let reached = json!({"type": "response", "success": true, "body": true});
        assert_eq!(
            navigation_not_reached_reason("ct/seek-to-geid", &reached),
            None
        );
        // `ct/goto-ticks` answers `{}`; no other command's body is a verdict.
        assert_eq!(
            navigation_not_reached_reason("ct/goto-ticks", &refused),
            None
        );
        assert_eq!(navigation_not_reached_reason("next", &refused), None);
    }

    #[test]
    fn test_method_to_dap_command_unknown() {
        assert_eq!(method_to_dap_command("unknown_method"), None);
        assert_eq!(method_to_dap_command(""), None);
    }

    #[test]
    fn test_extract_location_from_stack_trace_normal() {
        let msg = json!({
            "type": "response",
            "command": "stackTrace",
            "body": {
                "stackFrames": [{
                    "id": 0,
                    "name": "main",
                    "source": {"path": "main.nim"},
                    "line": 42,
                    "column": 5,
                    "ticks": 12345,
                    "endOfTrace": false,
                }]
            }
        });

        let loc = extract_location_from_stack_trace(&msg);
        assert_eq!(loc["path"], "main.nim");
        assert_eq!(loc["line"], 42);
        assert_eq!(loc["column"], 5);
        assert_eq!(loc["ticks"], 12345);
        assert_eq!(loc["endOfTrace"], false);
    }

    #[test]
    fn test_extract_location_from_stack_trace_end_of_trace() {
        let msg = json!({
            "type": "response",
            "command": "stackTrace",
            "body": {
                "stackFrames": [{
                    "id": 0,
                    "name": "main",
                    "source": {"path": "main.nim"},
                    "line": 100,
                    "column": 1,
                    "ticks": 99999,
                    "endOfTrace": true,
                }]
            }
        });

        let loc = extract_location_from_stack_trace(&msg);
        assert_eq!(loc["endOfTrace"], true);
        assert_eq!(loc["ticks"], 99999);
    }

    #[test]
    fn test_extract_location_from_stack_trace_empty_frames() {
        let msg = json!({
            "type": "response",
            "command": "stackTrace",
            "body": {
                "stackFrames": []
            }
        });

        let loc = extract_location_from_stack_trace(&msg);
        assert_eq!(loc["path"], "");
        assert_eq!(loc["line"], 0);
        assert_eq!(loc["ticks"], 0);
        assert_eq!(loc["endOfTrace"], false);
    }

    #[test]
    fn test_extract_location_from_stack_trace_no_body() {
        let msg = json!({
            "type": "response",
            "command": "stackTrace",
        });

        let loc = extract_location_from_stack_trace(&msg);
        assert_eq!(loc["path"], "");
        assert_eq!(loc["line"], 0);
    }

    #[test]
    fn test_py_bridge_state_seq_counter() {
        let mut state = PyBridgeState::new();
        assert_eq!(state.next_seq(), 1_000_000);
        assert_eq!(state.next_seq(), 1_000_001);
        assert_eq!(state.next_seq(), 1_000_002);
    }

    // --- format_locals_response tests ---

    #[test]
    fn test_format_locals_response_success_backend_format() {
        // The real backend returns `locals` with `expression` and a complex
        // `value` object containing `i` (string repr) and `typ.langType`.
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "locals": [
                    {
                        "expression": "x",
                        "value": {"i": "42", "typ": {"langType": "int"}},
                        "address": -1,
                    },
                    {
                        "expression": "y",
                        "value": {"i": "20", "typ": {"langType": "int"}},
                        "address": -1,
                    },
                ]
            }
        });

        let (success, body) = format_locals_response(&backend_resp);
        assert!(success);
        let vars = body["variables"]
            .as_array()
            .expect("variables should be array");
        assert_eq!(vars.len(), 2);
        assert_eq!(vars[0]["name"], "x");
        assert_eq!(vars[0]["value"], "42");
        assert_eq!(vars[0]["type"], "int");
        assert_eq!(vars[1]["name"], "y");
        assert_eq!(vars[1]["value"], "20");
    }

    #[test]
    fn test_format_locals_response_failure() {
        let backend_resp = json!({
            "type": "response",
            "success": false,
            "message": "no locals available"
        });

        let (success, body) = format_locals_response(&backend_resp);
        assert!(!success);
        assert_eq!(body["message"], "no locals available");
    }

    #[test]
    fn test_format_locals_response_missing_body() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
        });

        let (success, body) = format_locals_response(&backend_resp);
        assert!(success);
        let vars = body["variables"]
            .as_array()
            .expect("variables should be array");
        assert!(vars.is_empty());
    }

    #[test]
    fn test_format_locals_response_fallback_variables_key() {
        // If a future backend uses `variables` instead of `locals`, the
        // formatter should still work.
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "variables": [
                    {"name": "a", "value": "1", "type": "i32"},
                ]
            }
        });

        let (success, body) = format_locals_response(&backend_resp);
        assert!(success);
        let vars = body["variables"]
            .as_array()
            .expect("variables should be array");
        assert_eq!(vars.len(), 1);
        // When `name` is present (not `expression`), it falls through to the
        // `name` fallback.
        assert_eq!(vars[0]["name"], "a");
        // When `value` is a plain string (not an object), it falls through to
        // the plain-string fallback.
        assert_eq!(vars[0]["value"], "1");
    }

    #[test]
    fn test_format_locals_response_preserves_children() {
        // The mock backend returns variables with `children` arrays
        // for nested structures.  The formatter should preserve them.
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "variables": [
                    {
                        "name": "point",
                        "value": "Point{x: 1, y: 2}",
                        "type": "Point",
                        "children": [
                            {"name": "x", "value": "1", "type": "int", "children": []},
                            {"name": "y", "value": "2", "type": "int", "children": []},
                        ]
                    },
                ]
            }
        });

        let (success, body) = format_locals_response(&backend_resp);
        assert!(success);
        let vars = body["variables"]
            .as_array()
            .expect("variables should be array");
        assert_eq!(vars.len(), 1);
        assert_eq!(vars[0]["name"], "point");
        let children = vars[0]["children"]
            .as_array()
            .expect("point should have children");
        assert_eq!(children.len(), 2);
        assert_eq!(children[0]["name"], "x");
        assert_eq!(children[0]["value"], "1");
        assert_eq!(children[1]["name"], "y");
    }

    // --- format_evaluate_response tests ---
    //
    // The evaluate response formatter now handles ct/load-locals
    // responses (body.locals) rather than DAP evaluate responses,
    // because the backend does not support the DAP evaluate command.

    #[test]
    fn test_format_evaluate_response_success_from_locals() {
        // Simulates a ct/load-locals response with a single local
        // variable, which is what the daemon sends when handling
        // ct/py-evaluate.
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "locals": [
                    {
                        "expression": "x",
                        "value": {
                            "i": "42",
                            "typ": { "langType": "int" }
                        },
                        "address": 0
                    }
                ]
            }
        });

        let (success, body) = format_evaluate_response(&backend_resp, "x");
        assert!(success);
        assert_eq!(body["result"], "42");
        assert_eq!(body["type"], "int");
    }

    #[test]
    fn test_format_evaluate_response_no_locals() {
        // When no locals are found, the formatter returns failure.
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "locals": []
            }
        });

        let (success, body) = format_evaluate_response(&backend_resp, "x");
        assert!(!success);
        assert_eq!(body["message"], "no variables found at current location");
    }

    #[test]
    fn test_format_evaluate_response_watch_error() {
        // When the mock marks a watch expression as unresolvable
        // via the `_watch_error` sentinel, the formatter should
        // return failure.
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "variables": [
                    {
                        "name": "nonexistent_var",
                        "value": "",
                        "type": "",
                        "children": [],
                        "_watch_error": true
                    }
                ]
            }
        });

        let (success, body) = format_evaluate_response(&backend_resp, "nonexistent_var");
        assert!(!success);
        assert_eq!(body["message"], "cannot evaluate: nonexistent_var");
    }

    #[test]
    fn test_format_evaluate_response_mock_variables() {
        // The mock backend returns variables in the simplified
        // {name, value, type, children} format under body.variables.
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "variables": [
                    {"name": "x + y", "value": "30", "type": "int", "children": []},
                    {"name": "x", "value": "42", "type": "int", "children": []},
                ]
            }
        });

        let (success, body) = format_evaluate_response(&backend_resp, "x + y");
        assert!(success);
        assert_eq!(body["result"], "30");
        assert_eq!(body["type"], "int");
    }

    #[test]
    fn test_format_evaluate_response_failure() {
        let backend_resp = json!({
            "type": "response",
            "success": false,
            "message": "cannot evaluate: foo"
        });

        let (success, body) = format_evaluate_response(&backend_resp, "foo");
        assert!(!success);
        assert_eq!(body["message"], "cannot evaluate: foo");
    }

    #[test]
    fn test_format_evaluate_response_matches_by_expression_name() {
        // When the backend returns ALL locals (not just the requested
        // expression), the formatter should match by expression name
        // instead of blindly taking the first entry.
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "locals": [
                    {
                        "expression": "a",
                        "value": {"i": "1", "typ": {"langType": "int"}},
                        "address": 0
                    },
                    {
                        "expression": "b",
                        "value": {"i": "2", "typ": {"langType": "int"}},
                        "address": 0
                    },
                    {
                        "expression": "x",
                        "value": {"i": "42", "typ": {"langType": "int"}},
                        "address": 0
                    },
                    {
                        "expression": "z",
                        "value": {"i": "99", "typ": {"langType": "int"}},
                        "address": 0
                    },
                ]
            }
        });

        // Requesting "x" should find the matching local, not "a" (first).
        let (success, body) = format_evaluate_response(&backend_resp, "x");
        assert!(success);
        assert_eq!(body["result"], "42");
        assert_eq!(body["type"], "int");

        // Requesting "b" should find "b".
        let (success, body) = format_evaluate_response(&backend_resp, "b");
        assert!(success);
        assert_eq!(body["result"], "2");

        // Requesting an unknown expression falls back to first local.
        let (success, body) = format_evaluate_response(&backend_resp, "unknown_var");
        assert!(success);
        assert_eq!(body["result"], "1"); // "a" is the first local
    }

    #[test]
    fn test_format_evaluate_response_empty_expression_uses_first() {
        // When the expression is empty, the formatter should take the
        // first local (backward compatibility).
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "locals": [
                    {
                        "expression": "first_var",
                        "value": {"i": "100", "typ": {"langType": "int"}},
                        "address": 0
                    },
                    {
                        "expression": "second_var",
                        "value": {"i": "200", "typ": {"langType": "int"}},
                        "address": 0
                    },
                ]
            }
        });

        let (success, body) = format_evaluate_response(&backend_resp, "");
        assert!(success);
        assert_eq!(body["result"], "100");
    }

    #[test]
    fn test_extract_value_str_composite_type_json_fallback() {
        // Composite types (e.g., Seq kind=1) without simple string
        // fields should return a JSON representation instead of "".
        let composite_val = json!({
            "kind": 1,
            "elements": [1, 2, 3]
        });
        let result = extract_value_str(Some(&composite_val));
        assert!(
            !result.is_empty(),
            "composite types should not return empty string"
        );
        // The result should be a valid JSON representation.
        let parsed: Result<Value, _> = serde_json::from_str(&result);
        assert!(parsed.is_ok(), "result should be valid JSON");
    }

    #[test]
    fn test_extract_value_str_composite_with_r_field() {
        // Composite types that have a `r` (raw) field should use it.
        let val_with_raw = json!({
            "kind": 2,
            "r": "Point(x=1, y=2)"
        });
        let result = extract_value_str(Some(&val_with_raw));
        assert_eq!(result, "Point(x=1, y=2)");
    }

    // --- format_stack_trace_response tests ---

    #[test]
    fn test_format_stack_trace_response_success() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "stackFrames": [
                    {
                        "id": 0,
                        "name": "main",
                        "source": {"path": "main.nim"},
                        "line": 42,
                        "column": 1,
                    },
                    {
                        "id": 1,
                        "name": "helper",
                        "source": {"path": "helpers.nim"},
                        "line": 10,
                        "column": 5,
                    },
                ],
                "totalFrames": 2,
            }
        });

        let (success, body) = format_stack_trace_response(&backend_resp);
        assert!(success);
        let frames = body["frames"].as_array().expect("frames should be array");
        assert_eq!(frames.len(), 2);
        assert_eq!(frames[0]["name"], "main");
        assert_eq!(frames[0]["location"]["path"], "main.nim");
        assert_eq!(frames[0]["location"]["line"], 42);
        assert_eq!(frames[1]["name"], "helper");
        assert_eq!(frames[1]["location"]["path"], "helpers.nim");
    }

    #[test]
    fn test_format_stack_trace_response_failure() {
        let backend_resp = json!({
            "type": "response",
            "success": false,
            "message": "stack trace unavailable"
        });

        let (success, body) = format_stack_trace_response(&backend_resp);
        assert!(!success);
        assert_eq!(body["message"], "stack trace unavailable");
    }

    #[test]
    fn test_format_stack_trace_response_empty_frames() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "stackFrames": [],
                "totalFrames": 0,
            }
        });

        let (success, body) = format_stack_trace_response(&backend_resp);
        assert!(success);
        let frames = body["frames"].as_array().expect("frames should be array");
        assert!(frames.is_empty());
    }

    // --- BreakpointState tests ---

    #[test]
    fn test_breakpoint_state_add_and_remove() {
        let mut state = BreakpointState::default();

        // Add two breakpoints in the same file.
        let (bp1, lines1, index1) = state.add_breakpoint("main.nim", 10);
        assert_eq!(bp1, 1);
        assert_eq!(lines1, vec![10]);
        assert_eq!(index1, 0);

        let (bp2, lines2, index2) = state.add_breakpoint("main.nim", 20);
        assert_eq!(bp2, 2);
        assert!(lines2.contains(&10));
        assert!(lines2.contains(&20));
        // The returned index must select the line just added out of the
        // per-file array — that is how the caller pairs the backend's
        // per-line `verified` verdict with this breakpoint's id.
        assert_eq!(
            lines2[index2], 20,
            "index {index2} must point at the newly added line in {lines2:?}"
        );

        // Remove the first breakpoint.
        let result = state.remove_breakpoint(bp1);
        assert!(result.is_some());
        let (file, remaining) = result.unwrap();
        assert_eq!(file, "main.nim");
        assert_eq!(remaining, vec![20]);

        // Removing a nonexistent ID returns None.
        assert!(state.remove_breakpoint(999).is_none());
    }

    #[test]
    fn test_breakpoint_state_multiple_files() {
        let mut state = BreakpointState::default();

        let (bp1, _, _) = state.add_breakpoint("main.nim", 10);
        let (_bp2, _, _) = state.add_breakpoint("helpers.nim", 5);
        let (_bp3, _, _) = state.add_breakpoint("main.nim", 30);

        // Only main.nim lines should be returned.
        let main_lines = state.breakpoints_for_file("main.nim");
        assert!(main_lines.contains(&10));
        assert!(main_lines.contains(&30));
        assert_eq!(main_lines.len(), 2);

        let helper_lines = state.breakpoints_for_file("helpers.nim");
        assert_eq!(helper_lines, vec![5]);

        // Remove bp1 (main.nim:10); helpers.nim should be unaffected.
        state.remove_breakpoint(bp1);
        assert_eq!(state.breakpoints_for_file("main.nim"), vec![30]);
        assert_eq!(state.breakpoints_for_file("helpers.nim"), vec![5]);
    }

    #[test]
    fn test_watchpoint_state_add_and_remove() {
        let mut state = BreakpointState::default();

        let (wp1, all1, idx1) = state.add_watchpoint("counter");
        assert_eq!(wp1, 1);
        assert_eq!(all1, vec!["counter".to_string()]);
        assert_eq!(idx1, 0);

        let (wp2, all2, idx2) = state.add_watchpoint("total");
        assert_eq!(wp2, 2);
        // Ordered by ascending watchpoint id, and the index names the
        // slot this watchpoint's `verified` verdict occupies in the
        // backend's `setDataBreakpoints` answer.
        assert_eq!(all2, vec!["counter".to_string(), "total".to_string()]);
        assert_eq!(idx2, 1);
        assert_eq!(all2[idx2], "total".to_string());

        // Remove the first watchpoint.
        let remaining = state.remove_watchpoint(wp1);
        assert!(remaining.is_some());
        assert_eq!(remaining.unwrap(), vec!["total".to_string()]);

        // Removing nonexistent ID returns None.
        assert!(state.remove_watchpoint(999).is_none());
    }

    /// STRICT — a removal the backend refuses must be undoable.
    ///
    /// `ct/py-remove-watchpoint` drops the entry from the daemon's table
    /// and re-sends `setDataBreakpoints` with the remaining set.  If the
    /// backend refuses that re-send, the replay engine is STILL watching
    /// — so the daemon's table has to go back to matching it, under the
    /// same id, or the next add for this trace sends a set that omits an
    /// entry the engine is still holding.
    ///
    /// This path only became reachable when watchpoints started actually
    /// binding.  Before that the removal was fire-and-forget, excused by
    /// "a watchpoint that was never set cannot fail to be removed".
    #[test]
    fn test_restore_watchpoint_undoes_a_removal_the_backend_refused() {
        let mut state = BreakpointState::default();
        let (wp1, _, _) = state.add_watchpoint("counter");
        let (wp2, _, _) = state.add_watchpoint("total");

        // The expression must be readable BEFORE the removal, or there
        // is nothing to restore.
        let expression = state
            .watchpoint_expression(wp1)
            .expect("the id was just handed out by add_watchpoint");
        assert_eq!(expression, "counter");

        let remaining = state.remove_watchpoint(wp1).expect("wp1 existed");
        assert_eq!(remaining, vec!["total".to_string()]);
        assert_eq!(state.watchpoint_expression(wp1), None);

        // Backend refused the re-send: put it back.
        state.restore_watchpoint(wp1, &expression);
        assert_eq!(
            state.all_watchpoint_expressions(),
            vec!["counter".to_string(), "total".to_string()],
            "a restored watchpoint must return to its ORDERED slot; the order is what pairs              each per-entry verdict with the id that asked for it"
        );
        assert_eq!(
            state.watchpoint_expression(wp1),
            Some("counter".to_string()),
            "restored under the SAME id, so a client told the removal failed can retry with              the id it already holds"
        );
        assert_eq!(state.watchpoint_expression(wp2), Some("total".to_string()));
    }

    /// STRICT — the expression of an unknown id is `None`, not a panic
    /// and not an empty string.  An empty string would restore a
    /// watchpoint on `""`, which `ct_data_breakpoints::verdict` refuses
    /// as `EmptyDataId` — a refusal the user never asked for.
    #[test]
    fn test_watchpoint_expression_of_an_unknown_id_is_none() {
        let mut state = BreakpointState::default();
        state.add_watchpoint("counter");
        assert_eq!(state.watchpoint_expression(999), None);
    }

    #[test]
    fn test_tracepoint_state_add_and_remove() {
        let mut state = BreakpointState::default();

        let (tp1, entry1) = state.add_tracepoint("main.c", 42, "log(x, y)");
        assert_eq!(tp1, 1);
        assert_eq!(entry1.source_path, "main.c");
        assert_eq!(entry1.line, 42);
        assert_eq!(entry1.expression, "log(x, y)");

        let (tp2, entry2) = state.add_tracepoint("helper.c", 10, "log(a)");
        assert_eq!(tp2, 2);
        assert_eq!(entry2.source_path, "helper.c");

        // All tracepoints should be returned.
        let all = state.all_tracepoints();
        assert_eq!(all.len(), 2);

        // Remove the first tracepoint.
        assert!(state.remove_tracepoint(tp1));
        let remaining = state.all_tracepoints();
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].0, tp2);

        // Removing nonexistent ID returns false.
        assert!(!state.remove_tracepoint(999));
    }

    #[test]
    fn test_tracepoint_state_clear_all_includes_tracepoints() {
        let mut state = BreakpointState::default();

        state.add_breakpoint("main.nim", 10);
        state.add_watchpoint("counter");
        state.add_tracepoint("main.c", 42, "log(x)");

        assert_eq!(state.all_tracepoints().len(), 1);

        state.clear_all();

        // All three kinds should be cleared.
        assert!(state.breakpoints_for_file("main.nim").is_empty());
        assert!(state.all_watchpoint_expressions().is_empty());
        assert!(state.all_tracepoints().is_empty());

        // IDs should not be reused after clear.
        let (bp_id, _, _) = state.add_breakpoint("main.nim", 10);
        assert!(bp_id > 1, "breakpoint ID should not be reused");
        let (wp_id, _, _) = state.add_watchpoint("counter");
        assert!(wp_id > 1, "watchpoint ID should not be reused");
        let (tp_id, _) = state.add_tracepoint("main.c", 42, "log(x)");
        assert!(tp_id > 1, "tracepoint ID should not be reused");
    }

    #[test]
    fn test_py_bridge_state_breakpoint_state_lazy_creation() {
        let mut state = PyBridgeState::new();
        let trace_path = SessionKey::new("/traces/my-trace", HostSourceReads::Refused);

        // First access creates the state.
        let bp_state = state.breakpoint_state_mut(&trace_path);
        let (bp_id, _, _) = bp_state.add_breakpoint("main.nim", 10);
        assert_eq!(bp_id, 1);

        // Subsequent access returns the same state.
        let bp_state2 = state.breakpoint_state_mut(&trace_path);
        assert_eq!(bp_state2.breakpoints_for_file("main.nim"), vec![10]);
    }

    // --- format_flow_response tests ---

    #[test]
    fn test_format_flow_response_success() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "steps": [
                    {
                        "line": 10, "ticks": 100, "loopId": 1, "iteration": 0,
                        "beforeValues": {"i": "0"}, "afterValues": {"x": "0"}
                    },
                    {
                        "line": 10, "ticks": 110, "loopId": 1, "iteration": 1,
                        "beforeValues": {"i": "1"}, "afterValues": {"x": "2"}
                    },
                ],
                "loops": [
                    {"id": 1, "startLine": 8, "endLine": 12, "iterationCount": 2}
                ],
                "finished": true,
            }
        });

        let (success, body) = format_flow_response(&backend_resp);
        assert!(success);

        let steps = body["steps"].as_array().expect("steps should be array");
        assert_eq!(steps.len(), 2);
        assert_eq!(steps[0]["line"], 10);
        assert_eq!(steps[0]["beforeValues"]["i"], "0");
        assert_eq!(steps[0]["afterValues"]["x"], "0");
        assert_eq!(steps[1]["iteration"], 1);

        let loops = body["loops"].as_array().expect("loops should be array");
        assert_eq!(loops.len(), 1);
        assert_eq!(loops[0]["id"], 1);
        assert_eq!(loops[0]["iterationCount"], 2);
    }

    #[test]
    fn test_format_flow_response_failure() {
        let backend_resp = json!({
            "type": "response",
            "success": false,
            "message": "flow data unavailable"
        });

        let (success, body) = format_flow_response(&backend_resp);
        assert!(!success);
        assert_eq!(body["message"], "flow data unavailable");
    }

    #[test]
    fn test_format_flow_response_missing_body() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
        });

        let (success, body) = format_flow_response(&backend_resp);
        assert!(success);
        let steps = body["steps"].as_array().expect("steps should be array");
        assert!(steps.is_empty());
        let loops = body["loops"].as_array().expect("loops should be array");
        assert!(loops.is_empty());
    }

    // --- format_calltrace_response tests ---

    #[test]
    fn test_format_calltrace_response_success() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "calls": [
                    {"id": 0, "name": "main", "location": {"path": "main.nim", "line": 1},
                     "returnValue": "0", "childrenCount": 2, "depth": 0},
                    {"id": 1, "name": "helper", "location": {"path": "helpers.nim", "line": 10},
                     "returnValue": "42", "childrenCount": 0, "depth": 1},
                ]
            }
        });

        let (success, body) = format_calltrace_response(&backend_resp);
        assert!(success);
        let calls = body["calls"].as_array().expect("calls should be array");
        assert_eq!(calls.len(), 2);
        assert_eq!(calls[0]["name"], "main");
        assert_eq!(calls[1]["name"], "helper");
    }

    #[test]
    fn test_format_calltrace_response_failure() {
        let backend_resp = json!({
            "type": "response",
            "success": false,
            "message": "calltrace unavailable"
        });

        let (success, body) = format_calltrace_response(&backend_resp);
        assert!(!success);
        assert_eq!(body["message"], "calltrace unavailable");
    }

    #[test]
    fn test_format_calltrace_response_missing_body() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
        });

        let (success, body) = format_calltrace_response(&backend_resp);
        assert!(success);
        let calls = body["calls"].as_array().expect("calls should be array");
        assert!(calls.is_empty());
    }

    // --- format_search_calltrace_response tests ---

    #[test]
    fn test_format_search_calltrace_response_success() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "calls": [
                    {"id": 0, "name": "main", "location": {"path": "main.nim", "line": 1}},
                ]
            }
        });

        let (success, body) = format_search_calltrace_response(&backend_resp);
        assert!(success);
        let calls = body["calls"].as_array().expect("calls should be array");
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0]["name"], "main");
    }

    #[test]
    fn test_format_search_calltrace_response_failure() {
        let backend_resp = json!({
            "type": "response",
            "success": false,
            "message": "search failed"
        });

        let (success, body) = format_search_calltrace_response(&backend_resp);
        assert!(!success);
        assert_eq!(body["message"], "search failed");
    }

    // --- format_events_response tests ---

    #[test]
    fn test_format_events_response_success() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "events": [
                    {"id": 0, "type": "stdout", "ticks": 100, "content": "Hello\n",
                     "location": {"path": "main.nim", "line": 5, "column": 1}},
                ]
            }
        });

        let (success, body) = format_events_response(&backend_resp);
        assert!(success);
        let events = body["events"].as_array().expect("events should be array");
        assert_eq!(events.len(), 1);
        assert_eq!(events[0]["type"], "stdout");
        assert_eq!(events[0]["content"], "Hello\n");
    }

    #[test]
    fn test_format_events_response_failure() {
        let backend_resp = json!({
            "type": "response",
            "success": false,
            "message": "events unavailable"
        });

        let (success, body) = format_events_response(&backend_resp);
        assert!(!success);
        assert_eq!(body["message"], "events unavailable");
    }

    #[test]
    fn test_format_events_response_missing_body() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
        });

        let (success, body) = format_events_response(&backend_resp);
        assert!(success);
        let events = body["events"].as_array().expect("events should be array");
        assert!(events.is_empty());
    }

    // --- format_terminal_response tests ---

    #[test]
    fn test_format_terminal_response_success() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "output": "Hello, World!\nDone.\n"
            }
        });

        let (success, body) = format_terminal_response(&backend_resp);
        assert!(success);
        assert_eq!(body["output"], "Hello, World!\nDone.\n");
    }

    #[test]
    fn test_format_terminal_response_failure() {
        let backend_resp = json!({
            "type": "response",
            "success": false,
            "message": "terminal unavailable"
        });

        let (success, body) = format_terminal_response(&backend_resp);
        assert!(!success);
        assert_eq!(body["message"], "terminal unavailable");
    }

    #[test]
    fn test_format_terminal_response_missing_body() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
        });

        let (success, body) = format_terminal_response(&backend_resp);
        assert!(success);
        assert_eq!(body["output"], "");
    }

    // --- format_read_source_response tests ---

    #[test]
    fn test_format_read_source_response_success() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "content": "proc main() =\n  echo \"hello\"\n"
            }
        });

        let (success, body) = format_read_source_response(&backend_resp);
        assert!(success);
        assert_eq!(body["content"], "proc main() =\n  echo \"hello\"\n");
    }

    #[test]
    fn test_format_read_source_response_failure() {
        let backend_resp = json!({
            "type": "response",
            "success": false,
            "message": "file not found"
        });

        let (success, body) = format_read_source_response(&backend_resp);
        assert!(!success);
        assert_eq!(body["message"], "file not found");
    }

    #[test]
    fn test_format_read_source_response_missing_body() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
        });

        let (success, body) = format_read_source_response(&backend_resp);
        assert!(success);
        assert_eq!(body["content"], "");
    }

    // --- format_processes_response tests ---

    #[test]
    fn test_format_processes_response_success() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "processes": [
                    {"id": 1, "name": "main", "command": "/usr/bin/prog"},
                    {"id": 2, "name": "child", "command": "/usr/bin/prog --worker"},
                ]
            }
        });

        let (success, body) = format_processes_response(&backend_resp);
        assert!(success);
        let procs = body["processes"]
            .as_array()
            .expect("processes should be array");
        assert_eq!(procs.len(), 2);
        assert_eq!(procs[0]["id"], 1);
        assert_eq!(procs[0]["name"], "main");
        assert_eq!(procs[0]["command"], "/usr/bin/prog");
        assert_eq!(procs[1]["id"], 2);
        assert_eq!(procs[1]["name"], "child");
    }

    #[test]
    fn test_format_processes_response_failure() {
        let backend_resp = json!({
            "type": "response",
            "success": false,
            "message": "process list unavailable"
        });

        let (success, body) = format_processes_response(&backend_resp);
        assert!(!success);
        assert_eq!(body["message"], "process list unavailable");
    }

    #[test]
    fn test_format_processes_response_missing_body() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
        });

        let (success, body) = format_processes_response(&backend_resp);
        assert!(success);
        let procs = body["processes"]
            .as_array()
            .expect("processes should be array");
        assert!(procs.is_empty());
    }

    // --- format_select_process_response tests ---

    #[test]
    fn test_format_select_process_response_success() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {}
        });

        let (success, body) = format_select_process_response(&backend_resp);
        assert!(success);
        assert!(body.is_object());
    }

    #[test]
    fn test_format_select_process_response_failure() {
        let backend_resp = json!({
            "type": "response",
            "success": false,
            "message": "invalid process ID"
        });

        let (success, body) = format_select_process_response(&backend_resp);
        assert!(!success);
        assert_eq!(body["message"], "invalid process ID");
    }

    // ----- format_origin_chain_response tests (M8) -----

    #[test]
    fn test_format_origin_chain_response_forwards_body_verbatim() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "queryVariable": "c",
                "queryStepId": 42,
                "hops": [{"kind": "trivialCopy", "targetExpr": "c"}],
                "terminator": {"kind": "literal", "expression": "10"},
                "truncated": false,
                "confidence": 0.9,
            }
        });
        let (success, body) = format_origin_chain_response(&backend_resp);
        assert!(success);
        // Body must be the wire shape verbatim — `OriginChain.from_wire`
        // depends on exact field names (camelCase).
        assert_eq!(body["queryVariable"], "c");
        assert_eq!(body["terminator"]["kind"], "literal");
        assert_eq!(body["hops"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn test_format_origin_chain_response_failure() {
        let backend_resp = json!({
            "type": "response",
            "success": false,
            "message": "variable not found",
        });
        let (success, body) = format_origin_chain_response(&backend_resp);
        assert!(!success);
        assert_eq!(body["message"], "variable not found");
    }

    // ----- format_resolve_variable_step_response tests (M8) -----

    #[test]
    fn test_format_resolve_variable_step_finds_latest_assignment() {
        // Wire shape mirrors `task::HistoryUpdate` — the formatter
        // walks the array in reverse to find the most recent match.
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {
                "updates": [
                    {
                        "expression": "x",
                        "stepId": 5,
                        "location": {"path": "main.py", "line": 1},
                    },
                    {
                        "expression": "x",
                        "stepId": 7,
                        "location": {"path": "main.py", "line": 3},
                    },
                    {
                        "expression": "y",
                        "stepId": 9,
                        "location": {"path": "main.py", "line": 5},
                    },
                ]
            }
        });
        let (success, body) = format_resolve_variable_step_response(&backend_resp, "x");
        assert!(success, "expected success, got body={body}");
        assert_eq!(body["stepId"], 7);
        assert_eq!(body["variable"], "x");
        assert_eq!(body["location"]["line"], 3);
    }

    #[test]
    fn test_format_resolve_variable_step_no_match() {
        let backend_resp = json!({
            "type": "response",
            "success": true,
            "body": {"updates": []},
        });
        let (success, body) = format_resolve_variable_step_response(&backend_resp, "x");
        assert!(!success);
        let msg = body["message"].as_str().unwrap_or("");
        assert!(
            msg.contains("no assignment recorded"),
            "expected no-assignment error, got: {msg}"
        );
    }
}
