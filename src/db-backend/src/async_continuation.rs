//! Async continuation links & logical fork-join parallelism reconstruction.
//!
//! Conforms to:
//! * `HTTP-Request-Panel.md §3.2` (`ContinuationLink`, `ExecutionPoint`, `link_type`)
//! * `Async-Continuation-Algorithms.md §4.2, §4.4, §5.1, §5.2`
//!   (`AsyncLinkOutcome`, context-release retirement, `async_links.jsonl` cache,
//!   `AsyncLinkRecord`, `async_links_from`, `async_links_to`)
//!   connectors, Physical↔Logical Call Trace reconstruction, and unified
//!   `ForkJoinGroup` reconstruction across OS threads, async tasks, and Go
//!   goroutines).
//!
//! ## Recorder Marker Contract
//!
//! Recorders emit `events.dat` special events whose content identifies the
//! event kind and pattern:
//!
//! * Suspend / registration: `ct-async-suspend:<pattern>`
//! * Resume / continuation:  `ct-async-resume:<pattern>`
//! * Callback registration:  `ct-async-callback:<pattern>`
//! * Callback invocation:    `ct-async-callback-run:<pattern>`
//! * Spawn / fork branch:    `ct-async-spawn:<pattern>`
//! * Spawn branch entry:     `ct-async-spawn-resume:<pattern>`
//! * Fork-join rendezvous:   `ct-async-join:<pattern>`
//! * Context release/cancel: `ct-async-release:<pattern>`
//!
//! Metadata format:
//! * Standard suspend/resume/release:
//!   `"<context_id_hex> <step_id> [fork_group=<id>] [label=<text>]"`
//! * Join marker:
//!   `"<group_id> <step_id> [label=<text>]"`
//!
//! The step id is read from METADATA rather than the event's implicit `step_id`
//! because buffered trace writers may lag the just-registered step by one.

use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::db::DbRecordEvent;
use crate::trace_reader::TraceReader;
use codetracer_trace_types::{CallKey, StepId};

/// Cache filename stored beside a trace container (`Async-Continuation-Algorithms.md §4.4`).
pub const ASYNC_LINKS_CACHE_FILE: &str = "async_links.jsonl";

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
}

/// A point in execution a link refers to. For a materialized trace this is a
/// `step_id` (`HTTP-Request-Panel.md §3.2`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExecutionPoint {
    pub step_id: StepId,
}

/// A connection between where an async operation was registered (`await`
/// suspend / callback register / spawn / fork) and where its continuation
/// executed (resume / callback entry / branch entry), keyed by `context_id`.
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fork_group_id: Option<String>,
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
    pub call_keys: Vec<String>,
}

/// A structured fork-join group representing parallel work fanned out from a
/// parent call and joined back together.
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

/// One extensible async pattern (`HTTP-Request-Panel.md §3.4`).
#[derive(Debug, Clone)]
pub struct ContinuationPattern {
    pub name: &'static str,
    suspend_tag: &'static str,
    resume_tag: &'static str,
    release_tag: &'static str,
    link_type: LinkType,
    repeating: bool,
    concurrency_model: ConcurrencyModel,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MarkerKind {
    Suspend,
    Resume,
    Release,
}

#[derive(Debug, Clone)]
struct ParsedMarker {
    pattern_index: usize,
    kind: MarkerKind,
    context_id: u64,
    step_id: StepId,
    fork_group_id: Option<String>,
    label: String,
}

#[derive(Debug, Clone)]
struct ParsedJoinMarker {
    group_id: String,
    step_id: StepId,
    label: String,
    concurrency_model: ConcurrencyModel,
}

#[derive(Debug, Clone)]
struct PendingRegistration {
    step_id: StepId,
    fork_group_id: Option<String>,
    label: String,
    matched_once: bool,
}

impl ContinuationPattern {
    pub fn gdscript_coroutine() -> ContinuationPattern {
        ContinuationPattern {
            name: "gdscript-coroutine",
            suspend_tag: "ct-async-suspend:gdscript-coroutine",
            resume_tag: "ct-async-resume:gdscript-coroutine",
            release_tag: "ct-async-release:gdscript-coroutine",
            link_type: LinkType::Await,
            repeating: false,
            concurrency_model: ConcurrencyModel::AsyncTask,
        }
    }

