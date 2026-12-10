//! The Step List's rows: `ct/load-step-lines` (`Handler::load_step_lines`).
//!
//! Each row is one executed step with the text of the line it ran. That text
//! is resolved when rows are requested, per step, from the recording's own
//! copy of the VERSION the step ran when the recording carries one, and
//! otherwise from the replay host's working tree, labelled as such
//! ([`LineStep::source_origin`]). See [`StepLineSources::line_for`] for why
//! the order and the label matter.

use std::cmp::{max, min};
use std::collections::HashSet;
use std::path::Path;
use std::sync::Arc;

use codetracer_trace_types::{CallKey, StepId};
use log::info;

use crate::dap_ext::SourceOriginKind;
use crate::db::{DbStep, MaterializedReplaySession};
use crate::distinct_vec::DistinctVec;
use crate::expr_loader::{ExprLoader, SourceOrigin};
use crate::flow_preloader::FlowPreloader;
use crate::task::{FlowMode, LineStep, LineStepKind, LineStepValue, Location, TraceKind};
use crate::trace_reader::TraceReader;

/// The text a line row shows when its step's source line could not be read
/// from anywhere (the row's `source_origin` is then `unavailable`).
pub const NOT_READABLE: &str = "<not readable>";

/// What [`StepLinesLoader::load_lines`] reads each row's source line with.
///
/// The text is read when rows are requested, not when the loader is built.
/// The loader is built with the handler, before the session knows where the
/// recording's own copies are (`Handler::load_bundled_sources` runs after
/// construction), so a text read then could only ever have come from the
/// working tree: that is how every version of a hot-reloaded path used to
/// render against the replay-time file, under no label.
pub struct StepLineSources<'a> {
    /// The session's source loader: its file cache and its source-reading
    /// rule (`crate::source_access`).
    pub expr_loader: &'a mut ExprLoader,
    /// The directory holding the recording's bundled sources, keyed by
    /// recorded path AND version (`crate::expr_loader::bundled_source_path`),
    /// when the recording has one (`Handler::meta_dat_sources_root`).
    pub bundled_sources_root: Option<&'a Path>,
}

impl StepLineSources<'_> {
    /// The text of the line `step` ran, and where it was read.
    ///
    /// A recording can hold several versions of one path (a hot code reload
    /// records each under its own path id), and the replay host's file at that
    /// path holds at most one of them — or none, once it is edited after
    /// recording. Showing that file's line for every step renders pre-reload
    /// steps against post-reload text (or edits nobody ran) as if it were what
    /// ran. So, in order:
    ///
    /// 1. **The recording's own copy of this step's version**: the bundle,
    ///    read for the version ordinal of the step's OWN path id
    ///    (`TraceReader::path_version_ordinal`) and keyed by the path as
    ///    recorded, which is how the bundle is written. Labelled
    ///    [`SourceOriginKind::Payload`].
    /// 2. **The working tree**, through [`ExprLoader::get_source_line_v2`]'s
    ///    filesystem read of the file the row names (the recorded path under
    ///    the recorded working directory, as `Location::path` spells it).
    ///    Nothing ties that file to the version the step ran, so it is labelled
    ///    [`SourceOriginKind::WorkingTree`] — unverified, never reported as
    ///    the recording's (the contract `SourceOriginKind` documents and the
    ///    clients' `source_provider.nim` enforces). With host source reads
    ///    off, the loader reads only the recording's unversioned copies there
    ///    (`crate::source_access`), which are no more tied to the step's
    ///    version, so the label is the same.
    /// 3. **Nothing**: [`NOT_READABLE`], labelled
    ///    [`SourceOriginKind::Unavailable`].
    ///
    /// The trace folder's `files/` is not consulted on its own: it holds one
    /// copy per path string, and for a recording made through `ct record`
    /// that copy is taken after the program ran, so for a file reloaded in
    /// place it holds only the last version. A recorder that keeps one path id
    /// across a reload leaves nothing that tells those apart.
    pub fn line_for(&mut self, reader: &dyn TraceReader, step: &DbStep) -> (String, SourceOriginKind) {
        let recorded = reader.path(step.path_id).unwrap_or("");
        if recorded.is_empty() {
            return (NOT_READABLE.to_string(), SourceOriginKind::Unavailable);
        }
        // 1-based, as `ExprLoader::get_source_line` counts. A step on line 0
        // names no line: there is nothing to show, as there never was.
        let row = usize::try_from(step.line.0).unwrap_or(0);
        if row == 0 {
            return (String::new(), SourceOriginKind::Unavailable);
        }
        let generation = reader.path_version_ordinal(step.path_id);
        if let Some(root) = self.bundled_sources_root
            && let Some(line) = self
                .expr_loader
                .bundled_source_line(Path::new(recorded), row, root, generation)
        {
            return (line, SourceOriginKind::Payload);
        }
        // The file this row names (`Location::path`, which a client opens
        // beside it): the recorded path under the recorded working directory.
        // No bundle root here: step 1 asked the bundle under the recorded
        // spelling, which is how it is keyed.
        let working_tree_path = reader.workdir().join(recorded);
        match self
            .expr_loader
            .get_source_line_v2(&working_tree_path, row, None, generation)
        {
            (line, SourceOrigin::Filesystem) => (line, SourceOriginKind::WorkingTree),
            (line, SourceOrigin::BundledMetaData) => (line, SourceOriginKind::Payload),
            (_, SourceOrigin::Unavailable) => (NOT_READABLE.to_string(), SourceOriginKind::Unavailable),
        }
    }
}

