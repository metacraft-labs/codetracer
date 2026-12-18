//! Async continuation links and fork-join reconstruction for materialized traces.
//!
//! Conforms to:
//! * `HTTP-Request-Panel.md §3.2` (`ContinuationLink`, `ExecutionPoint`, `link_type`)
//! * `Async-Continuation-Algorithms.md §4.2, §4.4, §5.1, §5.2`
//!   (`AsyncLinkOutcome`, release retirement, the `async_links.jsonl` cache,
//!   `AsyncLinkRecord`, `async_links_from`, `async_links_to`)
//!
//! Every link is derived from a primitive a real recorder writes. Nothing here
//! defines a marker vocabulary for recorders to adopt later.
//!
//! ## Input 1: GDScript coroutine markers (events stream)
//!
//! The patched Godot GDScript VM (metacraft-labs/codetracer-engine-godot,
//! `modules/gdscript/gdscript_ct_trace.cpp`) writes, per `await`, a special
//! event with content `ct-async-suspend:gdscript-coroutine` at the `await`
//! step and `ct-async-resume:gdscript-coroutine` at the first resumed line.
//! Both carry, in the event METADATA, `"<context_id_hex> <step_id>"`:
//! `context_id` is the coroutine's `CallState` pointer (the same at suspend and
//! resume) and `step_id` is the exec-stream step the marker refers to. The step
//! is read from the metadata because the writer FFI buffers one pending step,
//! so the event's own `step_id` lags by one. Further tokens are ignored.
//!
//! Pairing is FIFO per context. The recorder writes no release marker, so an
//! abandoned coroutine (never resumed) stays pending. When its `CallState`
//! address is reused, a resume finds two pending suspends for one context and
//! cannot tell which one it resumes: every pending candidate then gets an
//! `Ambiguous` link and all are retired. A suspend still pending at the end of
//! the trace is `Unresolved` (§4.2 step 6).
//!
//! ## Input 2: thread primitives (execution stream)
//!
//! `ThreadStart` / `ThreadSwitch` / `ThreadExit` are exec records in the trace
//! format, surfaced by [`TraceReader::thread_events`] as [`ThreadEvent`]s. The
//! native recorders write them for OS threads; the JavaScript recorder maps
//! every Node async context (`async_hooks.executionAsyncId()`) onto a thread,
//! emitting `ThreadStart(x)` + `ThreadSwitch(x)` when a new context first runs.
//! [`thread_links`] turns them into spawn/fork links: the first thread seen is
//! the main thread; a later thread's start is its registration (the last step
//! executed before the start record, on the spawning thread) and its first
//! switch-in is its continuation. A thread that exits before it ever runs is
//! retired as `Unresolved` (release retirement from a real event), and so is one
//! still waiting when the trace ends. A recording without any switch record
//! (the BEAM recorder announces processes but not which one runs) yields no
//! thread links.
//!
//! For JavaScript the registration is the step that ran just before the new
//! async context first ran: the recorder does not record `triggerAsyncId`, so
//! the code that created the promise is not known.
//!
//! The concurrency model comes from the trace's sources ([`model_for_reader`]):
//! JavaScript/TypeScript async contexts are async tasks (`spawn`), Go threads
//! are goroutines (`fork`), anything else is an OS thread (`fork`).
//!
//! ## One validated index
//!
//! [`AsyncLinkIndex::build`] is the only place links are formed. The DAP
//! handler caches one per trace, and the origin-chain walk in `db.rs` reads the
//! same index, so `ct/async-links`, `ct/step-into-async` and the origin chain
//! always agree.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::db::DbRecordEvent;
use crate::trace_reader::TraceReader;
use codetracer_trace_types::{CallKey, StepId};

/// Cache filename stored beside a trace container (`Async-Continuation-Algorithms.md §4.4`).
pub const ASYNC_LINKS_CACHE_FILE: &str = "async_links.jsonl";

/// `format` value of the cache header line.
pub const ASYNC_LINKS_CACHE_FORMAT: &str = "ct-async-links";

/// Schema version of the cache. Bump whenever link discovery or the record
/// shape changes, so a cache written by an older build is recomputed.
pub const ASYNC_LINKS_CACHE_VERSION: u32 = 2;

/// At most this many call keys are listed per fork-join branch; the total is
/// in [`ForkJoinBranch::call_key_count`].
pub const MAX_BRANCH_CALL_KEYS: usize = 256;

/// Kind of async link (`HTTP-Request-Panel.md §3.2`, `Async-Continuation-Algorithms.md §5.1`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LinkType {
    Await,
    Callback,
    Then,
    Spawn,
    Fork,
}

impl LinkType {
    /// Wire byte matching `Async-Continuation-Algorithms.md §5.1`.
    pub fn as_u8(self) -> u8 {
        match self {
            LinkType::Await => 0,
            LinkType::Callback => 1,
            LinkType::Then => 2,
            LinkType::Spawn => 3,
            LinkType::Fork => 4,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            LinkType::Await => "await",
            LinkType::Callback => "callback",
            LinkType::Then => "then",
            LinkType::Spawn => "spawn",
            LinkType::Fork => "fork",
        }
    }
}

/// Resolution outcome of an async continuation link (`Async-Continuation-Algorithms.md §4.2, §5.1`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum AsyncLinkOutcome {
    #[default]
    Linked,
    Ambiguous,
    Unresolved,
}

impl AsyncLinkOutcome {
    pub fn as_u8(self) -> u8 {
        match self {
            AsyncLinkOutcome::Linked => 0,
            AsyncLinkOutcome::Ambiguous => 1,
            AsyncLinkOutcome::Unresolved => 2,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            AsyncLinkOutcome::Linked => "linked",
            AsyncLinkOutcome::Ambiguous => "ambiguous",
            AsyncLinkOutcome::Unresolved => "unresolved",
        }
    }
}

/// Unified concurrency model for `ForkJoinGroup`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum ConcurrencyModel {
    OsThread,
    #[default]
    AsyncTask,
    Goroutine,
}

impl ConcurrencyModel {
    pub fn as_str(self) -> &'static str {
        match self {
            ConcurrencyModel::OsThread => "os_thread",
            ConcurrencyModel::AsyncTask => "async_task",
            ConcurrencyModel::Goroutine => "goroutine",
        }
    }

    /// The link kind a thread start produces under this model.
    fn thread_link_type(self) -> LinkType {
        match self {
            ConcurrencyModel::AsyncTask => LinkType::Spawn,
            ConcurrencyModel::OsThread | ConcurrencyModel::Goroutine => LinkType::Fork,
        }
    }

    fn thread_pattern(self) -> &'static str {
        match self {
            ConcurrencyModel::OsThread => "os-thread",
            ConcurrencyModel::AsyncTask => "async-context",
            ConcurrencyModel::Goroutine => "goroutine",
        }
    }

    fn branch_prefix(self) -> &'static str {
        match self {
            ConcurrencyModel::OsThread => "Thread",
            ConcurrencyModel::AsyncTask => "Task",
            ConcurrencyModel::Goroutine => "Goroutine",
        }
    }

    fn group_label(self) -> &'static str {
        match self {
            ConcurrencyModel::OsThread => "OS Thread Fork-Join",
            ConcurrencyModel::AsyncTask => "Async Parallel Join",
            ConcurrencyModel::Goroutine => "Goroutine Fan-Out / Join",
        }
    }
}