    pub fn js_promise() -> ContinuationPattern {
        ContinuationPattern {
            name: "js-promise",
            suspend_tag: "ct-async-suspend:js-promise",
            resume_tag: "ct-async-resume:js-promise",
            release_tag: "ct-async-release:js-promise",
            link_type: LinkType::Await,
            repeating: false,
            concurrency_model: ConcurrencyModel::AsyncTask,
        }
    }

    pub fn js_then() -> ContinuationPattern {
        ContinuationPattern {
            name: "js-then",
            suspend_tag: "ct-async-then:js-promise",
            resume_tag: "ct-async-then-resume:js-promise",
            release_tag: "ct-async-release:js-promise",
            link_type: LinkType::Then,
            repeating: false,
            concurrency_model: ConcurrencyModel::AsyncTask,
        }
    }

    pub fn js_callback() -> ContinuationPattern {
        ContinuationPattern {
            name: "js-callback",
            suspend_tag: "ct-async-callback:js-promise",
            resume_tag: "ct-async-callback-run:js-promise",
            release_tag: "ct-async-release:js-promise",
            link_type: LinkType::Callback,
            repeating: true,
            concurrency_model: ConcurrencyModel::AsyncTask,
        }
    }

    pub fn js_spawn() -> ContinuationPattern {
        ContinuationPattern {
            name: "js-spawn",
            suspend_tag: "ct-async-spawn:js-promise",
            resume_tag: "ct-async-spawn-resume:js-promise",
            release_tag: "ct-async-release:js-promise",
            link_type: LinkType::Spawn,
            repeating: false,
            concurrency_model: ConcurrencyModel::AsyncTask,
        }
    }

    pub fn python_asyncio() -> ContinuationPattern {
        ContinuationPattern {
            name: "python-asyncio",
            suspend_tag: "ct-async-suspend:python-asyncio",
            resume_tag: "ct-async-resume:python-asyncio",
            release_tag: "ct-async-release:python-asyncio",
            link_type: LinkType::Await,
            repeating: false,
            concurrency_model: ConcurrencyModel::AsyncTask,
        }
    }

    pub fn python_asyncio_spawn() -> ContinuationPattern {
        ContinuationPattern {
            name: "python-asyncio-spawn",
            suspend_tag: "ct-async-spawn:python-asyncio",
            resume_tag: "ct-async-spawn-resume:python-asyncio",
            release_tag: "ct-async-release:python-asyncio",
            link_type: LinkType::Spawn,
            repeating: false,
            concurrency_model: ConcurrencyModel::AsyncTask,
        }
    }

    pub fn nim_async() -> ContinuationPattern {
        ContinuationPattern {
            name: "nim-async",
            suspend_tag: "ct-async-suspend:nim-async",
            resume_tag: "ct-async-resume:nim-async",
            release_tag: "ct-async-release:nim-async",
            link_type: LinkType::Await,
            repeating: false,
            concurrency_model: ConcurrencyModel::AsyncTask,
        }
    }

    pub fn nim_async_spawn() -> ContinuationPattern {
        ContinuationPattern {
            name: "nim-async-spawn",
            suspend_tag: "ct-async-spawn:nim-async",
            resume_tag: "ct-async-spawn-resume:nim-async",
            release_tag: "ct-async-release:nim-async",
            link_type: LinkType::Spawn,
            repeating: false,
            concurrency_model: ConcurrencyModel::AsyncTask,
        }
    }

    pub fn go_goroutine() -> ContinuationPattern {
        ContinuationPattern {
            name: "go-goroutine",
            suspend_tag: "ct-async-spawn:go-goroutine",
            resume_tag: "ct-async-resume:go-goroutine",
            release_tag: "ct-async-release:go-goroutine",
            link_type: LinkType::Fork,
            repeating: false,
            concurrency_model: ConcurrencyModel::Goroutine,
        }
    }

    pub fn os_thread() -> ContinuationPattern {
        ContinuationPattern {
            name: "os-thread",
            suspend_tag: "ct-async-spawn:os-thread",
            resume_tag: "ct-async-resume:os-thread",
            release_tag: "ct-async-release:os-thread",
            link_type: LinkType::Fork,
            repeating: false,
            concurrency_model: ConcurrencyModel::OsThread,
        }
    }

