use codetracer_trace_types::StepId;
use std::error::Error;

use crate::db::DbRecordEvent;
use crate::expr_loader::ExprLoader;
use crate::lang::Lang;
use crate::task::{
    Action, Breakpoint, CallLine, CtLoadLocalsArguments, DapTracepoint, Events, HistoryResultWithRecord,
    LoadHistoryArg, Location, ProcessInfo, ProgramEvent, TracepointHit, VariableWithRecord,
};
use crate::value::ValueRecordWithType;

pub trait ReplaySession: std::fmt::Debug {
    fn load_location(&mut self, expr_loader: &mut ExprLoader) -> Result<Location, Box<dyn Error>>;

    /// A watch on the CPU time of the worker process this session drives, for
    /// a session that drives one (see `recreator_session::WorkerCpuWatch`).
    fn cpu_watch(&self) -> Option<crate::recreator_session::WorkerCpuWatch> {
        None
    }

    /// Wait for a motion of this replay while its worker is busy, past the
    /// query timeout, even when the replay is a side one. A side replay's
    /// queries give up at the timeout by default: a flow walk is better off
    /// with a fresh worker than with one that stopped answering. A motion one
    /// user request waits on (the flow value popup returning to a step's stop)
    /// is not, on a loaded host. A no-op for a session without a worker.
    fn set_waits_on_busy_motions(&mut self, _on: bool) {}

    /// Returns the C-level location from the last `load_location` call, if available.
    ///
    /// For sourcemapped languages (e.g. Nim compiled to C), this returns the
    /// generated C location that was extracted alongside the high-level location.
    /// For non-sourcemapped languages, returns `None`.
    fn last_c_location(&self) -> Option<Location> {
        None
    }
    fn run_to_entry(&mut self) -> Result<(), Box<dyn Error>>;
    fn load_events(&mut self) -> Result<Events, Box<dyn Error>>;
    fn step(&mut self, action: Action, forward: bool) -> Result<bool, Box<dyn Error>>;

    /// The flag a DAP `pause` sets while a move runs (`None` between moves).
    /// An engine whose moves traverse the recording checks it at its
    /// cancellation points and stops where it got to; one that does not
    /// keeps the default and runs every move to its end.
    fn set_move_cancel(&mut self, _cancel: Option<std::sync::Arc<std::sync::atomic::AtomicBool>>) {}

    /// Whether this engine implements native instruction into/over motions
    /// in both directions. Source-only recordings retain their line fallback.
    fn supports_instruction_stepping(&mut self) -> bool {
        false
    }

    /// Does a line breakpoint of this engine stop once per visit to its line?
    ///
    /// The materialized engine decides visits from the recording
    /// (`MaterializedReplaySession::breakpoint_slot_fires_at`): one stop per
    /// run of the line, and a loop's next iteration is a new run.  A
    /// debugger-driven engine can resolve one source line to several
    /// addresses and stop at each of them, so a caller that wants one hit per
    /// visit steps past the line itself, which is right there and wrong here:
    /// it would also step past every further iteration of a loop that never
    /// leaves the line.
    fn breakpoints_stop_once_per_visit(&self) -> bool {
        false
    }

    /// M2 — statement-granularity step-over.
    ///
    /// Advance by exactly one /statement/ rather than by one source
    /// /line/.  The default implementation falls back to the legacy
    /// line-granularity step (`step(Action::Next, forward)`) so that
    /// sessions without column data — emulator-backed MCR, recreator,
    /// etc. — see no behaviour change.  The materialised replay
    /// session overrides this to consult the recorded `DbStep.column`
    /// data and advance to the next recorded step at same-or-shallower
    /// call depth (each recorded step is its own statement under the
    /// column-aware recorder contract).
    ///
    /// Returns `true` when execution advanced, `false` when the cursor
    /// is already at the trace boundary and there is nothing to step
    /// to.  Mirrors the `step()` return shape so the DAP handler's
    /// limit-of-record notification works uniformly across granularities.
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M2.
    fn step_over_statement(&mut self, forward: bool) -> Result<bool, Box<dyn Error>> {
        self.step(Action::Next, forward)
    }