/// Which thread primitive a [`ThreadEvent`] is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ThreadEventKind {
    Start,
    Switch,
    Exit,
}

/// A real `ThreadStart` / `ThreadSwitch` / `ThreadExit` record, pinned to the
/// step it refers to:
///
/// * `Start`: the last positioned step executed before the record (the
///   spawning step), `StepId(-1)` when none ran yet;
/// * `Switch`: the first positioned step executed after the record (readers
///   drop a switch no step follows);
/// * `Exit`: the last positioned step executed before the record.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadEvent {
    pub kind: ThreadEventKind,
    pub thread_id: u64,
    pub step_id: StepId,
}

/// A point in execution a link refers to. For a materialized trace this is a
/// `step_id` (`HTTP-Request-Panel.md §3.2`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExecutionPoint {
    pub step_id: StepId,
}

/// A connection between where an async operation was registered (`await`
/// suspend / thread start) and where its continuation executed (resume /
/// first step of the thread), keyed by `context_id`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContinuationLink {
    pub id: u64,
    pub registration: ExecutionPoint,
    pub continuation: ExecutionPoint,
    pub context_id: u64,
    pub link_type: LinkType,
    pub async_thread_id: u64,
    #[serde(default)]
    pub outcome: AsyncLinkOutcome,
    #[serde(default)]
    pub pattern: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub concurrency_model: ConcurrencyModel,
}

/// Omniscient-path record shape (`Async-Continuation-Algorithms.md §5.1`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct AsyncLinkRecord {
    pub registration_step: StepId,
    pub continuation_step: StepId,
    pub context_id: u64,
    pub link_type: u8,
    #[serde(default)]
    pub outcome: u8,
    pub async_thread_id: u64,
}

impl From<&ContinuationLink> for AsyncLinkRecord {
    fn from(link: &ContinuationLink) -> Self {
        AsyncLinkRecord {
            registration_step: link.registration.step_id,
            continuation_step: link.continuation.step_id,
            context_id: link.context_id,
            link_type: link.link_type.as_u8(),
            outcome: link.outcome.as_u8(),
            async_thread_id: link.async_thread_id,
        }
    }
}

/// Enriched continuation link projected for DAP `ct/async-links` and front-ends.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ContinuationLinkSummary {
    pub id: u64,
    pub registration_step: i64,
    pub continuation_step: i64,
    pub registration_call_key: String,
    pub continuation_call_key: String,
    pub registration_function: String,
    pub continuation_function: String,
    pub registration_path: String,
    pub registration_line: i64,
    pub continuation_path: String,
    pub continuation_line: i64,
    pub context_id: String,
    pub link_type: String,
    pub outcome: String,
    pub async_thread_id: u64,
    pub pattern: String,
    pub label: String,
    pub concurrency_model: String,
    /// Id of the reconstructed [`ForkJoinGroup`] this link is a branch of.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fork_group_id: Option<String>,
}

/// One concurrent branch inside a [`ForkJoinGroup`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ForkJoinBranch {
    pub branch_id: String,
    pub label: String,
    pub concurrency_model: String,
    pub thread_id: u64,
    pub link_id: u64,
    pub entry_call_key: String,
    pub entry_function: String,
    pub entry_step_id: i64,
    pub end_step_id: i64,
    pub entry_path: String,
    pub entry_line: i64,
    /// The branch's entry call and its descendants, at most
    /// [`MAX_BRANCH_CALL_KEYS`] of them.
    pub call_keys: Vec<String>,
    /// How many calls the branch's entry subtree really holds.
    pub call_key_count: usize,
    /// `call_keys` lists fewer than `call_key_count` keys.
    pub call_keys_truncated: bool,
}

/// A structured fork-join group: parallel work fanned out from a parent call
/// and joined back together.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ForkJoinGroup {
    pub id: String,
    pub label: String,
    pub concurrency_model: String,
    pub parent_call_key: String,
    pub parent_function: String,
    pub fork_step_id: i64,
    pub join_step_id: i64,
    pub join_call_key: String,
    pub join_path: String,
    pub join_line: i64,
    pub branches: Vec<ForkJoinBranch>,
}

/// One marker-based async pattern (`HTTP-Request-Panel.md §3.4`).
#[derive(Debug, Clone)]
pub struct ContinuationPattern {
    pub name: &'static str,
    suspend_tag: &'static str,
    resume_tag: &'static str,
    link_type: LinkType,
    concurrency_model: ConcurrencyModel,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MarkerKind {
    Suspend,
    Resume,
}

#[derive(Debug, Clone, Copy)]
struct ParsedMarker {
    pattern_index: usize,
    kind: MarkerKind,
    context_id: u64,
    step_id: StepId,
}

impl ContinuationPattern {
    /// The GDScript coroutine / `await` pattern: the only marker pattern a
    /// recorder emits today.
    pub fn gdscript_coroutine() -> ContinuationPattern {
        ContinuationPattern {
            name: "gdscript-coroutine",
            suspend_tag: "ct-async-suspend:gdscript-coroutine",
            resume_tag: "ct-async-resume:gdscript-coroutine",
            link_type: LinkType::Await,
            concurrency_model: ConcurrencyModel::AsyncTask,
        }
    }

    /// Parse metadata `"<context_id_hex> <step_id>"`; further tokens are ignored.
    fn extract_context(metadata: &str) -> Option<(u64, StepId)> {
        let mut it = metadata.split_whitespace();
        let ctx_tok = it.next()?;
        let step_tok = it.next()?;
        let ctx_hex = ctx_tok
            .strip_prefix("0x")
            .or_else(|| ctx_tok.strip_prefix("0X"))
            .unwrap_or(ctx_tok);
        let context_id = u64::from_str_radix(ctx_hex, 16).ok()?;
        let step = step_tok.parse::<i64>().ok()?;
        Some((context_id, StepId(step)))
    }
}

/// Registered set of marker patterns.
#[derive(Debug, Clone)]
pub struct ContinuationPatternSet {
    patterns: Vec<ContinuationPattern>,
}

impl Default for ContinuationPatternSet {
    fn default() -> Self {
        ContinuationPatternSet::built_in()
    }
}

impl ContinuationPatternSet {
    pub fn built_in() -> ContinuationPatternSet {
        ContinuationPatternSet {
            patterns: vec![ContinuationPattern::gdscript_coroutine()],
        }
    }

    pub fn patterns(&self) -> &[ContinuationPattern] {
        &self.patterns
    }

    fn parse_event(&self, event: &DbRecordEvent) -> Option<ParsedMarker> {
        for (idx, pat) in self.patterns.iter().enumerate() {
            let kind = if event.content.starts_with(pat.suspend_tag) {
                MarkerKind::Suspend
            } else if event.content.starts_with(pat.resume_tag) {
                MarkerKind::Resume
            } else {
                continue;
            };
            let (context_id, step_id) = ContinuationPattern::extract_context(&event.metadata)?;
            return Some(ParsedMarker {
                pattern_index: idx,
                kind,
                context_id,
                step_id,
            });
        }
        None
    }