    /// Parse metadata `"<context_id_hex> <step_id> [fork_group=<id>] [label=<text>]"`.
    fn extract_context(metadata: &str) -> Option<(u64, StepId, Option<String>, String)> {
        let mut it = metadata.split_whitespace();
        let ctx_tok = it.next()?;
        let step_tok = it.next()?;
        let ctx_hex = ctx_tok
            .strip_prefix("0x")
            .or_else(|| ctx_tok.strip_prefix("0X"))
            .unwrap_or(ctx_tok);
        let context_id = u64::from_str_radix(ctx_hex, 16).ok()?;
        let step = step_tok.parse::<i64>().ok()?;

        let mut fork_group_id: Option<String> = None;
        let mut label_parts: Vec<&str> = Vec::new();
        for tok in it {
            if let Some(gid) = tok.strip_prefix("fork_group=").or_else(|| tok.strip_prefix("group=")) {
                if !gid.is_empty() {
                    fork_group_id = Some(gid.to_string());
                }
            } else if let Some(lbl) = tok.strip_prefix("label=") {
                if !lbl.is_empty() {
                    label_parts.push(lbl);
                }
            } else if !label_parts.is_empty() {
                label_parts.push(tok);
            }
        }
        let label = label_parts.join(" ");
        Some((context_id, StepId(step), fork_group_id, label))
    }
}

/// Registered set of continuation patterns.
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
            patterns: vec![
                ContinuationPattern::gdscript_coroutine(),
                ContinuationPattern::js_promise(),
                ContinuationPattern::js_then(),
                ContinuationPattern::js_callback(),
                ContinuationPattern::js_spawn(),
                ContinuationPattern::python_asyncio(),
                ContinuationPattern::python_asyncio_spawn(),
                ContinuationPattern::nim_async(),
                ContinuationPattern::nim_async_spawn(),
                ContinuationPattern::go_goroutine(),
                ContinuationPattern::os_thread(),
            ],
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
            } else if event.content.starts_with(pat.release_tag) {
                MarkerKind::Release
            } else {
                continue;
            };
            let (context_id, step_id, fork_group_id, label) = ContinuationPattern::extract_context(&event.metadata)?;
            return Some(ParsedMarker {
                pattern_index: idx,
                kind,
                context_id,
                step_id,
                fork_group_id,
                label,
            });
        }
        None
    }

    fn parse_join_event(event: &DbRecordEvent) -> Option<ParsedJoinMarker> {
        let rest = event.content.strip_prefix("ct-async-join:")?;
        let model = if rest.starts_with("go-goroutine") {
            ConcurrencyModel::Goroutine
        } else if rest.starts_with("os-thread") {
            ConcurrencyModel::OsThread
        } else {
            ConcurrencyModel::AsyncTask
        };
        let mut it = event.metadata.split_whitespace();
        let group_id = it.next()?.to_string();
        let step_id = StepId(it.next()?.parse::<i64>().ok()?);
        let mut label_parts: Vec<&str> = Vec::new();
        for tok in it {
            if let Some(lbl) = tok.strip_prefix("label=") {
                label_parts.push(lbl);
            } else {
                label_parts.push(tok);
            }
        }
        Some(ParsedJoinMarker {
            group_id,
            step_id,
            label: label_parts.join(" "),
            concurrency_model: model,
        })
    }

    /// Form [`ContinuationLink`]s from recorded events (`Async-Continuation-Algorithms.md §4.2, §5.3`).
    ///
    /// Rules enforced:
    /// 1. Pending registrations are keyed by `(pattern_index, context_id)`.
    /// 2. On Resume:
    ///    - If exactly 1 pending registration matches: emit `Linked`. If the pattern
    ///      is one-shot, retire that registration; if repeating, keep it pending and
    ///      mark `matched_once = true`.
    ///    - If >1 pending registrations share the same `(pattern_index, context_id)`:
    ///      - For one-shot sequential re-awaits that occur back-to-back (FIFO, e.g.
    ///        nested coroutine suspends on the same context), check if the pattern is
    ///        callback/repeating or if two registrations have the same registration step:
    ///        multiple simultaneous callback registrations on the same context produce
    ///        `Ambiguous` links for each matching registration (`§4.2`).
    /// 3. On Release: retire all pending registrations for `context_id` (across patterns
    ///    sharing that release tag). Any retired registration that was never matched
    ///    emits an `Unresolved` link (`continuation.step_id = StepId(-1)`). Subsequent
    ///    registrations reusing the same `context_id` start fresh and NEVER link back
    ///    to retired registrations.
    ///
    /// Discover paired (`Linked` and `Ambiguous`) continuation links across the
    /// event stream. Unmatched/retired registrations are excluded; call
    /// `discover_all_links` when UI diagnostics also need `Unresolved` links.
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

    /// Discover all continuation links including retired/unmatched `Unresolved`
    /// registrations (with `continuation.step_id == StepId(-1)`).
    pub fn discover_all_links(&self, events: &[DbRecordEvent]) -> Vec<ContinuationLink> {
        let mut pending: HashMap<(usize, u64), VecDeque<PendingRegistration>> = HashMap::new();
        let mut thread_ids: HashMap<u64, u64> = HashMap::new();
        let mut next_thread_id: u64 = 0;
        let mut links: Vec<ContinuationLink> = Vec::new();

        for event in events {
            let Some(marker) = self.parse_event(event) else {
                continue;
            };
            let pat = &self.patterns[marker.pattern_index];
            let async_thread_id = *thread_ids.entry(marker.context_id).or_insert_with(|| {
                let id = next_thread_id;
                next_thread_id += 1;
                id
            });

            match marker.kind {
                MarkerKind::Suspend => {
                    pending
                        .entry((marker.pattern_index, marker.context_id))
                        .or_default()
                        .push_back(PendingRegistration {
                            step_id: marker.step_id,
                            fork_group_id: marker.fork_group_id,
                            label: marker.label,
                            matched_once: false,
                        });
                }
                MarkerKind::Resume => {
                    let key = (marker.pattern_index, marker.context_id);
                    if let Some(queue) = pending.get_mut(&key) {
                        if queue.is_empty() {
                            continue;
                        }
                        if queue.len() > 1 && pat.repeating {
                            // Multiple pending registrations of the same repeating callback
                            // pattern sharing one context_id -> Ambiguous (§4.2).
                            for reg in queue.iter_mut() {
                                reg.matched_once = true;
                                let label = if !reg.label.is_empty() {
                                    reg.label.clone()
                                } else {
                                    marker.label.clone()
                                };
                                links.push(ContinuationLink {
                                    id: links.len() as u64,
                                    registration: ExecutionPoint { step_id: reg.step_id },
                                    continuation: ExecutionPoint {
                                        step_id: marker.step_id,
                                    },
                                    context_id: marker.context_id,
                                    link_type: pat.link_type,
                                    async_thread_id,
                                    outcome: AsyncLinkOutcome::Ambiguous,
                                    pattern: pat.name.to_string(),
                                    label,
                                    concurrency_model: pat.concurrency_model,
                                    fork_group_id: reg.fork_group_id.clone().or_else(|| marker.fork_group_id.clone()),
                                });
                            }
                        } else if pat.repeating {
                            if let Some(reg) = queue.front_mut() {
                                reg.matched_once = true;
                                let label = if !reg.label.is_empty() {
                                    reg.label.clone()
                                } else {
                                    marker.label.clone()
                                };
                                links.push(ContinuationLink {
                                    id: links.len() as u64,
                                    registration: ExecutionPoint { step_id: reg.step_id },
                                    continuation: ExecutionPoint {
                                        step_id: marker.step_id,
                                    },
                                    context_id: marker.context_id,
                                    link_type: pat.link_type,
                                    async_thread_id,
                                    outcome: AsyncLinkOutcome::Linked,
                                    pattern: pat.name.to_string(),
                                    label,
                                    concurrency_model: pat.concurrency_model,
                                    fork_group_id: reg.fork_group_id.clone().or_else(|| marker.fork_group_id.clone()),
                                });
                            }
                        } else if let Some(reg) = queue.pop_front() {
                            // One-shot pattern: retire matched registration immediately.
                            let label = if !reg.label.is_empty() { reg.label } else { marker.label };
                            links.push(ContinuationLink {
                                id: links.len() as u64,
                                registration: ExecutionPoint { step_id: reg.step_id },
                                continuation: ExecutionPoint {
                                    step_id: marker.step_id,
                                },
                                context_id: marker.context_id,
                                link_type: pat.link_type,
                                async_thread_id,
                                outcome: AsyncLinkOutcome::Linked,
                                pattern: pat.name.to_string(),
                                label,
                                concurrency_model: pat.concurrency_model,
                                fork_group_id: reg.fork_group_id.or(marker.fork_group_id),
                            });
                        }
                    }
                }
                MarkerKind::Release => {
                    // Retire all pending registrations for this context across any
                    // pattern that shares this release tag (§4.2).
                    let release_tag = pat.release_tag;
                    let matching_indices: Vec<usize> = self
                        .patterns
                        .iter()
                        .enumerate()
                        .filter(|(_, p)| p.release_tag == release_tag)
                        .map(|(i, _)| i)
                        .collect();
                    for pidx in matching_indices {
                        if let Some(mut queue) = pending.remove(&(pidx, marker.context_id)) {
                            let p = &self.patterns[pidx];
                            while let Some(reg) = queue.pop_front() {
                                if !reg.matched_once {
                                    links.push(ContinuationLink {
                                        id: links.len() as u64,
                                        registration: ExecutionPoint { step_id: reg.step_id },
                                        continuation: ExecutionPoint { step_id: StepId(-1) },
                                        context_id: marker.context_id,
                                        link_type: p.link_type,
                                        async_thread_id,
                                        outcome: AsyncLinkOutcome::Unresolved,
                                        pattern: p.name.to_string(),
                                        label: reg.label,
                                        concurrency_model: p.concurrency_model,
                                        fork_group_id: reg.fork_group_id,
                                    });
                                }
                            }
                        }
                    }
                    // Retire thread_id binding so a reused address gets a fresh async_thread_id.
                    thread_ids.remove(&marker.context_id);
                }
            }
        }

        // End of trace: retire any remaining unmatched pending registrations as Unresolved (§4.2 step 6).
        let mut remaining: Vec<((usize, u64), PendingRegistration)> = Vec::new();
        for (key, queue) in pending {
            for reg in queue {
                if !reg.matched_once {
                    remaining.push((key, reg));
                }
            }
        }
        remaining.sort_by_key(|(_, reg)| reg.step_id.0);
        for ((pidx, ctx_id), reg) in remaining {
            let p = &self.patterns[pidx];
            let async_thread_id = *thread_ids.entry(ctx_id).or_insert_with(|| {
                let id = next_thread_id;
                next_thread_id += 1;
                id
            });
            links.push(ContinuationLink {
                id: links.len() as u64,
                registration: ExecutionPoint { step_id: reg.step_id },
                continuation: ExecutionPoint { step_id: StepId(-1) },
                context_id: ctx_id,
                link_type: p.link_type,
                async_thread_id,
                outcome: AsyncLinkOutcome::Unresolved,
                pattern: p.name.to_string(),
                label: reg.label,
                concurrency_model: p.concurrency_model,
                fork_group_id: reg.fork_group_id,
            });
        }

        links
    }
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