    /// M7 — statement-granularity step BACK.
    ///
    /// Reverse-direction counterpart to [`step_over_statement`].  The
    /// runner walks the recorded step stream backwards from the entry
    /// cursor until it lands on the prior statement boundary — defined
    /// symmetrically to the forward case (the start of the prior
    /// statement is the prior recorded step on the same line whose
    /// column is STRICTLY LESS than the entry column, or the first
    /// recorded step on a different line).
    ///
    /// The default implementation simply delegates to
    /// [`step_over_statement`] with `forward = false` — the
    /// materialised replay session's override of
    /// `step_over_statement` already handles both directions via the
    /// `forward` flag plumbed through
    /// `next_step_id_relative_to_with_granularity`.  This thin
    /// inverse-named entry point keeps the trait surface symmetric
    /// with the forward navigation API at no behaviour cost.
    ///
    /// Returns `true` when execution moved, `false` at the trace
    /// boundary.  Mirrors the `step()` return shape so the DAP
    /// handler's limit-of-record notification works uniformly across
    /// directions.
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M7.
    fn step_back_statement(&mut self) -> Result<bool, Box<dyn Error>> {
        self.step_over_statement(false)
    }

    fn load_locals(&mut self, arg: CtLoadLocalsArguments) -> Result<Vec<VariableWithRecord>, Box<dyn Error>>;