    /// Paired (`Linked` and `Ambiguous`) links, ids renumbered from 0.
    /// Call [`discover_all_links`](Self::discover_all_links) when `Unresolved`
    /// registrations are wanted too.
    pub fn discover_links(&self, events: &[DbRecordEvent]) -> Vec<ContinuationLink> {
        let mut links: Vec<ContinuationLink> = self
            .discover_all_links(events)
            .into_iter()
            .filter(|l| l.outcome != AsyncLinkOutcome::Unresolved)
            .collect();
        for (idx, link) in links.iter_mut().enumerate() {
            link.id = idx as u64;
        }
        links
    }

    /// Form links from marker events (`Async-Continuation-Algorithms.md §4.2`):
    ///
    /// 1. Pending suspends are queued per `(pattern, context_id)`.
    /// 2. A resume with exactly one pending suspend links to it (`Linked`) and
    ///    retires it.
    /// 3. A resume with several pending suspends for its context (the context's
    ///    address was reused after an abandoned coroutine) cannot be attributed:
    ///    every pending suspend gets an `Ambiguous` link to that resume, and all
    ///    of them are retired.
    /// 4. A resume with nothing pending is dropped.
    /// 5. Suspends still pending at the end of the trace are `Unresolved`
    ///    (`continuation.step_id == StepId(-1)`), in registration order.
    pub fn discover_all_links(&self, events: &[DbRecordEvent]) -> Vec<ContinuationLink> {
        let mut pending: HashMap<(usize, u64), Vec<StepId>> = HashMap::new();
        let mut links: Vec<ContinuationLink> = Vec::new();

        for event in events {
            let Some(marker) = self.parse_event(event) else {
                continue;
            };
            let pat = &self.patterns[marker.pattern_index];
            let key = (marker.pattern_index, marker.context_id);
            match marker.kind {
                MarkerKind::Suspend => pending.entry(key).or_default().push(marker.step_id),
                MarkerKind::Resume => {
                    let Some(queue) = pending.remove(&key) else {
                        continue;
                    };
                    let outcome = if queue.len() > 1 {
                        AsyncLinkOutcome::Ambiguous
                    } else {
                        AsyncLinkOutcome::Linked
                    };
                    for reg in queue {
                        links.push(ContinuationLink {
                            id: links.len() as u64,
                            registration: ExecutionPoint { step_id: reg },
                            continuation: ExecutionPoint {
                                step_id: marker.step_id,
                            },
                            context_id: marker.context_id,
                            link_type: pat.link_type,
                            async_thread_id: marker.context_id,
                            outcome,
                            pattern: pat.name.to_string(),
                            label: String::new(),
                            concurrency_model: pat.concurrency_model,
                        });
                    }
                }
            }
        }

        let mut remaining: Vec<((usize, u64), StepId)> = pending
            .into_iter()
            .flat_map(|(key, queue)| queue.into_iter().map(move |s| (key, s)))
            .collect();
        remaining.sort_by_key(|(_, s)| s.0);
        for ((pidx, ctx_id), reg) in remaining {
            let p = &self.patterns[pidx];
            links.push(ContinuationLink {
                id: links.len() as u64,
                registration: ExecutionPoint { step_id: reg },
                continuation: ExecutionPoint { step_id: StepId(-1) },
                context_id: ctx_id,
                link_type: p.link_type,
                async_thread_id: ctx_id,
                outcome: AsyncLinkOutcome::Unresolved,
                pattern: p.name.to_string(),
                label: String::new(),
                concurrency_model: p.concurrency_model,
            });
        }
        links
    }
}

/// The thread events with every switch that ran no step removed.
///
/// A switch is pinned to the first step after it, so when the recording
/// switches twice with no step in between (the JavaScript recorder announces
/// one async context and immediately moves to the next), both point at the
/// step the SECOND thread runs. Only the last switch of such a run did run
/// that step; the earlier ones are dropped, so their thread is not credited
/// with another thread's step.
pub fn effective_thread_events(events: &[ThreadEvent]) -> Vec<ThreadEvent> {
    let mut out: Vec<ThreadEvent> = Vec::with_capacity(events.len());
    let mut last_switch_at: Option<usize> = None;
    for ev in events {
        if ev.kind == ThreadEventKind::Switch {
            if let Some(idx) = last_switch_at
                && out[idx].step_id == ev.step_id
            {
                out.remove(idx);
            }
            last_switch_at = Some(out.len());
        }
        out.push(*ev);
    }
    out
}

/// Spawn/fork links from real thread primitives (module doc, "Input 2").
/// A recording with no switch records yields none.
///
/// Ids are numbered from 0; [`discover_reader_links`] renumbers them after
/// merging with marker links.
pub fn thread_links(events: &[ThreadEvent], model: ConcurrencyModel) -> Vec<ContinuationLink> {
    let events = effective_thread_events(events);
    // A recorder that announces threads but never says which one runs (no
    // switch record survives) gives nothing to link: every start would read
    // as "never ran".
    if !events.iter().any(|e| e.kind == ThreadEventKind::Switch) {
        return Vec::new();
    }
    let mut main: Option<u64> = None;
    let mut seen: HashSet<u64> = HashSet::new();
    // thread id -> registration (spawning) step
    let mut pending: HashMap<u64, StepId> = HashMap::new();
    let mut links: Vec<ContinuationLink> = Vec::new();

    let make = |id: usize, thread: u64, reg: StepId, cont: StepId, outcome: AsyncLinkOutcome| ContinuationLink {
        id: id as u64,
        registration: ExecutionPoint { step_id: reg },
        continuation: ExecutionPoint { step_id: cont },
        context_id: thread,
        link_type: model.thread_link_type(),
        async_thread_id: thread,
        outcome,
        pattern: model.thread_pattern().to_string(),
        label: format!("{} {thread}", model.branch_prefix()),
        concurrency_model: model,
    };

    for ev in &events {
        let t = ev.thread_id;
        match ev.kind {
            ThreadEventKind::Start => {
                if main.is_none() {
                    main = Some(t);
                    seen.insert(t);
                    continue;
                }
                if !seen.insert(t) {
                    continue; // a repeated start of a known thread adds nothing
                }
                if ev.step_id.0 >= 0 {
                    pending.insert(t, ev.step_id);
                }
            }
            ThreadEventKind::Switch => {
                if main.is_none() {
                    main = Some(t);
                }
                seen.insert(t);
                if let Some(reg) = pending.remove(&t)
                    && ev.step_id.0 >= reg.0
                {
                    links.push(make(links.len(), t, reg, ev.step_id, AsyncLinkOutcome::Linked));
                }
            }
            ThreadEventKind::Exit => {
                if let Some(reg) = pending.remove(&t) {
                    links.push(make(links.len(), t, reg, StepId(-1), AsyncLinkOutcome::Unresolved));
                }
            }
        }
    }

    let mut remaining: Vec<(u64, StepId)> = pending.into_iter().collect();
    remaining.sort_by_key(|(t, s)| (s.0, *t));
    for (t, reg) in remaining {
        links.push(make(links.len(), t, reg, StepId(-1), AsyncLinkOutcome::Unresolved));
    }
    links
}

/// The concurrency model a recording's threads stand for, from its source
/// paths: JavaScript/TypeScript async contexts are tasks, Go threads are
/// goroutines, any other thread is an OS thread.
pub fn model_for_reader(reader: &dyn TraceReader) -> ConcurrencyModel {
    let mut go = false;
    for idx in 0..reader.path_count().min(4096) {
        let Some(path) = reader.path(codetracer_trace_types::PathId(idx)) else {
            continue;
        };
        let ext = Path::new(path)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        match ext.as_str() {
            "js" | "mjs" | "cjs" | "jsx" | "ts" | "tsx" | "mts" | "cts" => return ConcurrencyModel::AsyncTask,
            "go" => go = true,
            _ => {}
        }
    }
    if go {
        ConcurrencyModel::Goroutine
    } else {
        ConcurrencyModel::OsThread
    }
}

/// Every link of a recording: marker links, then thread links, with ids
/// renumbered `0..n` in that order.
pub fn discover_links_from(
    events: &[DbRecordEvent],
    thread_events: &[ThreadEvent],
    model: ConcurrencyModel,
) -> Vec<ContinuationLink> {
    let mut links = ContinuationPatternSet::built_in().discover_all_links(events);
    links.extend(thread_links(thread_events, model));
    for (idx, link) in links.iter_mut().enumerate() {
        link.id = idx as u64;
    }
    links
}

/// [`discover_links_from`] over a reader.
pub fn discover_reader_links(reader: &dyn TraceReader) -> Vec<ContinuationLink> {
    discover_links_from(reader.events(), &reader.thread_events(), model_for_reader(reader))
}

/// All continuations registered at `step` (`registration.step_id == step`).
/// `Async-Continuation-Algorithms.md §5.2 async_links_from`.
pub fn async_links_from(links: &[ContinuationLink], step: StepId) -> Vec<AsyncLinkRecord> {
    links
        .iter()
        .filter(|l| l.registration.step_id == step)
        .map(AsyncLinkRecord::from)
        .collect()
}

/// All registrations that led to the continuation at `step`
/// (`continuation.step_id == step`). `§5.2 async_links_to`.
pub fn async_links_to(links: &[ContinuationLink], step: StepId) -> Vec<AsyncLinkRecord> {
    links
        .iter()
        .filter(|l| l.outcome != AsyncLinkOutcome::Unresolved && l.continuation.step_id == step)
        .map(AsyncLinkRecord::from)
        .collect()
}

/// Every step id of every link lies inside the trace: a registration in
/// `[0, step_count)`, a continuation in `[0, step_count)`, or `-1` for an
/// `Unresolved` link only.
pub fn links_within_bounds(links: &[ContinuationLink], step_count: usize) -> bool {
    let n = step_count as i64;
    links.iter().all(|l| {
        let reg = l.registration.step_id.0;
        let cont = l.continuation.step_id.0;
        let reg_ok = (0..n).contains(&reg);
        let cont_ok = if l.outcome == AsyncLinkOutcome::Unresolved {
            cont == -1
        } else {
            (0..n).contains(&cont)
        };
        reg_ok && cont_ok
    })
}

// ---------------------------------------------------------------------------
// The async_links.jsonl cache (§4.4)
// ---------------------------------------------------------------------------

/// One trace-container file the cache is bound to.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FingerprintFile {
    pub name: String,
    pub size: u64,
    pub mtime_ns: u128,
}