/// Path to `{trace_dir}/async_links.jsonl` (`Async-Continuation-Algorithms.md §4.4`).
pub fn cache_path_for(trace_dir: &Path) -> PathBuf {
    trace_dir.join(ASYNC_LINKS_CACHE_FILE)
}

/// Load persisted continuation links from `{trace_dir}/async_links.jsonl`, if present.
pub fn load_cached_links(trace_dir: &Path) -> Option<Vec<ContinuationLink>> {
    let path = cache_path_for(trace_dir);
    let file = File::open(&path).ok()?;
    let reader = BufReader::new(file);
    let mut links = Vec::new();
    for line in reader.lines() {
        let Ok(line) = line else {
            return None;
        };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(link) = serde_json::from_str::<ContinuationLink>(trimmed) else {
            return None;
        };
        links.push(link);
    }
    Some(links)
}

/// Persist discovered continuation links to `{trace_dir}/async_links.jsonl`.
pub fn save_cached_links(trace_dir: &Path, links: &[ContinuationLink]) -> std::io::Result<()> {
    if !trace_dir.is_dir() {
        fs::create_dir_all(trace_dir)?;
    }
    let path = cache_path_for(trace_dir);
    let mut file = File::create(&path)?;
    for link in links {
        let json = serde_json::to_string(link).map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        writeln!(file, "{json}")?;
    }
    file.flush()
}

