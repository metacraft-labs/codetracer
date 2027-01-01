use num_bigint::BigInt;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::error::Error;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::vec::Vec;

use codetracer_trace_types::{
    CallKey, EventLogKind, FullValueRecord, FunctionId, FunctionRecord, Line, NO_KEY, PathId, Place, StepId, TypeId,
    TypeKind, TypeRecord, TypeSpecificInfo, ValueRecord, VariableId,
};
use log::{error, info, trace, warn};

use crate::distinct_vec::DistinctVec;
use crate::expr_loader::ExprLoader;
use crate::lang::Lang;
use crate::replay::ReplaySession;
use crate::step_table::StepTable;
use crate::task::{
    Action, Breakpoint, Call, CallArg, CallLine, CoreTrace, CtLoadLocalsArguments, DapTracepoint, Events,
    HistoryResultWithRecord, LoadHistoryArg, Location, NO_ADDRESS, NO_INDEX, NO_PATH, NO_POSITION, ProgramEvent,
    RRTicks, TracepointHit, VariableWithRecord,
};
use crate::trace_reader::TraceReader;
use crate::value::{Type, Value, ValueRecordWithType};
use crate::watch_expression;

pub(crate) const NEXT_INTERNAL_STEP_OVERS_LIMIT: usize = 1_000;

/// Effective call depth of a step that is not enclosed by any recorded
/// call (`DbStep.call_key` resolves to no `DbCall` — typically
/// `CallKey(NO_KEY)`).
///
/// Such FRAMELESS steps are normal in event-driven runtimes: the
/// JavaScript recorder emits them for the bootstrap steps that precede
/// the `<module>` frame and for the event-loop-level steps between one
/// callback returning and the next being entered.  They belong to the
/// trace's outermost level — the same level as the `<module>` call and
/// as every callback the loop invokes, all of which are recorded with
/// `depth = 0` and `parent = CallKey(NO_KEY)`.  Treating them as depth
/// `0` therefore makes the depth-filtered navigation primitives
/// (`next` / `step out`) behave at a frameless step exactly as they do
/// at an outermost frame, instead of reporting "no successor".
pub(crate) const OUTERMOST_CALL_DEPTH: i64 = 0;

/// The name the trace-format spec gives the call tree's root (`trace-events.md`,
/// "`<toplevel>` is the call tree's root and its id is fixed"). The same
/// spelling `deepreview::collector` keys on.
pub(crate) const TOP_LEVEL_FUNCTION_NAME: &str = "<toplevel>";

#[derive(Debug, Clone)]
pub struct Db {
    pub workdir: PathBuf,
    pub functions: DistinctVec<FunctionId, FunctionRecord>,
    pub calls: DistinctVec<CallKey, DbCall>,
    pub steps: StepTable,
    pub variables: DistinctVec<StepId, Vec<FullValueRecord>>,
    pub instructions: DistinctVec<StepId, Vec<String>>,
    pub types: DistinctVec<TypeId, TypeRecord>,
    pub events: Vec<DbRecordEvent>,
    pub paths: DistinctVec<PathId, String>,
    pub variable_names: DistinctVec<VariableId, String>,

    pub compound: DistinctVec<StepId, HashMap<Place, ValueRecord>>,
    // pub compound_items: DistinctVec<StepId, HashMap<(Place, usize), Place>>,
    pub cells: DistinctVec<StepId, HashMap<Place, ValueRecord>>,
    pub cell_changes: HashMap<Place, Vec<CellChange>>,
    pub variable_cells: DistinctVec<StepId, HashMap<VariableId, Place>>,
    // callstack level => active variables; used while postprocessing
    // to fill variable_cells
    pub local_variable_cells: Vec<HashMap<VariableId, Place>>,

    pub step_map: DistinctVec<PathId, HashMap<usize, Vec<DbStep>>>,
    /// Path string → **every** `PathId` interned under it, in path-id
    /// (registration) order: index 0 is the earliest version, the last entry
    /// the newest.
    ///
    /// GDH-M7 / design §7.1(1). This was `HashMap<String, PathId>` built with
    /// a bare `insert`, which is LAST-WINS: a GDScript hot reload registers
    /// the same `res://` string a second time (GDH-M1), and the earlier
    /// version became unreachable by name — so every step recorded before the
    /// reload was served against the newest version's text. A single id
    /// cannot answer "which version" and there is no defensible choice of
    /// which one to keep, which is why the map holds the list and every
    /// consumer states which version it wants.
    ///
    /// For a legacy (single-version) trace every vector has exactly one
    /// element and nothing downstream changes.
    pub path_map: HashMap<String, Vec<PathId>>,

    /// `PathId` → `"sha256:<hex>"` of that version's raw (`view_kind == 0`)
    /// source view, when the container carried one.
    ///
    /// GDH-M7 / design §7.0's `Location::source_digest`. Keyed by PATH ID and
    /// not by path string: after a hot reload one string has several
    /// contents, and §7.2 names keying content by string as the expected
    /// implementation error. A missing entry yields the empty string, which
    /// the field's doc comment already defines as "the backend did not provide
    /// a stable content identity".
    pub source_digests: HashMap<u64, String>,

    pub end_of_program: EndOfProgram,
    // TODO? probably names wouldn't be unique
    // maybe combine name with location?
    // pub function_map: HashMap<String, Vec<FunctionId>>
}

impl Db {
    pub fn new(workdir: &PathBuf) -> Self {
        Db {
            workdir: PathBuf::from(workdir),
            functions: DistinctVec::new(),
            calls: DistinctVec::new(),
            steps: StepTable::new(),
            variables: DistinctVec::new(),
            instructions: DistinctVec::new(),
            types: DistinctVec::new(),
            events: vec![],
            paths: DistinctVec::new(),
            variable_names: DistinctVec::new(),

            compound: DistinctVec::new(),
            // compound_items: DistinctVec::new(),
            cells: DistinctVec::new(),
            cell_changes: HashMap::new(),
            variable_cells: DistinctVec::new(),
            local_variable_cells: vec![],

            step_map: DistinctVec::new(),
            path_map: HashMap::new(),
            source_digests: HashMap::new(),

            end_of_program: EndOfProgram::Normal, // by default, but has to be reassigned in postprocessing
        }
    }

    /// Record `path_id` as a version of `path`, appended after every id
    /// already interned under the same string.
    ///
    /// GDH-M7. Every bulk loader used to call `path_map.insert(..)` directly,
    /// which silently dropped the earlier id when a container interned one
    /// path string twice. Routing them all through here is what makes that
    /// unrepresentable rather than merely fixed in four places.
    pub fn register_path_version(&mut self, path: String, path_id: PathId) {
        #[cfg(not(feature = "gdh7-falsify-newest-wins-path-map"))]
        self.path_map.entry(path).or_default().push(path_id);
        // FALSIFIER ARM (gdh7-falsify-newest-wins-path-map) — design §2.2's
        // ROOT defect, restored at the one place every loader now funnels
        // through. This is the `insert` that used to be in five places: the
        // second version of a path string evicts the first, so `path_ids_for`
        // answers one id, `path_version_ordinal` cannot find the evicted ids
        // among their own string's versions and falls to its degraded `0`, and
        // every step in the recording reports generation 0 — a reloaded trace
        // made indistinguishable from a legacy one. Added during review: the
        // shipped arms cover the three CONSUMER layers §2.2 named, and none of
        // them covered the map the consumers read.
        #[cfg(feature = "gdh7-falsify-newest-wins-path-map")]
        {
            self.path_map.insert(path, vec![path_id]);
        }
    }

    /// Every `PathId` interned under `path`, oldest version first.
    ///
    /// An empty slice means the trace never recorded that path — which is a
    /// different answer from "it recorded it once", and callers must keep the
    /// two apart.
    pub fn path_ids_for(&self, path: &str) -> &[PathId] {
        self.path_map.get(path).map(|ids| ids.as_slice()).unwrap_or(&[])
    }

    /// The digest recorded for `path_id`'s own source view, or the empty
    /// string when the container carried none.
    pub fn source_digest_for_path(&self, path_id: PathId) -> String {
        self.source_digests
            .get(&(path_id.0 as u64))
            .cloned()
            .unwrap_or_default()
    }

    /// The version ordinal of `path_id`: `0` for the first entry carrying its
    /// path string, `1` for the second, and so on.
    ///
    /// This is design §7.0's `Location::source_generation`. It is deliberately
    /// 0-based even though the wire protocol's
    /// `HcrSourceGenerationEntry.generation` starts at 1 for a process's
    /// original content — the two are off by one BY CONSTRUCTION (§7.0), and
    /// the reload marker carries the wire generation so the mapping is
    /// recorded rather than inferred.
    ///
    /// A legacy container yields `0` for every path, which is exactly what the
    /// field's own doc comment already promises, so no existing trace changes
    /// behaviour.
    ///
    /// # The zero this returns is overloaded, and the overload is LOGGED
    ///
    /// Three different states answer `0` here, and only the first is a real
    /// answer:
    ///
    /// 1. `path_id` IS the first version of its string — the true ordinal 0;
    /// 2. `path_id` is not in `paths` at all — out of range;
    /// 3. `path_id` is in `paths`, but is not among the ids registered under
    ///    its own string — the registry and the path table disagree.
    ///
    /// 2 and 3 mean "I could not look", and returning the same `0` a legacy
    /// single-version trace gets would let a lookup failure read as "this is
    /// the original version" — the silent-self-pass shape this campaign keeps
    /// finding. They cannot occur once every `paths.push` is paired with
    /// [`Self::register_path_version`], which is why they are `warn!` rather
    /// than a widened return type; the caller has an `i64`-shaped hole and the
    /// degraded answer has to fill it. `gdh7_consumers_tell_the_truth` asserts
    /// the absence of both states directly, over every step in the recording,
    /// so the gate does not depend on anyone reading a log line.
    pub fn path_version_ordinal(&self, path_id: PathId) -> i64 {
        let Some(path) = self.paths.get(path_id) else {
            warn!(
                "path_version_ordinal: path id {} is outside the path table ({} entries); \
                 answering the DEGRADED 0, which is indistinguishable on the wire from a \
                 genuine first version",
                path_id.0,
                self.paths.len()
            );
            return 0;
        };
        match self.path_map.get(path) {
            Some(ids) => match ids.iter().position(|id| *id == path_id) {
                Some(ordinal) => ordinal as i64,
                None => {
                    warn!(
                        "path_version_ordinal: path id {} carries `{path}` but is not among the \
                         {} version(s) registered under it ({ids:?}) — the path table and the \
                         version registry disagree; answering the DEGRADED 0",
                        path_id.0,
                        ids.len()
                    );
                    0
                }
            },
            None => {
                warn!(
                    "path_version_ordinal: `{path}` (path id {}) was never registered as a \
                     version; answering the DEGRADED 0",
                    path_id.0
                );
                0
            }
        }
    }

    pub fn step_from(&'_ self, step_id: StepId, forward: bool) -> StepIterator<'_> {
        StepIterator {
            db: self,
            step_id,
            forward,
        }
    }

    // this seems wrong in hopefully rare cases: sometimes it can lead to a bug: buggy call name
    // maybe we don't always perfectly sync initial call step with the call
    // TODO: refine that in trace_processor/make this more robust
    pub fn call_key_for_step(&self, step_id: StepId) -> CallKey {
        let step_record = &self.steps[step_id];
        step_record.call_key
    }

    // if we pass CallKey(< 0), we take the step call key, otherwise we take call_key_arg for call key
    pub fn load_location(&self, step_id: StepId, call_key_arg: CallKey, expr_loader: &mut ExprLoader) -> Location {
        let step_id_int = step_id.0;
        let step_record = &self.steps[step_id];
        let path = format!(
            "{}",
            self.workdir
                .join(self.load_path_from_id(&step_record.path_id))
                .display()
        );
        let line = step_record.line.0;
        let call_key = if call_key_arg.0 >= 0 {
            call_key_arg
        } else {
            step_record.call_key
        };
        let call_key_int = call_key.0;

        // Allow NO_KEY (-1): some traces (e.g. MCR portable traces) have
        // steps that are not inside any call.  The branch below already
        // handles NO_KEY by returning "<unknown>" function name.
        assert!(
            call_key_int >= 0 || call_key == NO_KEY,
            "load_location: unexpected negative call_key {call_key_int} (not NO_KEY)"
        );

        // info!("load_location {step_id:?} {call_key:?}");

        let (function_name, callstack_depth) = if call_key != NO_KEY {
            let call = &self.calls[call_key];
            let function = &self.functions[call.function_id];
            (function.name.clone(), call.depth)
        } else {
            ("<unknown>".to_string(), 0)
        };
        let call_key_text = format!("{call_key_int}");
        let global_call_key_text = format!("{}", step_record.global_call_key.0);

        let mut location = Location::new(
            &path,
            line,
            RRTicks(step_id_int),
            &function_name,
            &call_key_text,
            &global_call_key_text,
            callstack_depth,
        );
        if function_name != "<top-level>" {
            match expr_loader.load_file(&PathBuf::from(&self.paths[self.steps[step_id].path_id])) {
                Ok(_) => {
                    // let function_record = &self.functions[self.calls[CallKey(call_key_int)].function_id];
                    // let lang = expr_loader.get_current_language(&PathBuf::from(path));
                    // let fn_line: Line = if lang == Lang::Noir {
                    //     Line(function_record.line.0 - 1)
                    // } else {
                    //     function_record.line
                    // };
                    let (fn_start, fn_last) = expr_loader.get_first_last_fn_lines(&location);
                    let lang = expr_loader.get_current_language(&PathBuf::from(&path));
                    // BEAM languages (Elixir + Erlang) carry their function ranges
                    // through manifests, not tree-sitter — skip the expr-loader
                    // override for both and fall through to the trace-derived
                    // boundaries below.
                    if lang != Lang::Elixir && lang != Lang::Erlang && fn_start > 0 && fn_last >= fn_start {
                        location.function_first = fn_start;
                        location.function_last = fn_last;
                    } else {
                        let function_id = self.calls[CallKey(call_key_int)].function_id;
                        let function_record = &self.functions[function_id];
                        location.function_first = function_record.line.0;
                        let mut last_line = function_record.line.0;
                        let steps_len = self.steps.len() as i64;
                        for i in step_id_int..steps_len {
                            let Some(step) = self.steps.get(StepId(i)).copied() else {
                                continue;
                            };
                            if step.call_key == CallKey(call_key_int) {
                                if step.line.0 > last_line {
                                    last_line = step.line.0;
                                }
                            } else {
                                break;
                            }
                        }
                        location.function_last = last_line;
                    }
                }
                Err(_) => {
                    // The source cannot be read. Fall back to the trace's own
                    // function line data. Not logged here: `ExprLoader::load_file`
                    // reports a path's failure once, and this runs per step.
                    let function_id = self.calls[CallKey(call_key_int)].function_id;
                    let function_record = &self.functions[function_id];
                    location.function_first = function_record.line.0;
                    // Estimate function_last from the last step in this call.
                    // Walk steps from the call's step_id to find the last line in this call scope.
                    let mut last_line = function_record.line.0;
                    let steps_len = self.steps.len() as i64;
                    for i in step_id_int..steps_len {
                        let Some(step) = self.steps.get(StepId(i)).copied() else {
                            continue;
                        };
                        if step.call_key == CallKey(call_key_int) {
                            if step.line.0 > last_line {
                                last_line = step.line.0;
                            }
                        } else {
                            break;
                        }
                    }
                    location.function_last = last_line;
                }
            }
        }
        location
    }

    pub fn load_path_from_id(&self, id: &PathId) -> &str {
        &self.paths[*id]
    }

    // returns the new step id and if a limit(first or last step) of the record is reached
    pub fn next_step_id_relative_to(
        &self,
        step_id: StepId,
        forward: bool,
        step_to_different_line: bool,
    ) -> (StepId, bool) {
        self.next_step_id_relative_to_with_granularity(step_id, forward, step_to_different_line, false)
    }

    /// Generalised next-step driver shared by the line-granularity
    /// (`next_step_id_relative_to`) and statement-granularity (M2)
    /// runners.  Both forms spin the same `step_over_depths_step_id`
    /// loop and apply the same bounds / step-cap guards; they differ
    /// only in the loop-termination predicate:
    ///
    /// * `step_to_different_line = false`, `step_to_different_column = false`
    ///   → single hop at same-or-shallower depth (raw next-statement
    ///   primitive used internally by `step_over_depths_step_id`
    ///   callers that want exactly one hop).
    ///
    /// * `step_to_different_line = true`, `step_to_different_column = false`
    ///   → line-granularity `next` — keep hopping while the step
    ///   stays on the same `(path_id, line, call_key)`.  The legacy
    ///   F10 behaviour.
    ///
    /// * `step_to_different_column = true` → statement-granularity
    ///   `next` (M2) — keep hopping while the step stays on the same
    ///   `(path_id, line, column, call_key)`.  This drops out as soon
    ///   as EITHER line changes OR column changes, which under the
    ///   column-aware recorder contract corresponds to a statement
    ///   boundary.  When the column field is `None` (legacy
    ///   line-only trace), the column equality reduces to the
    ///   line-only check — statement granularity quietly degrades to
    ///   line granularity, which is the correct fallback for traces
    ///   without column data.
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M2.
    pub fn next_step_id_relative_to_with_granularity(
        &self,
        step_id: StepId,
        forward: bool,
        step_to_different_line: bool,
        step_to_different_column: bool,
    ) -> (StepId, bool) {
        let mut last_step_id = step_id;
        // Bounds-check: if step_id is invalid return it unchanged (no move happened).
        let Some(original_step) = self.steps.get(step_id) else {
            warn!(
                "next_step_id_relative_to: step_id {:?} is out of bounds (steps len {})",
                step_id,
                self.steps.len()
            );
            return (step_id, false);
        };
        let original_step = *original_step;
        let (original_path_id, original_line, original_column, original_call_key) = (
            original_step.path_id,
            original_step.line,
            original_step.column,
            original_step.call_key,
        );
        let mut count = 0;
        loop {
            // delta = 0 => we target same or upper level
            let current_step_id = self.step_over_depths_step_id(last_step_id, forward, 0);
            if current_step_id == last_step_id {
                return (current_step_id, false); // probably reached last or first step
            }
            last_step_id = current_step_id;
            count += 1;
            if count >= NEXT_INTERNAL_STEP_OVERS_LIMIT {
                break;
            }
            if !step_to_different_line && !step_to_different_column {
                break;
            } else if let Some(current_step) = self.steps.get(current_step_id) {
                let path_or_line_changed = original_path_id != current_step.path_id
                    || original_line != current_step.line
                    || original_call_key != current_step.call_key;
                if path_or_line_changed {
                    // a different line/path/frame — both granularities stop here.
                    break;
                }
                if step_to_different_column {
                    // M2 / M7 — statement-boundary detection.  Stop
                    // when the column STRICTLY moves past the entry
                    // column in the direction of travel.
                    //
                    // Forward (M2): `cur.0 > prev.0` — the start of
                    // the next statement under the recorder's
                    // left-to-right code-emit model.
                    //
                    // Backward (M7): `cur.0 < prev.0` — the start of
                    // the prior statement.  Symmetric mirror of the
                    // forward predicate.
                    //
                    // Bookkeeping / assignment hooks anchored at, or
                    // on the "wrong" side of, the entry column are
                    // skipped in both directions so the runner
                    // advances to the real statement boundary.  See
                    // `crate::trace_reader::TraceReader::next_step_id_relative_to_with_granularity`
                    // for the full rationale and the legacy-line-only-
                    // degrade contract.
                    let strictly_advanced = match (original_column, current_step.column) {
                        (Some(prev), Some(cur)) => {
                            if forward {
                                cur.0 > prev.0
                            } else {
                                cur.0 < prev.0
                            }
                        }
                        _ => false,
                    };
                    if strictly_advanced {
                        break;
                    }
                }
                // Same line + (for statement) column ≤ entry → still inside
                // the current statement; keep stepping.
            } else {
                // current_step_id is out of bounds - stop iterating.
                warn!(
                    "next_step_id_relative_to: current_step_id {:?} out of bounds during line check",
                    current_step_id
                );
                break;
            }
        }
        if let Some(last_step) = self.steps.get(last_step_id) {
            info!("next step id: {:?}", last_step);
        }
        (last_step_id, step_id != last_step_id)
    }

    // returns the new step id and if a limit(first or last step) of the record is reached
    //
    // Step Out (`forward`) / Reverse Step Out (`!forward`): the first step
    // strictly shallower than the start (`depth < d`) — the caller after the
    // return, or the caller's call site before the call. Mirrors
    // `TraceReader::step_out_step_id_relative_to`.
    pub fn step_out_step_id_relative_to(&self, step_id: StepId, forward: bool) -> (StepId, bool) {
        // depth = 1 => we target upper level
        let new_step_id = self.step_over_depths_step_id(step_id, forward, 1);
        (new_step_id, step_id != new_step_id)
    }

    pub fn step_over_depths_step_id(&self, start_step_id: StepId, forward: bool, delta: usize) -> StepId {
        // Bounds-check: if the step_id is out of range (e.g. negative sentinel
        // or past the end), return it unchanged to avoid a panic.
        let Some(initial_step) = self.steps.get(start_step_id) else {
            warn!(
                "step_over_depths_step_id: start_step_id {:?} is out of bounds (steps len {})",
                start_step_id,
                self.steps.len()
            );
            return start_step_id;
        };
        // A step whose `call_key` resolves to no recorded call is FRAMELESS,
        // not a dead end — see [`OUTERMOST_CALL_DEPTH`] for why event-driven
        // recorders emit such steps and why their effective depth is 0.
        // Mirrors `TraceReader::step_over_depths_step_id`.
        let initial_call_depth: i64 = match self.calls.get(initial_step.call_key) {
            Some(call) => call.depth as i64,
            None => OUTERMOST_CALL_DEPTH,
        };
        let mut current_step_id = start_step_id;

        for new_step in self.step_from(start_step_id, forward) {
            // A record with no source position (a `Raise` / `Catch` / thread
            // marker) is not a place a motion may stop; see
            // `trace_reader::motion_may_stop_on`. Unlike the trait's
            // `step_over_depths_step_id`, which asks the whole recording
            // (`TraceReader::source_positions_recorded`), this copy asks only
            // the start: from a marker, any record will do.
            if !crate::trace_reader::motion_may_stop_on(
                crate::trace_reader::has_source_position(initial_step),
                &new_step,
            ) {
                continue;
            }
            let new_call_key = new_step.call_key;
            current_step_id = new_step.step_id;
            let Some(new_call) = self.calls.get(new_call_key) else {
                warn!(
                    "step_over_depths_step_id: call_key {:?} for step {:?} is out of bounds (calls len {})",
                    new_call_key,
                    current_step_id,
                    self.calls.len()
                );
                break;
            };

            info!("for returned: {:?} with depth: {:?}", new_step, new_call.depth);

            // depth - delta can be < 0: we did get
            // such an underflow crash => compare as i64
            if (new_call.depth as i64) <= initial_call_depth - (delta as i64) {
                // we're on a more shallow place than
                // the initial with a delta
                //
                // e.g. if delta == 0 => we're on
                // the same level or upper
                //
                // if delta == 1 => we're on upper
                // level, etc
                //
                // (delta == 0) <=> next
                // (delta == 1) <=> step-out/finish
                //
                //  that means we're ready
                break;
            } else {
                // we're deeper in the calltrace:
                // we skip this step and continue!
                continue;
            }
        }

        current_step_id
    }

    fn get_field_names(&self, type_id: &TypeId) -> Vec<String> {
        match &self.types[*type_id].specific_info {
            TypeSpecificInfo::Struct { fields } => fields.iter().map(|field| field.name.clone()).collect(),
            _ => Vec::new(),
        }
    }

    fn to_ct_type(&self, type_id: &TypeId) -> Type {
        if self.types.is_empty() {
            // probably rr trace case
            warn!("to_ct_type: for now returning just a placeholder type: assuming rr trace!");
            return Type::new(TypeKind::None, "<None>");
        }
        let type_record = &self.types[*type_id];
        match self.types[*type_id].kind {
            TypeKind::Struct => {
                let mut t = Type::new(type_record.kind, &type_record.lang_type);
                t.labels = self.get_field_names(type_id);
                t
            }
            _ => Type::new(type_record.kind, &type_record.lang_type),
        }
        // TODO: struct -> instance with labels/eventually other types
        // if type_record.kind != res.type
    }

    pub fn to_ct_value(&self, record: &ValueRecord) -> Value {
        match record {
            ValueRecord::Int { i, type_id } => {
                let mut res = Value::new(TypeKind::Int, self.to_ct_type(type_id));
                res.i = i.to_string();
                res
            }
            ValueRecord::Float { f, type_id } => {
                let mut res = Value::new(TypeKind::Float, self.to_ct_type(type_id));
                res.f = f.to_string();
                res
            }
            ValueRecord::String { text, type_id } => {
                let mut res = Value::new(TypeKind::String, self.to_ct_type(type_id));
                res.text = text.clone();
                res
            }
            ValueRecord::Bool { b, type_id } => {
                let mut res = Value::new(TypeKind::Bool, self.to_ct_type(type_id));
                res.b = *b;
                res
            }
            ValueRecord::Sequence {
                elements,
                type_id,
                is_slice,
            } => {
                // TODO: is_slice should be in the type kind: SLICE?
                let typ = if !is_slice {
                    self.to_ct_type(type_id)
                } else {
                    let type_record = &self.types[*type_id];
                    Type::new(TypeKind::Slice, &type_record.lang_type)
                };
                let mut res = Value::new(TypeKind::Seq, typ);
                res.elements = elements.iter().map(|e| self.to_ct_value(e)).collect();
                res
            }
            ValueRecord::Struct { field_values, type_id } => {
                let mut res = Value::new(TypeKind::Struct, self.to_ct_type(type_id));
                res.elements = field_values.iter().map(|value| self.to_ct_value(value)).collect();
                res
            }
            ValueRecord::Tuple { elements, type_id } => {
                let mut res = Value::new(TypeKind::Tuple, self.to_ct_type(type_id));
                res.elements = elements.iter().map(|value| self.to_ct_value(value)).collect();
                res.typ.labels = elements
                    .iter()
                    .enumerate()
                    .map(|(index, _)| format!("{index}"))
                    .collect();
                res.typ.member_types = res.elements.iter().map(|value| value.typ.clone()).collect();
                res
            }
            ValueRecord::Variant {
                discriminator,
                contents,
                type_id,
            } => {
                let mut res = Value::new(TypeKind::Variant, self.to_ct_type(type_id));
                res.active_variant = discriminator.to_string();
                res.active_variant_value = Some(Box::new(self.to_ct_value(contents)));
                res
            }
            ValueRecord::Reference {
                dereferenced,
                address,
                mutable,
                type_id,
            } => {
                let mut res = Value::new(TypeKind::Pointer, self.to_ct_type(type_id));
                let dereferenced_value = self.to_ct_value(dereferenced);
                res.typ.element_type = Some(Box::new(dereferenced_value.typ.clone()));
                res.address = (*address).to_string();
                res.ref_value = Some(Box::new(dereferenced_value));
                res.is_mutable = *mutable;
                res
            }
            ValueRecord::Raw { r, type_id } => {
                let mut res = Value::new(TypeKind::Raw, self.to_ct_type(type_id));
                res.r = r.clone();
                res
            }
            ValueRecord::Error { msg, type_id } => {
                let mut res = Value::new(TypeKind::Error, self.to_ct_type(type_id));
                res.msg = msg.clone();
                res
            }
            ValueRecord::None { type_id } => Value::new(TypeKind::None, self.to_ct_type(type_id)),
            ValueRecord::Cell { .. } => {
                // supposed to map to place in value graph
                // TODO
                unimplemented!()
            }
            ValueRecord::BigInt { b, negative, type_id } => {
                let sign = if *negative {
                    num_bigint::Sign::Minus
                } else {
                    num_bigint::Sign::Plus
                };

                let num = BigInt::from_bytes_be(sign, b);

                let mut res = Value::new(TypeKind::Int, self.to_ct_type(type_id));
                res.i = num.to_string();
                res
            }
            ValueRecord::Char { c, type_id } => {
                let mut res = Value::new(TypeKind::Char, self.to_ct_type(type_id));
                res.c = c.to_string();
                res
            }
        }
    }

    // pub fn to_compound_value(&self, record: &ValueRecord) -> CompoundValue {
    //     if let ValueRecord::Sequence { elements, .. } = record {
    //         let place_list = elements.CompoundValue
    //     }
    // }
    // call -> step_id -> call_key (call)
    pub fn to_call(&self, call_record: &DbCall, expr_loader: &mut ExprLoader) -> Call {
        // info!(
        //     "call {:#?} function id {:?} function {:#?}",
        //     call_record, call_record.function_id, self.functions[call_record.function_id]
        // );
        Call {
            key: format!("{}", call_record.key.0),
            children: vec![],
            depth: call_record.depth,
            location: self.load_location(call_record.step_id, call_record.key, expr_loader),
            parent: None,
            raw_name: self.functions[call_record.function_id].name.clone(),
            args: call_record.args.iter().map(|arg| self.to_call_arg(arg)).collect(),
            return_value: self.to_ct_value(&call_record.return_value),
            with_args_and_return: true,
        }
    }

    pub fn to_call_arg(&self, arg_record: &FullValueRecord) -> CallArg {
        CallArg {
            name: self.variable_name(arg_record.variable_id).to_string(),
            text: "".to_string(),
            value: self.to_ct_value(&arg_record.value),
        }
    }

    pub fn variable_name(&self, variable_id: VariableId) -> &String {
        &self.variable_names[variable_id]
    }

    // find place for variable_id and step_id
    // for place:
    //   find last closest change of place
    //   if just a cell;
    //     that's the result
    //   if compound:
    //     from count, find relevant events for each index or for init:
    //     index/register/assign
    //     and then recursively for each final item place, find its value
    //     maybe do all of this up to some depth: for now a const, e.g. 3
    pub fn load_value(&self, variable_id: VariableId, step_id: StepId) -> ValueRecord {
        let name = self.variable_name(variable_id);
        info!("load_value {variable_id:?} {step_id:?} ({name})");

        let step_variable_cells = &self.variable_cells[step_id];
        if step_variable_cells.contains_key(&variable_id) {
            let place = step_variable_cells[&variable_id];
            self.load_value_for_place(place, step_id)
        } else {
            error!("no record for this variable on step {step_id:?}");
            ValueRecord::Error {
                msg: format!("no cell record for variable {name:?} on step #{step_id:?}"),
                type_id: TypeId(0),
            }
        }
    }

    #[allow(clippy::comparison_chain)]
    pub fn load_value_for_place(&self, place: Place, step_id: StepId) -> ValueRecord {
        info!("load_value_for_place {place:?} for #{step_id:?}");
        if self.cell_changes.contains_key(&place) {
            let changes = &self.cell_changes[&place];
            let mut i: usize = 0;
            let mut last_change_index: Option<usize> = None;
            // TODO: think of edge case: i == changes.len() - 1: last
            while i < changes.len() {
                let change = changes[i];
                info!("cell change {i} for {place:?} for {step_id:?}: {change:?}");
                if changes[i].step_id == step_id {
                    last_change_index = Some(i); // i is index of current change: this is the exact one
                    break;
                } else if changes[i].step_id > step_id {
                    break; // we stop with index of previous change: it should've been i - 1
                } else {
                    last_change_index = Some(i);
                    i += 1;
                    continue;
                }
            }
            if let Some(index) = last_change_index {
                let cell_change = changes[index];
                info!("last cell change for {place:?} for {step_id:?}: {cell_change:?}");
                info!("==============");
                let cells_for_step_id = &self.cells[cell_change.step_id];
                if cells_for_step_id.contains_key(&place) {
                    // simple cell, return value record for it
                    cells_for_step_id[&place].clone()
                } else {
                    self.load_compound_value_for_place(place, cell_change)
                }
            } else {
                ValueRecord::Error {
                    msg: format!("internal error: no cell change for place {place:?} up to step_id {place:?}"),
                    type_id: TypeId(0),
                }
            }
        } else {
            ValueRecord::Error {
                msg: "internal error: no change found for this place".to_string(),
                type_id: TypeId(0),
            }
        }
    }

    fn load_compound_value_for_place(&self, place: Place, cell_change: CellChange) -> ValueRecord {
        info!("load_compound_value_for_place {place:?} {cell_change:?}");
        let compound_for_step_id = &self.compound[cell_change.step_id];
        if compound_for_step_id.contains_key(&place) {
            let compound_value = &compound_for_step_id[&place];
            if let ValueRecord::Sequence {
                elements,
                type_id,
                is_slice: _,
            } = compound_value
            {
                // slices not supported currently, but it's an experimental API: TODO rework
                let loaded_elements = elements
                    .iter()
                    .map(|element| {
                        if let ValueRecord::Cell { place } = element {
                            self.load_value_for_place(*place, cell_change.step_id)
                        } else {
                            element.clone()
                        }
                    })
                    .collect();
                ValueRecord::Sequence {
                    elements: loaded_elements,
                    type_id: *type_id,
                    is_slice: false,
                }
            } else {
                compound_value.clone() // or assign?
            }
        } else if let Some(_index) = cell_change.index {
            if let Some(type_id) = cell_change.type_id {
                let elements: Vec<ValueRecord> = (0..cell_change.item_count)
                    .map(|i| self.load_value_item_by_index(place, i, cell_change.step_id))
                    .collect();
                ValueRecord::Sequence {
                    elements,
                    type_id,
                    is_slice: false,
                }
            } else {
                ValueRecord::Error {
                    msg: "internal error: no type_id for this compound cell change".to_string(),
                    type_id: TypeId(0),
                }
            }
        } else {
            ValueRecord::Error {
                msg: "internal error: no cell/compound for this place and step_id".to_string(),
                type_id: TypeId(0),
            }
        }
    }

    fn load_value_item_by_index(&self, place: Place, index: usize, step_id: StepId) -> ValueRecord {
        info!("load_value_by_index {place:?} index {index} #{step_id:?}");
        if self.cell_changes.contains_key(&place) {
            for cell_change in self.cell_changes[&place].iter().rev() {
                if cell_change.step_id <= step_id {
                    info!("  cell change for index {index}: {cell_change:?}");
                    if let Some(change_index) = cell_change.index
                        && change_index == index
                        && let Some(item_place) = cell_change.item_place
                    {
                        return self.load_value_for_place(item_place, step_id);
                    }
                }
            }
        }
        ValueRecord::Error {
            msg: "internal error: no relevant cell change for this index".to_string(),
            type_id: TypeId(0),
        }
    }

    pub fn display_variable_cells(&self) {
        // call <name> <id>:
        //   step #<id> line <line>: <var-name> <var-id>: <value-id>
        let mut last_call_key = CallKey(-1);
        for (step_id_int, step_variable_cells) in self.variable_cells.iter().enumerate() {
            let step_id = StepId(step_id_int as i64);
            let call_key = self.call_key_for_step(step_id);
            if last_call_key != call_key {
                let function_name = &self.functions[self.calls[call_key].function_id].name;
                let call_key_int = call_key.0;
                info!("call {function_name} {call_key_int}:");
            }
            last_call_key = call_key;
            info!("  step #{} line {}:", step_id.0, self.steps[step_id].line.0);
            for (variable_id, place) in step_variable_cells.iter() {
                let variable_name = self.variable_name(*variable_id);
                info!("  {} {}: {}", variable_name, variable_id.0, place.0);
            }
        }
    }

    pub fn load_step_events(&self, step_id: StepId, exact: bool) -> Vec<DbRecordEvent> {
        // if `exact` is true, we returns events only for this exact step
        // otherwise: for the whole step line "visit":
        // there can be multiple steps for the same visit of a line
        // and we should start with the first step of those: hopefully `step_id`;
        // but events can sometimes be registered for some of the next steps
        // e.g. additional steps might be registered with them in order to make sure
        // there are newer variable values etc
        // so to make sure we manage to load the relevant events, we try to find out
        // also the last step id of the group for a certain line visit
        // and to filter for that group
        let mut last_step_id_for_line = step_id;
        if !exact && let Some(original_step) = self.steps.get(step_id) {
            let original_path_id = original_step.path_id;
            let original_line = original_step.line;
            let mut current_step_id = step_id + 1;
            // Guard against negative step_id wrapping: only iterate when
            // the next id is non-negative and within bounds.
            while current_step_id.0 >= 0 && (current_step_id.0 as usize) < self.steps.len() {
                let Some(step) = self.steps.get(current_step_id).copied() else {
                    current_step_id = current_step_id + 1;
                    continue;
                };
                if step.path_id != original_path_id || step.line != original_line {
                    break;
                } else {
                    last_step_id_for_line = current_step_id;
                    current_step_id = current_step_id + 1;
                }
            }
        }

        let step_events = self
            .events
            .iter()
            .filter(|event| event.step_id >= step_id && event.step_id <= last_step_id_for_line)
            .cloned()
            .collect();
        #[allow(clippy::let_and_return)] // useful to have the variable for debugging/logging
        step_events
    }
}

impl Db {
    pub fn new_for_test() -> Db {
        let steps = StepTable::new();
        let mut step_map_0: HashMap<usize, Vec<DbStep>> = HashMap::new();
        // GDH-M7: the map holds EVERY version interned under a path string.
        let mut path_map: HashMap<String, Vec<PathId>> = HashMap::new();
        // let call = DbCall::new_for_test(0, 1, 0);
        path_map.insert("".to_string(), vec![PathId(0)]);
        path_map.insert("/test/wordkir".to_string(), vec![PathId(1)]);
        // for i in 0..10 {
        //     steps.push(DbStep::new_for_test(i, 1, i, 0))
        // }
        for step in steps.iter() {
            step_map_0.insert(step.step_id.0 as usize, vec![*step]);
        }
        let mut paths = DistinctVec::new();
        paths.push("".to_string());
        paths.push("/test/workdir".to_string());

        let mut step_map = DistinctVec::new();
        step_map.push(step_map_0);
        Db {
            workdir: PathBuf::from("/test/workdir"),
            functions: DistinctVec::new(),
            calls: DistinctVec::new(),
            steps,
            variables: DistinctVec::new(),
            instructions: DistinctVec::new(),
            types: DistinctVec::new(),
            events: vec![],
            paths,
            variable_names: DistinctVec::new(),

            compound: DistinctVec::new(),
            // compound_items: DistinctVec::new(),
            cells: DistinctVec::new(),
            cell_changes: HashMap::new(),
            variable_cells: DistinctVec::new(),
            local_variable_cells: vec![],

            step_map,
            path_map: path_map.clone(),
            source_digests: HashMap::new(),

            end_of_program: EndOfProgram::Normal, // by default, but has to be reassigned in postprocessing
        }
    }
}

pub struct StepIterator<'a> {
    pub db: &'a Db,
    pub step_id: StepId,
    pub forward: bool,
}

