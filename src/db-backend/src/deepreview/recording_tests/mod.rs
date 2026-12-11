//! DeepReview over recordings written for the test: the collector and the
//! `review-collect` entry point, checked against what the recordings contain.
//!
//! # The recordings
//!
//! Each case writes its own recording with the production Rust trace writer
//! (`codetracer_trace_writer`, `TraceEventsFileFormat::Binary`) and reads it
//! through the production [`collect`](super::collector::collect): a legacy
//! `trace.bin` event stream beside its `trace_metadata.json`, which is the
//! layout `materialized_source::open_materialized_trace` reads without a
//! recorder, a `nargo` or the `nim-reader` feature. A case therefore states
//! the program it reviews event by event, and every number it asserts follows
//! from those events rather than from a recorder's version.
//!
//! The trace processor gives the step recorded just before a call to the
//! callee (`DbCall::step_id`, the call-site step), so a case that wants a step
//! to stay in the caller records one after the callee returns.
//!
//! The reviewed sources use a file extension no tree-sitter grammar claims, so
//! the flow falls back to the values the trace itself recorded at each step,
//! whichever grammars the build includes.
//!
//! [`collect`]: super::collector::collect

use std::path::{Path, PathBuf};

use codetracer_trace_types::{Line, NONE_TYPE_ID, TypeKind, ValueRecord};
use codetracer_trace_writer::{TraceEventsFileFormat, create_trace_writer, trace_writer::TraceWriter};

use super::collector::CollectOptions;
use super::json::{DeepReviewData, FileData};
use super::unified_diff::parse_unified_diff;

mod collect;
mod run;

/// A recording being written: a program's events, in the order it ran them.
///
/// Built by value so a case reads like the program it records:
/// `Recording::start(&dir, &source).call("main", 3).step(4).finish()`.
pub(super) struct Recording {
    writer: Box<dyn TraceWriter + Send>,
    dir: PathBuf,
    source: PathBuf,
    /// Calls opened and not yet returned from, `<toplevel>` included.
    open_calls: usize,
}

impl Recording {
    /// Start recording into `dir` a program whose entry point is line 1 of
    /// `source`. The writer's `start` opens the `<toplevel>` call and emits the
    /// entry step there (`trace-events.md`, "Recorder Integration — Starting a
    /// Recording").
    pub(super) fn start(dir: &Path, source: &Path) -> Self {
        std::fs::create_dir_all(dir).expect("create the recording directory");
        let mut writer = create_trace_writer("reviewed-program", &[], TraceEventsFileFormat::Binary);
        let w = writer.as_mut();
        TraceWriter::set_workdir(w, dir);
        TraceWriter::begin_writing_trace_metadata(w, &dir.join("trace_metadata.json")).expect("begin metadata");
        TraceWriter::finish_writing_trace_metadata(w).expect("write trace_metadata.json");
        TraceWriter::begin_writing_trace_events(w, &dir.join("trace.bin")).expect("begin trace.bin");
        TraceWriter::begin_writing_trace_paths(w, &dir.join("trace_paths.json")).expect("begin paths");
        TraceWriter::start(w, source, Line(1));
        Recording {
            writer,
            dir: dir.to_path_buf(),
            source: source.to_path_buf(),
            open_calls: 1,
        }
    }

    /// One step on `line` of the entry source.
    pub(super) fn step(self, line: i64) -> Self {
        let source = self.source.clone();
        self.step_at(&source, line)
    }

    /// One step on `line` of `path`.
    pub(super) fn step_at(mut self, path: &Path, line: i64) -> Self {
        TraceWriter::register_step(self.writer.as_mut(), path, Line(line));
        self
    }

    /// Enter `function`, defined at `defined_at` in the entry source.
    pub(super) fn call(self, function: &str, defined_at: i64) -> Self {
        let source = self.source.clone();
        self.call_at(function, &source, defined_at)
    }

    /// Enter `function`, defined at `defined_at` in `path`.
    pub(super) fn call_at(mut self, function: &str, path: &Path, defined_at: i64) -> Self {
        let id = TraceWriter::ensure_function_id(self.writer.as_mut(), function, path, Line(defined_at));
        TraceWriter::register_call(self.writer.as_mut(), id, vec![]);
        self.open_calls += 1;
        self
    }

    /// Return from the innermost open call.
    pub(super) fn ret(mut self) -> Self {
        assert!(self.open_calls > 0, "a return with no call open");
        TraceWriter::register_return(self.writer.as_mut(), ValueRecord::None { type_id: NONE_TYPE_ID });
        self.open_calls -= 1;
        self
    }

    /// The integer `value` of variable `name`, recorded at the latest step.
    pub(super) fn int(mut self, name: &str, value: i64) -> Self {
        let w = self.writer.as_mut();
        let int = TraceWriter::ensure_type_id(w, TypeKind::Int, "int");
        TraceWriter::register_variable_with_full_value(w, name, ValueRecord::Int { i: value, type_id: int });
        self
    }

    /// Return from every call still open, write the recording out and give its
    /// directory back.
    pub(super) fn finish(mut self) -> PathBuf {
        while self.open_calls > 0 {
            self = self.ret();
        }
        let w = self.writer.as_mut();
        TraceWriter::finish_writing_trace_events(w).expect("finish trace.bin");
        TraceWriter::finish_writing_trace_paths(w).expect("write trace_paths.json");
        TraceWriter::close(w).expect("close the writer");
        self.dir
    }
}

/// A directory that a case cannot mistake for a readable recording: it names
/// a `trace.bin`, so discovery accepts it, but the stream is empty.
pub(super) fn unreadable_recording(dir: &Path) -> PathBuf {
    std::fs::create_dir_all(dir).expect("create the recording directory");
    std::fs::write(dir.join("trace.bin"), b"").expect("write an empty trace.bin");
    dir.to_path_buf()
}

/// Collection options over `recordings` and `patch`, with progress events off
/// so the test output stays readable.
pub(super) fn options(recordings: Vec<PathBuf>, patch: &str) -> CollectOptions {
    CollectOptions {
        recordings,
        diff: parse_unified_diff(patch),
        progress: false,
        ..CollectOptions::default()
    }
}

/// A one-hunk patch that changes `path` and touches new-side lines
/// `first..=last`, every one of them an added line.
pub(super) fn patch_adding(path: &str, first: u32, last: u32) -> String {
    let count = last - first + 1;
    let mut patch =
        format!("diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n@@ -{first},0 +{first},{count} @@\n");
    for line in first..=last {
        patch.push_str(&format!("+line {line}\n"));
    }
    patch
}

/// The file `path` of a dataset; panics naming the paths present otherwise.
pub(super) fn file<'a>(data: &'a DeepReviewData, path: &str) -> &'a FileData {
    data.files.iter().find(|file| file.path == path).unwrap_or_else(|| {
        let present: Vec<&str> = data.files.iter().map(|file| file.path.as_str()).collect();
        panic!("no file {path} in the dataset; it has {present:?}")
    })
}

/// A file's coverage as `(line, executions)` pairs, in line order.
pub(super) fn coverage(file: &FileData) -> Vec<(u32, u32)> {
    file.coverage
        .iter()
        .map(|line| (line.line, line.execution_count))
        .collect()
}