#[derive(Debug, Clone)]
pub struct StepLinesLoader {
    pub global_line_steps: DistinctVec<StepId, Option<LineStep>>,
    flow_loaded: HashSet<i64>,
}

impl StepLinesLoader {
    #[allow(clippy::expect_used)]
    pub fn new(reader: &dyn TraceReader, expr_loader: &mut ExprLoader) -> Self {
        let mut global_line_steps = DistinctVec::new();
        for step_id_int in 0..reader.step_count() {
            let step_id = StepId(step_id_int as i64);
            let line_step = reader
                .step(step_id)
                .map(|_| Self::simple_line_step(step_id, reader, expr_loader));
            global_line_steps.push(line_step);
        }
        StepLinesLoader {
            global_line_steps,
            flow_loaded: HashSet::new(),
        }
    }

    /// The row of `step_id`, without its source text: that is read when the
    /// row is requested ([`StepLineSources::line_for`]).
    fn simple_line_step(step_id: StepId, reader: &dyn TraceReader, expr_loader: &mut ExprLoader) -> LineStep {
        LineStep {
            kind: LineStepKind::Line,
            // used with different meaning! absolute,
            // because it's a global list
            // when preparing for client, replace for now with a relative one
            // as we are compatible with the rr/gdb backend
            // no virtualization for now for this
            delta: step_id.0,

            location: reader.load_location(step_id, CallKey(-1), expr_loader),
            source_line: String::new(),
            source_origin: None,
            // TODO? iteration_info: vec![],
            values: vec![],
        }
    }