    // currently depth_limit, lang only used for rr!
    // for db returning full values in their existing form
    fn load_value(
        &mut self,
        expression: &str,
        depth_limit: Option<usize>,
        lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>>;

    /// `load_value`, loading at most `count_limit` elements of each collection
    /// (`ValueRecordWithType::Sequence::len` then says how long a cut one
    /// really is). A replay that cannot limit a load loads it whole.
    fn load_value_limited(
        &mut self,
        expression: &str,
        depth_limit: Option<usize>,
        count_limit: Option<usize>,
        lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        let _ = count_limit;
        self.load_value(expression, depth_limit, lang)
    }

    /// `expression` at the last step recorded before this one, when that step
    /// stands on the line and in the call of step `visit`: what the line left
    /// the variable as, for one that is out of scope here. `None` when the
    /// replay cannot say.
    fn load_value_where_the_line_ended(&mut self, expression: &str, visit: StepId) -> Option<ValueRecordWithType> {
        let _ = (expression, visit);
        None
    }

    /// The current stop's exact identity: a `replay_position` that
    /// `jump_to_call` returns to from anywhere. `None` when the replay cannot
    /// name its stops, or cannot return to them.
    fn load_stop_position(&mut self) -> Option<String> {
        None
    }

    // assuming currently the replay is stopped in the right `call`(frame) for both trace kinds;
    //   and if rr: possibly near the return value
    // currently depth_limit, lang only used for rr!
    // for db returning full values in their existing form
    fn load_return_value(
        &mut self,
        depth_limit: Option<usize>,
        lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>>;

    fn load_step_events(&mut self, step_id: StepId, exact: bool) -> Vec<DbRecordEvent>;
    fn load_callstack(&mut self) -> Result<Vec<CallLine>, Box<dyn Error>>;
    /// Disassemble the requested native function without moving the replay cursor.
    /// Materialized traces obtain their recorded instructions from the trace reader.
    fn load_asm_function(
        &mut self,
        _function: &crate::task::FunctionLocation,
    ) -> Result<crate::task::Instructions, Box<dyn Error>> {
        Err("function disassembly is not supported by this replay".into())
    }
    /// Search invocations without changing this replay's cursor or breakpoints.
    fn search_calls(
        &mut self,
        _pattern: &str,
        _limit: usize,
    ) -> Result<(Vec<crate::task::Call>, usize), Box<dyn Error>> {
        Err("call search is not supported by this replay".into())
    }
    fn load_history(&mut self, arg: &LoadHistoryArg) -> Result<(Vec<HistoryResultWithRecord>, i64), Box<dyn Error>>;

    /// Register a breakpoint at `(path, line[, column])` with an
    /// optional `condition` expression.
    ///
    /// `column` is `Some(c)` for the M1 column-aware path (matches a
    /// recorded `DbStep` whose `(line, column)` equals the breakpoint
    /// coordinates) and `None` for the legacy line-only path (matches
    /// any step on the line, regardless of column).  Implementations
    /// MUST keep the legacy line-only behaviour intact when `column`
    /// is `None`.
    ///
    /// `condition` is `Some(expr)` for the M9 conditional path — the
    /// Continue stop check evaluates `expr` against the locals
    /// recorded at the matched step and only fires the breakpoint
    /// when the expression yields a truthy value.  Composes
    /// orthogonally with `column`: both filters apply when both are
    /// `Some`.  `None` preserves the unconditional behaviour
    /// M1 shipped with.
    fn add_breakpoint(
        &mut self,
        path: &str,
        line: i64,
        column: Option<i64>,
        condition: Option<String>,
    ) -> Result<Breakpoint, Box<dyn Error>>;
    fn delete_breakpoint(&mut self, breakpoint: &Breakpoint) -> Result<bool, Box<dyn Error>>;
    fn delete_breakpoints(&mut self) -> Result<bool, Box<dyn Error>>;
    fn toggle_breakpoint(&mut self, breakpoint: &Breakpoint) -> Result<Breakpoint, Box<dyn Error>>;
    fn enable_breakpoints(&mut self) -> Result<(), Box<dyn Error>>;
    fn disable_breakpoints(&mut self) -> Result<(), Box<dyn Error>>;

    /// M10 — Column-Aware Replay Navigation §M10.  Register a
    /// DAP-pipeline-integrated *tracepoint* (logpoint) at
    /// `(path, line[, column])` carrying `log_message`.
    ///
    /// When the replay engine traverses a matched step during a
    /// `Continue`, it emits a DAP `output` event carrying
    /// `log_message` and continues WITHOUT stopping (the defining
    /// difference between a logpoint and a breakpoint).
    ///
    /// `column = None` is the legacy line-only logpoint: fires on
    /// every recorded step on the line.  `column = Some(c)` fires only
    /// when the step's recorded column equals `c`, mirroring the M1
    /// column-aware breakpoint contract.
    ///
    /// The default implementation returns an error so non-materialized
    /// backends (emulator, recreator, flow_preloader) surface a typed
    /// "not supported" rather than silently swallowing the request —
    /// M10 only wires the materialised path, matching the M1 / M9
    /// staging pattern for surfaces that haven't been ported to the
    /// stable Nim worker yet.
    fn add_tracepoint(
        &mut self,
        path: &str,
        line: i64,
        column: Option<i64>,
        log_message: String,
    ) -> Result<DapTracepoint, Box<dyn Error>> {
        let _ = (path, line, column, log_message);
        Err("DAP tracepoint (logpoint) registration is only supported by the materialised replay session".into())
    }

    /// M10 — clear every registered DAP-pipeline tracepoint.  Default
    /// implementation is a no-op so backends that never register one
    /// behave correctly when the DAP handler issues a blanket
    /// `clear_tracepoints` on session teardown.
    fn delete_tracepoints(&mut self) -> Result<bool, Box<dyn Error>> {
        Ok(true)
    }

    // ── Data breakpoints (watchpoints) ──────────────────────────────
    //
    // A live debugger implements a data breakpoint with a hardware
    // watch register.  A replay recording has no CPU, so what this
    // backend offers is a VALUE-CHANGE watchpoint over the per-step
    // variable value table: `continue` stops at the first later step
    // at which the named variable's recorded value differs from the
    // value it held at the previous step that recorded it.
    //
    // The admission rules live in the `ct-data-breakpoints` crate,
    // shared with the daemon's mock DAP backend so the mock cannot
    // claim a capability this backend refuses.  See that crate's
    // module docs for why it exists.

    /// Does this backend keep a per-step table of variable values?
    ///
    /// `true` only for the materialised replay session.  The
    /// MCR/emulator and recreator sessions do not — they already
    /// refuse `load_history` for exactly this reason — so a
    /// value-change watchpoint has no substrate on them.
    ///
    /// The default is `false`: a backend must OPT IN to claiming it
    /// can answer watchpoints.  Defaulting the other way is how the
    /// mock came to claim more than the product could do.
    fn has_per_step_values(&self) -> bool {
        false
    }

    /// Is `name` a variable recorded anywhere in this trace?
    ///
    /// Default `false` — see `has_per_step_values` on why the default
    /// declines rather than assumes.
    fn knows_variable(&self, name: &str) -> bool {
        let _ = name;
        false
    }

    /// Install the watchpoint set, replacing any previous one.
    ///
    /// DAP `setDataBreakpoints` has replace semantics (the same as
    /// `setBreakpoints`), so an empty `names` clears every watchpoint.
    ///
    /// Callers MUST have run each requested entry through
    /// `ct_data_breakpoints::verdict` first; this method receives only
    /// the names that were admitted.
    ///
    /// The default implementation refuses, so a backend that has not
    /// wired watchpoints surfaces a typed refusal rather than silently
    /// accepting and never firing — which is precisely the failure the
    /// Python API used to present as an unexplained `StopIteration`.
    fn set_watchpoints(&mut self, names: Vec<String>) -> Result<(), Box<dyn Error>> {
        if names.is_empty() {
            // Clearing a set that was never installed is vacuously
            // fine, and session teardown issues a blanket clear.
            return Ok(());
        }
        Err(format!(
            "{} (this backend does not implement value-change watchpoints)",
            ct_data_breakpoints::DataBreakpointRefusal::BackendLacksValueHistory.description()
        )
        .into())
    }

    /// M10 — drain the list of tracepoint hits collected during the
    /// last `step(Action::Continue, ...)` traversal.  Each hit
    /// corresponds to a recorded step the runner passed *through* on
    /// the way to the eventual stop point (or end-of-trace) that
    /// matched a registered logpoint.  The DAP handler emits an
    /// `output` event per drained hit.
    ///
    /// Default implementation returns an empty vec (backends without
    /// tracepoint support never collect hits).
    fn drain_tracepoint_hits(&mut self) -> Vec<TracepointHit> {
        Vec::new()
    }

    fn jump_to(&mut self, step_id: StepId) -> Result<bool, Box<dyn Error>>;
    fn jump_to_call(&mut self, location: &Location) -> Result<Location, Box<dyn Error>>;
    fn event_jump(&mut self, event: &ProgramEvent) -> Result<bool, Box<dyn Error>>;
    fn callstack_jump(&mut self, depth: usize) -> Result<(), Box<dyn Error>>;
    fn location_jump(&mut self, location: &Location) -> Result<(), Box<dyn Error>>;
    fn tracepoint_jump(&mut self, event: &ProgramEvent) -> Result<(), Box<dyn Error>>;
    fn evaluate_call_expression(
        &mut self,
        call_expression: &str,
        lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>>;

    /// Return the latest replayable position for a live recording.
    fn recording_head(&mut self) -> Result<u64, Box<dyn Error>> {
        Err("recording head is only available for live replay sessions".into())
    }

    /// Restore the debugger/replay state to a recorded live position.
    fn restore_at(
        &mut self,
        geid: u64,
        tid: Option<u32>,
        tick: Option<u64>,
        phase: Option<String>,
    ) -> Result<bool, Box<dyn Error>> {
        let _ = (geid, tid, tick, phase);
        Err("restore-at is only available for live replay sessions".into())
    }

    /// Seek to a GEID-backed event position.
    fn seek_to_geid(&mut self, geid: u64) -> Result<bool, Box<dyn Error>> {
        self.restore_at(geid, None, None, None)
    }

    /// Whether a geid names a position this replay can seek to: true only
    /// for a replay that serves [`ReplaySession::seek_to_geid`] (a native
    /// recording's live replay). A materialized trace's replay has no geid
    /// positions: the geid a link carries for it is a correlation coordinate,
    /// not a replay position, so a launch does not seek to it
    /// (`Handler::run_to_launch_position`).
    fn serves_geid_positions(&self) -> bool {
        false
    }

    /// How this session's out-of-process replay worker died, if it died with
    /// a query in flight and has not been replaced since.
    ///
    /// A consumer that builds one answer from many queries (the flow walk)
    /// checks this at the end: individual query failures are often treated as
    /// "stop here" or answered with a fallback, and a death read that way
    /// produces a short or substituted result that looks like a successful
    /// one. Default `None`: an in-process replay has no worker to lose.
    fn worker_death(&self) -> Option<String> {
        None
    }

    fn current_step_id(&mut self) -> StepId;

    /// The steps where Reverse Continue and Continue end when nothing stops
    /// them: the step the recording opens on and its last source step.
    /// `None` when the session doesn't know them (a recreated replay) or the
    /// recording has no steps.
    fn record_limits(&mut self) -> Option<(StepId, StepId)> {
        None
    }

    /// Enumerate the processes captured in this trace.
    ///
    /// Multi-process traces (fork / exec) record multiple processes; this
    /// method returns one [`ProcessInfo`] per recorded process. The DAP
    /// `threads` handler maps each entry to a `Thread { id: pid, name }`
    /// so that DAP clients see one thread per process.
    ///
    /// For single-process recordings (or backends that do not track per-
    /// process metadata) the default implementation returns a synthetic
    /// single-entry vector with `pid = 0` and `command = "main"`. This
    /// preserves the historical "one thread" behavior for non-multiprocess
    /// traces without weakening the multi-process case.
    ///
    /// Implementations that talk to a replay worker (RR / MCR) should
    /// override this method to forward a `GetProcessInfo` query and parse
    /// the returned `Vec<ProcessInfo>`.
    fn list_processes(&mut self) -> Result<Vec<ProcessInfo>, Box<dyn Error>> {
        Ok(vec![ProcessInfo {
            pid: 0,
            ppid: 0,
            exit_code: None,
            command: "main".to_string(),
            replayed: true,
        }])
    }

    /// Returns true when querying process metadata would eagerly spawn
    /// an out-of-process native replay worker that has not yet been
    /// started. Multi-trace sessions use this to avoid launching N-1
    /// idle native workers (`rr`/`mcr`) at session-open time before the
    /// user activates those secondary traces.
    fn has_unstarted_worker(&self) -> bool {
        false
    }

    /// Downcast hook used by `Handler::origin_chain` to call into the
    /// concrete `MaterializedReplaySession::origin_chain_inferred` (M2).
    /// The default implementation returns `None` so non-materialized
    /// sessions surface the DAP 6103 error without further plumbing.
    fn as_any_mut(&mut self) -> &mut dyn std::any::Any;

    /// M18 — surface the trace's omniscient DB when one is available
    /// (i.e. the recorder shipped a `memwrites.tc` / `linehits.tc`
    /// namespace in the CTFS container). Origin queries (M20) and
    /// `db.rs::load_history` consult this through the trait so they
    /// stay backend-agnostic; sessions without an omniscient log
    /// return `None` and callers fall back to their per-backend path.
    fn omniscient_db(&self) -> Option<&dyn crate::omniscient_db::OmniscientDb> {
        None
    }

    /// M22 — arm a per-write data breakpoint on
    /// `[address, address + size)`. Returns the new handle on success.
    /// Default impl returns
    /// [`crate::data_watch::DataWatchError::InvalidSize`] so non-emulator
    /// backends surface a typed error rather than crashing — they have
    /// no per-write probe to wire into. The [`EmulatorReplaySession`]
    /// override forwards to the Nim-side `mcrDataWatchInstall` shim per
    /// spec §6.6 (browser-replay path).
    fn data_watch_install(
        &mut self,
        address: u64,
        size: u32,
    ) -> Result<crate::data_watch::DataWatchHandle, crate::data_watch::DataWatchError> {
        let _ = (address, size);
        Err(crate::data_watch::DataWatchError::InvalidSize(size))
    }

    /// M22 — tear down a previously-installed data watch. Default impl
    /// surfaces [`crate::data_watch::DataWatchError::UnknownHandle`]
    /// because non-emulator backends never minted the handle in the
    /// first place.
    fn data_watch_clear(
        &mut self,
        handle: crate::data_watch::DataWatchHandle,
    ) -> Result<(), crate::data_watch::DataWatchError> {
        Err(crate::data_watch::DataWatchError::UnknownHandle(handle.raw()))
    }

    /// M22 — session-scoped reset: tear down every armed watch and
    /// reset the per-session counters. Called by the origin algorithm
    /// at the top of an origin-chain build to make sure leaked watches
    /// from a previous query never cross-talk into the next one.
    /// Default impl is a no-op for backends that don't support the
    /// primitive.
    fn data_watch_reset(&mut self) {}

    /// Puts the source loaders this session makes for itself (for a
    /// callstack, a location jump) under the replay session's
    /// source-reading rule (see [`crate::source_access`]). Sessions that
    /// make none ignore it.
    fn set_source_access(&mut self, _source_access: crate::source_access::SourceAccessHandle) {}
}