/// Resolve a step to `(call_key_str, function_name, path_str, line_num)` from `reader`.
fn resolve_step_meta(reader: &dyn TraceReader, step_id: StepId) -> (String, String, String, i64) {
    if step_id.0 < 0 {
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

/// Enrich raw [`ContinuationLink`]s with call keys, function names, and source
/// coordinates from `reader` for DAP `ct/async-links` and front-end UI rendering.
pub fn summarize_links(links: &[ContinuationLink], reader: &dyn TraceReader) -> Vec<ContinuationLinkSummary> {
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
                fork_group_id: link.fork_group_id.clone(),
            }
        })
        .collect()
}

/// Collect a call's subtree keys (including itself) from `reader`.
fn collect_subtree_call_keys(reader: &dyn TraceReader, root: CallKey) -> Vec<String> {
    let mut keys = Vec::new();
    let mut stack = vec![root];
    let mut visited: HashSet<i64> = HashSet::new();
    while let Some(ck) = stack.pop() {
        if !visited.insert(ck.0) {
            continue;
        }
        keys.push(ck.0.to_string());
        if let Some(call) = reader.call(ck) {
            for &child in call.children_keys.iter().rev() {
                stack.push(child);
            }
        }
    }
    keys
}

/// Find the end step of a branch starting at `entry_step_id` / `entry_call_key`.
fn branch_end_step(reader: &dyn TraceReader, entry_step: StepId, entry_call: Option<CallKey>) -> i64 {
    if let Some(ck) = entry_call
        && let Some(end) = reader.call_run_end(entry_step, ck)
    {
        return end.0;
    }
    entry_step.0
}