/// The identity a cache is valid for: the recording's own counts plus the
/// size and modification time of every file of the trace folder (except the
/// cache itself).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TraceFingerprint {
    pub step_count: usize,
    pub event_count: usize,
    pub thread_event_count: usize,
    pub files: Vec<FingerprintFile>,
}

impl TraceFingerprint {
    pub fn compute(step_count: usize, event_count: usize, thread_event_count: usize, trace_dir: &Path) -> Self {
        let mut files = Vec::new();
        if let Ok(entries) = fs::read_dir(trace_dir) {
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().to_string();
                if name == ASYNC_LINKS_CACHE_FILE || name.starts_with(ASYNC_LINKS_CACHE_FILE) {
                    continue;
                }
                let Ok(meta) = entry.metadata() else {
                    continue;
                };
                if !meta.is_file() {
                    continue;
                }
                let mtime_ns = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_nanos())
                    .unwrap_or(0);
                files.push(FingerprintFile {
                    name,
                    size: meta.len(),
                    mtime_ns,
                });
            }
        }
        files.sort_by(|a, b| a.name.cmp(&b.name));
        TraceFingerprint {
            step_count,
            event_count,
            thread_event_count,
            files,
        }
    }
}

/// First line of `async_links.jsonl`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CacheHeader {
    pub format: String,
    pub version: u32,
    pub fingerprint: TraceFingerprint,
}

/// Path to `{trace_dir}/async_links.jsonl` (`Async-Continuation-Algorithms.md §4.4`).
pub fn cache_path_for(trace_dir: &Path) -> PathBuf {
    trace_dir.join(ASYNC_LINKS_CACHE_FILE)
}

/// Load the cached links of `{trace_dir}/async_links.jsonl` when — and only
/// when — the file has this build's header (`format`, `version`), was written
/// for exactly `fingerprint`, parses completely, and every step id is inside
/// the trace ([`links_within_bounds`]). Anything else is `None`, and the
/// caller recomputes.
pub fn load_cached_links(trace_dir: &Path, fingerprint: &TraceFingerprint) -> Option<Vec<ContinuationLink>> {
    let file = File::open(cache_path_for(trace_dir)).ok()?;
    let mut lines = BufReader::new(file).lines();
    let header: CacheHeader = serde_json::from_str(lines.next()?.ok()?.trim()).ok()?;
    if header.format != ASYNC_LINKS_CACHE_FORMAT
        || header.version != ASYNC_LINKS_CACHE_VERSION
        || &header.fingerprint != fingerprint
    {
        return None;
    }
    let mut links = Vec::new();
    for line in lines {
        let line = line.ok()?;
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        links.push(serde_json::from_str::<ContinuationLink>(trimmed).ok()?);
    }
    if !links_within_bounds(&links, fingerprint.step_count) {
        return None;
    }
    Some(links)
}

/// Persist `links` to `{trace_dir}/async_links.jsonl` under a header bound to
/// `fingerprint`. Written to a temporary file first and renamed, so a reader
/// never sees a half-written cache.
pub fn save_cached_links(
    trace_dir: &Path,
    fingerprint: &TraceFingerprint,
    links: &[ContinuationLink],
) -> std::io::Result<()> {
    let to_io = |e: serde_json::Error| std::io::Error::new(std::io::ErrorKind::InvalidData, e);
    let path = cache_path_for(trace_dir);
    let tmp = trace_dir.join(format!("{ASYNC_LINKS_CACHE_FILE}.{}.tmp", std::process::id()));
    {
        let mut file = File::create(&tmp)?;
        let header = CacheHeader {
            format: ASYNC_LINKS_CACHE_FORMAT.to_string(),
            version: ASYNC_LINKS_CACHE_VERSION,
            fingerprint: fingerprint.clone(),
        };
        writeln!(file, "{}", serde_json::to_string(&header).map_err(to_io)?)?;
        for link in links {
            writeln!(file, "{}", serde_json::to_string(link).map_err(to_io)?)?;
        }
        file.flush()?;
    }
    fs::rename(&tmp, &path).inspect_err(|_| {
        let _ = fs::remove_file(&tmp);
    })
}