    /// The rows from `backward_count` steps before `location` to
    /// `forward_count` steps from it on, each line row with its source text
    /// read through `sources` ([`StepLineSources::line_for`]).
    pub fn load_lines(
        &mut self,
        location: &Location,
        backward_count: usize,
        forward_count: usize,
        reader: Arc<dyn TraceReader>,
        flow_preloader: &mut FlowPreloader,
        sources: &mut StepLineSources<'_>,
    ) -> Vec<LineStep> {
        let mut line_steps = vec![];
        let location_step_index = location.rr_ticks.0;

        // ensure `start_index` >= 0
        let start_index: usize = max(location_step_index - backward_count as i64, 0i64) as usize;

        // ensure `min_sum` >= 0 => `until_index` >= 0 if rr_ticks hypothetically is a very negative number
        let until_sum: usize = max(location_step_index + forward_count as i64, 0i64) as usize;
        let until_index: usize = min(until_sum, self.global_line_steps.len());

        let mut last_callstack_depth = location.callstack_depth;
        let mut last_function_name = location.function_name.clone();

        for step_id_int in start_index..until_index {
            if step_id_int >= self.global_line_steps.len() {
                break;
            }
            let step_id = StepId(step_id_int as i64);
            if self.global_line_steps[step_id].is_none() {
                continue;
            }
            let call_key = reader.call_key_for_step(step_id).unwrap_or(CallKey(-1));
            if !self.flow_loaded.contains(&call_key.0) {
                let Some(line_step) = self.global_line_steps[step_id].as_ref() else {
                    continue;
                };
                let location = line_step.location.clone();
                let mut replay = MaterializedReplaySession::new(Arc::clone(&reader));
                let flow_update = flow_preloader.load(location, FlowMode::Call, TraceKind::Materialized, &mut replay);
                if !flow_update.error && !flow_update.view_updates.is_empty() {
                    let flow_view_update = &flow_update.view_updates[0];
                    for flow_step in flow_view_update.steps.iter() {
                        let flow_values: Vec<LineStepValue> = flow_step
                            .before_values
                            .iter()
                            .map(|(expression, value)| LineStepValue {
                                expression: expression.clone(),
                                value: value.clone(),
                            })
                            .collect();
                        if let Some(Some(line_step)) = self.global_line_steps.get_mut(StepId(flow_step.rr_ticks.0)) {
                            line_step.values = flow_values;
                        }
                    }
                    self.flow_loaded.insert(call_key.0);
                }
            }
            if step_id_int < self.global_line_steps.len() {
                let Some(mut line_step) = self.global_line_steps[step_id].clone() else {
                    continue;
                };
                // should be
                //   negative for step_id < location_step_index: (backwards)
                //   positive for step_id >= location_step_index: (forwards)
                line_step.delta = step_id_int as i64 - location_step_index;
                let (source_line, source_origin) = match reader.step(step_id) {
                    Some(step) => sources.line_for(&*reader, step),
                    None => (NOT_READABLE.to_string(), SourceOriginKind::Unavailable),
                };
                line_step.source_line = source_line;
                line_step.source_origin = Some(source_origin);

                info!(
                    "new and last {} {}",
                    line_step.location.callstack_depth, last_callstack_depth
                );
                // TODO: potentially we can do it even in a simpler way, just by checking
                // calls on those steps, and call_key
                // but this was closer to the rr/gdb impl
                if line_step.location.callstack_depth != last_callstack_depth {
                    let event_line_step =
                        self.load_call_or_return_line_step(&line_step, last_callstack_depth, &last_function_name);
                    line_steps.push(event_line_step);
                }
                last_callstack_depth = line_step.location.callstack_depth;
                last_function_name = line_step.location.function_name.clone();
                line_steps.push(line_step);
            }
        }
        line_steps
    }

    fn load_call_or_return_line_step(
        &self,
        line_step: &LineStep,
        last_callstack_depth: usize,
        last_function_name: &str,
    ) -> LineStep {
        let function_name = &line_step.location.function_name;
        // TODO also location.key

        // (alexander):
        // here, the logic is different from rr/gdb backend!
        // we only iterate forward, in rr/gdb is more complex, as for reverse,
        // we iterate backwards
        // but trying initially to copy the logic was wrong, as I forgot that difference
        let (event_kind, description) = if line_step.location.callstack_depth > last_callstack_depth {
            (LineStepKind::Call, format!("call {function_name}"))
        } else {
            // <
            (LineStepKind::Return, format!("return from call {last_function_name}"))
        };
        LineStep {
            kind: event_kind,
            location: line_step.location.clone(),
            // for now preserving the same delta as step, for compat and consistensy:
            // it's used for jumping/stepping to the original line step in rr/gdb backend
            delta: line_step.delta,
            source_line: description,
            // A description, not source text: nothing was read.
            source_origin: None,
            values: vec![],
        }
    }
}