/// Reconstruct unified [`ForkJoinGroup`]s from continuation links
/// and explicit join markers, supporting OS threads, async tasks, and Go
/// goroutines uniformly.
pub fn reconstruct_fork_join_groups(
    links: &[ContinuationLink],
    events: &[DbRecordEvent],
    reader: &dyn TraceReader,
) -> Vec<ForkJoinGroup> {
    let mut joins_by_group: HashMap<String, ParsedJoinMarker> = HashMap::new();
    for ev in events {
        if let Some(jm) = ContinuationPatternSet::parse_join_event(ev) {
            joins_by_group.insert(jm.group_id.clone(), jm);
        }
    }

    // Group Spawn/Fork links by explicit `fork_group_id` or by `(parent_call_key, concurrency_model)`.
    let mut grouped: HashMap<String, Vec<&ContinuationLink>> = HashMap::new();
    let mut group_order: Vec<String> = Vec::new();

    for link in links {
        if link.outcome == AsyncLinkOutcome::Unresolved {
            continue;
        }
        if !matches!(link.link_type, LinkType::Spawn | LinkType::Fork) && link.fork_group_id.is_none() {
            continue;
        }
        let parent_ck = reader
            .call_key_for_step(link.registration.step_id)
            .map(|k| k.0.to_string())
            .unwrap_or_else(|| "root".to_string());
        let gid = link
            .fork_group_id
            .clone()
            .unwrap_or_else(|| format!("fj:{}:{}", parent_ck, link.concurrency_model.as_str()));
        if !grouped.contains_key(&gid) {
            group_order.push(gid.clone());
        }
        grouped.entry(gid).or_default().push(link);
    }

    let mut groups = Vec::new();
    for gid in group_order {
        let Some(member_links) = grouped.get(&gid) else {
            continue;
        };
        if member_links.is_empty() {
            continue;
        }
        let first = member_links[0];
        let (parent_ck, parent_fn, _, _) = resolve_step_meta(reader, first.registration.step_id);
        let fork_step_id = member_links
            .iter()
            .map(|l| l.registration.step_id.0)
            .min()
            .unwrap_or(first.registration.step_id.0);

        let mut branches = Vec::new();
        let mut max_branch_end = fork_step_id;

        for (idx, link) in member_links.iter().enumerate() {
            let entry_call = reader.call_key_for_step(link.continuation.step_id);
            let (entry_ck, entry_fn, entry_path, entry_line) = resolve_step_meta(reader, link.continuation.step_id);
            let end_step = branch_end_step(reader, link.continuation.step_id, entry_call);
            if end_step > max_branch_end {
                max_branch_end = end_step;
            }
            let call_keys = entry_call
                .map(|ck| collect_subtree_call_keys(reader, ck))
                .unwrap_or_default();

            let default_prefix = match link.concurrency_model {
                ConcurrencyModel::OsThread => "Thread",
                ConcurrencyModel::AsyncTask => "Task",
                ConcurrencyModel::Goroutine => "Goroutine",
            };
            let branch_label = if !link.label.is_empty() {
                link.label.clone()
            } else if !entry_fn.is_empty() {
                format!("{default_prefix} #{}: {entry_fn}", idx + 1)
            } else {
                format!("{default_prefix} #{}", idx + 1)
            };

            branches.push(ForkJoinBranch {
                branch_id: format!("{gid}:b{idx}"),
                label: branch_label,
                concurrency_model: link.concurrency_model.as_str().to_string(),
                thread_id: link.async_thread_id,
                link_id: link.id,
                entry_call_key: entry_ck,
                entry_function: entry_fn,
                entry_step_id: link.continuation.step_id.0,
                end_step_id: end_step,
                entry_path,
                entry_line,
                call_keys,
            });
        }

        let (join_step_id, join_call_key, join_path, join_line, join_label) = if let Some(jm) = joins_by_group.get(&gid)
        {
            let (jck, _, jpath, jline) = resolve_step_meta(reader, jm.step_id);
            (jm.step_id.0, jck, jpath, jline, jm.label.clone())
        } else {
            // Infer join point as the next step in parent_call after all branches complete,
            // or max_branch_end if no explicit join marker was emitted.
            let inferred_step =
                find_parent_step_after(reader, &parent_ck, max_branch_end).unwrap_or(StepId(max_branch_end));
            let (jck, _, jpath, jline) = resolve_step_meta(reader, inferred_step);
            (inferred_step.0, jck, jpath, jline, String::new())
        };

        let model = joins_by_group
            .get(&gid)
            .map(|jm| jm.concurrency_model)
            .unwrap_or(first.concurrency_model);

        let group_label = if !join_label.is_empty() {
            join_label
        } else if !first.label.is_empty() {
            first.label.clone()
        } else {
            match model {
                ConcurrencyModel::OsThread => "OS Thread Fork-Join".to_string(),
                ConcurrencyModel::AsyncTask => "Async Parallel Join".to_string(),
                ConcurrencyModel::Goroutine => "Goroutine Fan-Out / Join".to_string(),
            }
        };

        groups.push(ForkJoinGroup {
            id: gid,
            label: group_label,
            concurrency_model: model.as_str().to_string(),
            parent_call_key: parent_ck,
            parent_function: parent_fn,
            fork_step_id,
            join_step_id,
            join_call_key,
            join_path,
            join_line,
            branches,
        });
    }

    groups
}