// ---------------------------------------------------------------------------
// Enrichment and fork-join reconstruction
// ---------------------------------------------------------------------------

/// Resolve a step to `(call_key_str, function_name, path_str, line_num)` from `reader`.
fn resolve_step_meta(reader: &dyn TraceReader, step_id: StepId) -> (String, String, String, i64) {
    if step_id.0 < 0 || step_id.0 as usize >= reader.step_count() {
        return (String::new(), String::new(), String::new(), 0);
    }
    let call_key = reader.call_key_for_step(step_id);
    let call_key_str = call_key.map(|k| k.0.to_string()).unwrap_or_default();
    let func_name = call_key
        .and_then(|k| reader.call(k))
        .and_then(|c| reader.function(c.function_id))
        .map(|f| f.name.clone())
        .unwrap_or_default();
    let (path, line) = reader
        .step(step_id)
        .map(|s| {
            let p = reader.path(s.path_id).unwrap_or("").to_string();
            (p, s.line.0)
        })
        .unwrap_or_default();
    (call_key_str, func_name, path, line)
}

/// Enrich raw [`ContinuationLink`]s with call keys, function names and source
/// coordinates for DAP `ct/async-links` and the front-ends. `group_of` maps a
/// link id to the fork-join group it is a branch of.
pub fn summarize_links(
    links: &[ContinuationLink],
    reader: &dyn TraceReader,
    group_of: &HashMap<u64, String>,
) -> Vec<ContinuationLinkSummary> {
    links
        .iter()
        .map(|link| {
            let (reg_ck, reg_fn, reg_path, reg_line) = resolve_step_meta(reader, link.registration.step_id);
            let (cont_ck, cont_fn, cont_path, cont_line) = if link.outcome == AsyncLinkOutcome::Unresolved {
                (String::new(), String::new(), String::new(), 0)
            } else {
                resolve_step_meta(reader, link.continuation.step_id)
            };
            ContinuationLinkSummary {
                id: link.id,
                registration_step: link.registration.step_id.0,
                continuation_step: link.continuation.step_id.0,
                registration_call_key: reg_ck,
                continuation_call_key: cont_ck,
                registration_function: reg_fn,
                continuation_function: cont_fn,
                registration_path: reg_path,
                registration_line: reg_line,
                continuation_path: cont_path,
                continuation_line: cont_line,
                context_id: format!("0x{:x}", link.context_id),
                link_type: link.link_type.as_str().to_string(),
                outcome: link.outcome.as_str().to_string(),
                async_thread_id: link.async_thread_id,
                pattern: link.pattern.clone(),
                label: link.label.clone(),
                concurrency_model: link.concurrency_model.as_str().to_string(),
                fork_group_id: group_of.get(&link.id).cloned(),
            }
        })
        .collect()
}

/// Up to [`MAX_BRANCH_CALL_KEYS`] keys of a call's subtree (itself first), and
/// the subtree's real size.
fn collect_subtree_call_keys(reader: &dyn TraceReader, root: CallKey) -> (Vec<String>, usize) {
    let mut keys = Vec::new();
    let mut count = 0usize;
    let mut stack = vec![root];
    let mut visited: HashSet<i64> = HashSet::new();
    while let Some(ck) = stack.pop() {
        if !visited.insert(ck.0) {
            continue;
        }
        count += 1;
        if keys.len() < MAX_BRANCH_CALL_KEYS {
            keys.push(ck.0.to_string());
        }
        if let Some(call) = reader.call(ck) {
            for &child in call.children_keys.iter().rev() {
                stack.push(child);
            }
        }
    }
    (keys, count)
}

/// Which thread ran which steps, from the thread events: contiguous segments
/// `[start, end]` per run of one thread, plus each thread's last step.
#[derive(Debug, Default, Clone)]
pub struct ThreadTimeline {
    /// `(start_step, end_step, thread)` in step order, non-overlapping.
    segments: Vec<(i64, i64, u64)>,
    /// thread -> its last executed step (exit, or end of its last segment).
    last_step: HashMap<u64, i64>,
}

impl ThreadTimeline {
    /// Build from thread events over a trace of `step_count` steps. The steps
    /// before the first switch belong to the first thread seen.
    pub fn build(events: &[ThreadEvent], step_count: usize) -> Self {
        let events = &effective_thread_events(events)[..];
        let mut timeline = ThreadTimeline::default();
        if events.is_empty() || step_count == 0 {
            return timeline;
        }
        let last = step_count as i64 - 1;
        let first_thread = events[0].thread_id;
        let mut switches: Vec<(i64, u64)> = vec![(0, first_thread)];
        for ev in events {
            if ev.kind == ThreadEventKind::Switch && ev.step_id.0 >= 0 && ev.step_id.0 <= last {
                switches.push((ev.step_id.0, ev.thread_id));
            }
        }
        switches.sort_by_key(|(s, _)| *s);
        for (i, &(start, thread)) in switches.iter().enumerate() {
            let end = switches.get(i + 1).map(|(next, _)| next - 1).unwrap_or(last);
            if end < start {
                continue;
            }
            // merge a switch back into the thread that is already running
            if let Some(prev) = timeline.segments.last_mut()
                && prev.2 == thread
                && prev.1 + 1 == start
            {
                prev.1 = end;
            } else {
                timeline.segments.push((start, end, thread));
            }
        }
        for &(_, end, thread) in &timeline.segments {
            let e = timeline.last_step.entry(thread).or_insert(end);
            *e = (*e).max(end);
        }
        // A thread's exit marks its real end when it exits mid-segment.
        for ev in events {
            if ev.kind == ThreadEventKind::Exit && ev.step_id.0 >= 0 {
                timeline.last_step.insert(ev.thread_id, ev.step_id.0);
            }
        }
        timeline
    }

    pub fn is_empty(&self) -> bool {
        self.segments.is_empty()
    }

    /// The thread that ran `step`.
    pub fn thread_at(&self, step: i64) -> Option<u64> {
        let idx = self.segments.partition_point(|(start, _, _)| *start <= step);
        let (start, end, thread) = *self.segments.get(idx.checked_sub(1)?)?;
        (start <= step && step <= end).then_some(thread)
    }

    /// The last step `thread` executed.
    pub fn last_step_of(&self, thread: u64) -> Option<i64> {
        self.last_step.get(&thread).copied()
    }

    /// The first step `thread` runs strictly after `after`.
    pub fn first_step_of_thread_after(&self, thread: u64, after: i64) -> Option<i64> {
        let from = self.segments.partition_point(|(_, end, _)| *end <= after);
        self.segments[from..]
            .iter()
            .find(|(_, _, t)| *t == thread)
            .map(|(start, _, _)| (*start).max(after + 1))
    }
}