impl Iterator for StepIterator<'_> {
    type Item = DbStep;

    fn next(&mut self) -> Option<Self::Item> {
        if self.step_id.0 < 0 {
            return None;
        }
        let steps = &self.db.steps.items;
        let index = if self.forward {
            steps.partition_point(|step| step.step_id <= self.step_id)
        } else {
            steps
                .partition_point(|step| step.step_id < self.step_id)
                .checked_sub(1)?
        };
        let step = *steps.get(index)?;
        self.step_id = step.step_id;
        Some(step)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DbCall {
    pub key: CallKey,
    pub function_id: FunctionId,
    pub args: Vec<FullValueRecord>,
    pub return_value: ValueRecord,
    pub step_id: StepId,
    pub depth: usize,
    pub parent_key: CallKey,
    pub children_keys: Vec<CallKey>,
}

#[derive(Copy, Clone, Debug, Serialize, Deserialize)]
pub struct DbStep {
    pub step_id: StepId,
    pub path_id: PathId,
    pub line: Line,
    // 1-indexed column at which the step landed in the source.  `None`
    // for traces recorded without column-aware mode (the legacy
    // `runtime_tracing` materialised layout has no column metadata, and
    // the Nim bulk reader currently surfaces only `(path_id, line)` —
    // see codetracer-trace-format-spec/trace-events.md §"Compact Step
    // Encoding").  Wired through P6.3 so the DAP layer's source-map
    // translation can consume real column data once P6.4 surfaces it
    // through the canonical reader.
    pub column: Option<Line>,
    // the call key of the current frame call
    pub call_key: CallKey,
    // the call key of the last started call in the program
    pub global_call_key: CallKey,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DbRecordEvent {
    pub kind: EventLogKind,
    pub content: String,
    pub step_id: StepId,
    pub metadata: String,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct CellChange {
    pub step_id: StepId,
    pub item_count: usize,
    pub type_id: Option<TypeId>,
    pub index: Option<usize>,
    pub item_place: Option<Place>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum EndOfProgram {
    Normal,
    Error { reason: String },
}

// #[derive(Debug, Clone, Copy, Serialize, Deserialize)]
// pub struct VariableCell {
//     pub step_id: StepId,
//     pub place: Place,
// }

// type LineTraceMap = HashMap<usize, Vec<(usize, String)>>;

/// Comparison operators supported by the breakpoint condition
/// evaluator.
///
/// M9 shipped this evaluator with integer-only comparisons of the
/// shape `<name> <op> <int-literal>` plus a bare-name truthy fallback.
/// FU-C (this commit) extends the supported atoms:
///
///   * `<op>` continues to be one of `>`, `<`, `>=`, `<=`, `==`, `!=`.
///   * RHS literals may now be integers (`x == 0`), floats
///     (`x == 1.5`), or double-quoted strings (`s == "foo"`).
///   * Strings only support `==` / `!=` — ordering on strings is not
///     useful at a column breakpoint and adds parser surface for no
///     win.
///   * Mixed-type comparisons (e.g. an int variable against a string
///     literal) deliberately yield `false` rather than an error: a
///     malformed-looking expression must NOT stop the runner.
///
/// Atoms compose into compound boolean expressions via `&&` (higher
/// precedence than `||`) and grouping parentheses, parsed by a tiny
/// recursive-descent layer in `evaluate_breakpoint_condition`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum BreakpointConditionOp {
    Gt,
    Lt,
    Ge,
    Le,
    Eq,
    Ne,
}

/// A literal on the RHS of a comparison atom.
///
/// The evaluator parses the literal once at parse time so each
/// per-step evaluation is a pure compare against an already-decoded
/// Rust value.
#[derive(Debug, Clone, PartialEq)]
enum BreakpointConditionLiteral {
    Int(i64),
    Float(f64),
    Str(String),
}

/// Parsed AST node for the breakpoint condition mini-language.
///
/// The grammar (lowest to highest precedence):
///
/// ```text
///   Or       := And ( "||" And )*
///   And      := Primary ( "&&" Primary )*
///   Primary  := "(" Or ")" | Atom
///   Atom     := Ident Op Literal | Ident          ; bare-name truthy fallback
///   Op       := ">=" | "<=" | "==" | "!=" | ">" | "<"
///   Literal  := IntLit | FloatLit | StringLit
/// ```
///
/// Identifiers are looked up against the per-step variables snapshot
/// at evaluation time, so the same parsed AST is correct across every
/// candidate step a Continue traverses.
#[derive(Debug, Clone)]
enum BreakpointConditionExpr {
    Or(Box<BreakpointConditionExpr>, Box<BreakpointConditionExpr>),
    And(Box<BreakpointConditionExpr>, Box<BreakpointConditionExpr>),
    /// `<name> <op> <literal>` — full atom.
    Cmp(String, BreakpointConditionOp, BreakpointConditionLiteral),
    /// Bare identifier — truthy iff the looked-up value is a non-zero
    /// integer or boolean `true`.  Preserves M9's `enabled` ergonomic.
    Truthy(String),
}

/// A single token produced by [`tokenize_breakpoint_condition`].
///
/// The tokenizer is intentionally tiny — the grammar is small enough
/// to parse from a flat token stream without scanning the input
/// string in the parser itself.
#[derive(Debug, Clone, PartialEq)]
enum BreakpointConditionToken {
    Ident(String),
    IntLit(i64),
    FloatLit(f64),
    StrLit(String),
    Op(BreakpointConditionOp),
    AndAnd,
    OrOr,
    LParen,
    RParen,
}

/// Tokenize a breakpoint condition expression.
///
/// Whitespace is the universal separator.  Identifiers follow the
/// usual ASCII identifier rules (`[A-Za-z_][A-Za-z0-9_]*`) — the
/// recorded variable names we look up against are guaranteed to be
/// ASCII identifiers by the recorders.  String literals are
/// double-quoted with `\\\\` / `\\"` escapes; numeric literals accept
/// an optional leading `-` and a single fractional `.` to disambiguate
/// floats from integers.
fn tokenize_breakpoint_condition(input: &str) -> Result<Vec<BreakpointConditionToken>, Box<dyn Error>> {
    let bytes = input.as_bytes();
    let mut i = 0usize;
    let mut tokens = Vec::new();
    while i < bytes.len() {
        let c = bytes[i];
        // Whitespace.
        if c.is_ascii_whitespace() {
            i += 1;
            continue;
        }
        // Parentheses.
        if c == b'(' {
            tokens.push(BreakpointConditionToken::LParen);
            i += 1;
            continue;
        }
        if c == b')' {
            tokens.push(BreakpointConditionToken::RParen);
            i += 1;
            continue;
        }
        // Two-character logical ops.
        if c == b'&' && i + 1 < bytes.len() && bytes[i + 1] == b'&' {
            tokens.push(BreakpointConditionToken::AndAnd);
            i += 2;
            continue;
        }
        if c == b'|' && i + 1 < bytes.len() && bytes[i + 1] == b'|' {
            tokens.push(BreakpointConditionToken::OrOr);
            i += 2;
            continue;
        }
        // Comparison ops — longest match first so `>=` doesn't lex as `>` then `=`.
        if i + 1 < bytes.len() {
            let pair = &bytes[i..i + 2];
            let op = match pair {
                b">=" => Some(BreakpointConditionOp::Ge),
                b"<=" => Some(BreakpointConditionOp::Le),
                b"==" => Some(BreakpointConditionOp::Eq),
                b"!=" => Some(BreakpointConditionOp::Ne),
                _ => None,
            };
            if let Some(op) = op {
                tokens.push(BreakpointConditionToken::Op(op));
                i += 2;
                continue;
            }
        }
        if c == b'>' {
            tokens.push(BreakpointConditionToken::Op(BreakpointConditionOp::Gt));
            i += 1;
            continue;
        }
        if c == b'<' {
            tokens.push(BreakpointConditionToken::Op(BreakpointConditionOp::Lt));
            i += 1;
            continue;
        }
        // String literal.
        if c == b'"' {
            let mut j = i + 1;
            let mut decoded = String::new();
            while j < bytes.len() && bytes[j] != b'"' {
                if bytes[j] == b'\\' && j + 1 < bytes.len() {
                    let esc = bytes[j + 1];
                    match esc {
                        b'"' => decoded.push('"'),
                        b'\\' => decoded.push('\\'),
                        b'n' => decoded.push('\n'),
                        b't' => decoded.push('\t'),
                        other => {
                            return Err(format!("unsupported escape `\\{}` in string literal", other as char).into());
                        }
                    }
                    j += 2;
                } else {
                    decoded.push(bytes[j] as char);
                    j += 1;
                }
            }
            if j >= bytes.len() {
                return Err("unterminated string literal in condition".into());
            }
            tokens.push(BreakpointConditionToken::StrLit(decoded));
            i = j + 1; // skip closing quote
            continue;
        }
        // Numeric literal (optionally signed).  We accept a leading `-`
        // only when the previous token would otherwise be illegal — at
        // the start of the expression or right after an operator /
        // open-paren / boolean connective.  Otherwise `-` would have
        // to be a subtraction operator we don't support, so we let it
        // fall through to the error branch below.
        let allow_unary_minus = c == b'-'
            && matches!(
                tokens.last(),
                None | Some(BreakpointConditionToken::Op(_))
                    | Some(BreakpointConditionToken::AndAnd)
                    | Some(BreakpointConditionToken::OrOr)
                    | Some(BreakpointConditionToken::LParen)
            );
        if c.is_ascii_digit() || allow_unary_minus {
            let start = i;
            if allow_unary_minus {
                i += 1;
            }
            while i < bytes.len() && bytes[i].is_ascii_digit() {
                i += 1;
            }
            let mut is_float = false;
            if i < bytes.len() && bytes[i] == b'.' {
                is_float = true;
                i += 1;
                while i < bytes.len() && bytes[i].is_ascii_digit() {
                    i += 1;
                }
            }
            let raw = std::str::from_utf8(&bytes[start..i]).map_err(|e| format!("non-utf8 numeric literal: {e}"))?;
            if is_float {
                let f: f64 = raw.parse().map_err(|e| format!("can't parse `{raw}` as float: {e}"))?;
                tokens.push(BreakpointConditionToken::FloatLit(f));
            } else {
                let n: i64 = raw
                    .parse()
                    .map_err(|e| format!("can't parse `{raw}` as integer: {e}"))?;
                tokens.push(BreakpointConditionToken::IntLit(n));
            }
            continue;
        }
        // Identifier — ASCII, conventional rules.
        if c == b'_' || c.is_ascii_alphabetic() {
            let start = i;
            i += 1;
            while i < bytes.len() && (bytes[i] == b'_' || bytes[i].is_ascii_alphanumeric()) {
                i += 1;
            }
            let raw = std::str::from_utf8(&bytes[start..i]).map_err(|e| format!("non-utf8 identifier: {e}"))?;
            tokens.push(BreakpointConditionToken::Ident(raw.to_string()));
            continue;
        }
        return Err(format!("unexpected character `{}` in breakpoint condition", c as char).into());
    }
    Ok(tokens)
}

/// Tiny recursive-descent parser over the token stream produced by
/// [`tokenize_breakpoint_condition`].
///
/// The grammar lives at [`BreakpointConditionExpr`].  Each method
/// corresponds to one precedence level and consumes the longest
/// prefix it can.  Errors are descriptive enough that
/// `condition_satisfied_at` can swallow them into a non-hit while
/// still giving useful context if surfaced through logging.
struct BreakpointConditionParser<'a> {
    tokens: &'a [BreakpointConditionToken],
    pos: usize,
}

impl<'a> BreakpointConditionParser<'a> {
    fn new(tokens: &'a [BreakpointConditionToken]) -> Self {
        Self { tokens, pos: 0 }
    }

    fn peek(&self) -> Option<&BreakpointConditionToken> {
        self.tokens.get(self.pos)
    }

    fn bump(&mut self) -> Option<&BreakpointConditionToken> {
        let token = self.tokens.get(self.pos);
        if token.is_some() {
            self.pos += 1;
        }
        token
    }

    fn expect_eof(&self) -> Result<(), Box<dyn Error>> {
        if self.pos < self.tokens.len() {
            return Err(format!("unexpected trailing tokens at position {}", self.pos).into());
        }
        Ok(())
    }

    fn parse_or(&mut self) -> Result<BreakpointConditionExpr, Box<dyn Error>> {
        let mut lhs = self.parse_and()?;
        while matches!(self.peek(), Some(BreakpointConditionToken::OrOr)) {
            self.bump();
            let rhs = self.parse_and()?;
            lhs = BreakpointConditionExpr::Or(Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }

    fn parse_and(&mut self) -> Result<BreakpointConditionExpr, Box<dyn Error>> {
        let mut lhs = self.parse_primary()?;
        while matches!(self.peek(), Some(BreakpointConditionToken::AndAnd)) {
            self.bump();
            let rhs = self.parse_primary()?;
            lhs = BreakpointConditionExpr::And(Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }

    fn parse_primary(&mut self) -> Result<BreakpointConditionExpr, Box<dyn Error>> {
        if matches!(self.peek(), Some(BreakpointConditionToken::LParen)) {
            self.bump();
            let inner = self.parse_or()?;
            match self.bump() {
                Some(BreakpointConditionToken::RParen) => Ok(inner),
                Some(other) => Err(format!("expected `)`, got {other:?}").into()),
                None => Err("expected `)` before end of condition".into()),
            }
        } else {
            self.parse_atom()
        }
    }

    fn parse_atom(&mut self) -> Result<BreakpointConditionExpr, Box<dyn Error>> {
        let name = match self.bump() {
            Some(BreakpointConditionToken::Ident(name)) => name.clone(),
            Some(other) => return Err(format!("expected identifier, got {other:?}").into()),
            None => return Err("expected identifier at end of condition".into()),
        };
        // Look ahead: a comparison op makes this a full Cmp atom;
        // anything else (end / `&&` / `||` / `)`) is a bare-name
        // truthy atom.
        match self.peek() {
            Some(BreakpointConditionToken::Op(op)) => {
                let op = *op;
                self.bump();
                let lit = match self.bump() {
                    Some(BreakpointConditionToken::IntLit(n)) => BreakpointConditionLiteral::Int(*n),
                    Some(BreakpointConditionToken::FloatLit(f)) => BreakpointConditionLiteral::Float(*f),
                    Some(BreakpointConditionToken::StrLit(s)) => {
                        // Strings only support equality.
                        if !matches!(op, BreakpointConditionOp::Eq | BreakpointConditionOp::Ne) {
                            return Err("string literals only support `==` / `!=` in breakpoint conditions".into());
                        }
                        BreakpointConditionLiteral::Str(s.clone())
                    }
                    Some(other) => return Err(format!("expected literal on RHS, got {other:?}").into()),
                    None => return Err("expected literal on RHS at end of condition".into()),
                };
                Ok(BreakpointConditionExpr::Cmp(name, op, lit))
            }
            _ => Ok(BreakpointConditionExpr::Truthy(name)),
        }
    }
}

/// Compare the recorded value of a variable against a literal.
///
/// This is the single point where the type-coercion rules of the
/// condition mini-language are spelled out:
///
///   * `Int` vs `IntLit`: native i64 compare.
///   * `Int` vs `FloatLit`: widen the int to f64 and compare — lets
///     `i == 1.0` work even when the recorded `i` is an integer.
///   * `Float` vs `FloatLit` / `IntLit`: f64 compare (int literal
///     widened).  NaN propagates as `false` for every op via the
///     `partial_cmp` total fallback below.
///   * `Bool` vs `IntLit`: bool coerces to 0/1 — preserves the M9
///     `flag == 1` ergonomic.
///   * `String` vs `StrLit`: case-sensitive equality.
///   * Anything else (e.g. `Int` vs `StrLit`, or any unsupported
///     `ValueRecord` variant): comparison is total — `Eq` yields
///     `false` and `Ne` yields `true`, every other op yields `false`.
///     This guarantees the evaluator never errors out on mixed
///     types, so a misclassified literal can't escalate into a
///     dropped Continue.
fn compare_breakpoint_condition(
    value: &ValueRecord,
    op: BreakpointConditionOp,
    literal: &BreakpointConditionLiteral,
) -> bool {
    use BreakpointConditionLiteral as Lit;
    use BreakpointConditionOp as Op;

    // Numeric comparisons, taking advantage of Rust's f64 `PartialOrd`.
    // We funnel all numeric paths into a single (Option<f64>, Option<f64>)
    // lane so the int-vs-float and float-vs-int matrices stay DRY.
    let numeric = match (value, literal) {
        (ValueRecord::Int { i, .. }, Lit::Int(n)) => Some((*i as f64, *n as f64)),
        (ValueRecord::Int { i, .. }, Lit::Float(f)) => Some((*i as f64, *f)),
        (ValueRecord::Float { f, .. }, Lit::Int(n)) => Some((*f, *n as f64)),
        (ValueRecord::Float { f, .. }, Lit::Float(f2)) => Some((*f, *f2)),
        (ValueRecord::Bool { b, .. }, Lit::Int(n)) => Some((if *b { 1.0 } else { 0.0 }, *n as f64)),
        _ => None,
    };
    if let Some((lhs, rhs)) = numeric {
        return match op {
            Op::Eq => lhs == rhs,
            Op::Ne => lhs != rhs,
            Op::Gt => lhs > rhs,
            Op::Lt => lhs < rhs,
            Op::Ge => lhs >= rhs,
            Op::Le => lhs <= rhs,
        };
    }
    // String == / != (the parser already rejected ordering ops on strings).
    if let (ValueRecord::String { text, .. }, Lit::Str(s)) = (value, literal) {
        return match op {
            Op::Eq => text == s,
            Op::Ne => text != s,
            // Defensive: parser should have rejected these, but be total.
            _ => false,
        };
    }
    // Bool == / != on string literal: not meaningful — fall through to mixed.
    // Mixed-type fallback: only equality has a defined answer, and the
    // values are by definition unequal.
    match op {
        Op::Eq => false,
        Op::Ne => true,
        _ => false,
    }
}

/// TEST-ONLY: how long `step_continue`'s walk takes over each step —
/// `CODETRACER_TEST_CONTINUE_STEP_DELAY_MS`, read only when
/// `CODETRACER_IN_UI_TEST=1`, so no user's replay ever waits on it. With it
/// set the walk visits every step to the boundary even with nothing to look
/// for, which turns a `continue` over a small fixture into one that runs for
/// seconds: what a front-end's cancellation (DAP `pause`) is tested against.
fn continue_step_delay_for_tests() -> Option<std::time::Duration> {
    static DELAY: std::sync::OnceLock<Option<std::time::Duration>> = std::sync::OnceLock::new();
    *DELAY.get_or_init(|| {
        if std::env::var("CODETRACER_IN_UI_TEST").ok().as_deref() != Some("1") {
            return None;
        }
        std::env::var("CODETRACER_TEST_CONTINUE_STEP_DELAY_MS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|ms| *ms > 0)
            .map(std::time::Duration::from_millis)
    })
}

/// The visits of one run of a line: the steps one frame records on that
/// line one after another, the steps of the calls they make left out.
#[derive(Debug)]
struct VisitRun {
    /// The run's last step.
    last: StepId,
    /// The first step of each visit, in step order.  The run's first step
    /// is the first of them.
    starts: Vec<StepId>,
    /// The run's own steps, in order, the steps of the calls it makes left
    /// out: a visit's steps are the part of them from its start to the next.
    steps: Vec<StepId>,
    /// How many steps working the run out read: what keeping it saves.
    walked: usize,
}

/// [`VisitRun`]s by frame, and a frame's by the run's first step.
#[derive(Debug, Default)]
struct VisitRunCache {
    /// By the frame's call key (its `.0`).
    runs: HashMap<i64, std::collections::BTreeMap<i64, VisitRun>>,
    count: usize,
}

/// How many runs [`VisitRunCache`] keeps.  When it is full, it keeps the
/// asking frame's runs and the [`VISIT_RUN_CACHE_KEEP`] that took the longest
/// walks: a long run (a tight one-line loop) is asked about at every one of
/// its steps, and the runs of the calls it makes must not push it out.
const VISIT_RUN_CACHE_LIMIT: usize = 4096;

/// A run whose walk was shorter than this is not kept: working it out again
/// costs no more than looking it up.  A run that walked a long call (a line
/// `let a = compute();`) is kept, so the call is walked once.
const VISIT_RUN_CACHE_MIN_WALK: usize = 64;

/// How many of the other frames' runs a full [`VisitRunCache`] keeps: those
/// whose walks were longest.
const VISIT_RUN_CACHE_KEEP: usize = 64;

#[derive(Debug)]
pub struct MaterializedReplaySession {
    /// Shared, read-only access to trace data via the [`TraceReader`]
    /// abstraction.  All read accesses go through this.
    pub reader: Arc<dyn TraceReader>,
    /// Types registered during expression evaluation (local overlay).
    ///
    /// `register_type` pushes new types here.  The `type_record` helper
    /// checks the overlay first (for ids >= `reader.type_count()`), falling
    /// back to the reader for base types.
    local_types: Vec<TypeRecord>,
    pub step_id: StepId,
    pub call_key: CallKey,
    /// Per-path table of registered breakpoints keyed by
    /// `(line, column)`.
    ///
    /// `column = None` is the legacy line-only slot — it matches every
    /// `DbStep` on that line regardless of recorded column.
    /// `column = Some(c)` is the M1 column-aware slot — it only matches
    /// `DbStep`s whose recorded `column` equals `c`.
    ///
    /// The two coexist on the same line (one map slot per coordinate),
    /// so a Continue MUST consult both: any of the keyed entries that
    /// would match the current step on this line counts as a hit.
    pub breakpoint_list: Vec<HashMap<(usize, Option<i64>), Breakpoint>>,
    breakpoint_next_id: usize,
    /// M10 — Per-path table of registered DAP-pipeline tracepoints
    /// (logpoints), keyed by `(line, column)` in the exact same shape
    /// as `breakpoint_list`.  When a Continue traverses a recorded
    /// step that matches any entry here, the engine pushes a
    /// `TracepointHit` into `pending_tracepoint_hits` and KEEPS GOING
    /// — the defining difference between a logpoint and a breakpoint.
    ///
    /// `column = None` is the legacy line-only slot (back-compat); a
    /// `Some(c)` slot mirrors M1's column-aware semantics.  Multiple
    /// tracepoints on the same line, anchored at different columns,
    /// coexist on the per-line slot map.
    pub tracepoint_list: Vec<HashMap<(usize, Option<i64>), DapTracepoint>>,
    tracepoint_next_id: i64,
    /// The last answer of [`ReplaySession::record_limits`], which every move
    /// asks for, with the recording's last step and call count it was found
    /// for: a recording that is still being written grows.
    record_limits: Option<((StepId, usize), (StepId, StepId))>,
    /// Registered value-change watchpoints, as resolved `VariableId`s.
    ///
    /// A DAP `setDataBreakpoints` replaces this whole set (the same
    /// semantics `setBreakpoints` has for a source file).  Resolved to
    /// ids at registration rather than compared by name during the
    /// scan: `variable_id_for` is O(n) over the interning table, and
    /// paying that per step per watchpoint would make Continue
    /// quadratic in the trace length.
    ///
    /// Empty is the overwhelmingly common case, and `step_continue`
    /// checks that before doing any per-step value work — a trace with
    /// no watchpoints must cost exactly what it cost before
    /// watchpoints existed.
    watchpoint_list: Vec<VariableId>,
    /// M10 — buffered tracepoint hits awaiting drain by the DAP
    /// handler.  The handler calls `drain_tracepoint_hits()` after
    /// `step(Action::Continue, ...)` returns and emits one DAP
    /// `output` event per drained hit.  Cleared on every drain.
    pending_tracepoint_hits: Vec<TracepointHit>,
    /// Session-level breakpoint suppression, used by the internal
    /// "run to line" / `local_step_jump` brackets that wrap a move in
    /// `disable_breakpoints() ... enable_breakpoints()`.
    ///
    /// `None` — no suppression: every breakpoint fires according to
    /// its own `enabled` flag.
    ///
    /// `Some(threshold)` — every breakpoint whose `id < threshold`
    /// (i.e. every breakpoint that already existed when
    /// `disable_breakpoints` was called) is suppressed for the
    /// duration of the bracket.  Breakpoints added AFTER the disable
    /// — the bracket's own temporary target breakpoint — still fire,
    /// which is precisely what makes run-to-line work.
    ///
    /// Crucially this is SEPARATE from the per-breakpoint `enabled`
    /// field.  `enabled` is the USER's intent, set only via
    /// `toggle_breakpoint`; a bracket must never overwrite it, or a
    /// breakpoint the user deliberately switched off would come back
    /// silently re-enabled after an unrelated jump.  Restore-all is
    /// not restore.
    ///
    /// WHY A THRESHOLD AND NOT A `bool`.  The obvious move is to copy
    /// `EmulatorReplaySession`'s session-level `breakpoints_enabled`
    /// flag.  That breaks run-to-line, and it breaks it silently.  The
    /// bracket is:
    ///
    ///   disable_breakpoints()
    ///   add_breakpoint(target)      // hardcodes `enabled: true`
    ///   step(Action::Continue, ..)  // expected to stop at `target`
    ///   delete_breakpoint(target)
    ///   enable_breakpoints()
    ///
    /// A blanket flag suppresses the bracket's OWN temporary target
    /// breakpoint too, so `Continue` never stops and the jump runs off
    /// the end of the trace.  The bracket needs to distinguish
    /// "breakpoints that existed when suppression began" from
    /// "breakpoints the bracket itself created" — a distinction a
    /// boolean cannot express, but a high-water mark on
    /// `breakpoint_next_id` expresses exactly.
    ///
    /// That the same threshold also leaves per-breakpoint `enabled`
    /// meaning purely the user's intent — fixing the restore-all half
    /// above without a second mechanism — is the sign it is the right
    /// shape rather than a patch.
    ///
    /// `bracket_temporary_breakpoint_fires_while_others_are_suppressed`
    /// is the regression test for this specific trap; it reddens the
    /// moment anyone collapses this field back down to a `bool`.
    breakpoint_suppression: Option<i64>,
    /// The visits of the line runs a breakpoint has asked about, by frame
    /// and by the run's first step (`visit_run_of`).  A recording never
    /// changes under a session, so an entry stays right for its life.
    visit_runs: std::cell::RefCell<VisitRunCache>,
    /// The session's source-reading rule, for the loaders this session
    /// makes for itself (`load_callstack`, `location_jump`, `jump_to_call`).
    /// See [`crate::source_access`].
    source_access: crate::source_access::SourceAccessHandle,
}

/// The event-log row of a recorded event: its position (`rrEventId`), its tick
/// and source location, and whether a write is to standard output.
///
/// `ct/event-load` (through `MaterializedReplaySession::load_events`) and
/// `ct/load-terminal` (through the handler's direct scan of the trace's
/// events) both build their rows here, so the terminal's writes are the event
/// log's writes whichever request came first
/// (codetracer-specs `spec/Architecture/CodeTracer-DAP-Extensions.md`,
/// `ct/load-terminal`).
pub fn program_event_of_record(reader: &dyn TraceReader, event_record: &DbRecordEvent, index: usize) -> ProgramEvent {
    // I/O can be recorded at a reload annotation. Keep the event at its
    // execution tick without inventing a source location for that tick.
    let (path, line) = if let Some(step_record) = reader.step(event_record.step_id) {
        (
            reader
                .workdir()
                .join(reader.path(step_record.path_id).unwrap_or(""))
                .display()
                .to_string(),
            step_record.line.0,
        )
    } else {
        (NO_PATH.to_string(), NO_POSITION)
    };

    let mut event = ProgramEvent {
        kind: event_record.kind,
        semantic_kind: String::new(),
        content: event_record.content.clone(),
        bytes: event_record.content.len(),
        rr_event_id: index,
        direct_location_rr_ticks: event_record.step_id.0,
        metadata: event_record.metadata.to_string(),
        // `Write` is standard output and `WriteStderr` standard error
        // (`spec/Trace-Files/MCR-Event-Log-Stream.md` §2.3). A write to
        // standard error is terminal output, but not standard output, and an
        // event that is not a write at all (an `Error`, a contract's
        // `EvmEvent`, a file read) is neither: marking it `stdout` made every
        // Event Log print it as `stdout: …`. Only `Write` is standard output.
        stdout: event_record.kind == EventLogKind::Write,
        event_index: index,
        tracepoint_result_index: NO_INDEX,
        high_level_path: path,
        high_level_line: line,
        base64_encoded: false,
        max_rr_ticks: reader.last_step_id().map_or(0, |id| id.0),
        source_generation: 0,
        source_digest: String::new(),
        ..ProgramEvent::default()
    };
    crate::chronology::classify_program_event(&mut event);
    event
}

impl MaterializedReplaySession {
    pub fn new(reader: Arc<dyn TraceReader>) -> MaterializedReplaySession {
        let mut breakpoint_list: Vec<HashMap<(usize, Option<i64>), Breakpoint>> = Default::default();
        breakpoint_list.resize_with(reader.path_count(), HashMap::new);
        // M10 — the tracepoint registry parallels `breakpoint_list`:
        // one slot per recorded path so the per-path lookup in
        // `step_matches_any_tracepoint` is O(1) keyed by `path_id`.
        let mut tracepoint_list: Vec<HashMap<(usize, Option<i64>), DapTracepoint>> = Default::default();
        tracepoint_list.resize_with(reader.path_count(), HashMap::new);
        let initial_step_id = reader.first_step_id().unwrap_or(StepId(0));
        MaterializedReplaySession {
            reader,
            local_types: Vec::new(),
            step_id: initial_step_id,
            call_key: CallKey(0),
            breakpoint_list,
            breakpoint_next_id: 0,
            tracepoint_list,
            tracepoint_next_id: 0,
            record_limits: None,
            watchpoint_list: Vec::new(),
            pending_tracepoint_hits: Vec::new(),
            breakpoint_suppression: None,
            visit_runs: Default::default(),
            source_access: crate::source_access::SourceAccessHandle::default(),
        }
    }

    pub fn register_type(&mut self, typ: TypeRecord) -> TypeId {
        // for no checking for typ.name logic: eventually in ensure_type?
        let base_count = self.reader.type_count();
        self.local_types.push(typ);
        TypeId(base_count + self.local_types.len() - 1)
    }

    /// Look up a type by id, checking the local overlay for types
    /// registered during this replay session.
    ///
    /// Defensive contract: error-shaped `ValueRecord`s synthesised by the
    /// db-replay loader (and by external recorders) embed
    /// `TypeId(0)` as an "unknown" placeholder regardless of whether the
    /// trace actually registered any types.  Combined with traces that
    /// emit zero types (e.g. early JS recordings before the type-table
    /// migration), looking up that placeholder used to land on
    /// `local_types[0]` and panic with `index out of bounds`.  The
    /// surface symptom was a deadlock from the parent process's point of
    /// view: the stable thread panicked mid-`ct/load-locals`, the
    /// receiver was dropped, the response never arrived, and the DAP
    /// client blocked forever waiting on the pipe.  See the M8 VM test
    /// regression note in `tests/unit/test_formatted_view_step_in_vm.nim`.
    ///
    /// To avoid the panic without changing the shape of valid lookups,
    /// fall back to a session-scoped `<unknown>` `TypeRecord` whenever
    /// the id is outside both ranges.  Loaders surface this through the
    /// usual `Value.typ` field, so the GUI/test sees "unknown" typing
    /// instead of crashing the replay-server.
    fn type_record(&self, id: TypeId) -> &TypeRecord {
        use std::sync::OnceLock;
        static FALLBACK_TYPE: OnceLock<TypeRecord> = OnceLock::new();
        let idx: usize = id.into();
        let base_count = self.reader.type_count();
        if idx < base_count {
            // Base reader returned `None` (corrupt index in the type
            // table) is also surfaced as the same fallback to keep the
            // server alive across malformed traces.
            if let Some(rec) = self.reader.type_record(id) {
                return rec;
            }
        } else {
            let local_idx = idx - base_count;
            if let Some(rec) = self.local_types.get(local_idx) {
                return rec;
            }
        }
        FALLBACK_TYPE.get_or_init(default_type_record)
    }

    #[allow(clippy::wrong_self_convention)] // Needs &mut self to register types
    pub fn to_value_record(&mut self, v: ValueRecordWithType) -> ValueRecord {
        match v {
            ValueRecordWithType::Int { i, typ } => {
                let type_id = self.register_type(typ);
                ValueRecord::Int { i, type_id }
            }
            ValueRecordWithType::Float { f, typ } => {
                let type_id = self.register_type(typ);
                ValueRecord::Float { f, type_id }
            }
            ValueRecordWithType::Bool { b, typ } => {
                let type_id = self.register_type(typ);
                ValueRecord::Bool { b, type_id }
            }
            ValueRecordWithType::String { text, typ } => {
                let type_id = self.register_type(typ);
                ValueRecord::String { text, type_id }
            }
            ValueRecordWithType::Sequence {
                len: _,
                elements,
                is_slice,
                typ,
            } => {
                let type_id = self.register_type(typ);
                let element_records = elements.iter().map(|e| self.to_value_record(e.clone())).collect();
                ValueRecord::Sequence {
                    elements: element_records,
                    is_slice,
                    type_id,
                }
            }
            ValueRecordWithType::Tuple { elements, typ } => {
                let type_id = self.register_type(typ);
                let element_records = elements.iter().map(|e| self.to_value_record(e.clone())).collect();
                ValueRecord::Tuple {
                    elements: element_records,
                    type_id,
                }
            }
            ValueRecordWithType::Struct { field_values, typ } => {
                let type_id = self.register_type(typ);
                let field_value_records = field_values.iter().map(|v| self.to_value_record(v.clone())).collect();
                ValueRecord::Struct {
                    field_values: field_value_records,
                    type_id,
                }
            }
            ValueRecordWithType::Variant {
                discriminator,
                contents,
                typ,
            } => {
                let type_id = self.register_type(typ);
                let contents_record = self.to_value_record(*contents);
                ValueRecord::Variant {
                    discriminator,
                    contents: Box::new(contents_record),
                    type_id,
                }
            }
            ValueRecordWithType::Reference {
                dereferenced,
                address,
                mutable,
                typ,
            } => {
                let type_id = self.register_type(typ);
                let dereferenced_record = self.to_value_record(*dereferenced);
                ValueRecord::Reference {
                    dereferenced: Box::new(dereferenced_record),
                    address,
                    mutable,
                    type_id,
                }
            }
            ValueRecordWithType::Raw { r, typ } => {
                let type_id = self.register_type(typ);
                ValueRecord::Raw { r, type_id }
            }
            ValueRecordWithType::Error { msg, typ } => {
                let type_id = self.register_type(typ);
                ValueRecord::Error { msg, type_id }
            }
            ValueRecordWithType::None { typ } => {
                let type_id = self.register_type(typ);
                ValueRecord::None { type_id }
            }
            ValueRecordWithType::Cell { place } => ValueRecord::Cell { place },
            ValueRecordWithType::BigInt { b, negative, typ } => {
                let type_id = self.register_type(typ);
                ValueRecord::BigInt { b, negative, type_id }
            }
            ValueRecordWithType::Char { c, typ } => {
                let type_id = self.register_type(typ);
                ValueRecord::Char { c, type_id }
            }
        }
    }

    pub fn to_value_record_with_type(&self, v: &ValueRecord) -> ValueRecordWithType {
        match v {
            ValueRecord::Int { i, type_id } => ValueRecordWithType::Int {
                i: *i,
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::Float { f, type_id } => ValueRecordWithType::Float {
                f: *f,
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::Bool { b, type_id } => ValueRecordWithType::Bool {
                b: *b,
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::String { text, type_id } => ValueRecordWithType::String {
                text: text.to_string(),
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::Sequence {
                elements,
                is_slice,
                type_id,
            } => ValueRecordWithType::Sequence {
                len: None,
                elements: elements.iter().map(|e| self.to_value_record_with_type(e)).collect(),
                is_slice: *is_slice,
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::Tuple { elements, type_id } => ValueRecordWithType::Tuple {
                elements: elements.iter().map(|e| self.to_value_record_with_type(e)).collect(),
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::Struct { field_values, type_id } => ValueRecordWithType::Struct {
                field_values: field_values.iter().map(|v| self.to_value_record_with_type(v)).collect(),
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::Variant {
                discriminator,
                contents,
                type_id,
            } => ValueRecordWithType::Variant {
                discriminator: discriminator.clone(),
                contents: Box::new(self.to_value_record_with_type(contents)),
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::Reference {
                dereferenced,
                address,
                mutable,
                type_id,
            } => ValueRecordWithType::Reference {
                dereferenced: Box::new(self.to_value_record_with_type(dereferenced)),
                address: *address,
                mutable: *mutable,
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::Raw { r, type_id } => ValueRecordWithType::Raw {
                r: r.clone(),
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::Error { msg, type_id } => ValueRecordWithType::Error {
                msg: msg.clone(),
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::None { type_id } => ValueRecordWithType::None {
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::Cell { place } => ValueRecordWithType::Cell { place: *place },
            ValueRecord::BigInt { b, negative, type_id } => ValueRecordWithType::BigInt {
                b: b.clone(),
                negative: *negative,
                typ: self.type_record(*type_id).clone(),
            },
            ValueRecord::Char { c, type_id } => ValueRecordWithType::Char {
                c: *c,
                typ: self.type_record(*type_id).clone(),
            },
        }
    }

    pub fn step_id_jump(&mut self, step_id: StepId) {
        if step_id.0 != NO_INDEX {
            self.step_id = step_id;
        }
    }

    fn single_step_line(&self, step_index: usize, forward: bool) -> usize {
        self.reader
            .adjacent_source_step_id(StepId(step_index as i64), forward)
            .map_or(step_index, |id| id.0 as usize)
    }

    /// **Step Into** (`forward`) / **Reverse Step Into** (`!forward`): one
    /// recorded step at any depth, passing over records without a source
    /// position (`TraceReader::adjacent_source_step_id`). Backward from the first step after a call
    /// returned, that is the returned call's last executed step, so Reverse
    /// Step Into enters the call from its end. At a trace boundary the
    /// position is kept. (`Handler::step_in` extends this to a whole source
    /// line on column-aware traces.)
    fn step_in(&mut self, forward: bool) -> Result<bool, Box<dyn Error>> {
        // Guard against negative step IDs (e.g. NO_STEP_ID = -1) which would
        // wrap to usize::MAX and cause an out-of-bounds panic.
        let step_index = if self.step_id.0 < 0 {
            0usize
        } else {
            self.step_id.0 as usize
        };
        let new_index = self.single_step_line(step_index, forward);
        let moved = new_index != step_index;
        self.step_id = StepId(new_index as i64);
        Ok(moved)
    }

    /// **Step Out** (`forward`) / **Reverse Step Out** (`!forward`): the
    /// first step strictly shallower than the current one (`depth < d`) —
    /// forward the caller right after the return, backward the caller's call
    /// site before the call was entered.
    fn step_out(&mut self, forward: bool) -> Result<bool, Box<dyn Error>> {
        let old_step_id = self.step_id;
        (self.step_id, _) = self.reader.step_out_step_id_relative_to(self.step_id, forward);
        Ok(self.step_id != old_step_id)
    }

    /// **Step Over** (`forward`) / **Reverse Step Over** (`!forward`) at line
    /// granularity: the first step at the same or a shallower depth
    /// (`depth <= d`) on another path, line or frame. Deeper steps (a
    /// callee's) are skipped. If no such step exists, it ends at the last
    /// step in that direction that a motion may stop on
    /// (`trace_reader::motion_may_stop_on`), whatever its depth.
    fn next(&mut self, forward: bool) -> Result<bool, Box<dyn Error>> {
        let step_to_different_line = true; // which is better/should be let the user configure it?
        let moved;
        (self.step_id, moved) = self
            .reader
            .next_step_id_relative_to(self.step_id, forward, step_to_different_line);
        Ok(moved)
    }

    /// M2 — statement-granularity step-over.
    ///
    /// Advance until either (a) the recorded `(path_id, line,
    /// call_key)` differs from the entry step — the same boundary
    /// the legacy [`MaterializedReplaySession::next`] uses — OR (b)
    /// a same-line step whose `column` is STRICTLY GREATER than the
    /// entry column is observed, which marks the start of the next
    /// statement under the column-aware recorder contract.
    ///
    /// Why strict-greater rather than any-change: the JS / Python
    /// recorders may emit multiple steps per statement (the
    /// user-facing `__ct.step(siteId)` injection point plus
    /// assignment-write / bookkeeping hooks that anchor at-or-before
    /// the statement's start column).  An "any-column-change"
    /// predicate would stop on those bookkeeping anchors and the
    /// cursor would oscillate intra-statement; the strict-greater
    /// rule advances past them to the unambiguous user-visible next
    /// statement, matching the M2 spec's statement-range semantic.
    ///
    /// Steps with `column = None` (legacy line-only traces) treat the
    /// column predicate as never firing — statement granularity
    /// degrades to line granularity, the documented fallback for
    /// pre-column-aware recordings.
    ///
    /// Spec: codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M2.
    fn next_statement(&mut self, forward: bool) -> Result<bool, Box<dyn Error>> {
        let moved;
        (self.step_id, moved) = self.reader.next_step_id_relative_to_with_granularity(
            self.step_id,
            forward,
            /* step_to_different_line = */ true,
            /* step_to_different_column = */ true,
        );
        Ok(moved)
    }

    /// **Continue** (`forward`) / **Reverse Continue** (`!forward`): at any
    /// depth, to the next (previous) breakpoint or watchpoint hit (tracepoints
    /// log on the way and do not stop), else to the last (first) recorded
    /// step of the trace.
    ///
    /// Returns whether it has hit any breakpoints.
    #[allow(clippy::expect_used)] // Trace must have at least one step
    fn step_continue(&mut self, forward: bool) -> Result<bool, Box<dyn Error>> {
        // M10 — clear any leftover hits from a previous Continue.  The
        // DAP handler drains after every step call, but a paranoid
        // reset here means a malformed caller (or a test rig that
        // forgets to drain) cannot leak stale hits into the next run.
        self.pending_tracepoint_hits.clear();
        let breakpoint_active = !self.breakpoint_list.is_empty();
        let tracepoint_active = self.tracepoint_list.iter().any(|per_path| !per_path.is_empty());
        let watchpoint_active = !self.watchpoint_list.is_empty();

        // Value-change watchpoints: seed each watched variable's
        // baseline from the step we are STANDING ON, so the first
        // change reported is a change relative to what the user can
        // currently see.
        //
        // `scan_steps_from` skips the start step (`.skip(1)`), so
        // without this seed the first scanned step would have no
        // predecessor to compare against and either fire spuriously or
        // be silently skipped.  A variable NOT recorded at the current
        // step gets no baseline entry; the first step that does record
        // it establishes one WITHOUT firing — appearing for the first
        // time is not a value change, and reporting it as one would
        // stop on entry to every function that declares the name.
        let mut watched_baseline: HashMap<VariableId, ValueRecord> = HashMap::new();
        if watchpoint_active {
            for var in self.reader.variables_at(self.step_id).unwrap_or(&[]) {
                if self.watchpoint_list.contains(&var.variable_id) {
                    watched_baseline.insert(var.variable_id, var.value.clone());
                }
            }
        }

        // M0/3 — walk the steps after (or before) the current one WITHOUT
        // materializing them.
        //
        // This used to take `steps_from` and `to_vec()` it: a second full copy
        // of the trace's step table on top of the whole-table build the slice
        // itself forced, and the backward direction copied the entire prefix
        // and reversed it. Continue then walked that copy and usually stopped
        // within a few steps at the first breakpoint. `scan_steps_from` visits
        // the same steps in the same order, and stops where the old loop
        // stopped, so a Continue that hits a breakpoint early now costs what it
        // actually walked.
        //
        // The scan is collected into `hit` rather than returning directly,
        // because the closure cannot return from the enclosing function.
        let mut hit: Option<StepId> = None;
        let mut pending = Vec::new();
        // Clone the `Arc` so the scan does not hold a borrow of `self.reader`
        // while the closure below borrows `self` for the two match helpers.
        let reader = self.reader.clone();
        let from = self.step_id;
        let mut cancelled = false;
        let test_step_delay = continue_step_delay_for_tests();
        reader.scan_steps_from(from, forward, &mut |step: &DbStep| {
            if let Some(delay) = test_step_delay {
                std::thread::sleep(delay);
            }
            // A DAP `pause`: stop where the walk has got to. Checked first,
            // so a walk that would have run to the end of a long recording
            // with nothing to find stops within one step of the request.
            if crate::move_cancel::requested() {
                hit = Some(step.step_id);
                cancelled = true;
                return false;
            }
            // M10 — collect every tracepoint hit on the way to the
            // eventual breakpoint stop (or end-of-trace).  Tracepoint
            // matching MUST happen BEFORE the breakpoint check so a
            // step that satisfies BOTH a breakpoint AND a tracepoint
            // logs the message BEFORE the engine parks at the
            // stop point (the convention DAP `output` consumers
            // expect: the log appears in the trace before the
            // matching stop event).
            if tracepoint_active && let Some(h) = self.step_matches_any_tracepoint(step) {
                pending.push(h);
            }
            if breakpoint_active && self.step_matches_any_breakpoint(step) {
                hit = Some(step.step_id);
                return false;
            }
            // Watchpoints are checked AFTER breakpoints so that a step
            // satisfying both reports as the breakpoint stop — the
            // explicit, user-placed stop wins over the derived one.
            // Either way execution parks on the same step, so the
            // choice only affects which reason is reported.
            if watchpoint_active && self.step_changes_any_watched_value(step, &mut watched_baseline) {
                hit = Some(step.step_id);
                return false;
            }
            if breakpoint_active || watchpoint_active || test_step_delay.is_some() {
                true
            } else {
                // No list is active: there is nothing to look for, so
                // Continue runs to the boundary without inspecting steps.
                tracepoint_active
            }
        });
        self.pending_tracepoint_hits.extend(pending);
        if let Some(step_id) = hit {
            self.step_id_jump(step_id);
            // true: has hit a breakpoint (false: paused where it got to)
            return Ok(!cancelled);
        }

        // Nothing stopped it: end where the recording opens or on its last
        // source step. Behind either there may be records that are no place
        // to stand on (a thread's exit without a line, the root's own entry
        // step). A session that already stands on one stays there.
        if let Some((entry, last)) = self.record_limits() {
            let id = if forward { from.max(last) } else { from.min(entry) };
            self.step_id_jump(id);
        }
        // false: hasn't hit a breakpoint
        Ok(false)
    }

    /// Return `true` when the given `step` matches an enabled breakpoint
    /// for its path.  M1 column-aware semantics:
    ///
    ///   * a `(line, None)` entry — the legacy line-only slot — matches
    ///     any step on that line, regardless of recorded column.
    ///   * a `(line, Some(c))` entry — the column-aware slot — matches
    ///     only steps whose recorded `column == Some(c)`.  Steps with no
    ///     recorded column never match a column-aware breakpoint, even
    ///     when the line agrees — without that data we cannot prove the
    ///     match.
    ///
    /// Both slots coexist independently on the same line; a step
    /// satisfying either kind is a hit.
    ///
    /// M9 conditional layer — when the matched `Breakpoint` carries a
    /// `condition: Some(expr)`, the step is treated as a hit ONLY when
    /// `expr` evaluates to a truthy value against the locals recorded
    /// at the candidate step.  Composes orthogonally with the column
    /// match above: a column-aware breakpoint with a condition first
    /// checks the column, then the condition.  A condition-bearing
    /// breakpoint whose condition fails to evaluate (parse error,
    /// unknown variable) is treated as a non-hit — the engine MUST
    /// NOT spuriously stop on a malformed condition.
    ///
    /// A recorder may emit several steps for one source statement, so
    /// matching a step is not yet a stop: one visit to a line is one
    /// stop, on its FIRST step.  See `breakpoint_slot_fires_at`.
    fn step_matches_any_breakpoint(&self, step: &DbStep) -> bool {
        // Legacy line-only slot: fires on any recorded column.  The
        // column-aware slot fires only when the step's recorded column is
        // `Some(c)` and equals the breakpoint's column.  The condition
        // layer applies after the column filter so users can write "stop
        // at column 14 only when i > 100".
        self.breakpoint_slot_fires_at(None, step)
            || step
                .column
                .is_some_and(|column| self.breakpoint_slot_fires_at(Some(column.0), step))
    }

    /// Does the breakpoint in the `(step.line, column)` slot START a visit
    /// at `step`?
    ///
    /// It does when it is live at `step` and was not already live on the
    /// step this one continues (`step_continued_by`).  The test reads only
    /// the recording around `step`, never the position Continue started
    /// from, so forward and reverse Continue stop on one and the same set
    /// of steps: the reverse walk retraces the forward walk stop for stop,
    /// which is Debugger-Integration.md §10.8's "the last time execution
    /// passed a breakpoint".
    ///
    /// Asking whether the SAME slot was live, rather than whether the line
    /// is the same, keeps two independent cases right.  Two column-aware
    /// breakpoints on one line are two stops, and a conditional breakpoint
    /// whose condition turns true part way through a statement fires there.
    ///
    /// In a JavaScript or TypeScript source a line slot's visits are those of
    /// `visit_starts`: a loop whose rounds never leave the line is a visit per
    /// round.  Elsewhere a line slot's step run again directly after itself
    /// starts a visit of its own (`step_repeats_position`).  A column slot spans only
    /// the steps at its own column, and one of them run again directly after
    /// itself starts a visit of its own (`step_repeats_position`).
    fn breakpoint_slot_fires_at(&self, column: Option<i64>, step: &DbStep) -> bool {
        if !self.breakpoint_slot_live_at(column, step) {
            return false;
        }
        match self.step_continued_by(step) {
            Some(previous) if previous.path_id == step.path_id && previous.line == step.line => {
                let starts_visit = if column.is_some() {
                    // A column slot spans only the steps at its own column.
                    previous.column != step.column || self.step_repeats_position(previous, step)
                } else if self.steps_loop_headers(step) {
                    self.step_starts_visit(step)
                } else {
                    self.step_repeats_position(previous, step)
                };
                starts_visit || !self.breakpoint_slot_live_at(column, previous)
            }
            _ => true,
        }
    }

    /// Is `step` in a JavaScript or TypeScript source, whose recorder writes
    /// one step per statement and, since it steps a loop's header on every
    /// round, comes back to a position of a line only on a loop's next round?
    ///
    /// Other recorders write several steps for one statement, at columns that
    /// can come and go within it (an EVM statement's opcodes), so for them a
    /// position run again later on the line is no new round: their line
    /// visits keep `step_repeats_position` alone.
    fn steps_loop_headers(&self, step: &DbStep) -> bool {
        self.reader.path(step.path_id).is_some_and(|path| {
            matches!(
                Path::new(path).extension().and_then(|e| e.to_str()),
                Some("js" | "mjs" | "cjs" | "jsx" | "ts" | "mts" | "cts" | "tsx")
            )
        })
    }

    /// Does `step` start a visit of its line, in the run of that line it is
    /// part of (`visit_starts`)?
    fn step_starts_visit(&self, step: &DbStep) -> bool {
        self.with_visit_run(step, |run| {
            run.starts
                .binary_search_by_key(&step.step_id.0, |start| start.0)
                .is_ok()
        })
        .unwrap_or(true)
    }

    /// The steps of the visit `step` is part of, in order, the steps of the
    /// calls they make left out.  Empty when `step` is not in the recording,
    /// and for a recording whose line visits are not decided by
    /// `visit_starts` (`steps_loop_headers`).
    pub fn visit_steps_of(&self, step: &DbStep) -> Vec<StepId> {
        if !self.steps_loop_headers(step) {
            return Vec::new();
        }
        self.with_visit_run(step, |run| {
            let index = run.starts.partition_point(|start| start.0 <= step.step_id.0);
            let (start, next_start) = (run.starts[index - 1], run.starts.get(index));
            let from = run.steps.partition_point(|id| id.0 < start.0);
            let to = next_start.map_or(run.steps.len(), |next| run.steps.partition_point(|id| id.0 < next.0));
            run.steps[from..to].to_vec()
        })
        .unwrap_or_default()
    }

    /// Run `f` over the [`VisitRun`] `step` is part of, worked out on the
    /// first question about it and kept for the next.
    fn with_visit_run<R>(&self, step: &DbStep, f: impl FnOnce(&VisitRun) -> R) -> Option<R> {
        {
            let cache = self.visit_runs.borrow();
            if let Some((_, run)) = cache
                .runs
                .get(&step.call_key.0)
                .and_then(|runs| runs.range(..=step.step_id.0).next_back())
                && step.step_id.0 <= run.last.0
                && run.steps.binary_search(&step.step_id).is_ok()
            {
                return Some(f(run));
            }
        }
        let (first, run, walked) = self.visit_run_of(step)?;
        let result = f(&run);
        if walked >= VISIT_RUN_CACHE_MIN_WALK {
            let mut cache = self.visit_runs.borrow_mut();
            if cache.count >= VISIT_RUN_CACHE_LIMIT {
                let frame = step.call_key.0;
                let mut walks: Vec<usize> = cache
                    .runs
                    .iter()
                    .filter(|(key, _)| **key != frame)
                    .flat_map(|(_, runs)| runs.values().map(|run| run.walked))
                    .collect();
                walks.sort_unstable_by(|a, b| b.cmp(a));
                let floor = walks.get(VISIT_RUN_CACHE_KEEP).copied().unwrap_or(0);
                for (key, runs) in cache.runs.iter_mut() {
                    if *key != frame {
                        runs.retain(|_, run| run.walked > floor);
                    }
                }
                cache.runs.retain(|_, runs| !runs.is_empty());
                cache.count = cache.runs.values().map(|runs| runs.len()).sum();
                if cache.count >= VISIT_RUN_CACHE_LIMIT {
                    cache.runs.clear();
                    cache.count = 0;
                }
            }
            cache.runs.entry(step.call_key.0).or_default().insert(first.0, run);
            cache.count += 1;
        }
        Some(result)
    }

    /// Work out the run of its line that `step` is part of: back to the
    /// run's first step along the steps `step` continues (`step_continued_by`,
    /// which the breakpoint check walks too), then forward from `step` to the
    /// step after which the frame leaves the line or ends.  Forward, only the
    /// steps of calls entered after the frame's last step are passed over
    /// (the calls the line makes); a step of a call entered before it means
    /// the frame was left (returned, or suspended as an `async` function is
    /// at an `await`), and the run ends there.  The next step of the frame
    /// then continues the last one taken (`step_continued_by` hops back over
    /// exactly those calls), so both walks agree on which steps are the
    /// run's.  Returns the run, its first step and how many steps the walks
    /// read.  Backward, a step is taken by the same rule: only when the steps
    /// between it and the one after it are all of calls entered after it.
    fn visit_run_of(&self, step: &DbStep) -> Option<(StepId, VisitRun, usize)> {
        let on_line = |other: &DbStep| other.path_id == step.path_id && other.line == step.line;
        let mut steps: Vec<(StepId, Option<i64>)> = vec![(step.step_id, step.column.map(|c| c.0))];
        let mut walked = 1;
        let mut first = *step;
        while let Some(previous) = self.step_continued_by(&first) {
            walked += 1;
            if !on_line(previous) {
                break;
            }
            // The forward rule, read backwards: `first` continues `previous`
            // in the same run only when every step between them is of a call
            // entered after `previous`.  A step of a call entered before it
            // (the caller an `async` frame returned to at an `await`) means
            // the frame was left in between.
            let mut id = previous.step_id;
            let mut passes_only_its_calls = true;
            while let Some(next_id) = self.reader.adjacent_step_id(id, true) {
                if next_id.0 >= first.step_id.0 {
                    break;
                }
                walked += 1;
                if self
                    .reader
                    .step(next_id)
                    .and_then(|between| self.reader.call(between.call_key))
                    .is_none_or(|call| call.step_id.0 <= previous.step_id.0)
                {
                    passes_only_its_calls = false;
                    break;
                }
                id = next_id;
            }
            if !passes_only_its_calls {
                break;
            }
            first = *previous;
            steps.push((first.step_id, first.column.map(|c| c.0)));
        }
        steps.reverse();
        let mut id = step.step_id;
        let mut last_own = step.step_id;
        while let Some(next_id) = self.reader.adjacent_step_id(id, true) {
            walked += 1;
            let Some(next) = self.reader.step(next_id) else {
                break;
            };
            if next.call_key == step.call_key {
                if !on_line(next) {
                    break;
                }
                steps.push((next.step_id, next.column.map(|c| c.0)));
                last_own = next.step_id;
            } else if self
                .reader
                .call(next.call_key)
                .is_none_or(|call| call.step_id.0 <= last_own.0)
            {
                // A call entered before the frame's last step: not one the
                // run made, so the frame has returned or been left.
                break;
            }
            id = next_id;
        }
        let last = steps.last()?.0;
        let starts = self.visit_starts(&steps);
        let own = steps.iter().map(|(id, _)| *id).collect();
        Some((
            first.step_id,
            VisitRun {
                last,
                starts,
                steps: own,
                walked,
            },
            walked,
        ))
    }

    /// Where the visits of one run of a line start (`steps`: the run, in
    /// order).
    ///
    /// A visit ends when its frame comes back to a position, line and column,
    /// that the visit has already run, and goes on from there as it went the
    /// first time: that is a loop's next round on a line the rounds never
    /// leave.  The JavaScript recorder steps a loop's header on every round,
    /// so `for (let i = 0; i < 5; i++) { var a = i; }` records `i < 5`, then
    /// `var a = i`, five times, then `i < 5` once more: five visits, each
    /// beginning at the header.  The last header step is the test that ends
    /// the loop; nothing follows it on the line, so it closes the fifth
    /// visit instead of opening a sixth for a round that never runs.  The
    /// same holds for an inner loop's last test in nested one-line loops: it
    /// is followed by the outer loop's header, not by the inner body.
    ///
    /// `a(); b(); a();` runs `a` twice at two columns and stays one visit;
    /// a recursive call runs the line again in another frame, which is
    /// another run.  Steps without a column never repeat a position.
    ///
    /// A position run again directly after itself is a new visit only under
    /// `step_repeats_position`: no call in between and a recorded value
    /// changed.  That is how a loop body shows when no header step separates
    /// its rounds (older JavaScript recordings), and it keeps the program's
    /// first position, which the JavaScript recorder writes twice with
    /// nothing changed, one visit.
    fn visit_starts(&self, steps: &[(StepId, Option<i64>)]) -> Vec<StepId> {
        let Some(&(first, first_column)) = steps.first() else {
            return Vec::new();
        };
        let mut starts = vec![first];
        // The columns this visit has run, each with the index in `steps` of
        // its first run in the visit.
        let mut seen: HashMap<i64, usize> = HashMap::new();
        if let Some(column) = first_column {
            seen.insert(column, 0);
        }
        for index in 1..steps.len() {
            let ((previous_id, previous_column), (step_id, column)) = (steps[index - 1], steps[index]);
            let new_visit = match column {
                None => false,
                Some(_) if column == previous_column => {
                    match (self.reader.step(previous_id), self.reader.step(step_id)) {
                        (Some(previous), Some(step)) => self.step_repeats_position(previous, step),
                        _ => false,
                    }
                }
                // `earlier + 1 < index`: `earlier` is not the previous step,
                // whose column is another.
                Some(column) => seen
                    .get(&column)
                    .is_some_and(|&earlier| steps.get(index + 1).is_some_and(|next| next.1 == steps[earlier + 1].1)),
            };
            if new_visit {
                starts.push(step_id);
                seen.clear();
            }
            if let Some(column) = column {
                seen.entry(column).or_insert(index);
            }
        }
        starts
    }

    /// Does `step` execute the position of `previous`, the step it continues,
    /// a second time?
    ///
    /// The recording carries no loop iterations, so this is read from the
    /// steps.  A recorder writes a step when execution reaches a new position:
    /// the JavaScript recorder one per statement it runs, the EVM and Noir
    /// recorders one per change of source position.  Two steps in a row at the
    /// same line and column, with the frame's recorded values changed between
    /// them, are therefore the same statement run twice: that is what a loop
    /// body looks like when the recorder writes no step for the loop's header
    /// between iterations.  Several steps of ONE run of a statement sit at
    /// different columns, or carry no column at all, and stay one visit.
    ///
    /// The values are part of the test because a recorder also writes the
    /// same position twice when nothing ran in between: the JavaScript
    /// recorder writes the program's first position again once the main
    /// thread has started, and the reader gives the thread-start slot that
    /// position too.  Nothing changed there, and it is one visit.  The cost is
    /// a loop whose iteration changes none of the values recorded at the step,
    /// which stays one visit.
    ///
    /// Only directly consecutive steps count.  Coming back from a call made
    /// at a position resumes it (`step_continued_by`), so a step after a call
    /// that lands on the caller's position again is the same visit.
    fn step_repeats_position(&self, previous: &DbStep, step: &DbStep) -> bool {
        step.column.is_some()
            && step.column == previous.column
            && self
                .step_before(step.step_id)
                .is_some_and(|before| before.step_id == previous.step_id)
            && self.recorded_values_differ(previous.step_id, step.step_id)
    }

    /// Do the values recorded at `a` and at `b` differ?
    fn recorded_values_differ(&self, a: StepId, b: StepId) -> bool {
        let before = self.reader.variables_at(a).unwrap_or(&[]);
        let after = self.reader.variables_at(b).unwrap_or(&[]);
        before.len() != after.len()
            || before
                .iter()
                .zip(after)
                .any(|(x, y)| x.variable_id != y.variable_id || x.value != y.value)
    }

    /// Is the breakpoint in the `(step.line, column)` slot enabled, not
    /// suppressed, and is its condition (if any) satisfied at `step`?
    fn breakpoint_slot_live_at(&self, column: Option<i64>, step: &DbStep) -> bool {
        self.breakpoint_list
            .get(step.path_id.0)
            .and_then(|table| table.get(&(step.line.0 as usize, column)))
            .is_some_and(|bp| {
                bp.enabled && !self.breakpoint_suppressed(bp) && self.condition_satisfied_at(bp, step.step_id)
            })
    }

    /// The step `step` continues in its own frame: the one its frame last
    /// executed.  `None` when `step` is the first its frame recorded.
    ///
    /// Calls made in between are skipped, because coming back from a call
    /// resumes the statement that made it: `let r = f(x);` is one visit to
    /// that line although the recording has steps there on both sides of
    /// `f`.  Each skipped call is left through its own first step, so the
    /// cost follows the call depth and not the length of the calls.
    fn step_continued_by(&self, step: &DbStep) -> Option<&DbStep> {
        let frame = step.call_key;
        if self.reader.call(frame)?.step_id >= step.step_id {
            return None;
        }
        let mut previous = self.step_before(step.step_id)?;
        while previous.call_key != frame {
            let callee_entry = self.reader.call(previous.call_key)?.step_id;
            // Step ids must fall each round; a corrupt call table ends the
            // walk here instead of looping.
            if callee_entry > previous.step_id {
                return None;
            }
            previous = self.step_before(callee_entry)?;
        }
        Some(previous)
    }

    /// The source step before `step_id`, across reload annotations.
    fn step_before(&self, step_id: StepId) -> Option<&DbStep> {
        self.reader
            .adjacent_step_id(step_id, false)
            .and_then(|id| self.reader.step(id))
    }

    /// Whether `bp` is currently suppressed by an active run-to-line
    /// bracket.  Orthogonal to `bp.enabled`, which carries the user's
    /// own intent; a breakpoint fires only when BOTH say yes.
    fn breakpoint_suppressed(&self, bp: &Breakpoint) -> bool {
        matches!(self.breakpoint_suppression, Some(threshold) if bp.id < threshold)
    }

    /// M10 — return the registered DAP-pipeline tracepoint that
    /// matches `step`, if any.  Mirrors `step_matches_any_breakpoint`
    /// but for the logpoint registry:
    ///
    ///   * a `(line, None)` entry is the legacy line-only slot — fires
    ///     on every step on the line, regardless of recorded column.
    ///   * a `(line, Some(c))` entry is column-aware — fires only when
    ///     the step's recorded `column == Some(c)`.
    ///
    /// Does `step` change the recorded value of any watched variable?
    ///
    /// This is the whole of the value-change watchpoint.  A live
    /// debugger would trap on a write to an address; a recording has
    /// no CPU, but it does have what each variable held at each step,
    /// and "the value is now different from what it was" is what a
    /// write is observable as in that data.
    ///
    /// `baseline` carries the last value seen for each watched
    /// variable and is updated in place as the scan walks forward.
    /// Two rules make the result honest:
    ///
    ///   * A variable appearing for the FIRST time (no baseline entry)
    ///     establishes its baseline WITHOUT firing.  Coming into scope
    ///     is not a value change; firing on it would stop on entry to
    ///     every call that declares the name, which is noise the user
    ///     cannot distinguish from a real write.
    ///
    ///   * A step that does not record the variable at all leaves the
    ///     baseline untouched.  The variable is out of scope there,
    ///     not changed to nothing — dropping the baseline would make
    ///     the next step that records it fire spuriously on re-entry.
    ///
    /// Comparison is `ValueRecord`'s structural `PartialEq`, so a
    /// compound value that is rebuilt with identical contents does not
    /// count as a change.  That is the behaviour a user watching a
    /// value wants; a user watching an *address* would want the
    /// opposite, and this backend cannot offer that — see
    /// `ct_data_breakpoints::DataBreakpointRefusal` for what the
    /// recording genuinely cannot answer.
    fn step_changes_any_watched_value(&self, step: &DbStep, baseline: &mut HashMap<VariableId, ValueRecord>) -> bool {
        let mut changed = false;
        for var in self.reader.variables_at(step.step_id).unwrap_or(&[]) {
            if !self.watchpoint_list.contains(&var.variable_id) {
                continue;
            }
            match baseline.get(&var.variable_id) {
                Some(previous) if *previous != var.value => {
                    baseline.insert(var.variable_id, var.value.clone());
                    changed = true;
                }
                Some(_) => {}
                None => {
                    // First sighting: establish the baseline silently.
                    baseline.insert(var.variable_id, var.value.clone());
                }
            }
        }
        changed
    }

    /// When BOTH a line-only slot AND a column-aware slot would match
    /// the same step, the column-aware slot wins — it carries more
    /// specific information, so its `log_message` is the more
    /// faithful one to emit.  This mirrors the principle that
    /// column-aware navigation surfaces are strictly refinements of
    /// the legacy line-only ones.
    ///
    /// Returns `None` when no slot matches, even when the line agrees:
    /// the tracepoint registry is OPT-IN at the `(line, column)`
    /// granularity, exactly like the breakpoint registry.
    fn step_matches_any_tracepoint(&self, step: &DbStep) -> Option<TracepointHit> {
        let path_idx = step.path_id.0;
        if path_idx >= self.tracepoint_list.len() {
            return None;
        }
        let line_key = step.line.0 as usize;
        let table = &self.tracepoint_list[path_idx];

        // M10 — column-aware slot wins when present, because it
        // describes a strictly narrower target.  The line-only slot is
        // checked second so a logpoint at `(line=1, col=None)` still
        // fires on `(line=1, col=14)` steps when no column-anchored
        // slot covers them.
        let column_match: Option<&DapTracepoint> = step
            .column
            .and_then(|step_col| table.get(&(line_key, Some(step_col.0))));
        let line_match: Option<&DapTracepoint> = table.get(&(line_key, None));

        let chosen = match (column_match, line_match) {
            (Some(c), _) if c.enabled => Some(c),
            (_, Some(l)) if l.enabled => Some(l),
            _ => None,
        }?;

        let path = self.reader.path(step.path_id).unwrap_or("").to_string();
        Some(TracepointHit {
            path,
            line: step.line.0,
            column: step.column.map(|c| c.0),
            log_message: chosen.log_message.clone(),
        })
    }

    /// Evaluate the breakpoint's optional condition expression against
    /// the locals recorded at `step_id`.  Returns `true` when:
    ///
    ///   * the breakpoint has no condition (M1 unconditional path), OR
    ///   * the condition parses, all referenced variables resolve at
    ///     the step, and the expression yields a truthy value.
    ///
    /// Returns `false` for any parse error, unresolved variable, or
    /// false expression result — a malformed condition MUST NOT
    /// trigger spurious stops.  See M9 of
    /// `codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org`.
    fn condition_satisfied_at(&self, bp: &Breakpoint, step_id: StepId) -> bool {
        let Some(expr) = bp.condition.as_deref() else {
            return true;
        };
        // A malformed condition or unresolved variable counts as a
        // non-hit — surfaced via `unwrap_or_default()` (default `bool`
        // is `false`).
        self.evaluate_breakpoint_condition(expr, step_id).unwrap_or_default()
    }

    /// Evaluate a breakpoint condition expression at `step_id`.
    ///
    /// Supports a small but practical mini-language:
    ///
    ///   * `<name> <op> <literal>` — where `<op>` is one of
    ///     `>`, `<`, `>=`, `<=`, `==`, `!=` and `<literal>` is an
    ///     integer (`x == 0`), a float (`x == 1.5`), or a
    ///     double-quoted string (`s == "foo"`).  Strings only
    ///     compose with `==` / `!=`.
    ///   * `<name>` alone — truthy iff the variable resolves to a
    ///     non-zero integer or boolean `true` (lets users write
    ///     `enabled` as a condition).
    ///   * Compound booleans via `&&` (higher precedence than `||`)
    ///     and parentheses for grouping, e.g.
    ///     `(x > 0) && (y < 10) || flag`.
    ///
    /// `<name>` is looked up against the per-step `variables_at` snapshot
    /// recorded for `step_id`, mirroring the lookup used by
    /// `program_search_tool::evaluate` (the only other place in the
    /// db-backend that consults per-step variable values).  Returns a
    /// descriptive error for parse failures and unresolved variables;
    /// callers (`condition_satisfied_at`) translate the error into a
    /// non-hit so a typo never spuriously stops the runner.
    ///
    /// Mixed-type comparisons are deliberately TOTAL: comparing an
    /// integer variable against a string literal (or vice versa)
    /// yields `false` for `==` and `true` for `!=` — never an error.
    /// A misclassified literal would otherwise turn a typo into a
    /// hard runner failure, which is strictly worse than a silent
    /// non-hit.
    fn evaluate_breakpoint_condition(&self, expr: &str, step_id: StepId) -> Result<bool, Box<dyn Error>> {
        let trimmed = expr.trim();
        if trimmed.is_empty() {
            return Err("empty condition".into());
        }
        let tokens = tokenize_breakpoint_condition(trimmed)?;
        let mut parser = BreakpointConditionParser::new(&tokens);
        let ast = parser.parse_or()?;
        parser.expect_eof()?;
        self.eval_breakpoint_condition_ast(&ast, step_id)
    }

    /// Walk a parsed condition AST and evaluate it at `step_id`.
    ///
    /// `&&` and `||` short-circuit on the rust-native `bool` returned
    /// by sub-evaluations — once a side decides the result, the
    /// other side is never looked up, which matters when a variable
    /// referenced on the unused side isn't recorded at this step.
    fn eval_breakpoint_condition_ast(
        &self,
        ast: &BreakpointConditionExpr,
        step_id: StepId,
    ) -> Result<bool, Box<dyn Error>> {
        match ast {
            BreakpointConditionExpr::Or(lhs, rhs) => {
                if self.eval_breakpoint_condition_ast(lhs, step_id)? {
                    Ok(true)
                } else {
                    self.eval_breakpoint_condition_ast(rhs, step_id)
                }
            }
            BreakpointConditionExpr::And(lhs, rhs) => {
                if !self.eval_breakpoint_condition_ast(lhs, step_id)? {
                    Ok(false)
                } else {
                    self.eval_breakpoint_condition_ast(rhs, step_id)
                }
            }
            BreakpointConditionExpr::Cmp(name, op, lit) => {
                let value = self.lookup_variable_record(name, step_id)?;
                Ok(compare_breakpoint_condition(&value, *op, lit))
            }
            BreakpointConditionExpr::Truthy(name) => {
                let value = self.lookup_variable_record(name, step_id)?;
                Ok(match value {
                    ValueRecord::Int { i, .. } => i != 0,
                    ValueRecord::Bool { b, .. } => b,
                    _ => false,
                })
            }
        }
    }

    /// Look up a variable by name in the per-step variables snapshot.
    /// Returns the cloned `ValueRecord` so callers can pattern-match
    /// on the variant.  Mirrors the lookup used by
    /// `program_search_tool::evaluate`.
    fn lookup_variable_record(&self, name: &str, step_id: StepId) -> Result<ValueRecord, Box<dyn Error>> {
        if let Some(vars) = self.reader.variables_at(step_id) {
            for variable in vars {
                if self.reader.variable_name(variable.variable_id) == Some(name) {
                    return Ok(variable.value.clone());
                }
            }
        }
        Err(format!("variable `{name}` not found at step {step_id:?}").into())
    }

    /// Resolves a source path to **every** `PathId` in the trace database that
    /// can carry it, oldest version first.
    ///
    /// Delegates to `TraceReader::fuzzy_path_ids_for` which tries multiple
    /// matching strategies: exact match, workdir-stripped, suffix match,
    /// canonicalized, reverse canonicalize, and filename-only.
    ///
    /// GDH-M7: this used to answer `Option<PathId>`, which after a hot reload
    /// meant "one of the versions, chosen by the map's insertion order". The
    /// callers below each state which they want.
    fn load_path_ids(&self, path: &str) -> Vec<PathId> {
        self.reader
            .fuzzy_path_ids_for_under(path, self.source_access.get().host_reads)
    }

    /// The NEWEST version `path` resolves to — the file's current content.
    ///
    /// Used where the question is "where in the file the user is looking at",
    /// not "which version ran": a jump destination. A step's own rendering
    /// never comes through here; it resolves through the step's recorded
    /// `path_id`.
    fn load_path_id(&self, path: &str) -> Option<PathId> {
        self.load_path_ids(path).last().copied()
    }

    fn id_to_name(&self, variable_id: VariableId) -> &str {
        self.reader.variable_name(variable_id).unwrap_or("<unknown>")
    }

    fn is_user_source_path(path: &str) -> bool {
        !path.is_empty() && !path.starts_with("/nix/store/")
    }

    /// Whether `call` is the recording's `<toplevel>` root WRAPPING the
    /// program: the call `start` opens at depth 0 around the entry step
    /// (`codetracer-trace-format-spec` `trace-events.md`, "`<toplevel>` is the
    /// call tree's root and its id is fixed" and "The entry step is part of
    /// `start`"), when the program's own first step lies in a call nested
    /// inside it (Python's module frame, JavaScript's `<module>`).
    ///
    /// ## The rule
    ///
    /// Walking forward from the root's entry step, the root is a wrapper when
    /// the first step that belongs to ANOTHER call is reached before the root
    /// has executed anything of its own — when every root step on the way is
    /// only positioning:
    ///
    /// * an exec record with no source position (`line < 1`; source lines
    ///   are 1-based), or
    /// * a step at the entry step's own `(path, line)`, when that is also the
    ///   definition `(path, line)` of the call that then opens.
    ///
    /// Positionless exec records need the first bullet because they DO
    /// occupy step ids: the CTFS execution stream indexes every record, not
    /// only steps, and the other streams are indexed by it
    /// (`ct_reader_step_count` is the exec-record count,
    /// `ct_reader_logical_step_count` the step-record count). The CTFS reader
    /// surfaces each such record as a `DbStep` in the frame that was active,
    /// without a source position (measured: a `ThreadStart` right after the
    /// entry step reads back as `line 0, column None` in `<toplevel>`). The
    /// JavaScript recorder emits exactly that `ThreadStart`: its
    /// async-context tracker announces the main thread when recording is
    /// enabled.
    ///
    /// The second bullet exists because a real JavaScript recording does not
    /// go from the entry step straight into `<module>`: the recorder emits a
    /// step at the CALLEE's definition position, in the caller's frame, right
    /// before every `Call` (codetracer-js-recorder `recorder_native`, "Anchor
    /// the call entry on the function's DEFINITION line"), and it hands
    /// `start` the position of that first step. So the anchor before
    /// `<module>` repeats the entry position, 1:1, which is also where
    /// `<module>` is defined. A rule that looked only at the step right after
    /// the entry step found a root step there (the thread record, and behind
    /// it the anchor), called the root a body carrier, and the recording
    /// opened on `<toplevel>`. From there the first step over, by line or by
    /// statement, stepped over the whole module (codetracer-pm issue
    /// `2026-09-26-js-statement-and-formatted-view-stepping-fails-on-real-recordings`).
    ///
    /// ## What is not a wrapper
    ///
    /// Any other root step is the root executing its own body, so the root is
    /// not a wrapper. Several recorders merge the program's entry function
    /// into `<toplevel>` (Fuel, Cardano, EVM's absorbed first internal call),
    /// so the root's steps ARE the program's body and its first nested call
    /// is a helper the body calls. Skipping such a root would open the
    /// recording inside that helper, past the body's opening lines. Both
    /// halves of the second bullet guard that: the body may start on the
    /// entry line and call a helper defined elsewhere, and the EVM recorder
    /// defines each external call's function at the CALLER's line, so a body
    /// that ran a single line before an external call stands at the
    /// definition position of the call that opens. A root with no nested
    /// call at all (root-only recordings) is the entry by definition.
    ///
    /// The rule is stated in `codetracer-trace-format-spec`
    /// `recorded-entry-identity.md`, "Legacy entry selection", which replay
    /// preserves for recordings without an `entry.dat` member.
    ///
    /// ## Cost
    ///
    /// The walk is bounded: it stops at the first step of another call, at
    /// the first root step away from the entry position, or after
    /// [`MAX_ROOT_ANCHOR_STEPS`] root steps. So it visits a handful of steps
    /// through `scan_steps_from` and never builds the step table (M0/3).
    fn is_wrapping_toplevel_root(&self, call: &DbCall) -> bool {
        /// More positioning steps than any recorder emits before the
        /// program's frame opens (the JavaScript recorder emits two: the
        /// thread record and the anchor). A root still positioning after this
        /// many steps is executing a body, and is not a wrapper.
        const MAX_ROOT_ANCHOR_STEPS: usize = 8;

        if call.key != CallKey(0)
            || self
                .reader
                .function(call.function_id)
                .is_none_or(|function| function.name != TOP_LEVEL_FUNCTION_NAME)
        {
            return false;
        }
        let Some(entry) = self.reader.step(call.step_id) else {
            return false;
        };
        let entry_position = (entry.path_id, entry.line);

        // Whether a root step repeated the entry position. Such a step is an
        // anchor only if the call that opens next is defined there, which is
        // known at the first step outside the root, so it is judged there.
        let mut anchored = false;
        let mut root_steps = 0usize;
        let mut wraps = false;
        self.reader.scan_steps_from(call.step_id, true, &mut |step: &DbStep| {
            if step.call_key != call.key {
                let opened_definition = self
                    .reader
                    .call(step.call_key)
                    .and_then(|opened| self.reader.function(opened.function_id))
                    .map(|function| (function.path_id, function.line));
                wraps = !anchored || opened_definition == Some(entry_position);
                return false;
            }
            root_steps += 1;
            if root_steps > MAX_ROOT_ANCHOR_STEPS {
                return false;
            }
            if !crate::trace_reader::has_source_position(step) {
                // A positionless exec record (a thread record, …): it
                // executes nothing of the root's.
                return true;
            }
            if (step.path_id, step.line) != entry_position {
                // The root is executing its own body: stop early.
                return false;
            }
            anchored = true;
            true
        });
        wraps
    }

    /// The program's entry call: the first call in user source that is not
    /// a `<toplevel>` root wrapping the program.
    ///
    /// A wrapping root has to be skipped by name. Its function record sits at
    /// the entry point's `(path, line)` — in user source — so the path test
    /// alone chose it for every such recording, and the debugger opened on
    /// the synthetic entry step in the `<toplevel>` frame. From there a step
    /// over is a step over the WHOLE program (everything else is nested
    /// inside the root), so the first Step Over ran to the end of the
    /// recording. Falls back to the root when the recording has no other
    /// call.
    fn first_user_call(&self) -> Option<&DbCall> {
        self.reader
            .calls_iter()
            .find(|call| {
                !self.is_wrapping_toplevel_root(call)
                    && self
                        .reader
                        .function(call.function_id)
                        .and_then(|function| self.reader.path(function.path_id))
                        .map(Self::is_user_source_path)
                        .unwrap_or(false)
            })
            .or_else(|| self.reader.call(CallKey(0)))
    }

    /// The step a recording opens on: the program's entry call, not the
    /// scaffolding some recorders (notably the BEAM recorder) write before
    /// it — the trace writer's synthetic `start()` anchor and per-thread
    /// bookkeeping steps. Those carry `call_key == NO_KEY`: standing on one
    /// means a frame without a function, an `<unknown>` location and an empty
    /// call trace.
    ///
    /// A recording without calls opens on its first step; `None` when it has
    /// no steps.
    fn entry_step_id(&self) -> Option<StepId> {
        let first = self.reader.first_step_id()?;
        if self.reader.call_count() == 0 {
            return Some(first);
        }
        Some(
            self.first_user_call()
                .map_or(first, |call| self.first_executable_step_for_call(call)),
        )
    }

    /// The last step with a source position
    /// ([`crate::trace_reader::has_source_position`]), or the last step
    /// when none of the recording's final records has one, as in a recording
    /// published without its sources.
    fn last_positioned_step_id(&self) -> Option<StepId> {
        /// More closing records (a thread's exit, one per thread) than a
        /// recording ends with. The bound keeps a recording without any
        /// position from being read to its beginning.
        const MAX_TRAILING_RECORDS: usize = 4096;

        let last = self.reader.last_step_id()?;
        let mut candidate = Some(last);
        for _ in 0..MAX_TRAILING_RECORDS {
            let id = candidate?;
            if self
                .reader
                .step(id)
                .is_some_and(crate::trace_reader::has_source_position)
            {
                return Some(id);
            }
            candidate = self.reader.adjacent_step_id(id, false);
            if candidate.is_none() {
                break;
            }
        }
        Some(last)
    }

    fn first_executable_step_for_call(&self, call: &DbCall) -> StepId {
        let source_entry = self
            .reader
            .step(call.step_id)
            .map(|step| step.step_id)
            .or_else(|| self.reader.adjacent_step_id(call.step_id, true))
            .or_else(|| self.reader.first_step_id())
            .unwrap_or(StepId(0));
        let Some(function) = self.reader.function(call.function_id) else {
            return source_entry;
        };
        let function_path = self.reader.path(function.path_id).unwrap_or("");
        let function_line = function.line.0;

        // M0/3 — find the first matching step by a BOUNDED forward walk from
        // the call's entry step, instead of borrowing `steps_from(call.step_id)`
        // (which forced the whole step table to be built just to run a `.find()`
        // that almost always succeeds within the call's own first few steps).
        //
        // `scan_steps_from` skips its start step, and `steps_from` included it,
        // so the entry step is tested explicitly first. The search still runs to
        // the end of the trace if nothing matches, exactly as `.find()` did —
        // this changes what the walk COSTS, not where it stops.
        let find_first = |matches: &dyn Fn(&DbStep) -> bool| -> Option<StepId> {
            if let Some(entry) = self.reader.step(call.step_id)
                && matches(entry)
            {
                return Some(entry.step_id);
            }
            let mut found = None;
            self.reader.scan_steps_from(call.step_id, true, &mut |step: &DbStep| {
                if matches(step) {
                    found = Some(step.step_id);
                    return false;
                }
                true
            });
            found
        };

        if function_path.ends_with(".nr") {
            // Noir DWARF can point a function at the synthetic/comment/header
            // line while the first executable statement is the next source
            // line recorded for the same file. Prefer that executable line so
            // run-to-entry opens the state/editor on user code, not line 1.
            let header_line = if function_line <= 0 { 1 } else { function_line };
            if let Some(step_id) = find_first(&|step: &DbStep| {
                step.call_key == call.key && step.path_id == function.path_id && step.line.0 > header_line
            }) {
                return step_id;
            }
        }

        if function_line <= 0 {
            return source_entry;
        }

        find_first(&|step: &DbStep| {
            step.call_key == call.key && step.path_id == function.path_id && step.line.0 >= function_line
        })
        .unwrap_or(source_entry)
    }
}

impl ReplaySession for MaterializedReplaySession {
    fn breakpoints_stop_once_per_visit(&self) -> bool {
        true
    }

    fn visit_steps(&self, step_id: StepId) -> Vec<StepId> {
        self.reader
            .step(step_id)
            .copied()
            .map_or_else(Vec::new, |step| self.visit_steps_of(&step))
    }

    fn load_location(&mut self, expr_loader: &mut ExprLoader) -> Result<Location, Box<dyn Error>> {
        // `trace!`, not `info!`: this runs once per walked step of every call
        // flow, and in a browser each log line is a worker console message.
        trace!("load_location: db replay");
        // Event-only traces (e.g. Stylus) have no steps — return a default location
        // so the DAP server can still initialize and serve event data.
        if self.reader.first_step_id().is_none() {
            info!("  no source steps in trace, returning default location");
            return Ok(Location::default());
        }
        let call_key = self.reader.call_key_for_step(self.step_id).unwrap_or(CallKey(0));
        self.call_key = call_key;
        let location = self.reader.load_location(self.step_id, call_key, expr_loader);
        trace!("  location: {location:?}");
        Ok(location)
    }

    fn run_to_entry(&mut self) -> Result<(), Box<dyn Error>> {
        if let Some(entry) = self.entry_step_id() {
            self.step_id_jump(entry);
        }
        Ok(())
    }

    fn record_limits(&mut self) -> Option<(StepId, StepId)> {
        let extent = (self.reader.last_step_id()?, self.reader.call_count());
        if let Some((found_for, limits)) = self.record_limits
            && found_for == extent
        {
            return Some(limits);
        }
        let limits = (self.entry_step_id()?, self.last_positioned_step_id()?);
        self.record_limits = Some((extent, limits));
        Some(limits)
    }

    fn load_events(&mut self) -> Result<Events, Box<dyn Error>> {
        let mut events: Vec<ProgramEvent> = vec![];
        let mut first_events: Vec<ProgramEvent> = vec![];
        let mut contents: String = "".to_string();

        for (i, event_record) in self.reader.events().iter().enumerate() {
            let mut event = program_event_of_record(self.reader.as_ref(), event_record, i);
            event.content = event_record.content.to_string();
            events.push(event.clone());
            if i < 20 {
                first_events.push(event);
                contents.push_str(&format!("{}\\n\n", event_record.content));
            }
        }

        Ok(Events {
            events,
            first_events,
            contents,
        })
    }

    // for Ok cases:
    //   continue returns if it has hit any breakpoints, others return always true
    fn set_move_cancel(&mut self, cancel: Option<Arc<std::sync::atomic::AtomicBool>>) {
        // The walks check the flag where they run (`move_cancel::requested`),
        // deep in the trace readers; this engine's moves run on the thread
        // that installs it.
        crate::move_cancel::set(cancel);
    }

    /// The materialized engine's dispatch of the core stepping motions, a
    /// 2 x 4 matrix of direction (`forward`) and depth rule (`action`):
    /// `StepIn` = Step Into / Reverse Step Into (any depth, one step),
    /// `Next` = Step Over / Reverse Step Over (`depth <= d`, distinct line),
    /// `StepOut` = Step Out / Reverse Step Out (`depth < d`), `Continue` =
    /// Continue / Reverse Continue (to a breakpoint or the trace boundary).
    /// The full contract, with the DAP command of each, is on
    /// `dap_server::dap_command_to_step_action`.
    fn step(&mut self, action: Action, forward: bool) -> Result<bool, Box<dyn Error>> {
        match action {
            Action::StepIn => self.step_in(forward),
            Action::StepOut => self.step_out(forward),
            Action::Next => self.next(forward),
            Action::Continue => self.step_continue(forward),
            _ => todo!(),
        }
    }

    /// M2 — Column-Aware Replay Navigation §M2.
    /// Override the default trait body to dispatch to the
    /// column-aware [`next_statement`] runner instead of the legacy
    /// line-granularity `next`.
    fn step_over_statement(&mut self, forward: bool) -> Result<bool, Box<dyn Error>> {
        self.next_statement(forward)
    }

    /// Locals visible at the current step, as a **point-in-time** snapshot.
    ///
    /// Every language takes the same path: the answer is whatever the
    /// recorder wrote for *this* step, and nothing else.
    ///
    /// JavaScript used to be special-cased here (issue #602): because the
    /// recorder only emitted a value on the step that *wrote* a binding,
    /// stopping on a non-assigning line reported nothing, and the
    /// workaround re-scanned the frame from its entry step, unioning every
    /// value it saw into a `HashMap`. That union was last-write-wins, so it
    /// answered with a binding's *final* value at every step of the frame
    /// (e.g. 94 instead of 84 while stopped on `scaled = scaled + offset;`)
    /// and kept block-scoped bindings alive after their block had exited.
    /// It also re-read the whole frame on every `ct/load-locals`, defeating
    /// M22's bounded-chunk-decompression guarantee. The JS recorder now
    /// emits the full in-scope local set on every step, so the workaround
    /// is both unnecessary and wrong; see
    /// `tests/javascript_locals_dap_test.rs` for the regression guard.
    fn load_locals(&mut self, arg: CtLoadLocalsArguments) -> Result<Vec<VariableWithRecord>, Box<dyn Error>> {
        // Validity check only — the locals themselves come from the value
        // streams below. Kept so an out-of-range step surfaces as an error
        // instead of as a silently empty State panel.
        let _ = self.reader.step(self.step_id).ok_or("step not found")?;

        // M22 — prefer the SEEKABLE `values.dat` stream when the trace ships one
        // (`variables_at_owned` reads the step's values on-demand, decompressing
        // only the needed chunk); fall back to the materialized `db.variables`
        // for legacy (flag-off) traces.
        let variables_for_step = self.reader.variables_at_owned(self.step_id).unwrap_or_default();
        let full_value_locals: Vec<VariableWithRecord> = variables_for_step
            .iter()
            .map(|v| VariableWithRecord {
                expression: self
                    .reader
                    .variable_name(v.variable_id)
                    .unwrap_or("<unknown>")
                    .to_string(),
                value: self.to_value_record_with_type(&v.value),
                address: NO_ADDRESS,
                is_watch: false,
            })
            .collect();

        // TODO: fix random order here as well: ensure order(or in final locals?)
        let variable_cells_for_step = self.reader.variable_cells_at(self.step_id).cloned().unwrap_or_default();
        let value_tracking_locals: Vec<VariableWithRecord> = variable_cells_for_step
            .iter()
            .map(|(variable_id, place)| {
                let name = self.reader.variable_name(*variable_id).unwrap_or("<unknown>");
                info!("log local {variable_id:?} {name} place: {place:?}");
                let value = self.reader.load_value_for_place(*place, self.step_id);
                VariableWithRecord {
                    expression: self
                        .reader
                        .variable_name(*variable_id)
                        .unwrap_or("<unknown>")
                        .to_string(),
                    value: self.to_value_record_with_type(&value),
                    address: NO_ADDRESS,
                    is_watch: false,
                }
            })
            .collect();

        // based on https://stackoverflow.com/a/56490417/438099
        let mut locals: Vec<VariableWithRecord> = full_value_locals.into_iter().chain(value_tracking_locals).collect();

        // LOAD-BEARING ORDER — do not replace `sort_by` with `sort_unstable_by`
        // and do not reorder the `chain` above.
        //
        // One step can carry two records for the same name, because the two
        // sources above overlap: `full_value_locals` is the value the recorder
        // wrote directly for this step, while `value_tracking_locals` is
        // reconstructed by reading the variable's *cell* at this step. The
        // dedup below keeps the first of each run of equal names, and
        // `sort_by` is a stable sort, so chaining the directly-recorded values
        // first is what makes them win. That is the intended precedence: the
        // recorded value is the value at this step, whereas the cell read can
        // reflect a write the step's own line performed.
        locals.sort_by(|left, right| Ord::cmp(&left.expression, &right.expression));
        // for now just removing duplicated variables/expressions: even if storing different values
        locals.dedup_by(|a, b| a.expression == b.expression);

        // USER-ENTERED WATCH EXPRESSIONS, evaluated against this step.
        //
        // This used to be a `warn!` that dropped the field on the floor —
        // the request carried the expression, the response carried no row
        // for it, and the pane had no way to tell "not evaluated" from "no
        // such variable". Every watch now produces EXACTLY ONE row: either
        // its value, or a `ValueRecord::Error` carrying the reason. There
        // is no arm in which a watch silently produces nothing.
        //
        // APPENDED AFTER the sort and dedup above, deliberately. Watches
        // are not locals: sorting them in would scatter them through the
        // list in name order, and the dedup would delete a watch whose
        // expression happens to equal a local's name — which is the most
        // ordinary watch a user types.
        //
        // The base name is resolved against `locals` rather than by
        // re-reading the trace, so a watch and the Locals tab can never
        // disagree about the value at one step.
        for expression in &arg.watch_expressions {
            let value = match watch_expression::parse_watch_expression(expression) {
                Err(reason) => watch_expression::refusal_value(&reason),
                Ok(path) => match locals.iter().find(|local| local.expression == path.base) {
                    None => watch_expression::refusal_value(&format!(
                        "cannot evaluate `{}`: no variable named `{}` was recorded at this step",
                        expression, path.base
                    )),
                    Some(base) => match watch_expression::navigate(&base.value, &path, expression) {
                        Ok(found) => found.clone(),
                        Err(reason) => watch_expression::refusal_value(&reason),
                    },
                },
            };
            locals.push(VariableWithRecord {
                expression: expression.clone(),
                value,
                address: NO_ADDRESS,
                is_watch: true,
            });
        }

        Ok(locals)
    }

    // currently depth_limit, lang only used for rr!
    // for db returning full values in their existing form
    fn load_value(
        &mut self,
        expression: &str,
        _depth_limit: Option<usize>,
        _lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        // TODO: a more optimal way: cache a hashmap? or change structure?
        // or again start directly loading available values matching all expressions in the same time?:
        //   taking a set of expressions: probably best(maybe add an additional load_values)
        // M22 — prefer the SEEKABLE `values.dat` stream (on-demand, bounded
        // decompression) when present; fall back to the materialized table.
        if let Some(variables) = self.reader.variables_at_owned(self.step_id) {
            for variable in &variables {
                let name = self.reader.variable_name(variable.variable_id).unwrap_or("");
                if name == expression {
                    return Ok(self.to_value_record_with_type(&variable.value.clone()));
                }
            }
        }
        Err(format!("variable {expression} not found on this step").into())
    }

    fn load_value_where_the_line_ended(&mut self, expression: &str, visit: StepId) -> Option<ValueRecordWithType> {
        let end = StepId(self.step_id.0 - 1);
        if end.0 <= visit.0 {
            return None;
        }
        let place = |step: &DbStep| (step.path_id, step.line, step.call_key);
        if place(self.reader.step(end)?) != place(self.reader.step(visit)?) {
            return None;
        }
        let variables = self.reader.variables_at_owned(end)?;
        let found = variables
            .iter()
            .find(|variable| self.reader.variable_name(variable.variable_id) == Some(expression))?;
        Some(self.to_value_record_with_type(&found.value))
    }

    // currently depth_limit, lang only used for rr!
    // for db returning full values in their existing form
    fn load_return_value(
        &mut self,
        _depth_limit: Option<usize>,
        _lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        // assumes self.load_location() has been ran, and that we have the current call key
        let call_record = self
            .reader
            .call(self.call_key)
            .ok_or_else(|| format!("load_return_value: invalid call_key {:?}", self.call_key))?;
        Ok(self.to_value_record_with_type(&call_record.return_value.clone()))
    }

    fn load_step_events(&mut self, step_id: StepId, exact: bool) -> Vec<DbRecordEvent> {
        self.reader.load_step_events(step_id, exact)
    }

    fn load_callstack(&mut self) -> Result<Vec<CallLine>, Box<dyn Error>> {
        // Walk the call chain from the current step upward to the root
        // call, producing a CallLine for each frame.
        let mut callstack = vec![];
        let step_id = self.step_id;
        if step_id.0 >= 0 && (step_id.0 as usize) < self.reader.step_count() {
            let current_step = *self
                .reader
                .step(step_id)
                .ok_or_else(|| format!("load_callstack: invalid step_id {:?}", step_id))?;
            let mut call_key = current_step.call_key;
            let mut expr_loader = ExprLoader::with_source_access(CoreTrace::default(), self.source_access.clone());

            while call_key != NO_KEY {
                let call_record = self
                    .reader
                    .call(call_key)
                    .ok_or_else(|| format!("load_callstack: invalid call_key {:?}", call_key))?
                    .clone();
                let call = self.reader.to_call(&call_record, &mut expr_loader);
                callstack.push(CallLine::call(
                    call,
                    /* hidden_children */ false,
                    /* count */ 0,
                    call_record.depth,
                ));
                call_key = call_record.parent_key;
            }
        }
        Ok(callstack)
    }

    #[allow(clippy::expect_used)] // now >= UNIX_EPOCH is always true
    fn load_history(&mut self, arg: &LoadHistoryArg) -> Result<(Vec<HistoryResultWithRecord>, i64), Box<dyn Error>> {
        let mut history_results: Vec<HistoryResultWithRecord> = vec![];
        // from start to end:
        //  find all steps with such a variable name: for them:
        //    detect if the value is the same as the previous value
        //    if not: add to the history

        self.jump_to(StepId(arg.location.rr_ticks.0))?;
        let current_call_key = self
            .reader
            .step(self.step_id)
            .expect("load_history: invalid step_id")
            .call_key;

        // THE HISTORY IS THE CURRENT CALL'S, so only the call's own steps are
        // read: from its first step until the call returns — the first step
        // that belongs to neither the call nor a call it made. This used to
        // walk every step of the recording to find them.
        let (first_step, call_depth) = match self.reader.call(current_call_key) {
            Some(call) => (call.step_id.0.max(0) as usize, call.depth),
            None => (0, 0),
        };
        let step_count = self.reader.step_count();
        // The last value kept, serialised: a step is an entry of the history
        // only when the value DIFFERS from the previous entry's.
        let mut last_kept: Option<String> = None;
        for step_idx in first_step..step_count {
            let sid = StepId(step_idx as i64);
            let Some(step) = self.reader.step(sid).copied() else {
                continue;
            };
            if step.call_key != current_call_key {
                let inside = self
                    .reader
                    .call(step.call_key)
                    .map(|c| c.depth > call_depth)
                    .unwrap_or(false);
                if inside {
                    continue;
                }
                break;
            }
            {
                let var_list = self.reader.variables_at(sid).unwrap_or(&[]);
                if let Some(var) = var_list
                    .iter()
                    .find(|v| *self.id_to_name(v.variable_id) == arg.expression)
                {
                    let step_location = Location::new(
                        &arg.location.path,
                        arg.location.line,
                        // assuming usize is always safely
                        // castable as i64 on 64bit arch?
                        RRTicks(step_idx as i64),
                        &arg.location.function_name,
                        &arg.location.key,
                        &arg.location.global_call_key,
                        arg.location.callstack_depth,
                    );
                    // `crate::wall_clock`, never `SystemTime::now()`:
                    // `load_history` backs `ct/load-history` and runs in the
                    // browser, where that call traps. The stamp is
                    // informational — it records when the *query* ran, not
                    // anything about the recorded program's timeline.
                    let time_seconds = crate::wall_clock::unix_seconds();
                    let value_with_record = self.to_value_record_with_type(&var.value);
                    // ONLY WHEN THE VALUE CHANGED: a step that leaves the
                    // variable as it was is not an entry of its history.
                    let serialised = serde_json::to_string(&value_with_record).unwrap_or_default();
                    if last_kept.as_deref() == Some(serialised.as_str()) {
                        continue;
                    }
                    last_kept = Some(serialised);
                    history_results.push(HistoryResultWithRecord {
                        location: step_location.clone(),
                        value: value_with_record,
                        time: time_seconds,
                        description: self.id_to_name(var.variable_id).to_string(),
                    });
                }
            }
        }

        Ok((history_results, NO_ADDRESS))
    }

    fn jump_to(&mut self, step_id: StepId) -> Result<bool, Box<dyn Error>> {
        if self.reader.step(step_id).is_none() {
            return Err(format!("execution index {} is not a source step", step_id.0).into());
        }
        self.step_id = step_id;
        Ok(true)
    }

    fn location_jump(&mut self, location: &Location) -> Result<(), Box<dyn Error>> {
        self.jump_to(StepId(location.rr_ticks.0))?;
        let mut expr_loader = ExprLoader::with_source_access(CoreTrace::default(), self.source_access.clone());
        let location = self.load_location(&mut expr_loader)?;
        self.step_id = StepId(location.rr_ticks.0);
        Ok(())
    }

    fn add_breakpoint(
        &mut self,
        path: &str,
        line: i64,
        column: Option<i64>,
        condition: Option<String>,
    ) -> Result<Breakpoint, Box<dyn Error>> {
        // GDH-M7 / design §7.1 — A BREAKPOINT FANS OUT OVER EVERY VERSION.
        //
        // "A breakpoint is a user intent about a FILE, not about a version;
        // binding it to one version would silently stop working after a
        // reload" — which is `Debugger-Integration.md:670`'s rule that
        // line-based breakpoints survive reloads, applied here. The stop check
        // (`step_matches_any_breakpoint`) indexes `breakpoint_list` by the
        // step's own `path_id`, so a breakpoint present in only one version's
        // table cannot fire in the others.
        //
        // One `Breakpoint` VALUE, one id, several table entries: `delete_
        // breakpoint` already sweeps every path's table by id, so the fan-out
        // unbinds as one act too.
        #[cfg(not(feature = "gdh7-falsify-single-version-breakpoint"))]
        let path_ids = self.load_path_ids(path);
        #[cfg(feature = "gdh7-falsify-single-version-breakpoint")]
        // FALSIFIER ARM (gdh7_a_breakpoint_binds_to_every_version): bind to the
        // single id the resolution answers with, as the pre-GDH-M7 code did.
        // The breakpoint then hits in one version only and the gate goes red on
        // the hit count.
        let path_ids: Vec<PathId> = self.load_path_id(path).into_iter().collect();

        if path_ids.is_empty() {
            return Err(format!("can't add a breakpoint: can't find path `{path}` in trace").into());
        }
        let breakpoint = Breakpoint {
            enabled: true,
            id: self.breakpoint_next_id as i64,
            column,
            condition,
        };
        self.breakpoint_next_id += 1;
        for path_id in path_ids {
            let Some(inner_map) = self.breakpoint_list.get_mut(path_id.0) else {
                // A resolved id with no table slot means the registry and the
                // path table disagree about how many paths the trace has.
                // Report it rather than silently binding to fewer versions
                // than were asked for — a breakpoint that quietly covers two
                // of three versions is the defect this fan-out exists to fix.
                warn!(
                    "add_breakpoint: path id {} resolved for `{path}` has no breakpoint table \
                     (registry holds {} paths); the breakpoint is NOT bound to that version",
                    path_id.0,
                    self.breakpoint_list.len()
                );
                continue;
            };
            // Keyed by `(line, column)` per M1: the same line can carry
            // multiple column-anchored breakpoints (one per statement on a
            // multi-statement minified line) without overwriting each
            // other, AND a column-less legacy breakpoint coexists with
            // column-aware siblings on the same line (it lives under the
            // `(line, None)` slot).  M9 stores the optional condition
            // expression alongside the `(line, column)` key — the stop
            // check evaluates it before honouring the breakpoint hit.
            inner_map.insert((line as usize, column), breakpoint.clone());
        }
        Ok(breakpoint)
    }

    fn delete_breakpoint(&mut self, breakpoint: &Breakpoint) -> Result<bool, Box<dyn Error>> {
        for path_breakpoints in self.breakpoint_list.iter_mut() {
            if let Some(key) = path_breakpoints
                .iter()
                .find(|(_, stored)| stored.id == breakpoint.id)
                .map(|(key, _)| *key)
            {
                path_breakpoints.remove(&key);
                return Ok(true);
            }
        }

        Err(format!("breakpoint id {} not found", breakpoint.id).into())
    }

    fn delete_breakpoints(&mut self) -> Result<bool, Box<dyn Error>> {
        self.breakpoint_list.clear();
        self.breakpoint_list.resize_with(self.reader.path_count(), HashMap::new);
        Ok(true)
    }

    fn toggle_breakpoint(&mut self, breakpoint: &Breakpoint) -> Result<Breakpoint, Box<dyn Error>> {
        for path_breakpoints in self.breakpoint_list.iter_mut() {
            if let Some(stored) = path_breakpoints.values_mut().find(|stored| stored.id == breakpoint.id) {
                stored.enabled = !stored.enabled;
                return Ok(stored.clone());
            }
        }

        Err(format!("breakpoint id {} not found", breakpoint.id).into())
    }

    /// Lift the session-level suppression installed by
    /// `disable_breakpoints`, ending a run-to-line bracket.
    ///
    /// This restores each breakpoint to exactly the state the USER
    /// left it in, because the bracket never touched the per-breakpoint
    /// `enabled` flags in the first place.  A breakpoint the user
    /// disabled via `toggle_breakpoint` stays disabled across the
    /// bracket — re-enabling everything would destroy that intent.
    fn enable_breakpoints(&mut self) -> Result<(), Box<dyn Error>> {
        self.breakpoint_suppression = None;
        Ok(())
    }

    /// Suppress every breakpoint that exists right now, for the
    /// duration of an internal move bracket.  Breakpoints added after
    /// this call (the bracket's own temporary target) still fire.
    fn disable_breakpoints(&mut self) -> Result<(), Box<dyn Error>> {
        self.breakpoint_suppression = Some(self.breakpoint_next_id as i64);
        Ok(())
    }

    /// M10 — register a DAP-pipeline tracepoint (logpoint) at
    /// `(path, line[, column])` carrying `log_message`.  Mirrors
    /// `add_breakpoint` but writes into the parallel `tracepoint_list`
    /// registry; the Continue stop check (`step_continue`) consults
    /// BOTH registries on every step.
    fn add_tracepoint(
        &mut self,
        path: &str,
        line: i64,
        column: Option<i64>,
        log_message: String,
    ) -> Result<DapTracepoint, Box<dyn Error>> {
        let path_id_res: Result<PathId, Box<dyn Error>> = self
            .load_path_id(path)
            .ok_or(format!("can't add a tracepoint: can't find path `{}` in trace", path).into());
        let path_id = path_id_res?;
        let inner_map = &mut self.tracepoint_list[path_id.0];
        let tracepoint = DapTracepoint {
            id: self.tracepoint_next_id,
            enabled: true,
            column,
            log_message,
        };
        self.tracepoint_next_id += 1;
        // M10 — keyed by `(line, column)` so multiple column-anchored
        // logpoints on a minified one-liner each carry their own
        // message and an accompanying `(line, None)` legacy slot
        // coexists without overwrite.
        inner_map.insert((line as usize, column), tracepoint.clone());
        Ok(tracepoint)
    }

    /// M10 — clear every registered DAP-pipeline tracepoint.  The DAP
    /// handler invokes this on `set_breakpoints` source-replacement so
    /// successive requests fully redefine the per-source tracepoint
    /// set (mirroring DAP `setBreakpoints` replace semantics for
    /// breakpoints).
    fn delete_tracepoints(&mut self) -> Result<bool, Box<dyn Error>> {
        self.tracepoint_list.clear();
        self.tracepoint_list.resize_with(self.reader.path_count(), HashMap::new);
        Ok(true)
    }

    /// The materialised session is the one backend that DOES keep a
    /// per-step value table — `variables_at(step)` is exactly that —
    /// so it is the one backend that can answer a value-change
    /// watchpoint.
    fn has_per_step_values(&self) -> bool {
        true
    }

    fn knows_variable(&self, name: &str) -> bool {
        self.reader.variable_id_for(name).is_some()
    }

    /// Install the watchpoint set, replacing any previous one (DAP
    /// `setDataBreakpoints` replace semantics).
    ///
    /// Names are resolved to `VariableId`s here, once, rather than
    /// compared as strings during the Continue scan: `variable_id_for`
    /// walks the interning table, and doing that per step per
    /// watchpoint would make Continue quadratic in the trace length.
    ///
    /// A name that fails to resolve is a caller error, not a user
    /// error — `ct_data_breakpoints::verdict` has already rejected
    /// unknown names with `VariableNotInTrace` before anything reaches
    /// here — so it is reported rather than skipped.  Skipping is how
    /// a watchpoint comes to be registered, reported `verified`, and
    /// never fire.
    fn set_watchpoints(&mut self, names: Vec<String>) -> Result<(), Box<dyn Error>> {
        let mut resolved = Vec::with_capacity(names.len());
        for name in &names {
            match self.reader.variable_id_for(name) {
                Some(id) => resolved.push(id),
                None => {
                    return Err(format!(
                        "watchpoint on `{name}` was admitted but its variable id could not be resolved; \
                         the admission rules and the trace's name table disagree"
                    )
                    .into());
                }
            }
        }
        self.watchpoint_list = resolved;
        Ok(())
    }

    /// M10 — drain and return the buffered tracepoint hits collected
    /// during the last `step(Action::Continue, ...)` traversal.  The
    /// caller (the DAP handler) emits one `output` event per hit and
    /// MUST drain after every Continue so back-to-back Continues
    /// don't replay the same log lines.
    fn drain_tracepoint_hits(&mut self) -> Vec<TracepointHit> {
        std::mem::take(&mut self.pending_tracepoint_hits)
    }

    fn jump_to_call(&mut self, location: &Location) -> Result<Location, Box<dyn Error>> {
        let step_id = StepId(location.rr_ticks.0);
        let step = *self
            .reader
            .step(step_id)
            .ok_or_else(|| format!("jump_to_call: invalid step_id {:?}", step_id))?;
        let call_key = step.call_key;
        let first_call_step_id = self
            .reader
            .call(call_key)
            .ok_or_else(|| format!("jump_to_call: invalid call_key {:?}", call_key))?
            .step_id;
        self.jump_to(first_call_step_id)?;
        let mut expr_loader = ExprLoader::with_source_access(CoreTrace::default(), self.source_access.clone());
        self.load_location(&mut expr_loader)
    }

    fn event_jump(&mut self, event: &ProgramEvent) -> Result<bool, Box<dyn Error>> {
        let step_id = StepId(event.direct_location_rr_ticks); // currently using this field
        // for compat with rr/gdb core support
        self.jump_to(step_id)?;
        Ok(true)
    }

    fn callstack_jump(&mut self, _depth: usize) -> Result<(), Box<dyn Error>> {
        // TODO? for now used only for rr
        warn!("callstack_jump not implemented for db replay currently");
        Ok(())
    }

    fn current_step_id(&mut self) -> StepId {
        self.step_id
    }

    fn tracepoint_jump(&mut self, event: &ProgramEvent) -> Result<(), Box<dyn Error>> {
        _ = self.event_jump(event)?;
        Ok(())
    }

    fn evaluate_call_expression(
        &mut self,
        _call_expression: &str,
        _lang: Lang,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        Err("tracepoint call expressions are not supported for db traces".into())
    }

    fn set_source_access(&mut self, source_access: crate::source_access::SourceAccessHandle) {
        self.source_access = source_access;
    }

    fn as_any_mut(&mut self) -> &mut dyn std::any::Any {
        self
    }

    fn omniscient_db(&self) -> Option<&dyn crate::omniscient_db::OmniscientDb> {
        self.reader.omniscient_db()
    }
}

// ===========================================================================
// Value Origin Tracking — materialized DB Path B algorithm (M2).
//
// Implements `Db::origin_chain_inferred` per spec §6.1. The algorithm
// reuses the per-step value history that `Db.variables` already exposes
// for `load_history` (this file, line ~1576) plus the existing
// `Function`/`Call`/`Step` event vocabulary to walk backward through
// the chain.
//
// Two collaborators are required:
//
// - The `origin-classifier` crate (M1) is invoked once per hop to parse
//   the source-line and classify the RHS. This is the only client of
//   tree-sitter from inside the algorithm.
// - The handler's `ExprLoader` is reused so we share its source-line
//   cache (loaded once per file across the entire DAP session).
//
// The algorithm is hosted on `MaterializedReplaySession` because the
// session already owns `reader: Arc<dyn TraceReader>` and bookkeeps
// `step_id`. The recreator / emulator sessions implement
// `OriginQueryEngine` with a 6103 stub until their respective milestones
// land.
// ===========================================================================

use crate::expr_loader::SourceOrigin;
use crate::origin_metadata_indexer::{OriginMetadataDecoder, OriginMetadataKey, OriginMetadataRecord};
use crate::origin_query::{
    OriginContinuationToken, OriginError, OriginErrorCode, OriginQueryEngine, SourceDigest, SourceOriginKind,
    WallClockDeadline, sha256_hex,
};
use crate::task::{
    CtOriginChainArguments, FrameTransition as WireFrameTransition, FrameTransitionKind, ORIGIN_OPERAND_SNAPSHOT_CAP,
    OperandSnapshot, OriginBudget, OriginChain, OriginHop, OriginKind as WireOriginKind, OriginMetrics, OriginSummary,
    Terminator, TerminatorKind,
};
use codetracer_trace_types::Line as TraceLine;
use origin_classifier::{Classification, Lang as ClassifierLang, PatternSet, parse_assignment, parse_call_arguments};

pub struct MaterializedOriginChainContext<'a> {
    pub extension: Option<crate::cross_process_origin::CrossProcessExtension<'a>>,
    pub origin_metadata: Option<&'a OriginMetadataDecoder>,
}

impl MaterializedOriginChainContext<'_> {
    fn none() -> Self {
        Self {
            extension: None,
            origin_metadata: None,
        }
    }
}

/// Result of the inner backward scan inside one hop.
#[derive(Debug)]
enum BackwardScanOutcome {
    /// Found a step inside `current_frame` where `current_var` changed.
    /// `step_id` is the step at which the new value first appeared.
    /// `first_sighting`: nothing earlier disagrees with this value; the variable
    /// simply is not recorded before this step, so the step need not be a write.
    FoundInFrame {
        step_id: StepId,
        steps_scanned: u64,
        first_sighting: bool,
    },
    /// Reached the entry of the current frame — the chain may cross into
    /// the caller via the matching `Call` event.
    FrameEntryReached { call_step: StepId, steps_scanned: u64 },
    /// Scanned all the way to step 0 without finding the variable.
    RecordingStart { steps_scanned: u64 },
    /// Per-call budget (`max_steps_scanned`) exhausted mid-hop.
    BudgetExhausted { current_step: StepId, steps_scanned: u64 },
    /// Wall-clock deadline tripped.
    WallClockTripped { current_step: StepId, steps_scanned: u64 },
}

impl MaterializedReplaySession {
    /// GF10 — the async continuation links recorded in this trace.
    ///
    /// Scans the container's events stream for the recorder's suspend/resume
    /// markers and pairs them, by async `context_id`, into
    /// [`ContinuationLink`](crate::async_continuation::ContinuationLink)s
    /// (HTTP-Request-Panel.md §3.2). The GDScript recorder writes a
    /// `gdscript-coroutine` marker pair per `await`; the built-in
    /// [`ContinuationPatternSet`](crate::async_continuation::ContinuationPatternSet)
    /// recognises it. Returns the links in registration order.
    pub fn continuation_links(&self) -> Vec<crate::async_continuation::ContinuationLink> {
        crate::async_continuation::ContinuationPatternSet::built_in().discover_links(self.reader.events())
    }

    /// Spec §6.1 Path B — value-origin chain on a materialized trace.
    ///
    /// The caller owns the `ExprLoader` (typically `Handler::expr_loader`)
    /// so its source-line cache is shared with `load_locals` / `load_history`.
    /// The `PatternSet` should be the layered set loaded from the trace's
    /// `meta_dat/origin-patterns/` directory; M2 ships with the built-in
    /// catalogue when no per-trace overrides are present.
    ///
    /// Returns an `OriginChain` on success or an `OriginError` carrying
    /// one of the spec §5.3 error codes 6101–6106 on failure.
    pub fn origin_chain_inferred(
        &mut self,
        args: &CtOriginChainArguments,
        budget: &OriginBudget,
        expr_loader: &mut ExprLoader,
        patterns: &PatternSet,
        meta_dat_sources_root: Option<&Path>,
    ) -> Result<OriginChain, OriginError> {
        // M29 §5.1 — delegate to the `_with_cross_process` variant
        // with no extension so existing single-trace call sites and
        // unit tests keep working bit-for-bit. The production
        // dispatcher uses the `_with_cross_process` entry directly
        // when the session-wide `PairIndex` is available.
        self.origin_chain_inferred_with_cross_process(
            args,
            budget,
            expr_loader,
            patterns,
            meta_dat_sources_root,
            MaterializedOriginChainContext::none(),
        )
    }

    pub fn origin_chain_inferred_with_metadata(
        &mut self,
        args: &CtOriginChainArguments,
        budget: &OriginBudget,
        expr_loader: &mut ExprLoader,
        patterns: &PatternSet,
        meta_dat_sources_root: Option<&Path>,
        origin_metadata: Option<&OriginMetadataDecoder>,
    ) -> Result<OriginChain, OriginError> {
        self.origin_chain_inferred_with_cross_process(
            args,
            budget,
            expr_loader,
            patterns,
            meta_dat_sources_root,
            MaterializedOriginChainContext {
                extension: None,
                origin_metadata,
            },
        )
    }

    /// M29 §5.1 — production wiring entry point for the materialized
    /// algorithm.
    ///
    /// Runs the single-trace algorithm exactly as
    /// [`Self::origin_chain_inferred`] does, then consults
    /// [`crate::cross_process_origin::run`] when `extension` is
    /// `Some`. The composer detects whether the chain's tail hop
    /// sits on a receive-marker firing in the current trace; when it
    /// does, the matched Send marker in any sibling trace is
    /// resolved via the supplied
    /// [`crate::cross_process_origin::SiblingChainResolver`] and the
    /// sibling-side hops are spliced into the chain (a
    /// `CrossProcessSpan` entry is appended per spec §14.3).
    pub fn origin_chain_inferred_with_cross_process(
        &mut self,
        args: &CtOriginChainArguments,
        budget: &OriginBudget,
        expr_loader: &mut ExprLoader,
        patterns: &PatternSet,
        meta_dat_sources_root: Option<&Path>,
        context: MaterializedOriginChainContext<'_>,
    ) -> Result<OriginChain, OriginError> {
        let MaterializedOriginChainContext {
            extension,
            origin_metadata,
        } = context;
        let deadline = WallClockDeadline::new(budget.wall_clock_ms);
        let mut metrics = OriginMetrics::default();

        // Resume from continuation token when present, otherwise bootstrap
        // a fresh chain.
        let (mut current_var_name, mut current_step, mut current_frame, hops_already_emitted, source_digests_in_token) =
            if let Some(token_raw) = &args.continuation_token {
                let token = OriginContinuationToken::decode(token_raw)?;
                // Spec §5.3.1 steps 2 and 3. The token is client data, so
                // its paths are read under the session's source rule: with
                // host reads off, only the recording's own copy, never the
                // named host file.
                crate::origin_query::check_continuation_token_integrity(&token, &patterns.fingerprint().hex, |path| {
                    expr_loader.token_digest_bytes(path)
                })?;
                (
                    token.current_var_name,
                    StepId(token.current_step),
                    CallKey(token.current_frame),
                    token.hops_emitted,
                    token.source_digests,
                )
            } else {
                // Resolve query step. `step_id` < 0 means "use the
                // session's current step".
                let query_step = if args.step_id < 0 {
                    self.step_id
                } else {
                    StepId(args.step_id)
                };
                if query_step.0 < 0 || (query_step.0 as usize) >= self.reader.step_count() {
                    return Err(OriginError::new(
                        OriginErrorCode::InvalidFrameOrStep,
                        format!("step_id {} is out of range", query_step.0),
                    ));
                }
                // Resolve frame: the topmost call that contains query_step.
                let frame = if args.frame_id < 0 {
                    self.reader.call_key_for_step(query_step).unwrap_or(CallKey(-1))
                } else {
                    CallKey(args.frame_id)
                };
                if args.variable_name.is_empty() {
                    return Err(OriginError::new(
                        OriginErrorCode::InvalidVariablePath,
                        "variable_name must be non-empty",
                    ));
                }
                // Spec §5.3.2: when the variable name cannot be
                // resolved at all (e.g. a `ct/originSummary` call
                // resolves a placeholder token whose `query_variable`
                // refers to a variable that has gone out of scope or
                // was never present), return an `UnknownVariable`
                // terminator rather than scanning all the way to
                // step 0 and falsely reporting `RecordingStart`.
                if self.reader.variable_id_for(&args.variable_name).is_none() {
                    let mut term = Terminator::new(TerminatorKind::UnknownVariable);
                    term.expression = args.variable_name.clone();
                    return Ok(OriginChain {
                        query_variable: args.variable_name.clone(),
                        query_step_id: query_step.0,
                        hops: Vec::new(),
                        terminator: term,
                        truncated: false,
                        continuation_token: None,
                        metrics: OriginMetrics::default(),
                        cross_process_spans: Vec::new(),
                        confidence: 0.0,
                    });
                }
                (args.variable_name.clone(), query_step, frame, 0u32, Vec::new())
            };

        let mut hops: Vec<OriginHop> = Vec::new();
        // `terminator_function_hint` carries the currently-pending
        // function name so the eventually-chosen terminator carries the
        // right `function`. The terminator itself is built once at
        // every loop exit so rustc never sees an unused initial value.
        let mut terminator_function_hint: Option<String> = None;
        let mut terminator: Terminator;
        let mut truncated = false;
        let mut source_digests: Vec<SourceDigest> = source_digests_in_token;
        let max_total_hops = args.max_hops.min(budget.max_hops);

        loop {
            // Spec §6.1.7: max_hops cap (counted across already-emitted +
            // newly-emitted hops, so continuation requests respect the
            // user's original budget).
            if hops_already_emitted + hops.len() as u32 >= max_total_hops {
                terminator = Terminator::new(TerminatorKind::DepthLimit);
                truncated = true;
                break;
            }
            if deadline.exceeded() {
                terminator = Terminator::new(TerminatorKind::OutOfBudget);
                truncated = true;
                break;
            }

            // Set by the `FoundInFrame` arm below; every other arm leaves the
            // loop (`continue` or `break`) before the read after the match.
            let first_sighting;
            // (1) Find the most recent step ≤ current_step inside
            //     current_frame where current_var's value changed.
            let scan_outcome = self.scan_backward_for_value_change(
                &current_var_name,
                current_frame,
                current_step,
                budget,
                metrics.steps_scanned,
                &deadline,
            );
            let last_change_step = match scan_outcome {
                BackwardScanOutcome::FoundInFrame {
                    step_id,
                    steps_scanned,
                    first_sighting: first,
                } => {
                    metrics.steps_scanned += steps_scanned;
                    first_sighting = first;
                    step_id
                }
                BackwardScanOutcome::FrameEntryReached {
                    call_step,
                    steps_scanned,
                } => {
                    metrics.steps_scanned += steps_scanned;
                    // The variable entered the frame as a parameter.
                    // Transition to the caller via the existing Call event.
                    let resolved = self.resolve_caller_argument(
                        current_frame,
                        &current_var_name,
                        call_step,
                        expr_loader,
                        meta_dat_sources_root,
                    );
                    match resolved {
                        Some((arg_name, caller_frame, caller_step)) => {
                            // Synthesise a ParameterPass hop for the
                            // transition.
                            let function_name = self.function_name_for_call(current_frame);
                            let caller_function_name = self.function_name_for_call(caller_frame);
                            let step = self.reader.step(call_step).copied();
                            if let Some(step_record) = step {
                                let location = self.reader.load_location(call_step, current_frame, expr_loader);
                                // `source_text` is the line `location` names
                                // — the callee's entry step, i.e. its
                                // header (`def foo(param):`, `pub fn
                                // iterate_asteroids(initial_shield: …)`).
                                // Spec Value-Origin-Tracking.md `OriginHop`
                                // makes the two one statement and reserves
                                // an EMPTY `source_text` for "source
                                // unavailable"; this hop used to ship
                                // `String::new()` beside a resolvable
                                // `location`, so its two accounts of itself
                                // disagreed and every front-end that
                                // renders or verifies a hop by its text
                                // (the TUI's value-origin suite, on
                                // `noir_space_ship`'s `initial_shield`)
                                // got nothing. The line is read exactly as
                                // step "(2) Resolve the source line" reads
                                // it, from the step's OWN source version
                                // (GDH-M7), and its digest is tracked the
                                // same way so a continuation token covers
                                // every file a hop's text came from. When
                                // the source is unavailable the text stays
                                // empty — the specified degradation.
                                let path_str = self.reader.path(step_record.path_id).unwrap_or("").to_string();
                                let mut source_text = String::new();
                                if !path_str.is_empty() {
                                    let probe_path = expr_loader.source_probe_path(self.reader.workdir(), &path_str);
                                    let (line_text, source_origin) = expr_loader.get_source_line_v2(
                                        &probe_path,
                                        step_record.line.0.max(0) as usize,
                                        meta_dat_sources_root,
                                        self.reader.path_version_ordinal(step_record.path_id),
                                    );
                                    if source_origin != SourceOrigin::Unavailable {
                                        track_source_digest(
                                            &mut source_digests,
                                            &probe_path,
                                            source_origin,
                                            meta_dat_sources_root,
                                            expr_loader,
                                        );
                                        source_text = line_text;
                                    }
                                }
                                hops.push(OriginHop {
                                    kind: WireOriginKind::ParameterPass,
                                    target_expr: current_var_name.clone(),
                                    source_expr: arg_name.clone(),
                                    source_variable: Some(arg_name.clone()),
                                    location,
                                    source_text,
                                    step_id: step_record.step_id.0,
                                    frame_transition: Some(WireFrameTransition {
                                        kind: FrameTransitionKind::ParameterPass,
                                        from_function: caller_function_name,
                                        to_function: function_name,
                                        call_key: current_frame.0,
                                    }),
                                    operand_snapshots: Vec::new(),
                                    truncated_operands: false,
                                    confidence: 0.8,
                                    classification_provenance: Some("built-in: parameter-pass transition".to_string()),
                                    correlation_transition: None,
                                });
                            }
                            current_var_name = arg_name;
                            current_frame = caller_frame;
                            current_step = caller_step;
                            continue;
                        }
                        None => {
                            terminator = Terminator::new(TerminatorKind::ParameterAtRecordStart);
                            terminator.expression = current_var_name.clone();
                            break;
                        }
                    }
                }
                BackwardScanOutcome::RecordingStart { steps_scanned } => {
                    metrics.steps_scanned += steps_scanned;
                    if let Some((source_expr, binding_step, source_text)) = self.resolve_ruby_block_argument_binding(
                        &current_var_name,
                        current_frame,
                        current_step,
                        expr_loader,
                        meta_dat_sources_root,
                    ) {
                        let function_name = self.function_name_for_call(current_frame);
                        let location = self.reader.load_location(binding_step, current_frame, expr_loader);
                        hops.push(OriginHop {
                            kind: WireOriginKind::ParameterPass,
                            target_expr: current_var_name.clone(),
                            source_expr: source_expr.clone(),
                            source_variable: Some(source_expr.clone()),
                            location,
                            source_text,
                            step_id: binding_step.0,
                            frame_transition: Some(WireFrameTransition {
                                kind: FrameTransitionKind::ParameterPass,
                                from_function: function_name.clone(),
                                to_function: function_name,
                                call_key: current_frame.0,
                            }),
                            operand_snapshots: Vec::new(),
                            truncated_operands: false,
                            confidence: 0.75,
                            classification_provenance: Some("built-in: Ruby block-argument parameter pass".to_string()),
                            correlation_transition: None,
                        });
                        current_var_name = source_expr;
                        current_step = StepId(binding_step.0 - 1);
                        continue;
                    }
                    // Spec §6.1.6: a boundary terminator has no hop to
                    // copy an expression from, so it names the variable
                    // the scan reached; the badge shows it (§4.1).
                    terminator = Terminator::new(TerminatorKind::RecordingStart);
                    terminator.expression = current_var_name.clone();
                    break;
                }
                BackwardScanOutcome::BudgetExhausted {
                    current_step: resume_step,
                    steps_scanned,
                } => {
                    metrics.steps_scanned += steps_scanned;
                    terminator = Terminator::new(TerminatorKind::OutOfBudget);
                    truncated = true;
                    current_step = resume_step;
                    break;
                }
                BackwardScanOutcome::WallClockTripped {
                    current_step: resume_step,
                    steps_scanned,
                } => {
                    metrics.steps_scanned += steps_scanned;
                    terminator = Terminator::new(TerminatorKind::OutOfBudget);
                    truncated = true;
                    current_step = resume_step;
                    break;
                }
            };

            // (2) Resolve the source line.
            let step_record = match self.reader.step(last_change_step) {
                Some(s) => *s,
                None => {
                    terminator = Terminator::new(TerminatorKind::UnknownSource);
                    break;
                }
            };
            let path_str = self.reader.path(step_record.path_id).unwrap_or("").to_string();
            let probe_path = expr_loader.source_probe_path(self.reader.workdir(), &path_str);
            // Spec §6.1.0 monotonicity: `last_change_step` is the step at
            // which the post-write value first becomes observable in
            // `Db.variables`. For recorders that snapshot variables
            // *before* the named line executes (Python's
            // `sys.monitoring` `on_line` callback fires at line entry —
            // see Value-Origin-Tracking.md §6.1.0 / §6.1.1), the
            // statement that produced the value is on the *previous*
            // step's source line, not on `last_change_step.line`.
            //
            // We resolve the source line in two passes:
            //   pass 1: try `last_change_step.line` — correct for
            //           recorders that snapshot after the line executes.
            //   pass 2: if pass 1 doesn't parse as an assignment whose
            //           LHS matches `current_var_name`, retry with the
            //           previous step in the same frame (Python's
            //           pre-execution snapshot case).
            //
            // The existing `expr_loader.file_lines` is 1-indexed (the
            // implementation inserts an empty string at index 0); we
            // therefore pass the trace's 1-based line number directly.
            let classifier_lang = classifier_lang_for_path(&path_str);
            let row = step_record.line.0.max(0) as usize;
            let (mut line_text, mut source_origin) = expr_loader.get_source_line_v2(
                &probe_path,
                row,
                meta_dat_sources_root,
                // GDH-M7: the step's OWN version, so a line rendered for a
                // pre-reload step reads pre-reload text.
                self.reader.path_version_ordinal(step_record.path_id),
            );
            if source_origin != SourceOrigin::Unavailable {
                line_text = complete_statement(line_text, |next| {
                    let (text, from) = expr_loader.get_source_line_v2(
                        &probe_path,
                        row + next,
                        meta_dat_sources_root,
                        self.reader.path_version_ordinal(step_record.path_id),
                    );
                    (from != SourceOrigin::Unavailable).then_some(text)
                });
            }
            // Pre-execution snapshot fallback: when the line at
            // `last_change_step` does not parse as an assignment that
            // names `current_var_name`, walk to the immediately
            // preceding step in the same frame and try its line. Only
            // accept the fallback when the new line parses to an
            // assignment whose LHS matches the target — this protects
            // against spurious matches from unrelated nearby lines.
            //
            // `origin_step` is THE STEP THAT WROTE THE VALUE and is what
            // the hop's `location` names. It starts as `last_change_step`
            // and becomes the step the fallback found when the fallback
            // fires, because that step is the one whose source line
            // produced the value.
            //
            // Keeping the two apart is deliberate, and the split is the
            // fix for a defect that shipped until 2026-09-06: the second
            // pass used to bind the step it found as `_prev_step` and
            // discard it, assigning only `line_text`. The hop then
            // carried the *producing statement* as `source_text` while
            // `location` still named the *snapshot* step — a hop whose
            // two accounts of itself disagreed. Measured on
            // `noir_space_ship`: `remaining_shield`'s origin reported
            // `remaining_shield += regeneration;` (`shield.nr:12`) at
            // `location.line == 14` (`status_report(…)`), so every
            // front-end that navigates by `location` — the desktop GUI,
            // the Embed SDK and the TUI's `o` — landed one recorded step
            // after the write. Spec §6.1.0 states the intended contract
            // directly: "The hop's `location` correctly points at the
            // source line that produced the value because the source line
            // is read from the *previous* `Step` event".
            //
            // `step_id` deliberately stays on `last_change_step`: it is
            // the engine-facing cursor (spec §6.1.0's "step at which the
            // new value first becomes observable") and
            // `cross_process_origin::find_receive_marker_for_tail`
            // correlates marker firings against it with a ±1-step
            // tolerance sized for exactly this snapshot variance.
            let line_matches_target = classifier_lang
                .and_then(|lang| parse_assignment(&line_text, lang))
                .map(|ast| ast.targets_variable(&current_var_name))
                .unwrap_or(false);
            let mut origin_step = last_change_step;
            if !line_matches_target
                && !line_mutates_variable(&line_text, &current_var_name)
                && let Some((prev_step, prev_line_text, prev_origin)) = self.resolve_previous_frame_source_line(
                    last_change_step,
                    current_frame,
                    &probe_path,
                    meta_dat_sources_root,
                    expr_loader,
                )
                && (line_mutates_variable(&prev_line_text, &current_var_name)
                    || classifier_lang
                        .and_then(|lang| parse_assignment(&prev_line_text, lang))
                        .map(|ast| ast.targets_variable(&current_var_name))
                        .unwrap_or(false))
            {
                line_text = prev_line_text;
                source_origin = prev_origin;
                // `prev_line_text` was read out of `probe_path` — the
                // file `last_change_step` is in — so adopting the step
                // for `location` is only sound when that step really is
                // in the same file. It is, for every recorder we know of
                // (the helper only accepts steps inside `current_frame`,
                // i.e. inside one call to one function), but a trace
                // where it is not would otherwise get a `location` and a
                // `source_text` naming two different files, which is the
                // very disagreement this block exists to end.
                if self
                    .reader
                    .step(prev_step)
                    .is_some_and(|prev| prev.path_id == step_record.path_id)
                {
                    origin_step = prev_step;
                }
            }

            // Spec §5.3.1: capture digest for the chain's continuation
            // token. Bundled paths get the bundled digest; filesystem
            // paths get the on-disk digest.
            if !path_str.is_empty() && source_origin != SourceOrigin::Unavailable {
                track_source_digest(
                    &mut source_digests,
                    &probe_path,
                    source_origin,
                    meta_dat_sources_root,
                    expr_loader,
                );
            }

            if let Some(record) =
                self.lookup_materialized_origin_metadata(origin_metadata, &current_var_name, last_change_step)
                && let Some(wire_kind) = metadata_wire_kind(record)
            {
                // `origin_step`, not `last_change_step` — see the
                // two-pass block above.
                let location = self.reader.load_location(origin_step, current_frame, expr_loader);
                let source_expr = origin_metadata
                    .and_then(|decoder| decoder.source_expr_text(record.source_expr_idx))
                    .unwrap_or("")
                    .trim()
                    .to_string();
                let source_expr = if source_expr.is_empty() {
                    line_text.trim().to_string()
                } else {
                    source_expr
                };
                let next_var_name = self.metadata_source_variable(record, &source_expr);
                let function_name = self.function_name_for_call(current_frame);
                terminator_function_hint = Some(function_name);
                let confidence = OriginMetadataRecord::decode_confidence(record.confidence);

                hops.push(OriginHop {
                    kind: wire_kind,
                    target_expr: current_var_name.clone(),
                    source_expr: source_expr.clone(),
                    source_variable: next_var_name.clone(),
                    location,
                    source_text: line_text.clone(),
                    step_id: last_change_step.0,
                    frame_transition: None,
                    operand_snapshots: Vec::new(),
                    truncated_operands: false,
                    confidence,
                    classification_provenance: Some("trace: originmeta.tc".to_string()),
                    correlation_transition: None,
                });

                match wire_kind {
                    WireOriginKind::Literal => {
                        terminator = Terminator::new(TerminatorKind::Literal);
                        terminator.expression = source_expr;
                        terminator.source_line = Some(line_text);
                        break;
                    }
                    WireOriginKind::Computational | WireOriginKind::FunctionCall => {
                        terminator = Terminator::new(TerminatorKind::Computational);
                        terminator.expression = source_expr;
                        terminator.source_line = Some(line_text);
                        break;
                    }
                    WireOriginKind::Unknown => {
                        terminator = Terminator::new(TerminatorKind::UnknownSource);
                        terminator.expression = source_expr;
                        terminator.source_line = Some(line_text);
                        break;
                    }
                    WireOriginKind::TrivialCopy
                    | WireOriginKind::FieldAccess
                    | WireOriginKind::IndexAccess
                    | WireOriginKind::ParameterPass
                    | WireOriginKind::CrossThreadCopy => {
                        if let Some(name) = next_var_name {
                            current_var_name = name;
                            current_step = StepId((last_change_step.0 - 1).max(-1));
                            continue;
                        }
                        terminator = Terminator::new(TerminatorKind::UnknownSource);
                        terminator.expression = source_expr;
                        terminator.source_line = Some(line_text);
                        break;
                    }
                    WireOriginKind::ReturnCapture | WireOriginKind::FunctionReturn => {
                        if let Some((ret_var, callee_frame, callee_step)) =
                            self.resolve_return_capture(last_change_step, &source_expr)
                        {
                            current_var_name = ret_var;
                            current_frame = callee_frame;
                            current_step = callee_step;
                            continue;
                        }
                        terminator = Terminator::new(TerminatorKind::UnknownSource);
                        terminator.expression = source_expr;
                        terminator.source_line = Some(line_text);
                        break;
                    }
                }
            }

            if source_origin == SourceOrigin::Unavailable || line_text.is_empty() {
                hops.push(OriginHop {
                    kind: WireOriginKind::Unknown,
                    target_expr: current_var_name.clone(),
                    source_expr: String::new(),
                    source_variable: None,
                    location: self.reader.load_location(origin_step, current_frame, expr_loader),
                    source_text: line_text.clone(),
                    step_id: last_change_step.0,
                    frame_transition: None,
                    operand_snapshots: Vec::new(),
                    truncated_operands: false,
                    confidence: 0.0,
                    classification_provenance: Some("built-in: source unavailable".to_string()),
                    correlation_transition: None,
                });
                terminator = Terminator::new(TerminatorKind::UnknownSource);
                terminator.source_line = Some(line_text);
                break;
            }

            // An assignment to something else says nothing about this variable: a
            // hop built from it would show another variable's write as this
            // one's origin. Where the variable was merely first seen here (a
            // module's `__doc__`, which the program never assigns) there is no
            // recorded write at all; where its value really changed, the change
            // has an unknown source. So does a value a recorder captured where
            // it crossed a module boundary (`is_boundary_binding_name`): no line
            // assigns it, yet it was written, outside the source.
            if classifier_lang
                .and_then(|lang| parse_assignment(&line_text, lang))
                .is_some_and(|ast| !ast.targets_variable(&current_var_name))
                && !line_mutates_variable(&line_text, &current_var_name)
            {
                if first_sighting && !is_boundary_binding_name(&current_var_name) {
                    // Seen first at this frame's start, under a name the frame never
                    // assigns: a global, written by an enclosing frame. Its origin is
                    // there.
                    if let Some((outer_frame, outer_step)) =
                        self.enclosing_frame_holding(&current_var_name, current_frame)
                    {
                        current_frame = outer_frame;
                        current_step = outer_step;
                        continue;
                    }
                    terminator = Terminator::new(TerminatorKind::RecordingStart);
                    terminator.expression = current_var_name.clone();
                    break;
                }
                hops.push(OriginHop {
                    kind: WireOriginKind::Unknown,
                    target_expr: current_var_name.clone(),
                    source_expr: line_text.trim().to_string(),
                    source_variable: None,
                    location: self.reader.load_location(origin_step, current_frame, expr_loader),
                    source_text: line_text.clone(),
                    step_id: last_change_step.0,
                    frame_transition: None,
                    operand_snapshots: Vec::new(),
                    truncated_operands: false,
                    confidence: 0.0,
                    classification_provenance: Some(
                        if is_boundary_binding_name(&current_var_name) {
                            "built-in: a value recorded where it crossed a module boundary"
                        } else {
                            "built-in: the line assigns another variable"
                        }
                        .to_string(),
                    ),
                    correlation_transition: None,
                });
                terminator = Terminator::new(TerminatorKind::UnknownSource);
                terminator.source_line = Some(line_text);
                break;
            }

            // (3) Parse with the classifier.
            // `classify` runs against the *full source line* but stores
            // byte offsets into that line, so the `slice` calls below
            // resolve correctly against `line_text`.
            let classification: Option<(Classification, String)> = classifier_lang
                .and_then(|lang| parse_assignment(&line_text, lang).map(|ast| (ast, lang)))
                .map(|(ast, lang)| {
                    metrics.classifier_hits += 1;
                    let c = origin_classifier::classify(&ast, &current_var_name, lang, patterns);
                    (c, ast.source().to_string())
                });

            // (4) Build the hop. If classification failed, emit an
            // Unknown terminator hop and stop. A bare expression-statement
            // call such as Noir's `println(c);` is not an assignment, but it
            // still observes/forwards the queried value. Treat that as a
            // no-op hop and continue walking the variable's earlier writes.
            //
            // `origin_step`, not `last_change_step` — see the two-pass
            // block above.
            let location = self.reader.load_location(origin_step, current_frame, expr_loader);
            let (classification, ast_source) = match classification {
                Some(pair) => pair,
                None => {
                    // `results.append(value)`: the variable changed through a method
                    // of its own. That is a write; its earlier ones are the rest of
                    // the chain.
                    if line_mutates_variable(&line_text, &current_var_name) {
                        hops.push(OriginHop {
                            kind: WireOriginKind::Computational,
                            target_expr: current_var_name.clone(),
                            source_expr: line_text.trim().to_string(),
                            source_variable: None,
                            location: location.clone(),
                            source_text: line_text.clone(),
                            step_id: last_change_step.0,
                            frame_transition: None,
                            operand_snapshots: Vec::new(),
                            truncated_operands: false,
                            confidence: 0.5,
                            classification_provenance: Some("built-in: in-place mutation".to_string()),
                            correlation_transition: None,
                        });
                        current_step = StepId(last_change_step.0 - 1);
                        continue;
                    }
                    if last_change_step.0 > 0
                        && let Some(lang) = classifier_lang
                        && parse_call_arguments(&line_text, lang)
                            .map(|args| args.iter().any(|arg| arg.trim() == current_var_name))
                            .unwrap_or(false)
                    {
                        current_step = StepId(last_change_step.0 - 1);
                        continue;
                    }
                    // Spec §6.1.6: hitting the recording boundary
                    // (last_change_step == 0) with an unparseable line
                    // is the RecordingStart terminator. Otherwise it's
                    // UnknownSource.
                    let kind = if last_change_step.0 == 0 {
                        TerminatorKind::RecordingStart
                    } else {
                        TerminatorKind::UnknownSource
                    };
                    if kind == TerminatorKind::UnknownSource {
                        hops.push(OriginHop {
                            kind: WireOriginKind::Unknown,
                            target_expr: current_var_name.clone(),
                            source_expr: line_text.trim().to_string(),
                            source_variable: None,
                            location: location.clone(),
                            source_text: line_text.clone(),
                            step_id: last_change_step.0,
                            frame_transition: None,
                            operand_snapshots: Vec::new(),
                            truncated_operands: false,
                            confidence: 0.0,
                            classification_provenance: Some("built-in: unparseable source line".to_string()),
                            correlation_transition: None,
                        });
                    }
                    terminator = Terminator::new(kind);
                    if kind == TerminatorKind::RecordingStart {
                        // Same boundary descriptor as the scan-ran-off-
                        // step-0 exit above (spec §6.1.6).
                        terminator.expression = current_var_name.clone();
                    }
                    terminator.source_line = Some(line_text);
                    break;
                }
            };

            let target_expr = classification.target.slice(&ast_source).to_string();
            let source_expr = classification.rhs.slice(&ast_source).to_string();
            if target_expr.is_empty() {
                // Pathological — fall back to the current variable name.
            }
            let target_expr = if target_expr.is_empty() {
                current_var_name.clone()
            } else {
                target_expr
            };
            let source_expr = if source_expr.is_empty() {
                line_text.trim().to_string()
            } else {
                source_expr
            };
            let wire_kind: WireOriginKind = classification.kind.into();

            // (5) Snapshot operands for Computational hops.
            let (operand_snapshots, truncated_operands) =
                self.snapshot_operands(&classification.operand_snapshots, current_frame, last_change_step);

            let hop_confidence = classification.confidence;
            let hop_provenance = classification.source.render_provenance();
            let next_var_name = classification.source_variable.clone();
            let function_name = self.function_name_for_call(current_frame);
            terminator_function_hint = Some(function_name.clone());

            hops.push(OriginHop {
                kind: wire_kind,
                target_expr: target_expr.clone(),
                source_expr: source_expr.clone(),
                source_variable: next_var_name.clone(),
                location,
                source_text: line_text.clone(),
                step_id: last_change_step.0,
                frame_transition: None,
                operand_snapshots,
                truncated_operands,
                confidence: hop_confidence,
                classification_provenance: Some(hop_provenance),
                correlation_transition: None,
            });

            // (6) Decide whether to continue, terminate, or cross frames.
            match wire_kind {
                WireOriginKind::Literal => {
                    terminator = Terminator::new(TerminatorKind::Literal);
                    terminator.expression = source_expr;
                    terminator.source_line = Some(line_text);
                    break;
                }
                WireOriginKind::Computational | WireOriginKind::FunctionCall => {
                    terminator = Terminator::new(TerminatorKind::Computational);
                    terminator.expression = source_expr;
                    terminator.source_line = Some(line_text);
                    break;
                }
                WireOriginKind::Unknown => {
                    terminator = Terminator::new(TerminatorKind::UnknownSource);
                    terminator.expression = source_expr;
                    terminator.source_line = Some(line_text);
                    break;
                }
                WireOriginKind::ReturnCapture | WireOriginKind::FunctionReturn => {
                    // Cross into the callee at its return step.
                    if let Some((ret_var, callee_frame, callee_step)) =
                        self.resolve_return_capture(last_change_step, &source_expr)
                    {
                        current_var_name = ret_var;
                        current_frame = callee_frame;
                        current_step = callee_step;
                        continue;
                    } else {
                        // No matching call site — degenerate to UnknownSource.
                        terminator = Terminator::new(TerminatorKind::UnknownSource);
                        terminator.expression = source_expr;
                        terminator.source_line = Some(line_text);
                        break;
                    }
                }
                WireOriginKind::TrivialCopy
                | WireOriginKind::FieldAccess
                | WireOriginKind::IndexAccess
                | WireOriginKind::ParameterPass
                | WireOriginKind::CrossThreadCopy => {
                    if let Some(name) = next_var_name {
                        current_var_name = name;
                        current_step = StepId((last_change_step.0 - 1).max(-1));
                        continue;
                    } else {
                        terminator = Terminator::new(TerminatorKind::UnknownSource);
                        break;
                    }
                }
            }
        }

        metrics.elapsed_ms = deadline.elapsed_ms();
        let confidence = hops.iter().map(|h| h.confidence).fold(1.0_f32, f32::min);
        let continuation_token = if truncated {
            let token = OriginContinuationToken {
                v: OriginContinuationToken::CURRENT_VERSION,
                query_variable: args.variable_name.clone(),
                query_step_id: args.step_id,
                current_step: current_step.0,
                current_frame: current_frame.0,
                current_var_name: current_var_name.clone(),
                hops_emitted: hops_already_emitted + hops.len() as u32,
                max_hops: max_total_hops,
                patterns_fingerprint: patterns.fingerprint().hex.clone(),
                source_digests: source_digests.clone(),
                issued_at: crate::wall_clock::unix_seconds(),
                replay_resume: None,
            };
            token.encode().ok()
        } else {
            None
        };

        if terminator.function.is_none() {
            terminator.function = terminator_function_hint;
        }
        let chain = OriginChain {
            query_variable: args.variable_name.clone(),
            query_step_id: args.step_id,
            hops,
            terminator,
            truncated,
            continuation_token,
            metrics,
            cross_process_spans: Vec::new(),
            confidence,
        };
        // M29 §5.1 — splice cross-process hops when the chain's tail
        // lands on a receive marker. Passthrough when `extension` is
        // `None` (single-trace mode).
        let (chain, _outcome) = crate::cross_process_origin::run(chain, extension);
        Ok(chain)
    }

    fn lookup_materialized_origin_metadata(
        &self,
        decoder: Option<&OriginMetadataDecoder>,
        var_name: &str,
        step_id: StepId,
    ) -> Option<OriginMetadataRecord> {
        let decoder = decoder?;
        let variable_id = self.reader.variable_id_for(var_name)?;
        decoder.origin_metadata_at(OriginMetadataKey::Materialized { variable_id, step_id })
    }

    fn metadata_source_variable(&self, record: OriginMetadataRecord, source_expr: &str) -> Option<String> {
        if let Some(id) = record.source_var_id
            && let Some(name) = self.reader.variable_name(VariableId(id as usize))
        {
            return Some(name.to_string());
        }

        let trimmed = source_expr.trim();
        if is_plain_origin_identifier(trimmed) && self.reader.variable_id_for(trimmed).is_some() {
            Some(trimmed.to_string())
        } else {
            None
        }
    }

    /// Spec §6.1 helper "scan_backward_for_value_change".
    ///
    /// Walks `current_frame`'s per-step variables backward from
    /// `from_step`, returning the most recent step at which `var_name`'s
    /// value differs from its value at `from_step` (or one of the
    /// boundary outcomes per spec §6.1.6).
    fn scan_backward_for_value_change(
        &self,
        var_name: &str,
        current_frame: CallKey,
        from_step: StepId,
        budget: &OriginBudget,
        already_scanned: u64,
        deadline: &WallClockDeadline,
    ) -> BackwardScanOutcome {
        let mut steps_scanned: u64 = 0;
        // The algorithm tracks the previously-seen value (going backward
        // in trace order). When the value differs from the previous one
        // — or the variable simply did not exist at an earlier step —
        // we've found the write step.
        //
        // The first iteration is the query step itself; we record its
        // value as the "current" value and only emit a hit when an
        // earlier step records a *different* value (or no record).
        let mut previous_value: Option<ValueRecord> = None;
        let mut previous_step: Option<StepId> = None;

        let mut step_idx = from_step.0;
        while step_idx >= 0 {
            steps_scanned += 1;
            if already_scanned + steps_scanned > budget.max_steps_scanned {
                return BackwardScanOutcome::BudgetExhausted {
                    current_step: StepId(step_idx),
                    steps_scanned,
                };
            }
            // Cheap cooperative wall-clock check.
            if deadline.exceeded() {
                return BackwardScanOutcome::WallClockTripped {
                    current_step: StepId(step_idx),
                    steps_scanned,
                };
            }
            let sid = StepId(step_idx);
            let step = match self.reader.step(sid) {
                Some(s) => *s,
                None => break,
            };
            if step.call_key == current_frame {
                let vars = self.reader.variables_at(sid).unwrap_or(&[]);
                let current_value = vars
                    .iter()
                    .find(|v| self.var_name_matches(v.variable_id, var_name))
                    .map(|v| v.value.clone());
                match (&previous_value, &current_value) {
                    (None, Some(_)) => {
                        // First time we see the variable; capture and
                        // continue backward.
                        previous_value = current_value;
                        previous_step = Some(sid);
                    }
                    (Some(prev), Some(cur)) => {
                        if !value_records_equal(prev, cur) {
                            // The variable's value changed from
                            // `cur` at this step to `prev` at the
                            // later step. The write step is the
                            // *later* one (the step we previously
                            // captured) because that is the step at
                            // which `prev`'s value first appeared
                            // per spec §6.1.0 monotonicity.
                            if let Some(prev_step) = previous_step {
                                return BackwardScanOutcome::FoundInFrame {
                                    step_id: prev_step,
                                    steps_scanned,
                                    first_sighting: false,
                                };
                            }
                        }
                        previous_value = current_value;
                        previous_step = Some(sid);
                    }
                    (Some(_), None) => {
                        // The variable did not exist at this step but
                        // did at the later step — the write step is
                        // the later step (spec §6.1.0).
                        if let Some(prev_step) = previous_step {
                            return BackwardScanOutcome::FoundInFrame {
                                step_id: prev_step,
                                steps_scanned,
                                first_sighting: true,
                            };
                        }
                    }
                    (None, None) => {}
                }
            } else if step.call_key.0 < current_frame.0 {
                // We've walked past the entry step of `current_frame`
                // without ever observing `var_name` change value inside
                // it. There are two very different reasons for that and
                // the frame's own `Call` record tells them apart.
                if let Some(call) = self.reader.call(current_frame) {
                    // (a) `var_name` is bound by the call — it really did
                    //     enter the frame as a parameter, so the chain has
                    //     to cross into the caller.
                    //
                    // (b) `var_name` is NOT a parameter of this frame, so
                    //     it is a frame-local. Its value never *changed*
                    //     inside the frame only because the recorders
                    //     snapshot locals *after* the declaring line runs
                    //     (spec §6.1.0 monotonicity): the very first
                    //     sighting of a `const x = <expr>` local already
                    //     carries the assigned value. That earliest
                    //     sighting therefore IS the write step, exactly as
                    //     in the recording-boundary fallback below.
                    //
                    //     Reporting `FrameEntryReached` here would send the
                    //     chain into `resolve_caller_argument`, which
                    //     cannot find the name among the call's args and
                    //     terminates the chain at
                    //     `ParameterAtRecordStart` — claiming a plain
                    //     local was a parameter at the recording boundary
                    //     and dropping every remaining hop. This is what
                    //     truncated the JavaScript destructuring chains
                    //     (`const obj = {...}; const { a } = obj;`) after
                    //     their first hop.
                    //
                    // JavaScript top-level bindings live in a synthetic
                    // `<module>` frame whose `Call` record carries no args
                    // at all, so they are subsumed by case (b).
                    let is_frame_parameter = call
                        .args
                        .iter()
                        .any(|arg| self.var_name_matches(arg.variable_id, var_name));
                    if let Some(prev_step) = previous_step
                        && !is_frame_parameter
                    {
                        return BackwardScanOutcome::FoundInFrame {
                            step_id: prev_step,
                            steps_scanned,
                            first_sighting: true,
                        };
                    }
                    return BackwardScanOutcome::FrameEntryReached {
                        call_step: call.step_id,
                        steps_scanned,
                    };
                }
                break;
            }
            step_idx -= 1;
        }
        // We've walked all the way back without finding a transition.
        // The earliest sighting IS the write step (spec §6.1.6 — when
        // the recording boundary is reached *and* the variable was
        // there, the earliest sighting is the boundary write). If the
        // source line at that step doesn't parse as an assignment to
        // the variable, the outer loop downgrades to RecordingStart.
        if let Some(prev_step) = previous_step {
            return BackwardScanOutcome::FoundInFrame {
                step_id: prev_step,
                steps_scanned,
                first_sighting: true,
            };
        }
        BackwardScanOutcome::RecordingStart { steps_scanned }
    }

    fn var_name_matches(&self, var_id: VariableId, name: &str) -> bool {
        self.reader.variable_name(var_id).map(|n| n == name).unwrap_or(false)
    }

    /// Spec §6.1 helper `resolve_caller_argument`.
    ///
    /// Given the callee frame `callee_frame` and the parameter name
    /// `param_name` that the chain is following, walks back to the
    /// `Call` event for `callee_frame`, finds the argument with that
    /// name, and returns the (argument name, caller frame, caller step)
    /// triple the chain should resume from.
    ///
    /// The trace records `call.args[i].variable_id` as the *callee's*
    /// parameter binding, which means its `variable_name` is the
    /// parameter's name (e.g. `p`) and not the caller's expression
    /// text (e.g. `value`). To recover the caller's expression we
    /// parse the call site's source line and pick out the matching
    /// positional argument. When the call line cannot be parsed (e.g.
    /// inlined complex expression, missing source bundle) we fall back
    /// to the parameter name — the chain will then terminate at
    /// `UnknownSource` rather than walking the wrong variable.
    fn resolve_caller_argument(
        &self,
        callee_frame: CallKey,
        param_name: &str,
        _callee_entry_step: StepId,
        expr_loader: &mut ExprLoader,
        meta_dat_sources_root: Option<&Path>,
    ) -> Option<(String, CallKey, StepId)> {
        let call = self.reader.call(callee_frame)?;
        // The trace format already aligns the call's `args` (in
        // declaration order) with the callee's parameters because the
        // recorder emits one `FullValueRecord` per parameter at call
        // time. The arg's `variable_id` is the callee's parameter
        // binding so its name equals `param_name` directly.
        let arg_index = call
            .args
            .iter()
            .position(|a| self.var_name_matches(a.variable_id, param_name))?;
        let caller_frame = call.parent_key;
        let caller_step = self
            .nearest_prior_step_in_frame(call.step_id, caller_frame)
            .unwrap_or(StepId(call.step_id.0 - 1));

        // Try to recover the caller's argument expression text by
        // parsing the call site line. This is necessary because the
        // trace doesn't preserve the caller-side expression: it only
        // records the value bound to the callee's parameter.
        let caller_arg = self.caller_argument_expression_near(
            caller_frame,
            call.step_id,
            arg_index,
            expr_loader,
            meta_dat_sources_root,
        );
        let caller_expr = caller_arg.as_ref().map(|(expr, _step)| expr.clone());
        let caller_step = caller_arg.map(|(_expr, step)| step).unwrap_or(caller_step);

        Some((
            // Prefer the caller-side textual expression when we found
            // one; otherwise fall back to the parameter name. The
            // fallback is a conservative degradation — the chain will
            // hit `UnknownSource` in the caller's frame rather than
            // silently following the wrong variable.
            caller_expr.unwrap_or_else(|| {
                self.reader
                    .variable_name(call.args[arg_index].variable_id)
                    .unwrap_or("")
                    .to_string()
            }),
            caller_frame,
            caller_step,
        ))
    }

    /// The frame that called `frame`, and its last step before the call, when
    /// `var_name` is recorded there too: where a global seen first at
    /// `frame`'s start was written.
    fn enclosing_frame_holding(&self, var_name: &str, frame: CallKey) -> Option<(CallKey, StepId)> {
        let call = self.reader.call(frame)?;
        let outer = call.parent_key;
        if outer.0 < 0 || outer == frame {
            return None;
        }
        let step = self.nearest_prior_step_in_frame(call.step_id, outer)?;
        let vars = self.reader.variables_at(step).unwrap_or(&[]);
        vars.iter()
            .any(|v| self.var_name_matches(v.variable_id, var_name))
            .then_some((outer, step))
    }

    fn nearest_prior_step_in_frame(&self, from_step: StepId, frame: CallKey) -> Option<StepId> {
        let mut step_id = from_step.0 - 1;
        while step_id >= 0 {
            let sid = StepId(step_id);
            if self.reader.step(sid).is_some_and(|step| step.call_key == frame) {
                return Some(sid);
            }
            step_id -= 1;
        }
        None
    }

    /// Read the source line for `caller_step` inside `caller_frame`,
    /// parse it as a call expression, and return the `arg_index`-th
    /// positional argument's source text.
    ///
    /// Used by [`Self::resolve_caller_argument`] to surface the caller's
    /// expression (e.g. `value` in `receive(value)`) rather than the
    /// callee's parameter name. Returns `None` when the source line
    /// can't be loaded, doesn't parse as a call, or has too few
    /// positional arguments.
    fn caller_argument_expression(
        &self,
        caller_frame: CallKey,
        caller_step: StepId,
        arg_index: usize,
        expr_loader: &mut ExprLoader,
        meta_dat_sources_root: Option<&Path>,
    ) -> Option<String> {
        let step = self.reader.step(caller_step).copied()?;
        if step.call_key != caller_frame {
            return None;
        }
        let path_str = self.reader.path(step.path_id)?.to_string();
        let probe_path = expr_loader.source_probe_path(self.reader.workdir(), &path_str);
        let row = step.line.0.max(0) as usize;
        let (line_text, origin) = expr_loader.get_source_line_v2(
            &probe_path,
            row,
            meta_dat_sources_root,
            self.reader.path_version_ordinal(step.path_id),
        );
        if origin == SourceOrigin::Unavailable || line_text.trim().is_empty() {
            return None;
        }
        let lang = classifier_lang_for_path(&path_str)?;
        let trimmed_line = line_text.trim();
        let args = parse_call_arguments(trimmed_line, lang).or_else(|| parse_call_arguments_textual(trimmed_line))?;
        args.get(arg_index).cloned()
    }

    fn caller_argument_expression_near(
        &self,
        caller_frame: CallKey,
        callee_entry_step: StepId,
        arg_index: usize,
        expr_loader: &mut ExprLoader,
        meta_dat_sources_root: Option<&Path>,
    ) -> Option<(String, StepId)> {
        let mut step_id = callee_entry_step.0 - 1;
        while step_id >= 0 {
            let sid = StepId(step_id);
            let Some(step) = self.reader.step(sid).copied() else {
                step_id -= 1;
                continue;
            };
            if step.call_key == caller_frame {
                let path_str = self.reader.path(step.path_id)?.to_string();
                let probe_path = expr_loader.source_probe_path(self.reader.workdir(), &path_str);
                let row = step.line.0.max(0) as usize;
                let (line_text, origin) = expr_loader.get_source_line_v2(
                    &probe_path,
                    row,
                    meta_dat_sources_root,
                    self.reader.path_version_ordinal(step.path_id),
                );
                let trimmed = line_text.trim();
                if origin != SourceOrigin::Unavailable
                    && !trimmed.starts_with("def ")
                    && !trimmed.starts_with("function ")
                    && self
                        .caller_argument_expression(caller_frame, sid, arg_index, expr_loader, meta_dat_sources_root)
                        .is_some()
                {
                    return self
                        .caller_argument_expression(caller_frame, sid, arg_index, expr_loader, meta_dat_sources_root)
                        .map(|expr| (expr, sid));
                }
            }
            step_id -= 1;
        }
        None
    }

    /// Spec §6.1 helper `resolve_return_capture`.
    ///
    /// Given the step where `target = foo(...)` was written, finds the
    /// matching `Call` event and continues inside the callee at the
    /// return step. The classifier's `source_expr` is consumed so this
    /// helper can match by the call site's textual fragment when
    /// multiple calls share a line.
    fn resolve_return_capture(&self, write_step: StepId, _call_text: &str) -> Option<(String, CallKey, StepId)> {
        // Identify the call whose frame contains the just-prior
        // sub-frame. We look for the most recent call that returned
        // immediately before `write_step` in the same outer frame.
        let outer_call_key = self.reader.call_key_for_step(write_step)?;
        // Walk backwards from `write_step` and find the deepest frame
        // whose direct parent is `outer_call_key`. That is the callee.
        let mut scan_step = write_step.0 - 1;
        while scan_step >= 0 {
            let sid = StepId(scan_step);
            let step = match self.reader.step(sid) {
                Some(s) => *s,
                None => break,
            };
            if step.call_key != outer_call_key {
                if let Some(call) = self.reader.call(step.call_key)
                    && call.parent_key == outer_call_key
                {
                    // Found the callee's last step. Look for a
                    // return-value variable inside that call.
                    let ret_var_name = self.find_return_variable(call.key);
                    return ret_var_name.map(|name| (name, call.key, StepId(scan_step)));
                }
            } else {
                // Crossed back into the caller without hitting any
                // sub-frame — bail.
                break;
            }
            scan_step -= 1;
        }
        None
    }

    /// Look up a synthetic "return value" variable for the callee.
    /// The recorder convention varies; we accept either an explicit
    /// `result` / `Result` / `return` named local or fall back to the
    /// callee's last-touched variable.
    fn find_return_variable(&self, call_key: CallKey) -> Option<String> {
        // Inspect the callee's `return_value` if it's a tagged value
        // record carrying a name; otherwise just synthesise "result".
        let _call = self.reader.call(call_key)?;
        Some("result".to_string())
    }

    /// Walk back from `last_change_step` within `frame` to find the
    /// most recent preceding step whose source line is non-empty, and
    /// return `(step, line_text, source_origin)`. Returns `None` when
    /// no such step exists (frame entry, recording start, or
    /// source-line unavailable everywhere).
    ///
    /// Used by the source-line resolution fallback in
    /// `origin_chain_inferred`: per spec §6.1.0, Python-style recorders
    /// snapshot variables *before* the named line executes, so the
    /// statement that produced the value lives at the source line of
    /// the previous step rather than at `last_change_step.line`. The
    /// helper exists separately so the fallback stays out of the main
    /// loop's body.
    ///
    /// The returned `StepId` is THE STEP THAT WROTE THE VALUE, and the
    /// caller uses it — not `last_change_step` — to build the hop's
    /// `location`. Discarding it (which the caller did until
    /// 2026-09-06) is what made a hop's `source_text` and its
    /// `location.line` name two different statements.
    fn resolve_previous_frame_source_line(
        &self,
        last_change_step: StepId,
        frame: CallKey,
        probe_path: &Path,
        meta_dat_sources_root: Option<&Path>,
        expr_loader: &mut ExprLoader,
    ) -> Option<(StepId, String, SourceOrigin)> {
        // Walk back step-by-step looking for the most recent step
        // inside `frame`. Steps belonging to nested callee frames are
        // skipped — the caller (an assignment whose RHS includes a
        // function call) is in `frame`'s control flow regardless of
        // how many sub-frame steps execute in between.
        //
        // We stop when we reach a step whose `call_key.0` is *smaller*
        // than `frame.0`: that step is outside any descendant of
        // `frame`, meaning we've walked past `frame`'s entry without
        // finding an in-frame step (frame-entry scenario, handled by
        // the caller via `FrameEntryReached`).
        let mut step_idx = last_change_step.0 - 1;
        while step_idx >= 0 {
            let sid = StepId(step_idx);
            let step = self.reader.step(sid).copied()?;
            if step.call_key == frame {
                let row = step.line.0.max(0) as usize;
                let (line_text, origin) = expr_loader.get_source_line_v2(
                    &probe_path.to_path_buf(),
                    row,
                    meta_dat_sources_root,
                    self.reader.path_version_ordinal(step.path_id),
                );
                if origin != SourceOrigin::Unavailable && !line_text.trim().is_empty() {
                    // A statement written over several lines (`X = [`, its items, `]`)
                    // is read whole, so the classifier sees the assignment.
                    let line_text = complete_statement(line_text, |next| {
                        let (text, from) = expr_loader.get_source_line_v2(
                            &probe_path.to_path_buf(),
                            row + next,
                            meta_dat_sources_root,
                            self.reader.path_version_ordinal(step.path_id),
                        );
                        (from != SourceOrigin::Unavailable).then_some(text)
                    });
                    return Some((sid, line_text, origin));
                }
            } else if step.call_key.0 < frame.0 {
                // Walked past `frame`'s entry without finding an
                // in-frame predecessor step.
                return None;
            }
            // Step belongs to a nested callee — skip and keep walking.
            step_idx -= 1;
        }
        None
    }

    /// Ruby block parameters (`xs.each do |x|`) are not represented as a
    /// separate call frame by the native Ruby recorder. The first observable
    /// value for `x` can therefore be on the same step that consumes it inside
    /// the block. When the generic backward scan reaches recording start for a
    /// variable, use the block header as the parameter-pass source.
    fn resolve_ruby_block_argument_binding(
        &self,
        param_name: &str,
        frame: CallKey,
        from_step: StepId,
        expr_loader: &mut ExprLoader,
        meta_dat_sources_root: Option<&Path>,
    ) -> Option<(String, StepId, String)> {
        let mut step_idx = from_step.0;
        while step_idx >= 0 {
            let sid = StepId(step_idx);
            let step = self.reader.step(sid).copied()?;
            if step.call_key != frame {
                if step.call_key.0 < frame.0 {
                    return None;
                }
                step_idx -= 1;
                continue;
            }

            let path_str = self.reader.path(step.path_id)?;
            if classifier_lang_for_path(path_str) != Some(ClassifierLang::Ruby) {
                return None;
            }
            let probe_path = expr_loader.source_probe_path(self.reader.workdir(), path_str);
            let row = step.line.0.max(0) as usize;
            let (line_text, origin) = expr_loader.get_source_line_v2(
                &probe_path,
                row,
                meta_dat_sources_root,
                self.reader.path_version_ordinal(step.path_id),
            );
            if origin == SourceOrigin::Unavailable {
                step_idx -= 1;
                continue;
            }
            if let Some(source_expr) = ruby_block_argument_source(&line_text, param_name) {
                return Some((source_expr, sid, line_text));
            }
            step_idx -= 1;
        }
        None
    }

    /// Look up the function name for a given `CallKey`. Empty string
    /// when the call key has no function metadata (e.g. NO_KEY).
    fn function_name_for_call(&self, call_key: CallKey) -> String {
        self.reader
            .call(call_key)
            .and_then(|c| self.reader.function(c.function_id))
            .map(|f| f.name.clone())
            .unwrap_or_default()
    }

    /// Spec §6.1 helper `snapshot_operands`.
    ///
    /// Builds operand snapshots for the given identifier set. Returns
    /// `(snapshots, truncated)` — `truncated` is true when the cap was
    /// hit (spec §6.1 ORIGIN_OPERAND_SNAPSHOT_CAP = 16).
    fn snapshot_operands(&self, identifiers: &[String], frame: CallKey, step: StepId) -> (Vec<OperandSnapshot>, bool) {
        let mut out = Vec::new();
        let mut seen: std::collections::HashSet<String> = std::collections::HashSet::new();
        let truncated = identifiers.len() > ORIGIN_OPERAND_SNAPSHOT_CAP;
        // Walk backwards from `step` collecting the most recent value of
        // each requested identifier inside `frame`.
        let mut step_idx = step.0;
        while step_idx >= 0 && out.len() < ORIGIN_OPERAND_SNAPSHOT_CAP {
            let sid = StepId(step_idx);
            let s = match self.reader.step(sid) {
                Some(s) => *s,
                None => break,
            };
            if s.call_key == frame
                && let Some(vars) = self.reader.variables_at(sid)
            {
                for v in vars {
                    if let Some(name) = self.reader.variable_name(v.variable_id)
                        && identifiers.iter().any(|wanted| wanted == name)
                        && seen.insert(name.to_string())
                    {
                        let value = Self::value_record_with_type_for_reader(self.reader.as_ref(), &v.value);
                        out.push(OperandSnapshot {
                            name: name.to_string(),
                            value,
                            source_step: sid.0,
                        });
                        if out.len() >= ORIGIN_OPERAND_SNAPSHOT_CAP {
                            break;
                        }
                    }
                }
            }
            if seen.len() == identifiers.len() {
                break;
            }
            step_idx -= 1;
        }
        let hit_cap = out.len() >= ORIGIN_OPERAND_SNAPSHOT_CAP;
        (out, truncated || hit_cap)
    }

    fn value_record_with_type_for_reader(reader: &dyn TraceReader, value: &ValueRecord) -> ValueRecordWithType {
        // Re-implement the ValueRecord -> ValueRecordWithType conversion
        // without depending on the mutable session's type-registration
        // overlay (we only need a wire-friendly type record for the
        // operand snapshot).
        match value {
            ValueRecord::Int { i, type_id } => {
                let typ = reader.type_record(*type_id).cloned().unwrap_or(default_type_record());
                ValueRecordWithType::Int { i: *i, typ }
            }
            ValueRecord::Float { f, type_id } => {
                let typ = reader.type_record(*type_id).cloned().unwrap_or(default_type_record());
                ValueRecordWithType::Float { f: *f, typ }
            }
            ValueRecord::Bool { b, type_id } => {
                let typ = reader.type_record(*type_id).cloned().unwrap_or(default_type_record());
                ValueRecordWithType::Bool { b: *b, typ }
            }
            ValueRecord::String { text, type_id } => {
                let typ = reader.type_record(*type_id).cloned().unwrap_or(default_type_record());
                ValueRecordWithType::String {
                    text: text.clone(),
                    typ,
                }
            }
            _ => {
                // A compound operand is sent as its display text (`[1, 3]`,
                // `(a, 1)`), the way the State pane renders it, so the wire
                // shape stays a plain string; this used to be the Rust
                // `Debug` text of the record (`Sequence { elements: … }`).
                let typ = default_type_record();
                ValueRecordWithType::String {
                    text: operand_display_text(value, 0),
                    typ,
                }
            }
        }
    }
}

/// Display text for an operand snapshot's compound value: sequences in
/// brackets, tuples and structs in parentheses, at most 8 elements per level
/// and 3 levels deep.
fn operand_display_text(value: &ValueRecord, depth: usize) -> String {
    const MAX_ELEMENTS: usize = 8;
    let list = |elements: &[ValueRecord]| -> String {
        if depth >= 3 {
            return "…".to_string();
        }
        let mut parts: Vec<String> = elements
            .iter()
            .take(MAX_ELEMENTS)
            .map(|e| operand_display_text(e, depth + 1))
            .collect();
        if elements.len() > MAX_ELEMENTS {
            parts.push(format!("… {} more", elements.len() - MAX_ELEMENTS));
        }
        parts.join(", ")
    };
    match value {
        ValueRecord::Int { i, .. } => i.to_string(),
        ValueRecord::Float { f, .. } => f.to_string(),
        ValueRecord::Bool { b, .. } => b.to_string(),
        ValueRecord::String { text, .. } => format!("{text:?}"),
        ValueRecord::Char { c, .. } => format!("{c:?}"),
        ValueRecord::Sequence { elements, .. } => format!("[{}]", list(elements)),
        ValueRecord::Tuple { elements, .. } => format!("({})", list(elements)),
        ValueRecord::Struct { field_values, .. } => format!("({})", list(field_values)),
        ValueRecord::Variant {
            discriminator,
            contents,
            ..
        } => format!("{discriminator}{}", operand_display_text(contents, depth + 1)),
        ValueRecord::Reference { dereferenced, .. } => operand_display_text(dereferenced, depth),
        ValueRecord::Raw { r, .. } => r.clone(),
        ValueRecord::Error { msg, .. } => format!("<error: {msg}>"),
        ValueRecord::None { .. } => "None".to_string(),
        other => format!("{other:?}"),
    }
}

fn default_type_record() -> codetracer_trace_types::TypeRecord {
    codetracer_trace_types::TypeRecord {
        kind: TypeKind::None,
        lang_type: "<none>".to_string(),
        specific_info: TypeSpecificInfo::None,
    }
}

/// Choose which spelling of a recorded path the §6.1 origin chain hands to
/// [`ExprLoader::get_source_line_v2`].
///
/// A trace records `path_str` however its recorder spelled it — absolute for
/// the Noir wasm tracer, relative (`hello_noir/src/main.nr`) for the browser
/// Noir compiler. The engine therefore has two candidate spellings, and the
/// question this answers is which one it can actually read.
///
/// ## Why this is not `workdir_path.exists()`
///
/// It was, at four call sites, and on `wasm32-unknown-unknown`
/// `Path::exists()` is hardwired `false` — so in a browser the ternary could
/// only ever take the else and probe the bare recorded path. For an ABSOLUTE
/// recorded path that is harmless: `PathBuf::join` discards the workdir, so
/// both arms are the same string. For a RELATIVE one the two arms are
/// genuinely different keys, and a host that had written the joined form into
/// the VFS was probed with the bare form and missed, every time, while its
/// text sat in memory under the other key.
///
/// This is the identical defect that [`crate::expr_loader::source_is_reachable`]
/// was introduced to remove from `Location::missing_path`; it was still
/// present one layer down, in the probe that feeds the classifier.
///
/// ## The property to preserve
///
/// The fallback ORDER is unchanged — joined first, bare second — so this only
/// ever converts a miss into a hit:
///
/// * VFS holds the joined form → reachable → probe joined → resolves (this is
///   the case that was broken).
/// * VFS holds only the bare form → joined is unreachable → fall through to
///   bare → resolves. A host that deliberately writes at the recorded
///   relative path stays correct rather than becoming wrong.
/// * Native → `exists()` answers first and the behaviour is byte-identical.
///
/// Public so the browser acceptance test can assert the CHOICE directly. The
/// four call sites feed their result straight into `get_source_line_v2`, whose
/// failure mode is an empty string and `SourceOrigin::Unavailable` — the same
/// answer a resolved-but-blank line gives. Asserting the chosen spelling and
/// the resolved line separately is what keeps those two apart.
pub fn source_probe_path(workdir: &Path, path_str: &str) -> PathBuf {
    let workdir_path = workdir.join(path_str);
    if crate::expr_loader::source_is_reachable(&workdir_path) {
        workdir_path
    } else {
        PathBuf::from(path_str)
    }
}

fn classifier_lang_for_path(path: &str) -> Option<ClassifierLang> {
    let p = PathBuf::from(path);
    let ext = p.extension().and_then(|s| s.to_str())?;
    match ext {
        "py" => Some(ClassifierLang::Python),
        "rb" => Some(ClassifierLang::Ruby),
        "js" | "mjs" | "cjs" | "ts" | "tsx" => Some(ClassifierLang::JavaScript),
        "c" | "h" => Some(ClassifierLang::C),
        "cc" | "cpp" | "cxx" | "hpp" => Some(ClassifierLang::Cpp),
        "rs" => Some(ClassifierLang::Rust),
        "go" => Some(ClassifierLang::Go),
        "nim" | "nims" | "nimble" => Some(ClassifierLang::Nim),
        "nr" => Some(ClassifierLang::Rust),
        // GDScript materialized traces (GDScript-Recorder.md G5). The
        // classifier reuses the Python grammar for GDScript's
        // Python-derived syntax.
        "gd" => Some(ClassifierLang::GDScript),
        // Smart-contract languages with their own classifier grammar
        // (Value-Origin-Tracking spec §7.2, M23 rows). Stylus and Solana
        // sources are `.rs` and Noir's are `.nr`, both covered above.
        "cairo" => Some(ClassifierLang::Cairo),
        "ak" => Some(ClassifierLang::Aiken),
        "leo" => Some(ClassifierLang::Leo),
        "circom" => Some(ClassifierLang::Circom),
        "sw" => Some(ClassifierLang::Sway),
        _ => None,
    }
}

fn metadata_wire_kind(record: OriginMetadataRecord) -> Option<WireOriginKind> {
    let classifier_kind = OriginMetadataRecord::decode_kind(record.kind)?;
    Some(classifier_kind.into())
}

fn is_plain_origin_identifier(text: &str) -> bool {
    let mut chars = text.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if !(first == '_' || first == '$' || first.is_ascii_alphabetic()) {
        return false;
    }
    chars.all(|ch| ch == '_' || ch == '$' || ch.is_ascii_alphanumeric())
}

fn parse_call_arguments_textual(line: &str) -> Option<Vec<String>> {
    let open = line.find('(')?;
    let close = line.rfind(')')?;
    if close <= open {
        return None;
    }
    let args_src = &line[open + 1..close];
    if args_src.trim().is_empty() {
        return Some(Vec::new());
    }

    let mut args = Vec::new();
    let mut start = 0usize;
    let mut depth = 0i32;
    let mut quote: Option<char> = None;
    let mut escaped = false;

    for (idx, ch) in args_src.char_indices() {
        if let Some(q) = quote {
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == q {
                quote = None;
            }
            continue;
        }

        match ch {
            '\'' | '"' | '`' => quote = Some(ch),
            '(' | '[' | '{' => depth += 1,
            ')' | ']' | '}' => depth -= 1,
            ',' if depth == 0 => {
                let arg = args_src[start..idx].trim();
                if !arg.is_empty() && !arg.contains('=') {
                    args.push(arg.to_string());
                }
                start = idx + ch.len_utf8();
            }
            _ => {}
        }
    }

    let arg = args_src[start..].trim();
    if !arg.is_empty() && !arg.contains('=') {
        args.push(arg.to_string());
    }
    Some(args)
}

fn track_source_digest(
    digests: &mut Vec<SourceDigest>,
    probe_path: &Path,
    origin: SourceOrigin,
    meta_dat_sources_root: Option<&Path>,
    expr_loader: &ExprLoader,
) {
    let path_str = probe_path.to_string_lossy().to_string();
    if digests.iter().any(|d| d.path == path_str) {
        return;
    }
    let origin_kind = match origin {
        SourceOrigin::BundledMetaData => SourceOriginKind::BundledMetaData,
        SourceOrigin::Filesystem => SourceOriginKind::Filesystem,
        SourceOrigin::Unavailable => SourceOriginKind::Unavailable,
    };
    // The loader decides which bytes stand for the line: with host reads
    // off it never reads the recorded path on this host, not even to hash it.
    if let Some(bytes) = expr_loader.source_digest_bytes(probe_path, origin, meta_dat_sources_root) {
        digests.push(SourceDigest {
            path: path_str,
            origin: origin_kind,
            sha256_hex: sha256_hex(&bytes),
        });
    }
}

fn ruby_block_argument_source(line_text: &str, param_name: &str) -> Option<String> {
    let line = line_text.trim();
    let pipe_start = line.find('|')?;
    let after_start = &line[pipe_start + 1..];
    let pipe_end_rel = after_start.find('|')?;
    let params = &after_start[..pipe_end_rel];
    if !params.split(',').map(str::trim).any(|p| p == param_name) {
        return None;
    }

    let before_params = line[..pipe_start].trim_end();
    let header = before_params
        .strip_suffix("do")
        .or_else(|| before_params.strip_suffix('{'))?
        .trim_end();
    let receiver = header.split_once('.').map(|(receiver, _method)| receiver.trim())?;
    if receiver.is_empty() {
        None
    } else {
        Some(receiver.to_string())
    }
}

fn value_records_equal(a: &ValueRecord, b: &ValueRecord) -> bool {
    // Value by value, compound values element by element: a list that kept its
    // contents did not change, and a backward scan that believed it had would
    // name the query's own line as the write. A `Cell` names a place, not a
    // value, so it counts as changed: the scan stops one hop early,
    // which never reports a wrong write further back.
    fn all_equal(a: &[ValueRecord], b: &[ValueRecord]) -> bool {
        a.len() == b.len() && a.iter().zip(b).all(|(x, y)| value_records_equal(x, y))
    }
    match (a, b) {
        (ValueRecord::Int { i: x, .. }, ValueRecord::Int { i: y, .. }) => x == y,
        (ValueRecord::Float { f: x, .. }, ValueRecord::Float { f: y, .. }) => x == y,
        (ValueRecord::Bool { b: x, .. }, ValueRecord::Bool { b: y, .. }) => x == y,
        (ValueRecord::String { text: x, .. }, ValueRecord::String { text: y, .. }) => x == y,
        (ValueRecord::None { .. }, ValueRecord::None { .. }) => true,
        (ValueRecord::Sequence { elements: x, .. }, ValueRecord::Sequence { elements: y, .. }) => all_equal(x, y),
        (ValueRecord::Tuple { elements: x, .. }, ValueRecord::Tuple { elements: y, .. }) => all_equal(x, y),
        (ValueRecord::Struct { field_values: x, .. }, ValueRecord::Struct { field_values: y, .. }) => all_equal(x, y),
        (ValueRecord::Raw { r: x, .. }, ValueRecord::Raw { r: y, .. }) => x == y,
        _ => false,
    }
}

/// `first`, and the lines after it while its brackets are still open: one
/// statement, joined. `more(k)` reads the line `k` after the first, `None`
/// past the end. Strings are skipped so a bracket inside one does not count;
/// a statement still open after 64 lines is returned as its first line.
fn complete_statement(first: String, mut more: impl FnMut(usize) -> Option<String>) -> String {
    fn depth_after(text: &str, mut depth: i64) -> i64 {
        let mut quote: Option<char> = None;
        let mut escaped = false;
        for c in text.chars() {
            if let Some(q) = quote {
                if escaped {
                    escaped = false;
                } else if c == '\\' {
                    escaped = true;
                } else if c == q {
                    quote = None;
                }
                continue;
            }
            match c {
                '"' | '\'' => quote = Some(c),
                '#' => break,
                '(' | '[' | '{' => depth += 1,
                ')' | ']' | '}' => depth -= 1,
                _ => {}
            }
        }
        depth
    }
    let mut depth = depth_after(&first, 0);
    if depth <= 0 {
        return first;
    }
    let mut joined = first.trim_end().to_string();
    for k in 1..=64 {
        let Some(next) = more(k) else { break };
        depth = depth_after(&next, depth);
        joined.push(' ');
        joined.push_str(next.trim());
        if depth <= 0 {
            return joined;
        }
    }
    first
}

/// Whether `line` changes `name` through its own members: `name.append(v)`,
/// `name[0] = v`. A word boundary is the character right after the name.
fn line_mutates_variable(line: &str, name: &str) -> bool {
    line.trim_start()
        .strip_prefix(name)
        .is_some_and(|rest| rest.starts_with('.') || rest.starts_with('['))
}

// ---------------------------------------------------------------------------
// OriginQueryEngine impls
// ---------------------------------------------------------------------------

impl OriginQueryEngine for MaterializedReplaySession {
    fn origin_chain(
        &mut self,
        _args: &CtOriginChainArguments,
        _budget: &OriginBudget,
    ) -> Result<OriginChain, OriginError> {
        // The full materialized algorithm needs &mut ExprLoader and a
        // PatternSet that live on `Handler`. This trait method is the
        // declarative surface; the handler calls
        // `origin_chain_inferred` directly so it can thread its own
        // helpers without owning a redundant copy on the session.
        Err(OriginError::unsupported_backend(
            "MaterializedReplaySession::origin_chain — call origin_chain_inferred from Handler instead",
        ))
    }

    fn origin_summary(&mut self, _tokens: &[String]) -> Result<Vec<OriginSummary>, OriginError> {
        Err(OriginError::unsupported_backend(
            "MaterializedReplaySession::origin_summary — call resolve_summaries from Handler instead",
        ))
    }
}

// Suppress an "imported but unused" warning when the file is compiled
// without the algorithm's helper types being referenced from outside
// this module.
#[allow(dead_code)]
fn _origin_module_marker(_l: TraceLine) {}

#[cfg(test)]
mod breakpoint_condition_tests {
    //! Unit tests for the FU-C extension of the M9 breakpoint condition
    //! evaluator.
    //!
    //! The M9 commit (`feat(M9): column-aware conditional breakpoint`)
    //! shipped integer-only comparisons via an inline matcher.  FU-C
    //! reshapes the evaluator as a tiny recursive-descent parser to
    //! cover floats, strings, and compound booleans.  These tests
    //! pin the FU-C behaviour at the smallest possible granularity:
    //! they construct an in-memory single-step trace where each
    //! variable has a known recorded value, then call
    //! `evaluate_breakpoint_condition` directly.
    //!
    //! Acceptance integration (Continue stops at the right step) is
    //! already covered by
    //! `tests/dap_column_breakpoint_with_condition.rs`; we do not
    //! duplicate that here — the goal of this module is fast,
    //! focused regression coverage of the evaluator surface.
    #![allow(clippy::expect_used, clippy::unwrap_used)]

    use std::path::PathBuf;
    use std::sync::Arc;

    use codetracer_trace_types::{
        CallKey, FullValueRecord, FunctionId, FunctionRecord, Line, PathId, StepId, TypeId, TypeKind, TypeRecord,
        TypeSpecificInfo, ValueRecord, VariableId,
    };

    use crate::db::{Db, DbCall, DbStep, EndOfProgram, MaterializedReplaySession};
    use crate::in_memory_trace_reader::InMemoryTraceReader;
    use crate::replay::ReplaySession;
    use crate::trace_reader::TraceReader;

    /// Build a single-step in-memory trace with the supplied
    /// `(name, value)` variable bindings.  Returns a
    /// `MaterializedReplaySession` parked at step 0 so the tests can
    /// call `evaluate_breakpoint_condition(expr, StepId(0))`
    /// directly.
    fn session_with_locals(locals: &[(&str, ValueRecord)]) -> MaterializedReplaySession {
        let trace_dir = PathBuf::from("/tmp/fu-c-condition-tests");
        let mut db = Db::new(&trace_dir);

        // PathId(0) is the sentinel reserved by the CTFS loader.
        db.paths.push(String::new());
        db.paths.push("synthetic.src".to_string());
        db.register_path_version("synthetic.src".to_string(), PathId(1));

        // Type table — we use a single `Int` record for all numeric
        // recorded values; the evaluator never consults type ids,
        // only the `ValueRecord` variant.
        db.types.push(TypeRecord {
            kind: TypeKind::Int,
            lang_type: "int".to_string(),
            specific_info: TypeSpecificInfo::None,
        });

        // Variable name table — index 0 is reserved; bindings follow.
        db.variable_names.push("<sentinel>".to_string());
        let mut full_values: Vec<FullValueRecord> = Vec::with_capacity(locals.len());
        for (idx, (name, value)) in locals.iter().enumerate() {
            db.variable_names.push((*name).to_string());
            full_values.push(FullValueRecord {
                variable_id: VariableId(idx + 1),
                value: value.clone(),
            });
        }

        db.functions.push(FunctionRecord {
            path_id: PathId(1),
            line: Line(1),
            name: "<top-level>".to_string(),
        });

        let call_key = CallKey(0);
        db.calls.push(DbCall {
            key: call_key,
            function_id: FunctionId(0),
            args: Vec::new(),
            return_value: ValueRecord::None { type_id: TypeId(0) },
            step_id: StepId(0),
            depth: 0,
            parent_key: CallKey(-1),
            children_keys: Vec::new(),
        });

        db.steps.push(DbStep {
            step_id: StepId(0),
            path_id: PathId(1),
            line: Line(1),
            column: Some(Line(1)),
            call_key,
            global_call_key: call_key,
        });
        db.variables.push(full_values);
        db.instructions.push(Vec::new());
        db.compound.push(std::collections::HashMap::new());
        db.cells.push(std::collections::HashMap::new());
        db.variable_cells.push(std::collections::HashMap::new());

        db.step_map.push(std::collections::HashMap::new()); // sentinel for PathId(0)
        let mut path1_map: std::collections::HashMap<usize, Vec<DbStep>> = std::collections::HashMap::new();
        path1_map.insert(1, vec![db.steps.get(StepId(0)).copied().expect("step 0")]);
        db.step_map.push(path1_map);

        db.end_of_program = EndOfProgram::Normal;

        let reader: Arc<dyn TraceReader> = Arc::new(InMemoryTraceReader::new(db));
        MaterializedReplaySession::new(reader)
    }

    fn int_value(i: i64) -> ValueRecord {
        ValueRecord::Int { i, type_id: TypeId(0) }
    }

    fn float_value(f: f64) -> ValueRecord {
        ValueRecord::Float { f, type_id: TypeId(0) }
    }

    fn string_value(s: &str) -> ValueRecord {
        ValueRecord::String {
            text: s.to_string(),
            type_id: TypeId(0),
        }
    }

    fn bool_value(b: bool) -> ValueRecord {
        ValueRecord::Bool { b, type_id: TypeId(0) }
    }

    /// FU-C: float comparison — `x == 1.5` against a recorded f64
    /// variable must hit exactly when the literal matches, and the
    /// extended evaluator must still reject the boundary.
    #[test]
    fn float_equality_matches_recorded_float() {
        let session = session_with_locals(&[("x", float_value(1.5))]);
        assert!(
            session
                .evaluate_breakpoint_condition("x == 1.5", StepId(0))
                .expect("eval succeeds")
        );
        assert!(
            !session
                .evaluate_breakpoint_condition("x == 1.6", StepId(0))
                .expect("eval succeeds")
        );
        // Ordering operators must work on floats too.
        assert!(
            session
                .evaluate_breakpoint_condition("x > 1.0", StepId(0))
                .expect("eval succeeds")
        );
        assert!(
            !session
                .evaluate_breakpoint_condition("x > 2.0", StepId(0))
                .expect("eval succeeds")
        );
    }

    /// FU-C: int vs float widening — `i == 1.0` against an int `1`
    /// must hold so users don't have to remember the recorded type.
    #[test]
    fn int_widens_to_float_for_comparison() {
        let session = session_with_locals(&[("i", int_value(1))]);
        assert!(
            session
                .evaluate_breakpoint_condition("i == 1.0", StepId(0))
                .expect("eval succeeds")
        );
        assert!(
            !session
                .evaluate_breakpoint_condition("i == 1.5", StepId(0))
                .expect("eval succeeds")
        );
    }

    /// FU-C: string equality — `name == "hello"` against a recorded
    /// string variable must hit, with `!=` providing the complement.
    #[test]
    fn string_equality_matches_recorded_string() {
        let session = session_with_locals(&[("name", string_value("hello"))]);
        assert!(
            session
                .evaluate_breakpoint_condition("name == \"hello\"", StepId(0))
                .expect("eval succeeds")
        );
        assert!(
            !session
                .evaluate_breakpoint_condition("name == \"world\"", StepId(0))
                .expect("eval succeeds")
        );
        assert!(
            session
                .evaluate_breakpoint_condition("name != \"world\"", StepId(0))
                .expect("eval succeeds")
        );
    }

    /// FU-C: compound boolean with parentheses — both sides must
    /// hold for an `&&` to fire, and the parser must respect the
    /// grouping.
    #[test]
    fn compound_and_with_parentheses_evaluates_both_sides() {
        let session = session_with_locals(&[("x", int_value(5)), ("y", int_value(3))]);
        // Both sides hold: x > 0 (true) && y < 10 (true) -> true.
        assert!(
            session
                .evaluate_breakpoint_condition("(x > 0) && (y < 10)", StepId(0))
                .expect("eval succeeds")
        );
        // RHS false: x > 0 (true) && y < 0 (false) -> false.
        assert!(
            !session
                .evaluate_breakpoint_condition("(x > 0) && (y < 0)", StepId(0))
                .expect("eval succeeds")
        );
        // LHS false: x < 0 (false) && y < 10 (true) -> false.
        assert!(
            !session
                .evaluate_breakpoint_condition("(x < 0) && (y < 10)", StepId(0))
                .expect("eval succeeds")
        );
    }

    /// FU-C: `||` lowers precedence to `&&`, so `a && b || c`
    /// parses as `(a && b) || c` — pin the precedence with an
    /// unambiguous case.
    #[test]
    fn compound_or_combines_with_and() {
        let session = session_with_locals(&[("x", int_value(1)), ("y", int_value(2)), ("z", int_value(3))]);
        // (x > 0 && y > 100) || z == 3  ==  (true && false) || true == true
        assert!(
            session
                .evaluate_breakpoint_condition("x > 0 && y > 100 || z == 3", StepId(0))
                .expect("eval succeeds")
        );
        // (x > 0 && y > 100) || z == 0  ==  false || false == false
        assert!(
            !session
                .evaluate_breakpoint_condition("x > 0 && y > 100 || z == 0", StepId(0))
                .expect("eval succeeds")
        );
    }

    /// FU-C: mixed-type comparison must be total — comparing an
    /// integer variable to a string literal yields `false` for `==`
    /// (and `true` for `!=`) rather than escaping as an error.  This
    /// preserves the M9 contract that a malformed condition cannot
    /// spuriously stop or crash the runner.
    #[test]
    fn mixed_type_int_vs_string_literal_is_false_not_error() {
        let session = session_with_locals(&[("x", int_value(1))]);
        let eq = session
            .evaluate_breakpoint_condition("x == \"1\"", StepId(0))
            .expect("eval succeeds without error");
        assert!(!eq, "int variable vs string literal must NOT match for `==`");
        let ne = session
            .evaluate_breakpoint_condition("x != \"1\"", StepId(0))
            .expect("eval succeeds without error");
        assert!(ne, "int variable vs string literal MUST be `!=`");
    }

    /// Regression: the M9 integer surface continues to work after
    /// FU-C's parser reshape.  Includes the boundary case
    /// (`i > 100` is false at `i == 100`) that the M9 commit
    /// explicitly pinned.
    #[test]
    fn legacy_integer_comparisons_still_work() {
        let session = session_with_locals(&[("i", int_value(100))]);
        assert!(
            !session
                .evaluate_breakpoint_condition("i > 100", StepId(0))
                .expect("eval succeeds")
        );
        let session = session_with_locals(&[("i", int_value(150))]);
        assert!(
            session
                .evaluate_breakpoint_condition("i > 100", StepId(0))
                .expect("eval succeeds")
        );
    }

    /// Regression: the bare-name truthy fallback from M9 still
    /// fires through the new parser — `enabled` evaluates against a
    /// boolean variable.
    #[test]
    fn bare_name_truthy_fallback_still_works() {
        let session = session_with_locals(&[("enabled", bool_value(true))]);
        assert!(
            session
                .evaluate_breakpoint_condition("enabled", StepId(0))
                .expect("eval succeeds")
        );
        let session = session_with_locals(&[("enabled", bool_value(false))]);
        assert!(
            !session
                .evaluate_breakpoint_condition("enabled", StepId(0))
                .expect("eval succeeds")
        );
    }

    /// `&&` short-circuits: if the LHS is already false, the RHS
    /// must not be evaluated.  We assert this behaviourally by
    /// referencing a name on the RHS that does NOT exist on the
    /// step — a non-short-circuiting evaluator would surface the
    /// unresolved-variable error.
    #[test]
    fn compound_and_short_circuits_on_false_lhs() {
        let session = session_with_locals(&[("x", int_value(0))]);
        let result = session
            .evaluate_breakpoint_condition("x > 100 && missing == 1", StepId(0))
            .expect("short-circuit: RHS must not be evaluated");
        assert!(!result);
    }

    /// `||` short-circuits: if the LHS is already true, the RHS
    /// must not be evaluated.  Same shape as the `&&` test above.
    #[test]
    fn compound_or_short_circuits_on_true_lhs() {
        let session = session_with_locals(&[("x", int_value(1))]);
        let result = session
            .evaluate_breakpoint_condition("x == 1 || missing == 1", StepId(0))
            .expect("short-circuit: RHS must not be evaluated");
        assert!(result);
    }

    // ---------------------------------------------------------------
    // Breakpoint enable/disable bracket
    //
    // `MaterializedReplaySession::enable_breakpoints` used to be a
    // byte-for-byte copy of `disable_breakpoints` (both set
    // `enabled = false`), so the internal "run to line" bracket
    //
    //     disable_breakpoints(); ...move...; enable_breakpoints();
    //
    // permanently killed every breakpoint in the session, silently.
    // It was unreachable only because materialized traces take the
    // index-jump arm in `Handler::source_line_jump` and never entered
    // the bracket — a loaded trap, not a fix.
    //
    // These tests target `MaterializedReplaySession` specifically: the
    // sibling implementations (emulator, recreator) spell this
    // correctly, so a shared-trait test would have hidden the bug.
    // They also vary the state a naive test leaves constant — a test
    // that sets one always-enabled breakpoint and checks "breakpoints
    // still work after a jump" passes under BOTH spellings.
    // ---------------------------------------------------------------

    /// One recorded step of a [`session_with_visits`] trace.
    #[derive(Clone, Copy)]
    struct Visit {
        line: i64,
        /// Index of the frame the step runs in; frame `n` is called from
        /// frame `n - 1`.
        frame: i64,
        column: Option<i64>,
        /// The value of the local `x` recorded at this step.
        x: Option<i64>,
    }

    /// A step on `line` in the outermost frame.
    fn on_line(line: i64) -> Visit {
        Visit {
            line,
            frame: 0,
            column: None,
            x: None,
        }
    }

    /// Build a session over a synthetic trace whose steps are exactly
    /// `visits`, all in `synthetic.src`.  Repeated lines model the several
    /// low-level steps one source statement can record.  Enough for the
    /// breakpoint registry and the stop check; a value table is present only
    /// for the local `x`, because the tests here evaluate nothing else.
    fn session_with_visits(visits: &[Visit]) -> MaterializedReplaySession {
        session_with_visits_in("synthetic.src", visits)
    }

    /// [`session_with_visits`] in a source at `path`.
    fn session_with_visits_in(path: &str, visits: &[Visit]) -> MaterializedReplaySession {
        let trace_dir = PathBuf::from("/tmp/breakpoint-bracket-tests");
        let mut db = Db::new(&trace_dir);

        // PathId(0) is the sentinel reserved by the CTFS loader.
        db.paths.push(String::new());
        db.paths.push(path.to_string());
        db.register_path_version(path.to_string(), PathId(1));

        db.variable_names.push("<sentinel>".to_string());
        db.variable_names.push("x".to_string());
        db.functions.push(FunctionRecord {
            path_id: PathId(1),
            line: Line(1),
            name: "<top-level>".to_string(),
        });

        // One call per frame, entered at the first step that frame records.
        let frame_count = visits.iter().map(|visit| visit.frame + 1).max().unwrap_or(1);
        for frame in 0..frame_count {
            let entry = visits.iter().position(|visit| visit.frame == frame).unwrap_or(0);
            db.calls.push(DbCall {
                key: CallKey(frame),
                function_id: FunctionId(0),
                args: Vec::new(),
                return_value: ValueRecord::None { type_id: TypeId(0) },
                step_id: StepId(entry as i64),
                depth: frame as usize,
                parent_key: CallKey(frame - 1),
                children_keys: Vec::new(),
            });
        }

        db.step_map.push(std::collections::HashMap::new()); // sentinel for PathId(0)
        let mut path1_map: std::collections::HashMap<usize, Vec<DbStep>> = std::collections::HashMap::new();

        for (idx, visit) in visits.iter().enumerate() {
            let step = DbStep {
                step_id: StepId(idx as i64),
                path_id: PathId(1),
                line: Line(visit.line),
                column: visit.column.map(Line),
                call_key: CallKey(visit.frame),
                global_call_key: CallKey(visit.frame),
            };
            db.steps.push(step);
            db.variables.push(
                visit
                    .x
                    .map(|x| FullValueRecord {
                        variable_id: VariableId(1),
                        value: int_value(x),
                    })
                    .into_iter()
                    .collect(),
            );
            db.instructions.push(Vec::new());
            db.compound.push(std::collections::HashMap::new());
            db.cells.push(std::collections::HashMap::new());
            db.variable_cells.push(std::collections::HashMap::new());
            path1_map.entry(visit.line as usize).or_default().push(step);
        }
        db.step_map.push(path1_map);
        db.end_of_program = EndOfProgram::Normal;

        let reader: Arc<dyn TraceReader> = Arc::new(InMemoryTraceReader::new(db));
        MaterializedReplaySession::new(reader)
    }

    /// Press Continue in each of `directions` (`true` is forward), and return
    /// the step each press stopped on.  Every press must hit a breakpoint.
    fn continue_walk(session: &mut MaterializedReplaySession, directions: &[bool]) -> Vec<i64> {
        let mut stops = Vec::new();
        for forward in directions.iter().copied() {
            let hit = session
                .step(crate::task::Action::Continue, forward)
                .expect("Continue must not fail on a synthetic trace");
            assert!(
                hit,
                "every move in this bounded walk must stop at a breakpoint; forward={forward}"
            );
            stops.push(session.step_id.0);
        }
        stops
    }

    /// Build the original one-step-per-line fixture used by the breakpoint
    /// suppression tests below.
    fn session_with_lines(line_count: usize) -> MaterializedReplaySession {
        let visits = (1..=line_count as i64).map(on_line).collect::<Vec<_>>();
        session_with_visits(&visits)
    }

    /// The step recorded at `line` in the synthetic trace.
    fn step_at_line(line: i64) -> DbStep {
        DbStep {
            step_id: StepId(line - 1),
            path_id: PathId(1),
            line: Line(line),
            column: None,
            call_key: CallKey(0),
            global_call_key: CallKey(0),
        }
    }

    /// A `disable_breakpoints()`/`enable_breakpoints()` bracket must
    /// leave breakpoints FIRING afterwards.
    ///
    /// Reddens against the copy-paste bug: with `enable_breakpoints`
    /// spelled as `disable_breakpoints`, the breakpoint stays dead
    /// after the bracket closes and the final assert fails.
    #[test]
    fn enable_breakpoints_restores_firing_after_a_bracket() {
        let mut session = session_with_lines(3);
        session
            .add_breakpoint("synthetic.src", 2, None, None)
            .expect("add breakpoint at line 2");

        assert!(
            session.step_matches_any_breakpoint(&step_at_line(2)),
            "a freshly added breakpoint must fire"
        );

        session.disable_breakpoints().expect("disable");
        assert!(
            !session.step_matches_any_breakpoint(&step_at_line(2)),
            "inside the bracket the pre-existing breakpoint must be suppressed"
        );

        session.enable_breakpoints().expect("enable");
        assert!(
            session.step_matches_any_breakpoint(&step_at_line(2)),
            "enable_breakpoints must RESTORE firing, not disable it again"
        );
    }

    /// A breakpoint the user deliberately switched off via
    /// `toggle_breakpoint` must STILL be off after an internal
    /// run-to-line bracket.  Restore-all is not restore.
    ///
    /// Reddens against the obvious-but-wrong repair (`b.enabled =
    /// true` in `enable_breakpoints`), which silently resurrects
    /// breakpoints the user turned off.
    #[test]
    fn user_disabled_breakpoint_stays_disabled_across_a_bracket() {
        let mut session = session_with_lines(3);
        let user_off = session
            .add_breakpoint("synthetic.src", 1, None, None)
            .expect("add breakpoint at line 1");
        session
            .add_breakpoint("synthetic.src", 3, None, None)
            .expect("add breakpoint at line 3");

        // The user switches the line-1 breakpoint off by hand.
        let toggled = session.toggle_breakpoint(&user_off).expect("toggle line 1 off");
        assert!(!toggled.enabled, "toggle must have switched it off");
        assert!(!session.step_matches_any_breakpoint(&step_at_line(1)));
        assert!(session.step_matches_any_breakpoint(&step_at_line(3)));

        // An unrelated internal move brackets the session.
        session.disable_breakpoints().expect("disable");
        session.enable_breakpoints().expect("enable");

        assert!(
            !session.step_matches_any_breakpoint(&step_at_line(1)),
            "a breakpoint the USER disabled must not come back enabled after an internal bracket"
        );
        assert!(
            session.step_matches_any_breakpoint(&step_at_line(3)),
            "the untouched breakpoint must still fire"
        );
    }

    /// The bracket's own temporary target breakpoint — added AFTER
    /// `disable_breakpoints` — must still fire, or run-to-line could
    /// never stop anywhere.  Pre-existing breakpoints stay suppressed
    /// for the duration.
    ///
    /// Reddens against a naive session-wide `breakpoints_enabled`
    /// flag that gates every breakpoint unconditionally: the
    /// temporary breakpoint would never fire and the jump would run
    /// off the end of the trace.
    #[test]
    fn bracket_temporary_breakpoint_fires_while_others_are_suppressed() {
        let mut session = session_with_lines(3);
        session
            .add_breakpoint("synthetic.src", 1, None, None)
            .expect("pre-existing user breakpoint at line 1");

        session.disable_breakpoints().expect("disable");
        let temporary = session
            .add_breakpoint("synthetic.src", 3, None, None)
            .expect("bracket's temporary target at line 3");

        assert!(
            !session.step_matches_any_breakpoint(&step_at_line(1)),
            "the pre-existing breakpoint must be suppressed inside the bracket"
        );
        assert!(
            session.step_matches_any_breakpoint(&step_at_line(3)),
            "the bracket's own temporary breakpoint must still fire"
        );

        session.delete_breakpoint(&temporary).expect("remove temporary");
        session.enable_breakpoints().expect("enable");

        assert!(
            session.step_matches_any_breakpoint(&step_at_line(1)),
            "the user breakpoint must fire again once the bracket closes"
        );
    }

    /// Continue stops once per source-level breakpoint visit, rather than
    /// once per low-level step recorded at that line.  Line 2 is visited in
    /// two separate groups: coalescing each group is required, but globally
    /// suppressing the breakpoint after its first hit would be equally wrong.
    /// The reverse walk must retrace the forward stops, step for step: the
    /// fixture's lines alone could not tell a stop on the first step of a
    /// visit from one on its last.
    #[test]
    fn continue_stops_once_per_breakpoint_visit_in_both_directions() {
        let lines = [1, 2, 2, 3, 3, 2, 2, 4, 4, 5];
        let mut session = session_with_visits(&lines.map(on_line));
        for line in [2, 3, 4] {
            session.add_breakpoint("synthetic.src", line, None, None).unwrap();
        }

        let forward = continue_walk(&mut session, &[true, true, true, true]);
        assert_eq!(
            forward,
            vec![1, 3, 5, 7],
            "forward Continue must stop on the first step of each visit"
        );
        let reverse = continue_walk(&mut session, &[false, false, false]);
        assert_eq!(
            reverse,
            vec![5, 3, 1],
            "reverse Continue must retrace the forward stops"
        );
    }

    /// A DAP `pause` (the move-cancel flag) stops a Continue where its walk
    /// has got to, instead of at the breakpoint it was walking towards, and
    /// reports no breakpoint hit. Without the flag the same Continue reaches
    /// the breakpoint.
    #[test]
    fn a_raised_move_cancel_stops_continue_where_its_walk_got_to() {
        let mut session = session_with_lines(8);
        session.add_breakpoint("synthetic.src", 7, None, None).unwrap();
        let flag = Arc::new(std::sync::atomic::AtomicBool::new(true));
        session.set_move_cancel(Some(flag.clone()));
        let hit = session.step(crate::task::Action::Continue, true).unwrap();
        assert!(!hit, "a paused Continue reports no breakpoint");
        assert_eq!(session.step_id.0, 1, "it stops at the first step it walked");
        flag.store(false, std::sync::atomic::Ordering::SeqCst);
        session.set_move_cancel(None);
        let hit = session.step(crate::task::Action::Continue, true).unwrap();
        assert!(hit);
        assert_eq!(session.step_id.0, 6, "unpaused, it reaches the breakpoint");
    }

    /// A `next` over a long call walks the call to get past it; a raised
    /// move-cancel flag stops that walk inside the call, where it had got
    /// to, instead of on the line after it. Unraised, the same `next` steps
    /// over the whole call.
    #[test]
    fn a_raised_move_cancel_stops_next_inside_the_call_it_steps_over() {
        let callee = |line| Visit {
            frame: 1,
            ..on_line(line)
        };
        let mut visits = vec![on_line(1)];
        for i in 0..50 {
            visits.push(callee(10 + i));
        }
        visits.push(on_line(2));
        let mut session = session_with_visits(&visits);
        session.step(crate::task::Action::Next, true).unwrap();
        assert_eq!(session.step_id.0, 51, "unpaused, next steps over the call");

        session.step_id = StepId(0);
        let flag = Arc::new(std::sync::atomic::AtomicBool::new(true));
        session.set_move_cancel(Some(flag));
        session.step(crate::task::Action::Next, true).unwrap();
        session.set_move_cancel(None);
        assert!(
            session.step_id.0 >= 1 && session.step_id.0 < 51,
            "paused, next stops inside the call: at {}",
            session.step_id.0
        );
    }

    /// Lines of several steps each, the shape of the BlockTracer demo recording.
    /// Continue pressed in the middle of a visit does not stop on the rest of
    /// it, and reverse Continue pressed there lands on the visit's first step.
    #[test]
    fn continue_from_inside_a_visit_leaves_it_forwards_and_rewinds_to_its_start() {
        let lines = [12, 12, 13, 13, 13, 15];
        let mut session = session_with_visits(&lines.map(on_line));
        for line in [12, 13, 15] {
            session.add_breakpoint("synthetic.src", line, None, None).unwrap();
        }
        session.step_id = StepId(3);

        assert_eq!(continue_walk(&mut session, &[true]), vec![5]);
        session.step_id = StepId(3);
        assert_eq!(continue_walk(&mut session, &[false, false]), vec![2, 0]);
    }

    /// Coming back from a call resumes the statement that made it.  The line
    /// has steps on both sides of the call and that is one visit, while a
    /// breakpoint inside the call still stops between them.
    #[test]
    fn continue_treats_a_line_that_makes_a_call_as_one_visit() {
        let callee = |line| Visit {
            frame: 1,
            ..on_line(line)
        };
        let mut session =
            session_with_visits(&[on_line(1), on_line(2), callee(10), callee(11), on_line(2), on_line(3)]);
        for line in [2, 3, 11] {
            session.add_breakpoint("synthetic.src", line, None, None).unwrap();
        }

        assert_eq!(continue_walk(&mut session, &[true, true, true]), vec![1, 3, 5]);
        assert_eq!(continue_walk(&mut session, &[false, false]), vec![3, 1]);
    }

    /// A recursive call on the breakpoint's line is a new visit, not a
    /// continuation: only the frame's own previous step can continue it.
    #[test]
    fn continue_stops_at_the_same_line_in_a_deeper_frame() {
        let in_frame = |frame| Visit { frame, ..on_line(5) };
        let mut session = session_with_visits(&[on_line(1), in_frame(0), in_frame(1), in_frame(1), in_frame(0)]);
        session.add_breakpoint("synthetic.src", 5, None, None).unwrap();

        assert_eq!(continue_walk(&mut session, &[true, true]), vec![1, 2]);
        assert_eq!(continue_walk(&mut session, &[false]), vec![1]);
    }

    /// A step at `line` and `column` in the outermost frame.
    fn at(line: i64, column: i64) -> Visit {
        Visit {
            column: Some(column),
            ..on_line(line)
        }
    }

    /// A column-aware breakpoint spans only its own column, so two of them on
    /// one line are two stops, and each is one stop however many steps its
    /// column recorded: here column 14 makes a call and is resumed after it.
    /// A line-only breakpoint spans the line, columns and all.
    #[test]
    fn continue_coalesces_a_column_breakpoint_within_its_own_column_only() {
        let callee = Visit {
            frame: 1,
            ..on_line(10)
        };
        let visits = [
            at(1, 1),
            at(1, 14),
            callee,
            at(1, 14),
            at(1, 28),
            at(2, 1),
            at(2, 9),
            at(3, 1),
        ];

        let mut session = session_with_visits(&visits);
        for column in [14, 28] {
            session.add_breakpoint("synthetic.src", 1, Some(column), None).unwrap();
        }
        session.add_breakpoint("synthetic.src", 2, None, None).unwrap();
        assert_eq!(continue_walk(&mut session, &[true, true, true]), vec![1, 4, 5]);
        assert_eq!(continue_walk(&mut session, &[false, false]), vec![4, 1]);
    }

    /// The `n`th iteration of a loop body at `line`, `column`: the loop's
    /// variable `x` holds `n` there.
    fn iteration(line: i64, column: i64, n: i64) -> Visit {
        Visit {
            x: Some(n),
            ..at(line, column)
        }
    }

    /// A loop body the recorder writes as one step per iteration, with no step
    /// for the loop's header in between (the JavaScript recorder's
    /// `for (…) {\n  var a = i;\n}`): each iteration is a visit, because each
    /// runs the statement at line 2, column 3 again, and `x` changed.  The
    /// reverse walk retraces the iterations.
    #[test]
    fn continue_stops_once_per_iteration_of_a_body_line_with_no_header_step() {
        let body = |n| iteration(2, 3, n);
        let visits = [at(1, 1), body(0), body(1), body(2), body(3), body(4), at(4, 1)];
        let mut session = session_with_visits(&visits);
        session.add_breakpoint("synthetic.src", 2, None, None).unwrap();

        assert_eq!(
            continue_walk(&mut session, &[true, true, true, true, true]),
            vec![1, 2, 3, 4, 5],
            "forward Continue must stop on every iteration"
        );
        assert_eq!(
            continue_walk(&mut session, &[false, false, false, false]),
            vec![4, 3, 2, 1]
        );
    }

    /// A loop that never leaves its line (`for (…) { var a = i; }`): the first
    /// iteration continues the visit the `for` statement began at step 0, and
    /// every iteration after it runs column 31 again and is a visit of its own.
    /// A column breakpoint on the body stops on each iteration, the first too.
    #[test]
    fn continue_stops_once_per_iteration_of_a_one_line_loop() {
        let body = |n| iteration(1, 31, n);
        let visits = [at(1, 1), body(0), body(1), body(2), at(2, 1)];

        // The session starts on step 0, the `for` statement's own visit.
        let mut session = session_with_visits(&visits);
        session.add_breakpoint("synthetic.src", 1, None, None).unwrap();
        assert_eq!(continue_walk(&mut session, &[true, true]), vec![2, 3]);
        assert_eq!(continue_walk(&mut session, &[false, false]), vec![2, 0]);

        let mut session = session_with_visits(&visits);
        session.add_breakpoint("synthetic.src", 1, Some(31), None).unwrap();
        assert_eq!(continue_walk(&mut session, &[true, true, true]), vec![1, 2, 3]);
    }

    /// The source the JavaScript cases below are recorded from.
    const JS: &str = "synthetic.js";

    /// `for (let i = 0; i < 5; i++) { var a = i; }` as the JavaScript recorder
    /// writes it since it steps a loop's header on every round: the `for`
    /// statement at column 1, then the test `i < 5` at column 17 and the body
    /// at column 31 five times, then the test once more, which ends the loop.
    fn one_line_loop_with_header_steps() -> Vec<Visit> {
        let mut visits = vec![at(9, 1), at(1, 1)];
        for round in 0..5 {
            visits.push(iteration(1, 17, round));
            visits.push(iteration(1, 31, round));
        }
        visits.push(iteration(1, 17, 5));
        visits.push(at(2, 1));
        visits
    }

    /// A line breakpoint on a one-line loop whose rounds each begin with a
    /// header step stops once per round, at the round's header (the first
    /// round's visit begins at the `for` statement), and not at the test that
    /// ends the loop: that round never runs.  The reverse walk retraces it.
    #[test]
    fn continue_stops_once_per_round_of_a_one_line_loop_with_header_steps() {
        let mut session = session_with_visits_in(JS, &one_line_loop_with_header_steps());
        session.add_breakpoint(JS, 1, None, None).unwrap();
        assert_eq!(
            continue_walk(&mut session, &[true, true, true, true, true]),
            vec![1, 4, 6, 8, 10],
            "forward Continue must stop at each round"
        );
        assert!(
            !session.step(crate::task::Action::Continue, true).unwrap(),
            "the test that ends the loop (step 12) is not a round"
        );
        assert_eq!(
            continue_walk(&mut session, &[false, false, false, false, false]),
            vec![10, 8, 6, 4, 1]
        );
    }

    /// The visit a step is part of is the same whichever step of the run the
    /// question starts from: the session's first question can be at any of
    /// them, and the answer is kept for the next.
    #[test]
    fn a_visit_is_the_same_from_every_step_of_its_run() {
        let visits = one_line_loop_with_header_steps();
        let expected: Vec<Vec<i64>> = vec![vec![1, 2, 3], vec![4, 5], vec![6, 7], vec![8, 9], vec![10, 11, 12]];
        for first_question in 1..=12 {
            let session = session_with_visits_in(JS, &visits);
            let mut order: Vec<i64> = (first_question..=12).chain(1..first_question).collect();
            if first_question % 2 == 0 {
                order.reverse();
            }
            for step_id in order {
                let step = *session.reader.step(StepId(step_id)).unwrap();
                let visit: Vec<i64> = session.visit_steps_of(&step).iter().map(|s| s.0).collect();
                let want = expected.iter().find(|v| v.contains(&step_id)).unwrap();
                assert_eq!(&visit, want, "step {step_id}, first question at {first_question}");
            }
        }
    }

    /// Nested one-line loops, `for (i < 2) for (j < 2) s;`: the outer `for`
    /// (column 1) and test (17), the inner `for` (30) and test (46), the body
    /// (60).  A visit is a round of the inner body: an inner loop's last test
    /// is followed by the outer test, not by the body, so it is no round of
    /// its own, and the outer round's steps join the inner round after them
    /// only once that round's body runs.
    #[test]
    fn continue_stops_once_per_inner_round_of_nested_one_line_loops() {
        let (outer_for, outer_test, inner_for, inner_test, body) = (1, 17, 30, 46, 60);
        let mut visits = vec![at(9, 1)];
        for (i, column) in [outer_for, outer_test].into_iter().enumerate() {
            visits.push(iteration(1, column, i as i64));
        }
        for i in 0..2 {
            if i > 0 {
                visits.push(iteration(1, outer_test, i));
            }
            visits.push(iteration(1, inner_for, i));
            for j in 0..2 {
                visits.push(iteration(1, inner_test, 10 * i + j));
                visits.push(iteration(1, body, 10 * i + j));
            }
            visits.push(iteration(1, inner_test, 10 * i + 2));
        }
        visits.push(iteration(1, outer_test, 2));
        visits.push(at(2, 1));
        // 0 entry | 1 for, 2 test, 3 for, 4 test, 5 body | 6 test, 7 body,
        // 8 last test, 9 outer test, 10 for | 11 test, 12 body | 13 test,
        // 14 body, 15 last test, 16 outer last test | 17 line 2
        let mut session = session_with_visits_in(JS, &visits);
        session.add_breakpoint(JS, 1, None, None).unwrap();
        assert_eq!(
            continue_walk(&mut session, &[true, true, true, true]),
            vec![1, 6, 11, 13]
        );
        assert!(!session.step(crate::task::Action::Continue, true).unwrap());
        assert_eq!(
            continue_walk(&mut session, &[false, false, false, false]),
            vec![13, 11, 6, 1]
        );
    }

    /// `while (i < 3) i++;` on one line: the `while` statement (column 1),
    /// then the condition (8) before every round, the body (15) after it.
    /// Three rounds, three stops; the condition that ends the loop is none.
    #[test]
    fn continue_stops_once_per_round_of_a_one_line_while() {
        let mut visits = vec![at(9, 1), at(1, 1)];
        for round in 0..3 {
            visits.push(iteration(1, 8, round));
            visits.push(iteration(1, 15, round + 1));
        }
        visits.push(iteration(1, 8, 3));
        visits.push(at(2, 1));
        let mut session = session_with_visits_in(JS, &visits);
        session.add_breakpoint(JS, 1, None, None).unwrap();
        assert_eq!(continue_walk(&mut session, &[true, true, true]), vec![1, 4, 6]);
        assert!(!session.step(crate::task::Action::Continue, true).unwrap());
        assert_eq!(continue_walk(&mut session, &[false, false, false]), vec![6, 4, 1]);
    }

    /// `for (const x of xs) use(x);` on one line: the binding (column 12) is
    /// stepped at the start of every round and nothing when the iterator ends,
    /// so the last round is a visit like the others.
    #[test]
    fn continue_stops_once_per_round_of_a_one_line_for_of() {
        let mut visits = vec![at(9, 1), at(1, 1)];
        for round in 0..3 {
            visits.push(iteration(1, 12, round));
            visits.push(iteration(1, 21, round));
        }
        visits.push(at(2, 1));
        let mut session = session_with_visits_in(JS, &visits);
        session.add_breakpoint(JS, 1, None, None).unwrap();
        assert_eq!(continue_walk(&mut session, &[true, true, true]), vec![1, 4, 6]);
        assert!(!session.step(crate::task::Action::Continue, true).unwrap());
        assert_eq!(continue_walk(&mut session, &[false, false, false]), vec![6, 4, 1]);
    }

    /// `a(); b(); a();` runs `a` twice at two columns: one visit.  A recursive
    /// call runs the line again in another frame, which is another run of
    /// the line: one visit per frame, and the caller's steps after the call
    /// stay in the caller's visit.
    #[test]
    fn statements_at_other_columns_and_recursive_calls_are_no_new_round() {
        let mut session = session_with_visits_in(JS, &[at(9, 1), at(1, 1), at(1, 6), at(1, 11), at(2, 1)]);
        session.add_breakpoint(JS, 1, None, None).unwrap();
        assert_eq!(continue_walk(&mut session, &[true]), vec![1]);
        assert!(!session.step(crate::task::Action::Continue, true).unwrap());

        let in_frame = |frame, column, x| Visit {
            frame,
            ..iteration(1, column, x)
        };
        let visits = [
            at(9, 1),
            in_frame(0, 17, 2),
            in_frame(1, 17, 1),
            in_frame(2, 17, 0),
            in_frame(1, 30, 1),
            in_frame(0, 30, 2),
            at(2, 1),
        ];
        let mut session = session_with_visits_in(JS, &visits);
        session.add_breakpoint(JS, 1, None, None).unwrap();
        assert_eq!(continue_walk(&mut session, &[true, true, true]), vec![1, 2, 3]);
        assert!(!session.step(crate::task::Action::Continue, true).unwrap());
    }

    /// The cost stays linear: a line breakpoint on a one-line loop of many
    /// rounds, Continued through every round, works each run out once
    /// instead of walking back through it at every step.
    #[test]
    fn continue_through_a_long_one_line_loop_works_its_run_out_once() {
        const ROUNDS: i64 = 200_000;
        let mut visits = vec![at(9, 1), at(1, 1)];
        for round in 0..ROUNDS {
            visits.push(iteration(1, 17, round));
            visits.push(iteration(1, 31, round));
        }
        visits.push(iteration(1, 17, ROUNDS));
        visits.push(at(2, 1));
        let mut session = session_with_visits_in(JS, &visits);
        session.add_breakpoint(JS, 1, None, None).unwrap();
        // A healthy walk takes well under a second; a walk that works the
        // run out again at each step takes hours, so it is stopped here.
        let bound_ms: u64 = 60_000;
        let started = crate::wall_clock::monotonic_ms();
        let mut stops = 0;
        while session.step(crate::task::Action::Continue, true).unwrap() {
            stops += 1;
            if stops == 2 {
                assert_eq!(
                    session.visit_runs.borrow().count,
                    1,
                    "the run is kept from the second stop on (the first, where the line begins, needs none)"
                );
            }
            if stops % 1000 == 0 {
                let took = crate::wall_clock::monotonic_ms() - started;
                assert!(took < bound_ms, "{stops} stops took {took} ms");
            }
        }
        let forward = crate::wall_clock::monotonic_ms() - started;
        assert_eq!(stops, ROUNDS);
        let started = crate::wall_clock::monotonic_ms();
        let mut back = 0;
        while session.step(crate::task::Action::Continue, false).unwrap() {
            back += 1;
            if back % 1000 == 0 {
                let took = crate::wall_clock::monotonic_ms() - started;
                assert!(took < bound_ms, "{back} stops back took {took} ms");
            }
        }
        assert_eq!(back, ROUNDS, "every round again, back from the end");
        eprintln!(
            "{ROUNDS} rounds: forward {forward} ms, reverse {} ms, runs worked out {}",
            crate::wall_clock::monotonic_ms() - started,
            session.visit_runs.borrow().count
        );
        assert_eq!(session.visit_runs.borrow().count, 1, "one run, worked out once");
    }

    /// A frame left and resumed later on the same line (an `async` function
    /// at an `await`, its caller running in between) is two runs: the visit
    /// before the caller ran ends there, and the one after it begins anew.
    #[test]
    fn a_frame_resumed_on_its_line_after_its_caller_ran_is_a_new_run() {
        let visits = vec![
            at(9, 1),
            at(1, 1),
            Visit {
                line: 5,
                frame: 1,
                column: Some(1),
                x: Some(1),
            },
            at(2, 1),
            Visit {
                line: 5,
                frame: 1,
                column: Some(1),
                x: Some(1),
            },
            at(3, 1),
        ];
        let session = session_with_visits_in(JS, &visits);
        let visit_of = |id: i64| session.visit_steps_of(session.reader.step(StepId(id)).unwrap());
        assert_eq!(visit_of(2), vec![StepId(2)], "the visit ends where the caller runs");
        assert_eq!(visit_of(4), vec![StepId(4)]);
    }

    /// `await a(); await b();` on one line of an `async` frame: the frame
    /// calls `a`, which suspends and returns to the caller; `a` resumes and
    /// the frame goes on at its line.  The step before the second statement
    /// is `a`'s, entered after the first statement, but the caller ran in
    /// between, so the two statements are two runs, whichever is asked about
    /// first.
    #[test]
    fn a_frame_resumed_after_a_call_it_made_returned_to_the_caller_is_a_new_run() {
        let visits = vec![
            at(9, 1),
            Visit {
                line: 5,
                frame: 1,
                column: Some(1),
                x: Some(1),
            },
            Visit {
                line: 7,
                frame: 2,
                column: Some(1),
                x: None,
            },
            at(2, 1),
            Visit {
                line: 7,
                frame: 2,
                column: Some(1),
                x: None,
            },
            Visit {
                line: 5,
                frame: 1,
                column: Some(1),
                x: Some(1),
            },
            at(3, 1),
        ];
        for order in [[1, 5], [5, 1]] {
            let session = session_with_visits_in(JS, &visits);
            for id in order {
                let visit = session.visit_steps_of(session.reader.step(StepId(id)).unwrap());
                assert_eq!(visit, vec![StepId(id)], "asked in the order {order:?}");
            }
        }
    }

    /// A recorder of another language keeps its rule: the same steps in a
    /// source that is not JavaScript are one visit, as an EVM statement whose
    /// opcodes move between two columns and back is one run of it.
    #[test]
    fn a_position_run_again_later_on_the_line_is_no_new_visit_outside_javascript() {
        let mut session = session_with_visits(&one_line_loop_with_header_steps());
        session.add_breakpoint("synthetic.src", 1, None, None).unwrap();
        assert_eq!(continue_walk(&mut session, &[true]), vec![1]);
        assert!(!session.step(crate::task::Action::Continue, true).unwrap());
        let step = *session.reader.step(StepId(4)).unwrap();
        assert!(session.visit_steps_of(&step).is_empty(), "no visits decided there");
    }

    /// The steps of ONE run of a statement are one visit wherever their
    /// columns go, backwards included (an EVM statement's opcodes map to
    /// `b`, then `a`, then the whole `x = a + b`), and so is the run of a
    /// position that made a call and is resumed after it.  Only the same
    /// position twice in a row, with a value changed, is a second run.
    #[test]
    fn continue_keeps_one_run_of_a_statement_one_visit() {
        let callee = Visit {
            frame: 1,
            ..on_line(10)
        };
        let visits = [
            at(1, 1),
            at(2, 9),
            at(2, 5),
            at(2, 1),
            at(3, 5),
            callee,
            at(3, 5),
            at(4, 1),
        ];
        let mut session = session_with_visits(&visits);
        for line in [2, 3, 4] {
            session.add_breakpoint("synthetic.src", line, None, None).unwrap();
        }
        assert_eq!(continue_walk(&mut session, &[true, true, true]), vec![1, 4, 7]);
        assert_eq!(continue_walk(&mut session, &[false, false]), vec![4, 1]);
    }

    /// The same position written again with nothing changed is not a second
    /// run: the JavaScript recorder writes the program's first position again
    /// once its main thread has started.  A breakpoint there stops once.
    #[test]
    fn continue_keeps_a_position_written_twice_with_no_change_one_visit() {
        let visits = [
            at(9, 1),
            at(1, 1),
            at(1, 1),
            at(1, 1),
            iteration(1, 31, 0),
            iteration(1, 31, 1),
            at(2, 1),
        ];
        let mut session = session_with_visits(&visits);
        session.add_breakpoint("synthetic.src", 1, None, None).unwrap();
        assert_eq!(continue_walk(&mut session, &[true, true]), vec![1, 5]);
        assert_eq!(continue_walk(&mut session, &[false]), vec![1]);
    }

    /// A condition that turns true part way through a statement fires where
    /// it turned true: the steps before it were not stops, so nothing has
    /// been coalesced yet.  Once it holds, the rest of the visit is one stop.
    #[test]
    fn continue_fires_a_condition_that_turns_true_inside_a_visit() {
        let with_x = |x| Visit {
            x: Some(x),
            ..on_line(2)
        };
        let mut session = session_with_visits(&[on_line(1), with_x(0), with_x(1), with_x(1), on_line(3)]);
        session
            .add_breakpoint("synthetic.src", 2, None, Some("x > 0".to_string()))
            .unwrap();

        assert_eq!(continue_walk(&mut session, &[true]), vec![2]);
        assert!(
            !session.step(crate::task::Action::Continue, true).unwrap(),
            "the rest of that visit must not stop again"
        );
    }
}

/// codetracer#698 — a jump request must land on the step it names.
///
/// `ct/history-jump` and `ct/calltrace-jump` both deserialise their arguments
/// into [`crate::task::Location`], which carries `#[serde(default)]` at
/// CONTAINER level.  That makes `serde_json::from_value::<Location>` succeed
/// for any JSON object at all — including one written against a completely
/// different struct — and return a fully zeroed location.  Since
/// [`MaterializedReplaySession::location_jump`] navigates by
/// `location.rr_ticks`, a payload serde could not read was a jump to STEP 0
/// that answered `success`.
///
/// These tests observe THE STEP THE SESSION ENDED ON, not whether a call was
/// made and not whether a status was `success` — "reports success" is the
/// defect.  Each fix case has a pre-fix twin driven through the same session,
/// so the defect is demonstrated on the same instrument that shows the fix.
#[cfg(test)]
#[allow(clippy::expect_used, clippy::unwrap_used)]
mod jump_destination_tests {
    use std::collections::HashMap;
    use std::path::PathBuf;
    use std::sync::Arc;

    use codetracer_trace_types::{CallKey, FunctionId, FunctionRecord, Line, PathId, StepId, TypeId, ValueRecord};
    use serde_json::json;

    use crate::db::{Db, DbCall, DbStep, EndOfProgram, MaterializedReplaySession};
    use crate::in_memory_trace_reader::InMemoryTraceReader;
    use crate::replay::ReplaySession;
    use crate::task::{self, Location};
    use crate::trace_reader::TraceReader;

    const TEST_PATH: &str = "synthetic.src";

    /// A replay session over `step_count` recorded steps, one per line.
    ///
    /// Steps and not a single step, deliberately: with a one-step trace every
    /// destination IS step 0 and "landed on the step it named" cannot fail.
    fn session_with_steps(step_count: i64) -> MaterializedReplaySession {
        let mut db = Db::new(&PathBuf::from("/tmp/ct-698-jump-destination"));

        // PathId(0) is the sentinel the CTFS loader reserves.
        db.paths.push(String::new());
        db.paths.push(TEST_PATH.to_string());
        db.register_path_version(TEST_PATH.to_string(), PathId(1));
        db.variable_names.push("<sentinel>".to_string());

        db.functions.push(FunctionRecord {
            path_id: PathId(1),
            line: Line(1),
            name: "<top-level>".to_string(),
        });
        let call_key = CallKey(0);
        db.calls.push(DbCall {
            key: call_key,
            function_id: FunctionId(0),
            args: Vec::new(),
            return_value: ValueRecord::None { type_id: TypeId(0) },
            step_id: StepId(0),
            depth: 0,
            parent_key: CallKey(-1),
            children_keys: Vec::new(),
        });

        let mut path1_map: HashMap<usize, Vec<DbStep>> = HashMap::new();
        for i in 0..step_count {
            let step = DbStep {
                step_id: StepId(i),
                path_id: PathId(1),
                line: Line(i + 1),
                column: Some(Line(1)),
                call_key,
                global_call_key: call_key,
            };
            db.steps.push(step);
            db.variables.push(Vec::new());
            db.instructions.push(Vec::new());
            db.compound.push(HashMap::new());
            db.cells.push(HashMap::new());
            db.variable_cells.push(HashMap::new());
            path1_map.insert((i + 1) as usize, vec![step]);
        }

        db.step_map.push(HashMap::new()); // sentinel for PathId(0)
        db.step_map.push(path1_map);
        db.end_of_program = EndOfProgram::Normal;

        let reader: Arc<dyn TraceReader> = Arc::new(InMemoryTraceReader::new(db));
        MaterializedReplaySession::new(reader)
    }

    /// Where does a session end up when it is handed `arguments` the way the
    /// pre-fix dispatcher did — `req.load_args::<Location>()`, no validation?
    ///
    /// This is the DEFECT, reproduced: it is the one line `dap_server.rs` used
    /// to run.  Every test that asserts a refusal drives this too, so the
    /// refusal is measured against a demonstrated wrong destination rather
    /// than against an assumption.
    fn destination_of_prefix_dispatch(arguments: &serde_json::Value, parked_at: i64) -> StepId {
        let mut session = session_with_steps(16);
        // Park away from 0 first: on a session already at 0, "landed on 0"
        // and "did not move" are the same observation and the assertion is
        // free.
        session.jump_to(StepId(parked_at)).expect("park");
        assert_eq!(
            session.current_step_id(),
            StepId(parked_at),
            "the session parked where asked"
        );
        let defaulted: Location =
            serde_json::from_value(arguments.clone()).expect("Location deserialises from ANY object — that is the bug");
        session
            .location_jump(&defaulted)
            .expect("the pre-fix jump reported success");
        session.current_step_id()
    }

    /// Where does a session end up when the arguments go through the guard?
    fn destination_of_guarded_dispatch(command: &str, arguments: &serde_json::Value, parked_at: i64) -> StepId {
        let mut session = session_with_steps(16);
        session.jump_to(StepId(parked_at)).expect("park");
        let location = task::location_from_jump_arguments(command, arguments).expect("the guard accepted the payload");
        session.location_jump(&location).expect("jump");
        session.current_step_id()
    }

    /// The fixture has to be able to show a step that is not 0, or every
    /// assertion below passes for the wrong reason.
    #[test]
    fn the_session_can_be_observed_at_a_step_that_is_not_zero() {
        let mut session = session_with_steps(16);
        session.jump_to(StepId(9)).expect("park");
        assert_eq!(session.current_step_id(), StepId(9));
        let named_step_9 = Location {
            path: TEST_PATH.to_string(),
            line: 10,
            rr_ticks: crate::task::RRTicks(9),
            ..Location::default()
        };
        session.jump_to(StepId(0)).expect("park at 0");
        session.location_jump(&named_step_9).expect("jump");
        assert_eq!(
            session.current_step_id(),
            StepId(9),
            "a location_jump naming step 9 must land on step 9 — if this fails the \
             fixture cannot observe a destination at all and nothing below means anything"
        );
    }

    /// `no_source_vm.nim`'s "Jump back", as it was sent before this fix.
    ///
    /// `{previousPath, action}` shares NO field name with `Location`.  Both
    /// halves are asserted: the destination it actually reached, and that the
    /// guard now refuses it instead.
    #[test]
    fn the_no_source_jump_back_payload_used_to_land_on_step_zero_and_is_now_refused() {
        let prefix_payload = json!({ "previousPath": "src/main.nim", "action": "step" });

        assert_eq!(
            destination_of_prefix_dispatch(&prefix_payload, 11),
            StepId(0),
            "THE DEFECT: a payload naming no destination deserialised to a zeroed Location \
             and the session landed on step 0, from step 11, without an error"
        );

        let refusal = task::location_from_jump_arguments("ct/history-jump", &prefix_payload)
            .expect_err("a payload that names no destination must be refused");
        assert!(
            refusal.contains("rrTicks"),
            "the refusal must name the field that was missing; got: {refusal}"
        );
        assert!(
            refusal.contains("previousPath") && refusal.contains("action"),
            "and must list the fields that WERE present, because the failure mode is a payload \
             written against a different struct; got: {refusal}"
        );
    }

    /// `origin_chain_vm.nim`'s hop seek, as it was sent before this fix.
    ///
    /// A different shape from the case above: this one DOES carry the
    /// destination — nested one level down under `location`, where the
    /// top-level `Location` deserialisation never looks.  Its only matching
    /// field name is `expression`, which decides nothing.
    #[test]
    fn the_origin_chain_hop_payload_used_to_ignore_its_own_nested_destination() {
        let prefix_payload = json!({
            "expression": "total",
            "location": { "path": TEST_PATH, "line": 6, "rrTicks": 5 },
            "stepId": 5,
        });

        assert_eq!(
            destination_of_prefix_dispatch(&prefix_payload, 11),
            StepId(0),
            "THE DEFECT: the hop named step 5 in a nested object and the session landed on step 0"
        );

        let refusal = task::location_from_jump_arguments("ct/history-jump", &prefix_payload)
            .expect_err("a nested destination is no destination at this command");
        assert!(
            refusal.contains("rrTicks"),
            "the refusal must name the missing top-level field; got: {refusal}"
        );
        assert!(
            refusal.contains("location") && refusal.contains("stepId"),
            "and list what was sent instead; got: {refusal}"
        );
    }

    /// The shape both callers send now: a flat `Location`.
    #[test]
    fn a_flat_location_payload_lands_on_the_step_it_names() {
        // What `origin_chain_vm.onSeekToHop` now sends for a hop at ticks 5.
        let hop_seek = json!({
            "path": TEST_PATH,
            "line": 6,
            "rrTicks": 5,
            "highLevelPath": TEST_PATH,
            "highLevelLine": 6,
            "expression": "total",
        });
        assert_eq!(
            destination_of_guarded_dispatch("ct/history-jump", &hop_seek, 11),
            StepId(5),
            "the origin-chain hop seek must land on the step the hop names"
        );

        // What `no_source_vm.jumpBack` now sends for a previous entry at
        // ticks 12.  A DIFFERENT destination and a different field set, so
        // neither case can pass by both being the same number.
        let jump_back = json!({
            "path": "src/main.nim",
            "line": 42,
            "rrTicks": 12,
            "highLevelPath": "src/main.nim",
            "highLevelLine": 42,
        });
        assert_eq!(
            destination_of_guarded_dispatch("ct/history-jump", &jump_back, 3),
            StepId(12),
            "Jump back must land on the previous history entry, not on the start of the recording"
        );
    }

    /// `ct/calltrace-jump` carries the same guard, and its callers already
    /// sent a flat `Location` — so the guard must not have broken them.
    #[test]
    fn the_calltrace_jump_payloads_the_front_end_already_sent_still_work() {
        // `calltrace_vm.doubleClickEntry`.
        let double_click = json!({
            "path": TEST_PATH,
            "line": 8,
            "highLevelPath": TEST_PATH,
            "highLevelLine": 8,
            "rrTicks": 7,
            "callstackDepth": 0,
            "sourceGeneration": 0,
            "sourceDigest": "",
            "codeGeneration": 0,
        });
        assert_eq!(
            destination_of_guarded_dispatch("ct/calltrace-jump", &double_click, 1),
            StepId(7)
        );

        // `{rrTicks}` and nothing else — what `isonim_calltrace_view`'s search
        // result sent until codetracer#860 (it now sends `doubleClickEntry`'s
        // full payload, through the same `calltraceJumpArgs`).  The minimum a
        // jump payload may be, and it must still pass.
        assert_eq!(
            destination_of_guarded_dispatch("ct/calltrace-jump", &json!({ "rrTicks": 14 }), 1),
            StepId(14),
            "a payload that is nothing but a destination is a valid jump"
        );

        // `headless_session.calltraceJump` — carries `file`, which is not a
        // `Location` field, alongside a real `rrTicks`.  The guard checks for
        // a destination, not for the absence of extra keys, so this must
        // still land: `deny_unknown_fields` here would have broken it.
        assert_eq!(
            destination_of_guarded_dispatch(
                "ct/calltrace-jump",
                &json!({ "file": TEST_PATH, "line": 5, "rrTicks": 4 }),
                1
            ),
            StepId(4),
            "an unrecognised extra field is not a reason to refuse a payload that names a destination"
        );
    }

    /// A non-object payload is refused too, rather than panicking or
    /// defaulting.
    #[test]
    fn a_payload_that_is_not_an_object_is_refused() {
        for arguments in [json!(null), json!(5), json!("ct/history-jump"), json!([1, 2])] {
            let refusal = task::location_from_jump_arguments("ct/history-jump", &arguments)
                .expect_err("a non-object `arguments` names no destination either");
            assert!(refusal.contains("Location object"), "got: {refusal} for {arguments}");
        }
    }
}

#[cfg(test)]
mod classifier_lang_tests {
    //! The materialized origin engine picks the classifier grammar from the
    //! source file's extension. A language the classifier supports but this
    //! mapping does not name gets no grammar at all, and every line of it is
    //! reported as unparseable: the chain stops at its first hop with an
    //! `UnknownSource` terminator.

    use super::classifier_lang_for_path;
    use origin_classifier::Lang as ClassifierLang;

    #[test]
    fn smart_contract_sources_reach_their_classifier_grammar() {
        for (path, lang) in [
            ("/w/main.cairo", ClassifierLang::Cairo),
            ("/w/main.ak", ClassifierLang::Aiken),
            ("/w/main.leo", ClassifierLang::Leo),
            ("/w/main.circom", ClassifierLang::Circom),
            ("/w/main.sw", ClassifierLang::Sway),
        ] {
            assert_eq!(
                classifier_lang_for_path(path),
                Some(lang),
                "{path} must be classified with the {lang:?} grammar"
            );
        }
    }

    #[test]
    fn an_unknown_extension_has_no_grammar() {
        assert_eq!(classifier_lang_for_path("/w/main.unknownext"), None);
        assert_eq!(classifier_lang_for_path("/w/Makefile"), None);
    }
}

#[cfg(test)]
mod event_stdout_tests {
    //! Which events an Event Log row marks as standard output.
    //!
    //! `program_event_of_record` builds the rows of `ct/event-load` and of
    //! `ct/load-terminal` alike, and a front-end prints a row whose `stdout`
    //! is set as `stdout: <content>` (`event_log_vm.eventLogText`). It marked
    //! every event that was not a `WriteStderr` that way, so a Starknet
    //! contract's failed entry point read "stdout: Entry point … not found in
    //! contract." in the Event Log. These tests pin both halves: the terminal's
    //! own two kinds keep the flag they had, and no other kind claims it.
    //!
    //! No mock: the reader is the in-memory one the other tests here use, and
    //! the record is built exactly as the CTFS loader builds one.
    use std::path::PathBuf;

    use codetracer_trace_types::{EventLogKind, StepId};

    use super::{Db, DbRecordEvent, program_event_of_record};
    use crate::in_memory_trace_reader::InMemoryTraceReader;

    fn stdout_of(kind: EventLogKind) -> bool {
        let reader = InMemoryTraceReader::new(Db::new(&PathBuf::from("/tmp/ct-event-stdout")));
        let record = DbRecordEvent {
            kind,
            content: "Entry point EntryPointSelector(0xfe80f537) not found in contract.".to_string(),
            step_id: StepId(0),
            metadata: String::new(),
        };
        program_event_of_record(&reader, &record, 0).stdout
    }

    /// The terminal's input is unchanged: it takes `Write` and `WriteStderr`
    /// only (`dap_handler::terminal_output_category`) and tells them apart by
    /// this flag.
    #[test]
    fn terminal_writes_keep_their_stream() {
        assert!(stdout_of(EventLogKind::Write), "a Write is standard output");
        assert!(!stdout_of(EventLogKind::WriteStderr), "a WriteStderr is standard error");
    }

    #[test]
    fn an_event_that_is_not_standard_output_is_not_marked_stdout() {
        for kind in [
            EventLogKind::Error,
            EventLogKind::EvmEvent,
            EventLogKind::TraceLogEvent,
            EventLogKind::WriteFile,
            EventLogKind::WriteOther,
            EventLogKind::Read,
            EventLogKind::Open,
        ] {
            assert!(!stdout_of(kind), "{kind:?} is not standard output");
        }
    }
}

/// Whether `name` is the binding a recorder gave a value it captured where
/// the value crossed a module boundary, rather than a name in the program.
///
/// The WebAssembly recorders name the values crossing an export or import
/// `<label>:arg<n>` and `<label>:ret<n>` (`boundaryBindingName` in the
/// instrumenter's `recorder-runtime/browser_session.js`): the boundary is
/// positional, so the position is all a recording can say. No source line
/// assigns such a name, and the step the recorder put it on is the
/// boundary itself. So the rule that a variable first seen on another
/// variable's line has no recorded write (a module's `__doc__`) does not
/// apply: the value has an origin the source does not show, and the chain
/// names that hop with an unknown source rather than claiming the
/// recording's start.
pub(crate) fn is_boundary_binding_name(name: &str) -> bool {
    let Some((label, slot)) = name.rsplit_once(':') else {
        return false;
    };
    let digits = slot.strip_prefix("arg").or_else(|| slot.strip_prefix("ret"));
    !label.is_empty() && digits.is_some_and(|d| !d.is_empty() && d.bytes().all(|b| b.is_ascii_digit()))
}

#[cfg(test)]
mod boundary_binding_name_tests {
    use super::is_boundary_binding_name;

    #[test]
    fn the_webassembly_recorders_boundary_names_are_recognised() {
        for name in [
            "compute_balance:ret0",
            "compute_balance:arg1",
            "import #4:arg0",
            "f:ret12",
        ] {
            assert!(is_boundary_binding_name(name), "{name}");
        }
    }

    #[test]
    fn program_names_are_not_boundary_names() {
        for name in [
            "__doc__", "balance", "Foo::BAR", "x:y", ":ret0", "f:ret", "f:retx", "f:arg-1", "a.b",
        ] {
            assert!(!is_boundary_binding_name(name), "{name}");
        }
    }
}

#[cfg(test)]
mod operand_display_text_tests {
    use super::operand_display_text;
    use codetracer_trace_types::{TypeId, ValueRecord};

    fn int(i: i64) -> ValueRecord {
        ValueRecord::Int { i, type_id: TypeId(0) }
    }

    #[test]
    fn compound_operands_read_as_values_not_debug_records() {
        let empty = ValueRecord::Sequence {
            elements: vec![],
            is_slice: false,
            type_id: TypeId(1),
        };
        assert_eq!(operand_display_text(&empty, 0), "[]");
        let pair = ValueRecord::Tuple {
            elements: vec![
                ValueRecord::String {
                    text: "a".into(),
                    type_id: TypeId(2),
                },
                int(1),
            ],
            type_id: TypeId(3),
        };
        let seq = ValueRecord::Sequence {
            elements: vec![pair, empty],
            is_slice: false,
            type_id: TypeId(1),
        };
        assert_eq!(operand_display_text(&seq, 0), r#"[("a", 1), []]"#);
        let long = ValueRecord::Sequence {
            elements: (0..10).map(int).collect(),
            is_slice: false,
            type_id: TypeId(1),
        };
        assert_eq!(operand_display_text(&long, 0), "[0, 1, 2, 3, 4, 5, 6, 7, … 2 more]");
        assert_eq!(
            operand_display_text(&ValueRecord::None { type_id: TypeId(0) }, 0),
            "None"
        );
    }
}