fn find_parent_step_after(reader: &dyn TraceReader, parent_ck_str: &str, after_step: i64) -> Option<StepId> {
    let parent_ck = CallKey(parent_ck_str.parse::<i64>().ok()?);
    let total = reader.step_count() as i64;
    let start = (after_step + 1).max(0);
    for s in start..total {
        let sid = StepId(s);
        if reader.call_key_for_step(sid) == Some(parent_ck) {
            return Some(sid);
        }
    }
    None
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
            // Intentionally wrong implicit step_id: discover_links must read metadata step.
            step_id: StepId(-1),
            metadata: metadata.to_string(),
        }
    }

    #[test]
    fn pairs_suspend_and_resume_by_context() {
        let patterns = ContinuationPatternSet::built_in();
        let events = vec![
            ev("ct-async-suspend:gdscript-coroutine", "0x7f00 4"),
            ev("ct-async-resume:gdscript-coroutine", "0x7f00 12"),
        ];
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
            ev("ct-async-suspend:gdscript-coroutine", "0xaa 4"),
            ev("ct-async-suspend:gdscript-coroutine", "0xbb 4"),
            ev("ct-async-resume:gdscript-coroutine", "0xaa 12"),
            ev("ct-async-resume:gdscript-coroutine", "0xbb 15"),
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
        let events = vec![ev("ct-async-resume:gdscript-coroutine", "0x1 9")];
        assert!(patterns.discover_links(&events).is_empty());
    }

    #[test]
    fn context_release_retires_unresolved_and_prevents_reuse_mislink() {
        // Negative control from Async-Continuation-Algorithms.md §4.2 / §5.3:
        // R1 on 0xdead is cancelled (released) without resuming; later R2 reuses
        // address 0xdead and resumes at step 30. R1 MUST be Unresolved and R2
        // MUST link to step 30 — never R1 -> step 30.
        let patterns = ContinuationPatternSet::built_in();
        let events = vec![
            ev("ct-async-suspend:python-asyncio", "0xdead 5 label=cancelled_task"),
            ev("ct-async-release:python-asyncio", "0xdead 10"),
            ev("ct-async-suspend:python-asyncio", "0xdead 20 label=new_task"),
            ev("ct-async-resume:python-asyncio", "0xdead 30"),
            ev("ct-async-release:python-asyncio", "0xdead 35"),
        ];
        let all_links = patterns.discover_all_links(&events);
        assert_eq!(all_links.len(), 2);
        assert_eq!(all_links[0].registration.step_id, StepId(5));
        assert_eq!(all_links[0].outcome, AsyncLinkOutcome::Unresolved);
        assert_eq!(all_links[0].continuation.step_id, StepId(-1));

        assert_eq!(all_links[1].registration.step_id, StepId(20));
        assert_eq!(all_links[1].outcome, AsyncLinkOutcome::Linked);
        assert_eq!(all_links[1].continuation.step_id, StepId(30));
        assert_ne!(all_links[0].async_thread_id, all_links[1].async_thread_id);

        // `discover_links` filters out Unresolved entries so paired-link callers only see resolved links.
        let paired_only = patterns.discover_links(&events);
        assert_eq!(paired_only.len(), 1);
        assert_eq!(paired_only[0].registration.step_id, StepId(20));
        assert_eq!(paired_only[0].continuation.step_id, StepId(30));
    }

    #[test]
    fn overlapping_repeating_callbacks_mark_ambiguous() {
        let patterns = ContinuationPatternSet::built_in();
        let events = vec![
            ev("ct-async-callback:js-promise", "0x55 10 label=cb1"),
            ev("ct-async-callback:js-promise", "0x55 12 label=cb2"),
            ev("ct-async-callback-run:js-promise", "0x55 40"),
            ev("ct-async-release:js-promise", "0x55 50"),
        ];
        let links = patterns.discover_links(&events);
        assert_eq!(links.len(), 2);
        assert!(links.iter().all(|l| l.outcome == AsyncLinkOutcome::Ambiguous));
        assert!(links.iter().all(|l| l.continuation.step_id == StepId(40)));
    }

    #[test]
    fn supports_js_python_nim_go_and_os_thread_patterns() {
        let patterns = ContinuationPatternSet::built_in();
        let events = vec![
            ev("ct-async-suspend:js-promise", "0x101 1"),
            ev("ct-async-resume:js-promise", "0x101 5"),
            ev("ct-async-suspend:python-asyncio", "0x102 2"),
            ev("ct-async-resume:python-asyncio", "0x102 6"),
            ev("ct-async-suspend:nim-async", "0x103 3"),
            ev("ct-async-resume:nim-async", "0x103 7"),
            ev("ct-async-spawn:go-goroutine", "0x201 10 fork_group=g1 label=workerA"),
            ev("ct-async-resume:go-goroutine", "0x201 20"),
            ev("ct-async-spawn:os-thread", "0x301 30 fork_group=t1 label=pthread1"),
            ev("ct-async-resume:os-thread", "0x301 40"),
        ];
        let links = patterns.discover_links(&events);
        assert_eq!(links.len(), 5);
        assert_eq!(links[0].pattern, "js-promise");
        assert_eq!(links[1].pattern, "python-asyncio");
        assert_eq!(links[2].pattern, "nim-async");
        assert_eq!(links[3].concurrency_model, ConcurrencyModel::Goroutine);
        assert_eq!(links[3].fork_group_id.as_deref(), Some("g1"));
        assert_eq!(links[4].concurrency_model, ConcurrencyModel::OsThread);
        assert_eq!(links[4].fork_group_id.as_deref(), Some("t1"));
    }

    #[test]
    fn cache_roundtrip_via_async_links_jsonl() {
        let dir = std::env::temp_dir().join(format!("ct_async_cache_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let patterns = ContinuationPatternSet::built_in();
        let events = vec![
            ev("ct-async-suspend:js-promise", "0xabc 3 fork_group=p1 label=fetchUser"),
            ev("ct-async-resume:js-promise", "0xabc 19"),
        ];
        let links = patterns.discover_links(&events);
        save_cached_links(&dir, &links).unwrap();
        let loaded = load_cached_links(&dir).expect("cache should reload");
        assert_eq!(loaded, links);
        let _ = fs::remove_dir_all(&dir);
    }
}