/// Reconstruct [`ForkJoinGroup`]s from `Linked` spawn/fork links.
///
/// Links are keyed by (registering call, registering thread, model) and
/// sorted by registration step. Inside one key, a link registered after every
/// branch so far has ended starts a NEW group, so two sequential fan-outs in
/// one function stay two groups. A group needs at least two branches; a lone
/// spawn stays a plain link. Branch end: the branch thread's last step, else
/// the end of the entry call's run, else the entry step. Join: the first step
/// the registering thread runs after the last branch ended.
///
/// Returns the groups and a map from branch link id to group id.
pub fn reconstruct_fork_join_groups(
    links: &[ContinuationLink],
    reader: &dyn TraceReader,
    timeline: &ThreadTimeline,
) -> (Vec<ForkJoinGroup>, HashMap<u64, String>) {
    struct Candidate<'a> {
        link: &'a ContinuationLink,
        end: i64,
    }
    let mut keyed: HashMap<(String, u64, ConcurrencyModel), Vec<Candidate>> = HashMap::new();
    let mut key_order: Vec<(String, u64, ConcurrencyModel)> = Vec::new();
    for link in links {
        if link.outcome != AsyncLinkOutcome::Linked || !matches!(link.link_type, LinkType::Spawn | LinkType::Fork) {
            continue;
        }
        let reg = link.registration.step_id;
        let cont = link.continuation.step_id;
        let parent_ck = reader
            .call_key_for_step(reg)
            .map(|k| k.0.to_string())
            .unwrap_or_else(|| "root".to_string());
        let parent_thread = timeline.thread_at(reg.0).unwrap_or(0);
        let end = timeline
            .last_step_of(link.async_thread_id)
            .filter(|e| *e >= cont.0)
            .or_else(|| {
                let ck = reader.call_key_for_step(cont)?;
                reader.call_run_end(cont, ck).map(|e| (e.0 - 1).max(cont.0))
            })
            .unwrap_or(cont.0);
        let key = (parent_ck, parent_thread, link.concurrency_model);
        if !keyed.contains_key(&key) {
            key_order.push(key.clone());
        }
        keyed.entry(key).or_default().push(Candidate { link, end });
    }

    let mut groups = Vec::new();
    let mut group_of = HashMap::new();
    for key in key_order {
        let Some(mut members) = keyed.remove(&key) else {
            continue;
        };
        members.sort_by_key(|c| c.link.registration.step_id.0);
        // split into concurrent runs
        let mut runs: Vec<Vec<Candidate>> = Vec::new();
        let mut run_end = i64::MIN;
        for c in members {
            if runs.is_empty() || c.link.registration.step_id.0 > run_end {
                runs.push(Vec::new());
                run_end = i64::MIN;
            }
            run_end = run_end.max(c.end);
            if let Some(run) = runs.last_mut() {
                run.push(c);
            }
        }
        let (parent_ck, parent_thread, model) = key;
        for (ordinal, run) in runs.into_iter().filter(|r| r.len() >= 2).enumerate() {
            let gid = format!("fj:{parent_ck}:{}:{ordinal}", model.as_str());
            let first = run[0].link;
            let (_, parent_fn, _, _) = resolve_step_meta(reader, first.registration.step_id);
            let fork_step_id = first.registration.step_id.0;
            let max_end = run.iter().map(|c| c.end).max().unwrap_or(fork_step_id);
            let mut branches = Vec::new();
            for (idx, c) in run.iter().enumerate() {
                let link = c.link;
                let entry_call = reader.call_key_for_step(link.continuation.step_id);
                let (entry_ck, entry_fn, entry_path, entry_line) = resolve_step_meta(reader, link.continuation.step_id);
                let (call_keys, call_key_count) = entry_call
                    .map(|ck| collect_subtree_call_keys(reader, ck))
                    .unwrap_or_default();
                let prefix = model.branch_prefix();
                let label = if !entry_fn.is_empty() {
                    format!("{prefix} #{}: {entry_fn}", idx + 1)
                } else {
                    format!("{prefix} #{}", idx + 1)
                };
                group_of.insert(link.id, gid.clone());
                branches.push(ForkJoinBranch {
                    branch_id: format!("{gid}:b{idx}"),
                    label,
                    concurrency_model: model.as_str().to_string(),
                    thread_id: link.async_thread_id,
                    link_id: link.id,
                    entry_call_key: entry_ck,
                    entry_function: entry_fn,
                    entry_step_id: link.continuation.step_id.0,
                    end_step_id: c.end,
                    entry_path,
                    entry_line,
                    call_keys_truncated: call_keys.len() < call_key_count,
                    call_keys,
                    call_key_count,
                });
            }
            let join_step = timeline
                .first_step_of_thread_after(parent_thread, max_end)
                .unwrap_or(max_end);
            let (join_ck, _, join_path, join_line) = resolve_step_meta(reader, StepId(join_step));
            groups.push(ForkJoinGroup {
                id: gid,
                label: model.group_label().to_string(),
                concurrency_model: model.as_str().to_string(),
                parent_call_key: parent_ck.clone(),
                parent_function: parent_fn,
                fork_step_id,
                join_step_id: join_step,
                join_call_key: join_ck,
                join_path,
                join_line,
                branches,
            });
        }
    }
    (groups, group_of)
}

// ---------------------------------------------------------------------------
// The shared index
// ---------------------------------------------------------------------------

/// Every async link of one recording, enriched, with its fork-join groups:
/// computed once per trace and shared by `ct/async-links`,
/// `ct/step-into-async` and the origin chain.
#[derive(Debug, Clone, Default)]
pub struct AsyncLinkIndex {
    /// All links, `Unresolved` included, ids `0..n`.
    pub links: Vec<ContinuationLink>,
    pub summaries: Vec<ContinuationLinkSummary>,
    pub groups: Vec<ForkJoinGroup>,
    /// The links were read from a valid `async_links.jsonl`.
    pub from_cache: bool,
    /// The trace's step count when the index was built.
    pub step_count: usize,
}

impl AsyncLinkIndex {
    /// Build the index of `reader`'s recording. With a `trace_dir`, a valid
    /// cache there is used and a missing or stale one is (best effort)
    /// rewritten; the links are bounds-checked either way.
    pub fn build(reader: &dyn TraceReader, trace_dir: Option<&Path>) -> Self {
        let step_count = reader.step_count();
        let thread_events = reader.thread_events();
        let fingerprint =
            trace_dir.map(|dir| TraceFingerprint::compute(step_count, reader.event_count(), thread_events.len(), dir));

        let cached = trace_dir
            .zip(fingerprint.as_ref())
            .and_then(|(dir, fp)| load_cached_links(dir, fp));
        let from_cache = cached.is_some();
        let links = match cached {
            Some(links) => links,
            None => {
                let mut links = discover_links_from(reader.events(), &thread_events, model_for_reader(reader));
                // A marker naming a step the trace does not have is dropped
                // rather than handed to a jump.
                links.retain(|l| links_within_bounds(std::slice::from_ref(l), step_count));
                for (idx, link) in links.iter_mut().enumerate() {
                    link.id = idx as u64;
                }
                if let (Some(dir), Some(fp)) = (trace_dir, fingerprint.as_ref())
                    && dir.is_dir()
                {
                    let _ = save_cached_links(dir, fp, &links);
                }
                links
            }
        };

        let timeline = ThreadTimeline::build(&thread_events, step_count);
        let (groups, group_of) = reconstruct_fork_join_groups(&links, reader, &timeline);
        let summaries = summarize_links(&links, reader, &group_of);
        AsyncLinkIndex {
            links,
            summaries,
            groups,
            from_cache,
            step_count,
        }
    }

    /// The paired (`Linked` + `Ambiguous`) links.
    pub fn paired_links(&self) -> Vec<ContinuationLink> {
        self.links
            .iter()
            .filter(|l| l.outcome != AsyncLinkOutcome::Unresolved)
            .cloned()
            .collect()
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests {
    use super::*;
    use codetracer_trace_types::EventLogKind;

    fn ev(content: &str, metadata: &str) -> DbRecordEvent {
        DbRecordEvent {
            kind: EventLogKind::WriteOther,
            content: content.to_string(),
            // Intentionally wrong implicit step_id: discovery must read the metadata step.
            step_id: StepId(-1),
            metadata: metadata.to_string(),
        }
    }

    fn th(kind: ThreadEventKind, thread_id: u64, step: i64) -> ThreadEvent {
        ThreadEvent {
            kind,
            thread_id,
            step_id: StepId(step),
        }
    }

    const SUSPEND: &str = "ct-async-suspend:gdscript-coroutine";
    const RESUME: &str = "ct-async-resume:gdscript-coroutine";

    #[test]
    fn pairs_suspend_and_resume_by_context() {
        let patterns = ContinuationPatternSet::built_in();
        let events = vec![ev(SUSPEND, "0x7f00 4"), ev(RESUME, "0x7f00 12 trailing tokens")];
        let links = patterns.discover_links(&events);
        assert_eq!(links.len(), 1);
        let l = &links[0];
        assert_eq!(l.registration.step_id, StepId(4));
        assert_eq!(l.continuation.step_id, StepId(12));
        assert_eq!(l.context_id, 0x7f00);
        assert_eq!(l.link_type, LinkType::Await);
        assert_eq!(l.outcome, AsyncLinkOutcome::Linked);
        assert_eq!(async_links_from(&links, StepId(4)).len(), 1);
        assert_eq!(async_links_to(&links, StepId(12)).len(), 1);
        assert_eq!(async_links_from(&links, StepId(999)).len(), 0);
    }

    #[test]
    fn two_contexts_form_two_independent_links() {
        let patterns = ContinuationPatternSet::built_in();
        let events = vec![
            ev(SUSPEND, "0xaa 4"),
            ev(SUSPEND, "0xbb 4"),
            ev(RESUME, "0xaa 12"),
            ev(RESUME, "0xbb 15"),
        ];
        let links = patterns.discover_links(&events);
        assert_eq!(links.len(), 2);
        let aa = links.iter().find(|l| l.context_id == 0xaa).unwrap();
        let bb = links.iter().find(|l| l.context_id == 0xbb).unwrap();
        assert_eq!(aa.continuation.step_id, StepId(12));
        assert_eq!(bb.continuation.step_id, StepId(15));
        assert_ne!(aa.async_thread_id, bb.async_thread_id);
    }

    #[test]
    fn resume_without_suspend_is_dropped() {
        let patterns = ContinuationPatternSet::built_in();
        let events = vec![ev(RESUME, "0x1 9")];
        assert!(patterns.discover_all_links(&events).is_empty());
    }

    #[test]
    fn invented_marker_vocabulary_is_not_recognised() {
        // No recorder emits these; they must form no link.
        let patterns = ContinuationPatternSet::built_in();
        let events = vec![
            ev("ct-async-suspend:js-promise", "0x101 1"),
            ev("ct-async-resume:js-promise", "0x101 5"),
            ev("ct-async-spawn:os-thread", "0x301 30 fork_group=t1"),
            ev("ct-async-resume:os-thread", "0x301 40"),
            ev("ct-async-join:os-thread", "t1 50"),
        ];
        assert!(patterns.discover_all_links(&events).is_empty());
    }

    #[test]
    fn reused_context_resume_is_ambiguous_and_retires_both() {
        // An abandoned coroutine (suspend at 5, never resumed) leaves its
        // CallState address pending; a new coroutine reuses the address
        // (suspend at 20) and resumes at 30. The resume cannot be attributed.
        let patterns = ContinuationPatternSet::built_in();
        let events = vec![
            ev(SUSPEND, "0xdead 5"),
            ev(SUSPEND, "0xdead 20"),
            ev(RESUME, "0xdead 30"),
            // retired: a later resume on the same context pairs with nothing
            ev(RESUME, "0xdead 40"),
        ];
        let all = patterns.discover_all_links(&events);
        assert_eq!(all.len(), 2, "{all:?}");
        assert!(all.iter().all(|l| l.outcome == AsyncLinkOutcome::Ambiguous));
        assert!(all.iter().all(|l| l.continuation.step_id == StepId(30)));
        let regs: Vec<i64> = all.iter().map(|l| l.registration.step_id.0).collect();
        assert_eq!(regs, vec![5, 20]);
    }

    #[test]
    fn end_of_trace_pending_suspend_is_unresolved() {
        let patterns = ContinuationPatternSet::built_in();
        let events = vec![ev(SUSPEND, "0x1 3"), ev(SUSPEND, "0x2 7"), ev(RESUME, "0x2 9")];
        let all = patterns.discover_all_links(&events);
        assert_eq!(all.len(), 2);
        let unresolved = all.iter().find(|l| l.context_id == 1).unwrap();
        assert_eq!(unresolved.outcome, AsyncLinkOutcome::Unresolved);
        assert_eq!(unresolved.continuation.step_id, StepId(-1));
        assert_eq!(patterns.discover_links(&events).len(), 1);
    }

    #[test]
    fn thread_links_spawn_switch_exit_and_unresolved() {
        use ThreadEventKind::*;
        let events = vec![
            th(Start, 1, -1),  // main thread announced before any step: no link
            th(Switch, 1, 0),  // main runs 0..
            th(Start, 2, 4),   // main spawns 2 at step 4
            th(Start, 3, 6),   // main spawns 3 at step 6
            th(Switch, 2, 8),  // 2 first runs at 8 -> linked 4 -> 8
            th(Switch, 1, 10), // back to main (known thread, no link)
            th(Exit, 3, 11),   // 3 exits without ever running -> unresolved
            th(Start, 4, 12),  // 4 spawned, trace ends before it runs -> unresolved
            th(Switch, 3, 13), // a switch after the exit forms nothing
        ];
        let links = thread_links(&events, ConcurrencyModel::OsThread);
        assert_eq!(links.len(), 3, "{links:?}");
        let l2 = links.iter().find(|l| l.async_thread_id == 2).unwrap();
        assert_eq!(l2.outcome, AsyncLinkOutcome::Linked);
        assert_eq!((l2.registration.step_id.0, l2.continuation.step_id.0), (4, 8));
        assert_eq!(l2.link_type, LinkType::Fork);
        assert_eq!(l2.concurrency_model, ConcurrencyModel::OsThread);
        let l3 = links.iter().find(|l| l.async_thread_id == 3).unwrap();
        assert_eq!(l3.outcome, AsyncLinkOutcome::Unresolved);
        assert_eq!(l3.continuation.step_id, StepId(-1));
        let l4 = links.iter().find(|l| l.async_thread_id == 4).unwrap();
        assert_eq!(l4.outcome, AsyncLinkOutcome::Unresolved);
        assert!(links.iter().all(|l| l.async_thread_id != 1), "main thread has no link");
    }

    #[test]
    fn back_to_back_switches_credit_the_step_to_the_last_thread_only() {
        // JavaScript: context 58 is announced and switched to, then context 60
        // immediately; no step runs in 58. Both switches pin to step 33.
        use ThreadEventKind::*;
        let events = vec![
            th(Start, 1, -1),
            th(Switch, 1, 0),
            th(Start, 58, 28),
            th(Switch, 58, 33),
            th(Start, 60, 28),
            th(Switch, 60, 33),
        ];
        let links = thread_links(&events, ConcurrencyModel::AsyncTask);
        let l60 = links.iter().find(|l| l.async_thread_id == 60).unwrap();
        assert_eq!(l60.outcome, AsyncLinkOutcome::Linked);
        assert_eq!(l60.continuation.step_id, StepId(33));
        let l58 = links.iter().find(|l| l.async_thread_id == 58).unwrap();
        assert_eq!(
            l58.outcome,
            AsyncLinkOutcome::Unresolved,
            "58 never ran a step of its own: {links:?}"
        );
        assert_eq!(ThreadTimeline::build(&events, 40).thread_at(33), Some(60));
    }

    #[test]
    fn no_switch_records_yield_no_thread_links() {
        use ThreadEventKind::*;
        let events = vec![th(Start, 1, 0), th(Start, 2, 0), th(Exit, 2, 0)];
        assert!(thread_links(&events, ConcurrencyModel::OsThread).is_empty());
    }

    #[test]
    fn thread_links_model_sets_link_type() {
        use ThreadEventKind::*;
        let events = vec![th(Switch, 1, 0), th(Start, 7, 2), th(Switch, 7, 3)];
        let js = thread_links(&events, ConcurrencyModel::AsyncTask);
        assert_eq!(js.len(), 1);
        assert_eq!(js[0].link_type, LinkType::Spawn);
        assert_eq!(js[0].pattern, "async-context");
        let go = thread_links(&events, ConcurrencyModel::Goroutine);
        assert_eq!(go[0].link_type, LinkType::Fork);
    }

    #[test]
    fn timeline_segments_and_queries() {
        use ThreadEventKind::*;
        let events = vec![
            th(Start, 1, -1),
            th(Start, 2, 3),
            th(Switch, 2, 5),
            th(Switch, 1, 9),
            th(Switch, 2, 12),
            th(Exit, 2, 13),
            th(Switch, 1, 15),
        ];
        let t = ThreadTimeline::build(&events, 20);
        assert_eq!(t.thread_at(0), Some(1));
        assert_eq!(t.thread_at(5), Some(2));
        assert_eq!(t.thread_at(8), Some(2));
        assert_eq!(t.thread_at(9), Some(1));
        assert_eq!(t.thread_at(19), Some(1));
        assert_eq!(t.last_step_of(2), Some(13));
        assert_eq!(t.first_step_of_thread_after(1, 13), Some(15));
        assert_eq!(t.first_step_of_thread_after(1, 9), Some(10));
        assert_eq!(t.first_step_of_thread_after(2, 14), None);
    }

    #[test]
    fn links_within_bounds_rejects_out_of_range_steps() {
        let mk = |reg: i64, cont: i64, outcome| ContinuationLink {
            id: 0,
            registration: ExecutionPoint { step_id: StepId(reg) },
            continuation: ExecutionPoint { step_id: StepId(cont) },
            context_id: 1,
            link_type: LinkType::Await,
            async_thread_id: 1,
            outcome,
            pattern: String::new(),
            label: String::new(),
            concurrency_model: ConcurrencyModel::AsyncTask,
        };
        assert!(links_within_bounds(&[mk(1, 5, AsyncLinkOutcome::Linked)], 10));
        assert!(links_within_bounds(&[mk(1, -1, AsyncLinkOutcome::Unresolved)], 10));
        assert!(!links_within_bounds(&[mk(1, 10, AsyncLinkOutcome::Linked)], 10));
        assert!(!links_within_bounds(&[mk(-1, 5, AsyncLinkOutcome::Linked)], 10));
        assert!(!links_within_bounds(&[mk(1, -1, AsyncLinkOutcome::Linked)], 10));
    }

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("ct_async_cache_{tag}_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("trace.ct"), b"container bytes").unwrap();
        dir
    }

    fn sample_links() -> Vec<ContinuationLink> {
        ContinuationPatternSet::built_in().discover_all_links(&[ev(SUSPEND, "0xabc 3"), ev(RESUME, "0xabc 19")])
    }

    #[test]
    fn cache_roundtrip_with_header() {
        let dir = temp_dir("roundtrip");
        let fp = TraceFingerprint::compute(40, 2, 0, &dir);
        let links = sample_links();
        save_cached_links(&dir, &fp, &links).unwrap();
        let first_line = fs::read_to_string(cache_path_for(&dir)).unwrap();
        let header: CacheHeader = serde_json::from_str(first_line.lines().next().unwrap()).unwrap();
        assert_eq!(header.format, ASYNC_LINKS_CACHE_FORMAT);
        assert_eq!(header.version, ASYNC_LINKS_CACHE_VERSION);
        assert_eq!(load_cached_links(&dir, &fp), Some(links));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn cache_rejects_version_fingerprint_legacy_and_out_of_bounds() {
        let dir = temp_dir("reject");
        let fp = TraceFingerprint::compute(40, 2, 0, &dir);
        let links = sample_links();

        // A different trace identity (step count) does not load.
        save_cached_links(&dir, &fp, &links).unwrap();
        let other = TraceFingerprint::compute(41, 2, 0, &dir);
        assert_eq!(load_cached_links(&dir, &other), None);

        // A changed container file (size) does not load.
        fs::write(dir.join("trace.ct"), b"container bytes, rewritten").unwrap();
        let changed = TraceFingerprint::compute(40, 2, 0, &dir);
        assert_ne!(changed, fp);
        assert_eq!(load_cached_links(&dir, &changed), None);

        // Another version does not load.
        let mut text = fs::read_to_string(cache_path_for(&dir)).unwrap();
        text = text.replacen(&format!("\"version\":{ASYNC_LINKS_CACHE_VERSION}"), "\"version\":1", 1);
        fs::write(cache_path_for(&dir), text).unwrap();
        assert_eq!(load_cached_links(&dir, &fp), None);

        // A legacy, header-less cache (one link per line) does not load.
        let legacy: String = links.iter().map(|l| serde_json::to_string(l).unwrap() + "\n").collect();
        fs::write(cache_path_for(&dir), legacy).unwrap();
        assert_eq!(load_cached_links(&dir, &changed), None);

        // A valid header over a step id past the trace does not load.
        let small = TraceFingerprint::compute(10, 2, 0, &dir);
        save_cached_links(&dir, &small, &links).unwrap();
        assert_eq!(load_cached_links(&dir, &small), None, "continuation 19 >= 10 steps");
        let _ = fs::remove_dir_all(&dir);
    }
}
