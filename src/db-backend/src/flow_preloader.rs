use std::collections::{HashMap, HashSet};
use std::error::Error;
use std::path::{Path, PathBuf};

use codetracer_trace_types::{CallKey, Line, NO_KEY, StepId, TypeKind, TypeRecord, TypeSpecificInfo};
use log::{error, info, trace, warn};

use crate::{
    db::DbRecordEvent,
    expr_loader::ExprLoader,
    lang::{Lang, lang_from_context},
    nim_mangling,
    replay::ReplaySession,
    task::{
        Action, BranchState, BranchesTaken, CoreTrace, CtLoadLocalsArguments, FlowEvent, FlowMode, FlowStep,
        FlowUpdate, FlowUpdateState, FlowUpdateStateKind, FlowViewUpdate, Iteration, Location, Loop, LoopId,
        LoopIterationSteps, Position, RRTicks, StepCount, TraceKind,
    },
    value::{Value, ValueRecordWithType, to_ct_value},
    value_budget,
};

const STEP_COUNT_LIMIT: usize = 10000;

/// Languages whose recorders write at a step what the step's line assigned
/// (Move's also what it read), with the value it has AFTER the line ran; a
/// call's result may come with the next step instead. The other recorders
/// write the state a line starts with, so that a line's result is first held
/// by the next step.
///
/// The recording does not say which kind it is, so the language does.
const STEP_HOLDS_ITS_LINES_RESULT: [Lang; 9] = [
    Lang::Aiken,
    Lang::Cairo,
    Lang::Circom,
    Lang::Elixir,
    Lang::Erlang,
    Lang::Leo,
    Lang::Move,
    Lang::Sway,
    Lang::Tolk,
];

/// Whether `source_line` is one plain assignment to `name`: `name = ..`,
/// `let mut name: T = ..`, `name += ..`, `name <== ..`. Anything else (several
/// targets, a field, a comparison) is not recognised.
fn assigns(source_line: &str, name: &str) -> bool {
    let Some(at) = source_line.find('=') else {
        return false;
    };
    // `<==` assigns in Circom; `==`, `=>` and `<=` assign nothing.
    if source_line[at + 1..].starts_with(['=', '>']) != source_line[..at].ends_with('<') {
        return false;
    }
    let target = source_line[..at].trim_end_matches(['+', '-', '*', '/', '%', '<', ':']);
    let target = target.split(':').next().unwrap_or(target);
    let word = |w: &str| w.chars().all(|c| c.is_alphanumeric() || c == '_');
    let mut words = target.split_whitespace().rev();
    words.next() == Some(name) && words.all(word)
}

fn is_word(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

/// `code` without its `//` and `/* */` comments.
fn without_comments(code: &str) -> String {
    let mut kept = String::new();
    let mut rest = code;
    while let Some(at) = rest.find("//").into_iter().chain(rest.find("/*")).min() {
        kept.push_str(&rest[..at]);
        kept.push(' ');
        let (end, skip) = if rest[at..].starts_with("//") {
            ("\n", 0)
        } else {
            ("*/", 2)
        };
        let body = &rest[at + 2..];
        rest = body.find(end).map_or("", |to| &body[to + skip..]);
    }
    kept.push_str(rest);
    kept
}

/// `text` as its brackets can be counted: without comments, every string
/// emptied. The flag is false when it holds a string, a character or a comment
/// whose end cannot be told for sure; the code is then what stands before it.
fn countable(text: &str, lang: Lang) -> (String, bool) {
    let comment = match lang {
        Lang::Elixir => "#",
        Lang::Erlang => "%",
        _ => "//",
    };
    let mut code = String::new();
    let mut rest = text.trim();
    let mut safe = true;
    while let Some(c) = rest.chars().next() {
        if rest.starts_with(comment) {
            break;
        }
        let after_word = code.ends_with(is_word);
        let mut taken = c.len_utf8();
        if comment == "//" && rest.starts_with("/*") {
            let body = &rest[2..];
            let end = body.find("*/").filter(|end| !body[..*end].contains("/*"));
            safe = end.is_some();
            taken = end.map_or(rest.len(), |end| end + 4);
            code.push(' ');
        } else if c == '"' || (c == '\'' && matches!(lang, Lang::Cairo | Lang::Elixir | Lang::Erlang)) {
            let body = &rest[1..];
            // `b"..."`, an escaped quote, `"""` and a string within `#{...}`.
            let end = body.find(c).filter(|end| {
                let inside = &body[..*end];
                let inserted = inside.find("#{").map_or("", |at| &inside[at..]);
                !after_word
                    && !inside.contains('\\')
                    && !body[end + 1..].starts_with(c)
                    && (lang != Lang::Elixir || inserted.matches('{').count() == inserted.matches('}').count())
            });
            safe = end.is_some();
            taken = end.map_or(rest.len(), |end| end + 2);
            if safe {
                code.push_str("\"\"");
            }
        } else {
            safe = match (lang, c) {
                (_, '\'' | '`' | '\\') | (Lang::Erlang, '$') => false,
                (Lang::Elixir, '?') => after_word,
                (Lang::Elixir, '~') => !rest[1..].starts_with(char::is_alphabetic),
                _ => comment != "//" || !rest.starts_with("*/"),
            };
            if safe {
                code.push(c);
            }
        }
        if !safe {
            break;
        }
        rest = &rest[taken..];
    }
    (code.trim().to_string(), safe)
}

/// How many brackets `code` closes without opening them, and where those
/// stand that it opens without closing them.
fn loose_brackets(code: &str) -> (usize, Vec<usize>) {
    let mut closing = 0;
    let mut opening = Vec::new();
    for (at, c) in code.char_indices() {
        if "([{".contains(c) {
            opening.push(at);
        } else if ")]}".contains(c) && opening.pop().is_none() {
            closing += 1;
        }
    }
    (closing, opening)
}

/// Whether the `{` that ends `code` begins a block of statements, as after
/// `if (...)` or `loop`, and not a value's or a pattern's parts. In doubt no.
fn opens_a_block(code: &str, lang: Lang) -> bool {
    const BLOCK_WORDS: [&str; 26] = [
        "if",
        "else",
        "while",
        "loop",
        "for",
        "do",
        "repeat",
        "match",
        "when",
        "try",
        "catch",
        "fn",
        "fun",
        "func",
        "function",
        "transition",
        "inline",
        "final",
        "constructor",
        "template",
        "test",
        "validator",
        "module",
        "mod",
        "impl",
        "program",
    ];
    let Some(head) = code.strip_suffix('{') else {
        return false;
    };
    // There a brace holds a tuple, a map or a record.
    if matches!(lang, Lang::Elixir | Lang::Erlang) {
        return false;
    }
    let outer = loose_brackets(head).1.last().copied();
    let head = &head[outer.map_or(0, |at| at + 1)..];
    let part = head
        .rmatch_indices([',', ';'])
        .find(|(at, _)| loose_brackets(&head[*at..]).0 == 0)
        .map_or(0, |(at, _)| at + 1);
    let head = head[part..].trim();
    if head.is_empty() {
        return outer.is_none();
    }
    if head.ends_with([')', '|']) || head.ends_with("=>") || head.ends_with("->") {
        return true;
    }
    let words: Vec<&str> = head.split(|c: char| !is_word(c)).collect();
    // `if let P {` and `for P {` begin a pattern.
    let in_pattern = head.rfind(" let ").is_some_and(|at| !head[at..].contains('='))
        || (words.contains(&"for") && !words.contains(&"in"));
    !in_pattern && words.iter().any(|word| BLOCK_WORDS.contains(word))
}

/// Whether a line that begins like `code` continues the one above it.
fn goes_on(code: &str) -> bool {
    code.is_empty() || code.starts_with(['.', ')', ']', '|', '=']) || code.starts_with("&&")
}

/// Whether a line that ends like `code` is continued by the one below it.
fn unfinished(code: &str, lang: Lang) -> bool {
    code.ends_with(['(', '[', '=', '+', '-', '*', '/', '&', '|'])
        || (lang != Lang::Erlang && code.ends_with('.'))
        || (lang == Lang::Elixir && code.ends_with(','))
}

const MOST_LINES_OF_A_STATEMENT: i64 = 50;

/// The first line of the statement that line `line` is part of, below line
/// `after`. `None` when a line cannot be read or the statement is too long.
fn first_line_of(code_of: &dyn Fn(i64) -> Option<String>, line: i64, after: i64, lang: Lang) -> Option<i64> {
    let mut first = line;
    let mut code = code_of(line)?;
    // The line whose closing brackets are being looked up.
    let mut closed_on = line;
    while line - first <= MOST_LINES_OF_A_STATEMENT {
        let mut up = first;
        let mut above = String::new();
        while above.is_empty() {
            up -= 1;
            if up <= after.max(0) {
                return Some(first);
            }
            above = code_of(up)?;
        }
        let closing = loose_brackets(&code).0;
        let apart = !goes_on(&code) && !unfinished(&above, lang) && !above.ends_with([',', '{']);
        if closing == 0 && apart {
            return Some(first);
        }
        let joined = format!("{above}\n{code}");
        if above.ends_with('{') && closing <= loose_brackets(&above).1.len() {
            let start = first_line_of(code_of, up, after, lang)?;
            let lines: Option<Vec<String>> = (start..=up).map(code_of).collect();
            let header = lines?.join("\n");
            let block = opens_a_block(&header, lang);
            return Some(match closing {
                0 if block => first,
                1.. if block && loose_brackets(&header).1.len() == 1 => closed_on,
                _ => start,
            });
        }
        if closing == 0 {
            closed_on = up;
        }
        first = up;
        code = joined;
    }
    None
}

/// The lines of the statement that line `line` is part of, as far as brackets,
/// a leading `.` and trailing operators tell, and none at or above line
/// `after`. The block below an `if (...) {` is no part of it. `None` when a
/// line has no source text or cannot be read safely, or no end is in sight.
fn statement_at(source_of: &dyn Fn(i64) -> Option<String>, line: i64, after: i64, lang: Lang) -> Option<String> {
    let line_of = |line: i64| source_of(line).map(|text| countable(&text, lang));
    let code_of = |line: i64| line_of(line).and_then(|(code, safe)| safe.then_some(code));

    let first = first_line_of(&code_of, line, after, lang)?;
    let lines: Option<Vec<String>> = (first..=line).map(code_of).collect();
    let mut code = lines?.join("\n");
    let mut last = line;
    loop {
        let so_far = code.trim_end();
        let open = loose_brackets(so_far).1.len();
        if open == 1 && opens_a_block(so_far, lang) {
            break;
        }
        let below = line_of(last + 1);
        let continued = below.as_ref().is_some_and(|(below, _)| goes_on(below));
        if open == 0 && !unfinished(so_far, lang) && !continued {
            break;
        }
        let (below, true) = below? else {
            return None;
        };
        code = format!("{code}\n{below}");
        last += 1;
        if last - first > MOST_LINES_OF_A_STATEMENT {
            return None;
        }
    }
    let lines: Option<Vec<String>> = (first..=last).map(source_of).collect();
    Some(lines?.join("\n"))
}

/// Whether `statement` may give `name` a new value: by `assigns`, as one of
/// several targets, by `++`, `--`, `==>`, `<-`, by reference, by a method
/// called on it or on a part of it, or by binding the name anew. In doubt yes.
fn may_assign(statement: &str, name: &str, lang: Lang) -> bool {
    !name.chars().all(is_word)
        || code_may_assign(statement, name, lang)
        || code_may_assign(&without_comments(statement), name, lang)
}

fn code_may_assign(code: &str, name: &str, lang: Lang) -> bool {
    let names_it = |text: &str| text.split(|c: char| !is_word(c)).any(|word| word == name);
    if !names_it(code) {
        return false;
    }
    // A reference, or a `ref mut` argument, is passed without any mark.
    if matches!(lang, Lang::Move | Lang::Sway) && code.contains('(') {
        return true;
    }
    let mark_words = ["for", "mutate", "ref"];
    if code.split(|c: char| !is_word(c)).any(|word| mark_words.contains(&word)) {
        return true;
    }
    let calls_a_method = code.match_indices(name).any(|(at, _)| {
        let rest = &code[at + name.len()..];
        if code[..at].ends_with(is_word) || rest.starts_with(is_word) {
            return false;
        }
        let path = rest.trim_start();
        let path_end = path.find(|c: char| !(is_word(c) || c.is_whitespace() || ".[]!?~:<>,".contains(c)));
        path.starts_with(['.', '[', '!', '?', '~']) && path_end.is_some_and(|end| path[end..].starts_with('('))
    });
    // In Erlang `<=` takes the parts of a binary; "at most" is `=<`.
    let takes = if lang == Lang::Erlang { "<=" } else { "<-" };
    let line = ["<--", "<==", "<<=", ">>=", "<-", takes]
        .iter()
        .fold(code.to_string(), |line, mark| line.replace(mark, "="));
    calls_a_method
        || ["++", "--", "==>", "&mut"].iter().any(|mark| line.contains(mark))
        || line
            .match_indices("->")
            .chain(line.match_indices("=>"))
            .any(|(at, _)| names_it(&line[..at]))
        || line.match_indices('=').any(|(at, _)| {
            let compares = line[at + 1..].starts_with(['=', '>']) || line[..at].ends_with(['=', '!', '<', '>']);
            !compares && names_it(&line[..at])
        })
}

const RETURN_VALUE_RR_DEPTH_LIMIT: usize = 7;
const LOAD_FLOW_VALUE_RR_DEPTH_LIMIT: usize = 2;

/// How many collection elements one flow value carries, over all its levels,
/// and how many each collection keeps at least.
///
/// A flow sends a value for every step whose line mentions it, so a large
/// array in a loop body went out whole on every pass: the Pascal sudoku's
/// `boards` (10 x 9 x 9) was about 40 KB a step and 76 MB over the 900 steps
/// of its initialisation loop, and the window stopped answering while it took
/// that in. A chip shows 30 characters, so a flow value carries the first
/// elements of each collection and its full length (`elementsTotal`), the
/// cut the locals budget makes (`value_budget`), and the renderer ends the
/// text in `…`; the eye's popup loads the whole value
/// (`ct/load-flow-value-elements`). Small, because every node carries its
/// full type: about 400 bytes of JSON each.
/// `Omniscience-Flow.md`, "A flow value is a preview".
const FLOW_VALUE_COUNT_BUDGET: i64 = 4;
const FLOW_VALUE_MIN_COUNT: i64 = 1;

/// A recorded value as the flow sends it: converted and cut to the flow's
/// per-value budget, with the uncut value beside it when the budget cut
/// anything (kept in `FlowViewUpdate::held_back` for
/// `ct/load-flow-value-elements`).
fn flow_ct_value(record: &ValueRecordWithType) -> (Value, Option<Value>) {
    let whole = to_ct_value(record);
    let mut value = whole.clone();
    let dropped = value_budget::apply_count_budget(&mut [&mut value], FLOW_VALUE_COUNT_BUDGET, FLOW_VALUE_MIN_COUNT);
    (value, (dropped > 0).then_some(whole))
}

fn should_seek_materialized_call_body_from_line_only_location(location: &Location) -> bool {
    location.rr_ticks.0 == 0 && location.event == 0 && location.line > 0
}

/// Why a call flow cannot be loaded at `location` on a replayed
/// (non-materialized) trace, or `None` when it can be attempted.
///
/// A call flow is the walk of the call that contains a source position, so a
/// location without one has no call to walk. That is the location a replay
/// reports once it has run past the end of the recording (`<unknown>:-1`,
/// carrying the end-of-trace tick count), and the worker cannot be sent there:
/// every way of reaching it seeks rr to that tick, which rr refuses (no event
/// of the trace matches), and before the native backend checked rr's answer
/// the seek's follow-up `stepi` crashed LLDB and killed the worker (codetracer-pm
/// issue 2026-10-21 "Rust rr flow worker segfaults in LLDB, so the flow finds
/// no variables"). Refusing here names the cause before any worker is driven.
///
/// Materialized traces are not judged by this: their locations are step ids,
/// and some recorders legitimately emit line 0 for a function's declaration.
fn replayed_call_flow_refusal(location: &Location) -> Option<String> {
    if location.line > 0 && !location.path.is_empty() {
        return None;
    }
    Some(format!(
        "cannot load a call flow at {}:{}: the location has no source position (a replay stands \
         there once it has run past the end of the recording), so there is no call to walk",
        if location.path.is_empty() {
            "<no path>"
        } else {
            &location.path
        },
        location.line
    ))
}

/// Remove `.` components from a path so two spellings of the same file compare
/// equal. Purely LEXICAL — nothing is read from the filesystem, because a flow
/// walk must not depend on whether the recorded machine's tree still exists.
///
/// `..` is deliberately NOT resolved: doing that lexically is wrong across
/// symlinks, and the only thing this comparison must never do is claim two
/// DIFFERENT files are the same one.
fn lexically_normalized(path: &str) -> PathBuf {
    Path::new(path)
        .components()
        .filter(|c| !matches!(c, std::path::Component::CurDir))
        .collect()
}

/// Does a step at `step_path` belong to the file the flow window is showing?
///
/// THE MISSING INVARIANT. A flow view is a view OF ONE FILE: its steps carry a
/// bare line number (`FlowStep.position`) and the frontend renders each one
/// against the window's own source. Nothing enforced that a line pushed into
/// the view actually came from the file the view names, and both halves of the
/// system paid for it:
///
/// * **JavaScript.** The recorder emits the callee's DEFINITION-line step
///   immediately *before* the `Call` event, on purpose
///   (`codetracer-js-recorder/crates/recorder_native/src/lib.rs`, the `1 => {}`
///   arm; the Ruby recorder's `:call` tracepoint does the same). Because the
///   call has not opened yet, that step carries the CALLER's `call_key` while
///   naming the CALLEE's file and line. `call_key` filtering is therefore
///   correct and still lets the step through. Measured on
///   `test-programs/javascript/javascript_hcr_flow_test`: the `index.js`
///   window reported 169 steps of which only 93 are `index.js`; the other 76
///   are `mymodule.js` rendered at `index.js` line numbers, and `index.js:13`
///   — a loop that runs 12 times — was reported 24 times, the extra 12 being
///   `mymodule.js:13`, the declaration line of `aggregate`.
///
/// * **Nim.** The same push with no path comparison put `system.nim` lines
///   394 and 398 inside a 23-line user file's window.
///
/// **Why the fix does not belong in the recorders.** The obvious alternative —
/// move the definition-line step *after* the `Call` so it carries the callee's
/// `call_key` — collides with the trace-format `entryStep` convention, but not
/// in the way the recorder's own comment claims. Both writers define `entryStep`
/// as the **next-step** semantic: the index of the first step emitted *after*
/// `registerCall` (`codetracer-trace-format-nim`'s
/// `MultiStreamTraceWriter.registerCall`, and `call_stream.rs`'s
/// `entry_step_id`, which returns `self.step_index`). The pre-`Call` step is
/// what the **leaf clamp** falls back to: `registerReturn` detects a callee that
/// emitted no body step (`stepCount == entryStep`) and clamps `entryStep` to the
/// step flushed just before the call, which is exactly why the recorder puts the
/// definition line there — so a leaf callee's entry anchors on its own
/// definition instead of on the caller's call site. Changing the ordering is
/// therefore a cross-recorder, cross-language contract change with a real
/// regression surface, not a local tweak. The invariant belongs here, where the
/// window's file is known and where one guard serves every language.
///
/// Comparison is byte equality first (the materialized path interns each file
/// once, so this is the normal case) and lexically-normalized equality second.
/// It never consults the filesystem and never treats two different files as
/// one.
fn step_belongs_to_window_file(window_path: &str, step_path: &str) -> bool {
    window_path == step_path || lexically_normalized(window_path) == lexically_normalized(step_path)
}

#[derive(Debug)]
pub struct FlowPreloader {
    pub expr_loader: ExprLoader,
    /// Who hears how a walk is going while it runs, if anyone (see
    /// [`FlowPreloader::report_progress`]).
    progress: Option<FlowProgressReporter>,
    /// The cancellation token of the `ct/load-flow` being loaded, if it can
    /// be superseded (`flow_supersession`): the walk stops at the next step
    /// once a newer request has superseded it, since its result will be
    /// dropped. Set by `Handler::load_flow` for each request.
    pub cancel: Option<crate::flow_supersession::FlowCancel>,
}

/// How far a flow walk has got: sent while it runs, so a front-end waiting
/// on `ct/load-flow` sees a working engine rather than silence.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FlowProgress {
    /// The steps the walk has visited so far, rendered or not.
    pub steps_walked: i64,
    /// Milliseconds since the walk began.
    pub elapsed_ms: u64,
}

/// A walk's progress listener and how often it is told.
struct FlowProgressReporter {
    every_ms: u64,
    report: Box<dyn Fn(FlowProgress) + Send>,
}

impl std::fmt::Debug for FlowProgressReporter {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("FlowProgressReporter")
            .field("every_ms", &self.every_ms)
            .finish()
    }
}

/// The walk's progress clock: when it began and when it last reported.
struct ProgressClock {
    started_ms: u64,
    last_report_ms: u64,
}

impl ProgressClock {
    fn start() -> Self {
        let now = crate::wall_clock::monotonic_ms();
        ProgressClock {
            started_ms: now,
            last_report_ms: now,
        }
    }

    /// Tell the reporter, if there is one and `every_ms` has passed since the
    /// last time it was told.
    fn tick(&mut self, reporter: Option<&FlowProgressReporter>, steps_walked: i64) {
        let Some(reporter) = reporter else {
            return;
        };
        let now = crate::wall_clock::monotonic_ms();
        if now.saturating_sub(self.last_report_ms) < reporter.every_ms {
            return;
        }
        self.last_report_ms = now;
        (reporter.report)(FlowProgress {
            steps_walked,
            elapsed_ms: now.saturating_sub(self.started_ms),
        });
    }
}

#[allow(clippy::new_without_default)]
impl FlowPreloader {
    pub fn new() -> Self {
        FlowPreloader {
            expr_loader: ExprLoader::new(CoreTrace::default()),
            progress: None,
            cancel: None,
        }
    }

    /// Report the progress of every walk this preloader runs, at most once
    /// per `every` while it walks, until [`Self::stop_reporting_progress`].
    pub fn report_progress(&mut self, every: std::time::Duration, report: impl Fn(FlowProgress) + Send + 'static) {
        self.progress = Some(FlowProgressReporter {
            every_ms: u64::try_from(every.as_millis()).unwrap_or(u64::MAX),
            report: Box::new(report),
        });
    }

    pub fn stop_reporting_progress(&mut self) {
        self.progress = None;
    }

    /// A preloader that may read recorded paths on this host
    /// ([`crate::source_access::SourceAccess::reading_host`]); [`Self::new`]
    /// reads only the recording's own copies.
    pub fn reading_host() -> Self {
        let access = crate::source_access::SourceAccess::reading_host();
        let mut preloader = Self::new();
        preloader.set_source_access(crate::source_access::SourceAccessHandle::new(access));
        preloader
    }

    /// Puts this preloader, and every walk it starts, under a session's
    /// source-reading rule (see [`crate::source_access`]).
    pub fn set_source_access(&mut self, source_access: crate::source_access::SourceAccessHandle) {
        self.expr_loader.set_source_access(source_access);
    }

    pub fn load(
        &mut self,
        location: Location,
        mode: FlowMode,
        kind: TraceKind,
        replay: &mut dyn ReplaySession,
    ) -> FlowUpdate {
        info!("flow: load: {:?}", location);
        let path_buf = PathBuf::from(&location.path);

        // CODETRACER_DISABLE_TREESITTER=1 forces the trace-embedded variable
        // fallback path, bypassing tree-sitter parsing entirely.  Useful for
        // testing the fallback and for languages whose tree-sitter grammars
        // are immature or produce incorrect ASTs.
        let treesitter_disabled = std::env::var("CODETRACER_DISABLE_TREESITTER")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);

        if treesitter_disabled {
            info!("  tree-sitter disabled via CODETRACER_DISABLE_TREESITTER — using trace-embedded variables");
        } else {
            match self.expr_loader.load_file(&path_buf) {
                Ok(_) => {
                    info!("  expression loader complete!");
                }
                Err(e) => {
                    // Tree-sitter parsing failed for this file.
                    // Continue loading the flow anyway — the fallback in log_expressions() will use
                    // trace-embedded variable data instead of tree-sitter-extracted names.
                    info!(
                        "  tree-sitter parse failed for {}: {} — will use trace-embedded variables",
                        location.path, e
                    );
                }
            }
        }
        let mut call_flow_preloader: CallFlowPreloader =
            CallFlowPreloader::new(self, location.clone(), HashSet::new(), HashSet::new(), mode, kind);
        call_flow_preloader.load_flow(location, replay)
    }

    pub fn load_diff_flow(
        &mut self,
        diff_lines: HashSet<(PathBuf, i64)>,
        reader: &dyn crate::trace_reader::TraceReader,
        trace_kind: TraceKind,
        replay: &mut dyn ReplaySession,
    ) -> Result<FlowUpdate, Box<dyn Error>> {
        info!("load_diff_flow");
        for diff_line in &diff_lines {
            match self.expr_loader.load_file(&diff_line.0) {
                Ok(_) => {
                    continue;
                }
                Err(e) => {
                    warn!("can't process file {}: error {}", diff_line.0.display(), e);
                    return Err(format!("can't process file {}", diff_line.0.display()).into());
                    // FlowUpdate::error(&format!("can't process file {}", diff_line.0.display()));
                }
            }
        }

        let mut diff_call_keys = HashSet::new();
        // put breakpoints on all of them
        for diff_line in &diff_lines {
            let _ = replay.add_breakpoint(&diff_line.0.display().to_string(), diff_line.1, None, None)?;
        }
        // TODO: breakpoints on function entries or function names as well
        //   so => we can count how many stops?
        //
        // just continue for now in next diff flow step; and if we go through the function/function entry line or
        // breakpoint; count a next call for it;
        // maybe this will just work because they're registered as loop first line

        for step_idx in 0..reader.step_count() {
            let step_id = codetracer_trace_types::StepId(step_idx as i64);
            if let Some(step) = reader.step(step_id) {
                let path_str = reader.path(step.path_id).unwrap_or("");
                if diff_lines.contains(&(PathBuf::from(path_str), step.line.0)) {
                    diff_call_keys.insert(step.call_key.0);
                    let location = reader.load_location(step.step_id, step.call_key, &mut self.expr_loader);
                    // register an artifficial loop for each function from the diff,
                    //   that we track, so we can visualize different global calls to those functions
                    //   with sliders/count etc:
                    self.expr_loader.register_loop(
                        Position(location.function_first),
                        Position(location.function_last),
                        &PathBuf::from(path_str),
                        None,
                    );
                }
            }
        }

        let mut call_flow_preloader = CallFlowPreloader::new(
            self,
            Location::default(),
            diff_lines,
            diff_call_keys,
            FlowMode::Diff,
            trace_kind,
        );
        let location = Location {
            line: 1,
            ..Location::default()
        };
        Ok(call_flow_preloader.load_flow(location, replay))
    }

    // fn load_file(&mut self, path: &str) {
    // self.expr_loader.load_file(&PathBuf::from(path.to_string())).unwrap();
    // }

    pub fn get_var_list(&self, line: Position, location: &Location) -> Option<Vec<String>> {
        self.expr_loader.get_expr_list(line, location)
    }

    // fn get_function_location(&self, location: &Location, line: &Line) -> Location {
    // self.expr_loader.find_function_location(location, line)
    // }
}

/// A conditional whose test the walk has just seen evaluated, and whose outcome
/// the NEXT step decides.
///
/// # What this is for
///
/// `load_branch_for_position` is the sound producer of branch state, and it
/// produces `NotTaken` only through `Branch.opposite` — observing one arm run
/// proves its SIBLINGS did not. A conditional with no sibling has an empty
/// `opposite`, so a lone `if` can be proved `Taken` and never proved declined.
/// That is issue #758 exactly: its program is
///
/// ```text
/// for i in 0..10 {
///   if i % 3 == 0 { result = result + y; }
/// }
/// ```
///
/// and measured on that shape before this existed, the payload held
/// `branches_taken[1][0] = [(5, Taken)]`, `[1][1] = []`, `[1][2] = []`,
/// `[1][3] = [(5, Taken)]` — the passes that entered the arm said so and the
/// passes that declined it said **nothing at all**
/// (`tests/flow_branch_state_test.rs`).
///
/// # Why the next step settles it, and why it is a proof and not a guess
///
/// A step ON the header line is the condition being evaluated: the walk is
/// there because the recording has a step there. The arm's lines are known
/// independently, from the AST. So the step after the evaluation is either
/// inside the arm — the arm was entered — or outside it, and there is no third
/// possibility for a conditional whose test has been evaluated. This claims
/// nothing about a conditional the walk never reached, which is the unsound
/// direction the file-wide sweep takes.
struct PendingBranch {
    /// The file the header is in.
    ///
    /// Only a step in the SAME file can resolve it. In `FlowMode::Call` this is
    /// automatic — `step_belongs_to_window_file` skips foreign steps before
    /// `process_loops` sees them — but `FlowMode::Diff` is explicitly a view
    /// over several files, and "the next step was somewhere else entirely" is
    /// not evidence that this arm was declined.
    path: PathBuf,
    /// The header line, i.e. the key the state is reported under.
    header_line: i64,
    /// The arm's interior, from the AST.
    first_line: i64,
    last_line: i64,
    /// `branches_taken[loop][iteration]` AS IT WAS when the test was evaluated.
    ///
    /// Captured rather than recomputed at resolution time, because a
    /// conditional that is the last statement of a loop body is resolved by the
    /// loop header — a step that has already opened the NEXT iteration. The
    /// verdict belongs to the pass that evaluated the test.
    cell: (usize, usize),
}

pub struct CallFlowPreloader<'a> {
    flow_preloader: &'a FlowPreloader,
    location: Location,
    active_loops: Vec<Position>,
    last_step_id: StepId,
    last_expr_order: Vec<String>,
    /// For Nim: the spelling a source name was last found under (`x_1`,
    /// `n_p0`, a mangled global), tried right after the plain name so a name
    /// looked up again later in the walk costs one probe, not the whole search.
    nim_spellings: HashMap<String, String>,
    /// The location `move_to_next_step` loaded after its step, handed to the
    /// top of the walk loop so the walk does not load it a second time. On an
    /// rr replay each location load is a worker round trip (about 70 ms on the
    /// Pascal sudoku solver's `main`), and the walk loaded every step's
    /// location twice. Taken once; `None` makes the walk load it.
    next_step_location: Option<Location>,
    /// Whether this walk loads its values cut to the flow's preview and
    /// leaves the rest in the recording: the replay names its stops exactly
    /// (`ReplaySession::load_stop_position`), so `ct/load-flow-value-elements`
    /// can go back to a step and load the value there whole. Otherwise every
    /// value is loaded whole and the part the preview cuts is kept in memory
    /// (`FlowViewUpdate::held_back`).
    ///
    /// Loading a large value whole at every step was most of a flow's time:
    /// the Pascal sudoku solver's `main` mentions a 10 x 9 x 9 array on each
    /// of about 1,900 steps, and showed 4 of its elements.
    cut_at_the_source: bool,
    /// The current stop, once a cut value at it asked for its position: the
    /// step count it was read at, and the stop's location with its
    /// `replay_position`.
    stop_position: Option<(i64, Option<Location>)>,
    diff_lines: HashSet<(PathBuf, i64)>,
    diff_call_keys: HashSet<i64>, //  TODO: if we add Eq, Hash it seems we can do CallKey
    mode: FlowMode,
    trace_kind: TraceKind,
    lang: Lang,
    /// Conditionals evaluated but not yet resolved. See `PendingBranch`.
    ///
    /// A `Vec` rather than an `Option` because conditionals nest: the step that
    /// enters an outer arm can itself be an inner header, and both are then
    /// awaiting their own next step. Anything still here when the walk ends is
    /// DROPPED — a walk that stopped is not evidence about the branch it
    /// stopped on.
    pending_branches: Vec<PendingBranch>,
    /// The loader every `load_location` of this walk is given.
    ///
    /// `load_location` populates the loader it is handed: it calls
    /// `load_file`, which reads the step's source file and parses it with
    /// tree-sitter unless the loader already holds it. The walk used to hand
    /// it a fresh loader on every step, so a file was re-read and re-parsed
    /// twice per walked step — a ~1100-step walk of a loop-heavy function
    /// parsed ~2200 times and took about thirty seconds (codetracer-pm
    /// `issues/2026-10-06-a-stop-inside-a-loop-heavy-python-function-takes-thirty-seconds.md`).
    /// One loader per walk parses each file once.
    ///
    /// It is the preloader's own loader that cannot be used here:
    /// `load_location` needs `&mut ExprLoader`, and this type holds only
    /// `&'a FlowPreloader`. It is per walk, not per session, so a source
    /// rewritten on disk between two flow loads is read again by the next one.
    walk_expr_loader: ExprLoader,
    /// Per loop of this window (its place in `FlowViewUpdate::loops`), what
    /// the recording has shown about where its passes begin; see
    /// `process_loops`.
    loop_pass_marks: HashMap<usize, LoopPassMarks>,
    /// Steps of another file were walked past (and not drawn) since the last
    /// step this window drew.
    foreign_steps_since_last_step: bool,
}

/// What the walk has seen of one loop's passes.
///
/// Recorders differ in when they step on a loop's header, and only the steps
/// after a header visit from the body tell them apart. A recorder that steps
/// on the header at every pass gives, within one entry of the loop, a visit
/// followed by more of the body (the next pass) and, at the end, a visit
/// followed by a line outside the loop (the exit). One that steps on it only
/// on the way in and out never gives the first. One that steps on it only on
/// the way in can still seem to come back to it, when the loop is the first
/// statement of an enclosing loop's body and that loop's next pass begins on
/// this header, but then never gives the second.
#[derive(Debug, Default, Clone)]
struct LoopPassMarks {
    /// Both were seen within one entry: the header marks every pass, and
    /// from here on it alone does.
    header_comes_back: bool,
    /// The pass the visit that entered the loop opened (the loop's first
    /// visit, or a later entry from outside it).
    entry_pass: usize,
    /// The passes the visits of the header from the body opened since that
    /// entry, in order.
    return_passes: Vec<usize>,
    /// Since that entry, a visit of the header from the body was followed by
    /// a line of the body.
    return_then_body: bool,
    /// The last step drawn was a visit of the header from the body; the next
    /// step says which kind it was.
    return_pending: bool,
    /// The check that ended the loop since that entry was taken out of the
    /// loop; the loop's last pass is now a round, never taken out too.
    exit_taken_out: bool,
}

impl<'a> CallFlowPreloader<'a> {
    pub fn new(
        flow_preloader: &'a FlowPreloader,
        location: Location,
        diff_lines: HashSet<(PathBuf, i64)>,
        diff_call_keys: HashSet<i64>,
        mode: FlowMode,
        trace_kind: TraceKind,
    ) -> Self {
        CallFlowPreloader {
            flow_preloader,
            location: location.clone(),
            active_loops: vec![],
            last_step_id: StepId(-1),
            last_expr_order: vec![],
            nim_spellings: HashMap::new(),
            next_step_location: None,
            cut_at_the_source: false,
            stop_position: None,
            diff_lines,
            diff_call_keys,
            mode,
            trace_kind,
            lang: lang_from_context(Path::new(&location.path)),
            pending_branches: vec![],
            // Under the session's source-reading rule, as the preloader's
            // own loader is.
            walk_expr_loader: ExprLoader::with_source_access(
                CoreTrace::default(),
                flow_preloader.expr_loader.source_access().clone(),
            ),
            loop_pass_marks: HashMap::new(),
            foreign_steps_since_last_step: false,
        }
    }

    // TODO:
    // refactor load_flow to several methods

    /// Load the flow for `location`, or an error update saying why it could
    /// not be loaded: a call flow at a location with no source position on a
    /// replayed trace (`replayed_call_flow_refusal`), a failure of the walk
    /// itself, or the death of the replay worker the walk drove.
    pub fn load_flow(&mut self, location: Location, replay: &mut dyn ReplaySession) -> FlowUpdate {
        if self.mode == FlowMode::Call
            && self.trace_kind != TraceKind::Materialized
            && let Some(refusal) = replayed_call_flow_refusal(&location)
        {
            warn!("flow refused: {refusal}");
            return FlowUpdate::error(&refusal);
        }

        let flow_update = self.walk_flow(location, replay);

        // A worker that died during the walk must surface as the flow's
        // failure, whatever the walk made of the query that observed it: the
        // walk reads many failures as "stop here" or answers them with a
        // fallback, and either turns a death into a short or substituted flow
        // that looks successful. Checked last so it also covers a death the
        // walk swallowed (see `ReplaySession::worker_death`).
        if let Some(death) = replay.worker_death() {
            error!("flow failed: {death}");
            return FlowUpdate::error(&format!("the flow was not loaded: {death}"));
        }
        flow_update
    }

    // TODO:
    //   we can add a NonEmptyVec or VecWithSizeAtLeast<1, ..>
    //   and with limiting its API we can make sure
    //   a `[0]` or `last()` method is safe, and remove unwraps
    //
    //   for now manually we saw that most collections which we
    //   use last/last_mut on seem to have at least 1 element
    //   by construction or because we push to them before using
    //   last
    //
    #[allow(clippy::unwrap_used)]
    fn walk_flow(&mut self, location: Location, replay: &mut dyn ReplaySession) -> FlowUpdate {
        // Update location on flow load
        if self.mode == FlowMode::Call {
            // let step_id = StepId(location.rr_ticks.0);
            // let call_key = self.db.steps[step_id].call_key;
            // let function_id = self.db.calls[call_key].function_id;
            // let function_first = self.db.functions[function_id].line;
            // info!("load {arg:?}");

            // BEAM languages (Elixir + Erlang) share the codetracer-beam-recorder
            // CTFS layout where the trace already encodes per-line steps inside
            // the active call frame and the location passed in already points at
            // the right step. Skip the tree-sitter `find_function_location` /
            // `jump_to_call` dance that the other materialized languages need.
            if self.trace_kind == TraceKind::Materialized && (self.lang == Lang::Elixir || self.lang == Lang::Erlang) {
                self.location = location.clone();
            } else {
                let original_ticks = location.rr_ticks.clone();
                let original_event = location.event;
                self.location = self
                    .flow_preloader
                    .expr_loader
                    .find_function_location(&location, &Line(location.line));
                // Preserve rr_ticks and event from the original location so
                // that RR/TTD flow workers can seek to the correct trace
                // position.  find_function_location only knows about source
                // boundaries and defaults these to zero.
                if self.location.rr_ticks.0 == 0 && original_ticks.0 != 0 {
                    self.location.rr_ticks = original_ticks;
                }
                if self.location.event == 0 && original_event != 0 {
                    self.location.event = original_event;
                }
                // When tree-sitter can't determine function boundaries (no grammar, parse
                // failure, or the line doesn't fall inside any function in the AST), fall back
                // to the boundaries from the incoming location.  The handler enriches the
                // location with Db-derived boundaries before calling load(), so this should
                // give valid boundaries even without tree-sitter.
                if self.location.function_first == 0 && self.location.function_last == 0 {
                    info!(
                        "  find_function_location returned (0,0) — using incoming location boundaries ({}, {})",
                        location.function_first, location.function_last
                    );
                    self.location.function_first = location.function_first;
                    self.location.function_last = location.function_last;
                    self.location.function_name = location.function_name.clone();
                    self.location.high_level_function_name = location.high_level_function_name.clone();
                }
            }

            // For DB traces, the flow should cover the entire function call,
            // not just from the breakpoint forward.
            //
            // That widening is done for ALL materialized locations by
            // `move_to_first_step` below, which resolves the enclosing call
            // entry from whatever step the request lands on. This pre-pass only
            // handles the line-only case (no rrTicks, no event): there is no
            // step to resolve a call from yet, so we seek to a plausible one —
            // jump_to_call finds the call containing step 0 and StepIn enters
            // its body — and record it as the request's rrTicks.
            if self.trace_kind == TraceKind::Materialized
                && self.lang != Lang::Elixir
                && self.lang != Lang::Erlang
                && should_seek_materialized_call_body_from_line_only_location(&self.location)
                && let Ok(call_loc) = replay.jump_to_call(&self.location)
            {
                // jump_to_call lands on the call entry step (the Call
                // event itself). StepIn from there enters the call body.
                if replay.step(Action::StepIn, true).is_ok() {
                    let step_id = replay.current_step_id();
                    info!(
                        "  flow: entered call body at step {} (from call entry at step {})",
                        step_id.0, call_loc.rr_ticks.0
                    );
                    self.location.rr_ticks = RRTicks(step_id.0);
                }
            }
        }

        // info!("location flow {:?}", self.location);

        match self.load_view_update(replay) {
            Ok(flow_view_update) => {
                let mut flow_update = FlowUpdate::new();
                flow_update.location = self.location.clone();
                flow_update.view_updates.push(flow_view_update);
                flow_update.status = FlowUpdateState {
                    kind: FlowUpdateStateKind::FlowFinished,
                    steps: 0,
                };
                // The walk is complete, and `finished` says so. It used to stay
                // `false` here (only `FlowUpdate::error` set it), so no client
                // could tell a finished window from one still loading.
                flow_update.finished = true;
                flow_update
            }
            Err(e) => {
                error!("flow error: {e:?}");
                FlowUpdate::error(&e.to_string())
            }
        }
    }

    fn add_return_value(
        &mut self,
        mut flow_view_update: FlowViewUpdate,
        replay: &mut dyn ReplaySession,
    ) -> FlowViewUpdate {
        // assumes that replay is stopped on the place where return value is available

        let return_string = "return".to_string();

        // The if condition ensures, that the Options on which .unwrap() is called
        // are never None, so it is safe to unwrap them.
        if !flow_view_update.steps.is_empty() {
            info!("  try to load return value");
            let return_value_record = replay
                .load_return_value(Some(RETURN_VALUE_RR_DEPTH_LIMIT), self.lang)
                .unwrap_or(ValueRecordWithType::Error {
                    msg: "<return value error>".to_string(),
                    typ: TypeRecord {
                        kind: TypeKind::Error,
                        lang_type: "<error>".to_string(),
                        specific_info: TypeSpecificInfo::None,
                    },
                });
            let (return_value, return_whole) = flow_ct_value(&return_value_record);
            info!("  return value: {:?}", return_value);

            #[allow(clippy::unwrap_used)]
            flow_view_update
                .steps
                .last_mut()
                .unwrap()
                .before_values
                .insert(return_string.clone(), return_value.clone());

            #[allow(clippy::unwrap_used)]
            flow_view_update
                .steps
                .last_mut()
                .unwrap()
                .expr_order
                .push(return_string.clone());

            #[allow(clippy::unwrap_used)]
            flow_view_update
                .steps
                .first_mut()
                .unwrap()
                .before_values
                .insert(return_string.clone(), return_value.clone());

            #[allow(clippy::unwrap_used)]
            flow_view_update
                .steps
                .first_mut()
                .unwrap()
                .expr_order
                .push(return_string.clone());

            if let Some(whole) = &return_whole {
                for step_count in [
                    flow_view_update.steps.first().map(|s| s.step_count.0),
                    flow_view_update.steps.last().map(|s| s.step_count.0),
                ]
                .into_iter()
                .flatten()
                {
                    flow_view_update
                        .held_back
                        .keep(step_count, false, &return_string, whole);
                }
            }
        }
        flow_view_update
    }

    fn next_diff_flow_step(
        &self,
        _from_step_id: StepId,
        _including_from: bool,
        _replay: &mut dyn ReplaySession,
    ) -> (StepId, bool, bool) {
        // TODO: maybe combination of replay.next, diff_call_keys check, different for cases?s
        //
        // if from_step_id.0 >= db.steps.len() as i64 {
        //     (from_step_id, false)
        // } else {
        //     // TODO: next diff step
        //     let mut next_step_id = if !including_from { from_step_id + 1 } else { from_step_id };
        //     loop {
        //         if next_step_id.0 >= db.steps.len() as i64 { // must be + 1! then we assume we should stay and report not progressing
        //             return (from_step_id, false);
        //         }
        //         let next_step = db.steps[next_step_id];
        //         info!("check {:?}", (PathBuf::from(db.paths[next_step.path_id].clone()), next_step.line.0));
        //         if self.diff_call_keys.contains(&next_step.call_key.0) {
        //             // &(PathBuf::from(db.paths[next_step.path_id].clone()), next_step.line.0)) {
        //             return (next_step_id, true);
        //         } else {
        //             next_step_id = next_step_id + 1;
        //             continue;
        //         }
        //     }
        // }
        todo!()
    }

    fn native_call_entry_request(&self, mut current_location: Location) -> Location {
        // A native stop may have no function extent even though the AST has
        // already supplied one for this flow. Keep the resolved stop/ticks,
        // but retain those boundaries so JumpToCall can find the call entry.
        // Never borrow an extent from a different source file.
        if current_location.path == self.location.path {
            if current_location.function_first <= 0 {
                current_location.function_first = self.location.function_first;
            }
            if current_location.function_last <= 0 {
                current_location.function_last = self.location.function_last;
            }
        }
        current_location
    }

    fn move_to_first_step(
        &mut self,
        from_step_id: StepId,
        replay: &mut dyn ReplaySession,
    ) -> Result<(StepId, bool, bool), Box<dyn Error>> {
        let (mut step_id, mut progressing, mut move_error) = match self.mode {
            FlowMode::Call => (from_step_id, true, false),
            FlowMode::Diff => self.next_diff_flow_step(StepId(0), true, replay),
        };
        if self.trace_kind == TraceKind::Materialized {
            // Both arms below end at the SAME place — the entry step of the
            // enclosing call — because `FlowMode::Call` is defined as "the
            // whole enclosing call". They differ only in how they reach a step
            // from which that call can be resolved:
            //
            //   step_id == 0: the caller gave only a source line (no rrTicks,
            //     no event), so we set a temporary breakpoint on that line and
            //     continue to it first.
            //   step_id != 0: the caller (normally the frontend, on every move)
            //     gave an exact step, so we can seek straight to it.
            //
            // `jump_to_call` then resolves step -> call_key -> call entry
            // (see `Db::jump_to_call`), which preserves the exact call
            // INSTANCE, so widening never moves us into a different call.
            if step_id.0 == 0 && self.mode == FlowMode::Call && self.location.line > 0 {
                replay.jump_to(StepId(0))?;
                // A continue looks only at the steps after the one it starts
                // on, so the opening step is asked first: a stop there names
                // the line of a step the recording may never come back to.
                let opening = replay.load_location(&mut self.walk_expr_loader)?;
                let hit = if opening.path == self.location.path && opening.line == self.location.line {
                    true
                } else {
                    let bp = replay.add_breakpoint(&self.location.path, self.location.line, None, None)?;
                    let hit = replay.step(Action::Continue, true)?;
                    let _ = replay.delete_breakpoint(&bp);
                    hit
                };
                if hit {
                    let at_line_loc = replay.load_location(&mut self.walk_expr_loader)?;
                    match replay.jump_to_call(&at_line_loc) {
                        Ok(call_start_loc) => {
                            step_id = StepId(call_start_loc.rr_ticks.0);
                            info!(
                                "  flow: navigated to function call entry at step {} (line {})",
                                step_id.0, call_start_loc.line
                            );
                        }
                        Err(e) => {
                            warn!("  flow: jump_to_call failed after breakpoint hit: {e:?}");
                            step_id = replay.current_step_id();
                        }
                    }
                } else {
                    warn!("  flow: breakpoint at line {} was never hit", self.location.line);
                    move_error = true;
                }
            } else {
                // The caller gave us an exact step. Seek there first so the
                // callstack is resolved for the right call instance, then widen
                // the flow window to the ENCLOSING CALL ENTRY — exactly what the
                // RR branch below does.
                //
                // Why widening is required and not just "nice to have":
                // `FlowMode::Call` is specified to return the whole enclosing
                // call window (see `.agents/codebase-insights.txt`). The loop
                // metadata the frontend's Omniscience controls depend on
                // (`Loop.iteration`, `rr_ticks_for_iterations`,
                // `loop_iteration_steps`) is built by `process_loops` while
                // walking forward from this start step, and a loop iteration is
                // only counted when the walker passes the loop HEADER line.
                // Starting the window at the current statement therefore drops
                // every iteration before the cursor, so the iteration counter
                // and the slider re-base on every move: "0 from 10" becomes
                // "0 from 8" after one forward click. Starting at the call entry
                // makes the window — and hence the iteration count — invariant
                // under movement inside the call.
                replay.jump_to(step_id)?;
                match replay.load_location(&mut self.walk_expr_loader) {
                    Ok(current_location) => match replay.jump_to_call(&current_location) {
                        Ok(call_start_loc) => {
                            step_id = StepId(call_start_loc.rr_ticks.0);
                            info!(
                                "  flow: navigated to function call entry at step {} (line {})",
                                step_id.0, call_start_loc.line
                            );
                        }
                        Err(e) => {
                            // Not fatal: without call-entry widening the flow is
                            // still usable, just scoped to the current statement.
                            warn!("  flow: jump_to_call failed, keeping current flow start: {e:?}");
                            step_id = replay.current_step_id();
                        }
                    },
                    Err(e) => {
                        warn!("  flow: load_location after jump_to failed: {e:?}");
                        step_id = replay.current_step_id();
                    }
                }
            }
        } else {
            // For RR traces we still need to resolve the current stop first so
            // function flow is scoped to the active call, but once that stop is
            // resolved we should still widen to the enclosing call entry.
            // Check both rr_ticks and event: Delve (Go) can't provide ticks but does
            // provide event numbers, which ct-native-replay uses as a fallback for seeking.
            if (self.location.rr_ticks.0 > 0 || self.location.event > 0) && self.location.line > 0 {
                info!(
                    "  move_to_first_step: jumping to location at line {} rr_ticks={} event={}",
                    self.location.line, self.location.rr_ticks.0, self.location.event
                );
                // The seeks that bring the walk to its stop wait while the
                // worker is still working (`WorkerProgress`, up to
                // `CODETRACER_REPLAY_QUERY_MAX_SECS`), not only the read
                // timeout: a side replay's worker starts fresh for every flow
                // and must replay from the start of the recording to the
                // stop, which on a loaded host takes longer than the timeout.
                // Under the plain timeout both seeks of `main`'s flow in the
                // Pascal sudoku solver (load 72-160) were cut off, the second
                // on a replacement worker, and the flow came back empty. The
                // walk's per-step queries keep the plain timeout, which is
                // what replaces a worker that stalls mid-walk.
                replay.set_waits_on_busy_motions(true);
                let positioned = self.seek_to_first_step((step_id, progressing, move_error), replay);
                replay.set_waits_on_busy_motions(false);
                (step_id, progressing, move_error) = positioned;
            } else if let Ok(location) = replay.jump_to_call(&self.location) {
                step_id = StepId(location.rr_ticks.0);
                progressing = true;
            } else {
                // Fallback for TTD traces where jump_to_call is not yet
                // supported: run_to_entry navigates the flow worker to the
                // program entry point (main) so the flow loop can start
                // stepping from there.
                info!("  flow: jump_to_call failed, falling back to run_to_entry");
                if let Ok(()) = replay.run_to_entry() {
                    step_id = replay.current_step_id();
                    progressing = true;
                } else {
                    move_error = true;
                }
            }
        }
        Ok((step_id, progressing, move_error))
    }

    /// A replayed (rr) walk's first move: seek to the requested stop, then
    /// widen to the entry of the call it is in. Returns the step to start
    /// from, whether stepping can go on, and whether the stop was not reached.
    fn seek_to_first_step(
        &mut self,
        from: (StepId, bool, bool),
        replay: &mut dyn ReplaySession,
    ) -> (StepId, bool, bool) {
        let (mut step_id, mut progressing, mut move_error) = from;
        if let Err(e) = replay.location_jump(&self.location) {
            warn!("  location_jump error: {e:?}, falling back to jump_to_call");
            let jumped = replay.jump_to_call(&self.location);
            match jumped {
                Ok(location) => {
                    step_id = StepId(location.rr_ticks.0);
                    progressing = true;
                }
                Err(e) => {
                    warn!("  flow: jump_to_call fallback failed too: {e:?}");
                    move_error = true;
                }
            }
        } else {
            match replay.load_location(&mut self.walk_expr_loader) {
                Ok(current_location) => match replay.jump_to_call(&self.native_call_entry_request(current_location)) {
                    Ok(call_start_loc) => {
                        step_id = StepId(call_start_loc.rr_ticks.0);
                        progressing = true;
                        info!(
                            "  flow: navigated to function call entry at step {} (line {})",
                            step_id.0, call_start_loc.line
                        );
                    }
                    Err(e) => {
                        warn!("  flow: jump_to_call failed, keeping current flow start: {e:?}");
                        step_id = replay.current_step_id();
                        progressing = true;
                    }
                },
                Err(e) => {
                    warn!("  flow: load_location after location_jump failed: {e:?}");
                    step_id = replay.current_step_id();
                    progressing = true;
                }
            }
        }
        (step_id, progressing, move_error)
    }

    // returns new step_id/rr ticks(?) and `progressing`(if false, the flow loop should stop)
    //   for RR: rr ticks might stay the same, but we still return progressing `true` unless we have an error for
    //      stepping/location
    fn move_to_next_step(&mut self, from_step_id: StepId, replay: &mut dyn ReplaySession) -> (StepId, bool, bool) {
        trace!("  move_to_next_step:");
        match self.mode {
            FlowMode::Call => {
                // let step_to_different_line = true; // for flow for now makes sense to try to always reach a new line
                //
                // A `next` over a call that computes for a while (the Pascal
                // sudoku solver's `SolveSudoku`) outlives the read timeout on
                // any host, and cut off there, every walk of that call ended
                // at the same step: its flow was always truncated. The step
                // is waited for while the worker is still working
                // (`WorkerProgress`, up to `CODETRACER_REPLAY_QUERY_MAX_SECS`);
                // a worker that stalls (uses no CPU) is still replaced at the
                // timeout.
                replay.set_waits_on_busy_motions(true);
                let stepped = replay.step(Action::Next, true);
                replay.set_waits_on_busy_motions(false);
                if let Err(e) = stepped {
                    // this might not really be a problem: we just need to stop the flow after this:
                    warn!("    `next` error: {e:}");
                    return (from_step_id, false, true); // assume we will break the flow loop if `progressing` is false
                }

                // for MaterializedReplaySession actually those replay methods shouldn't fail;
                //   but this might be unreliable/change in the future
                //   and for RR they can also surely fail
                match replay.load_location(&mut self.walk_expr_loader) {
                    Ok(location) => {
                        let new_step_id = StepId(location.rr_ticks.0);
                        self.next_step_location = Some(location.clone());
                        let progressing = if self.trace_kind == TraceKind::Materialized {
                            new_step_id != from_step_id
                        } else {
                            // for now hard to detect; assume true
                            //   we tried `new_step_id != from_step_id;`, but this is incorrect:
                            //   often rr ticks can be the same for many different lines.. maybe detect signal or
                            //   hope that difference in call key/other aspects will be enough!
                            true
                        };
                        (new_step_id, progressing, false)
                    }
                    Err(e) => {
                        warn!("    `load_location` error: {e:}");
                        // assume we will break the flow loop if `progressing` is false
                        (from_step_id, false, true)
                    }
                }
            }
            FlowMode::Diff => self.next_diff_flow_step(from_step_id, false, replay),
        }
    }

    fn call_key_from(&self, location: &Location) -> Result<CallKey, Box<dyn Error>> {
        Ok(CallKey(location.key.parse::<i64>()?)) // for now still assume it's an integer
    }

    fn reset_per_call_state(&mut self) {
        self.active_loops.clear();
        self.last_step_id = StepId(-1);
        self.last_expr_order.clear();
        self.next_step_location = None;
        self.stop_position = None;
        self.pending_branches.clear();
        self.loop_pass_marks.clear();
        self.foreign_steps_since_last_step = false;
    }

    fn load_view_update(&mut self, replay: &mut dyn ReplaySession) -> Result<FlowViewUpdate, Box<dyn Error>> {
        let target_ticks = self.location.rr_ticks.0;
        let (mut best_update, mut max_seen_ticks, entry_path, entry_line) = self.walk_single_call(replay, false)?;

        // Forward-only native replay workers (MCR) position a fresh flow worker
        // by replaying from the start to a source breakpoint, which lands on the
        // FIRST call to the function rather than the call active at `target_ticks`
        // (e.g. a helper called in an earlier test with different arguments).
        // When a walked call completely finishes before `target_ticks`, advance
        // to subsequent entries of that function until the walked call reaches
        // `target_ticks` so inline Flow values match `VARIABLES` at the stop.
        const MAX_EARLIER_CALL_SKIPS: usize = 256;
        if self.trace_kind != TraceKind::Materialized
            && self.mode == FlowMode::Call
            && target_ticks > 0
            && max_seen_ticks > 0
            && max_seen_ticks < target_ticks
            && !entry_path.is_empty()
            && entry_line > 0
        {
            for skipped in 0..MAX_EARLIER_CALL_SKIPS {
                if self
                    .flow_preloader
                    .cancel
                    .as_ref()
                    .and_then(|c| c.superseded_by())
                    .is_some()
                {
                    break;
                }
                let Ok(bp) = replay.add_breakpoint(&entry_path, entry_line, None, None) else {
                    break;
                };
                replay.set_waits_on_busy_motions(true);
                let hit = replay.step(Action::Continue, true);
                replay.set_waits_on_busy_motions(false);
                let _ = replay.delete_breakpoint(&bp);
                if !matches!(hit, Ok(true)) {
                    break;
                }
                self.reset_per_call_state();
                match self.walk_single_call(replay, true) {
                    Ok((next_update, next_max_ticks, _, _)) => {
                        if next_update.steps.is_empty() {
                            break;
                        }
                        info!(
                            "  flow: advanced past earlier call #{} (max_ticks={} < target={}) -> next call max_ticks={}",
                            skipped + 1,
                            max_seen_ticks,
                            target_ticks,
                            next_max_ticks
                        );
                        best_update = next_update;
                        max_seen_ticks = next_max_ticks;
                        if max_seen_ticks >= target_ticks {
                            break;
                        }
                    }
                    Err(e) => {
                        warn!("  flow: advance to later call failed ({e:?}); keeping last completed call");
                        break;
                    }
                }
            }
        }

        Ok(best_update)
    }

    fn walk_single_call(
        &mut self,
        replay: &mut dyn ReplaySession,
        already_at_entry: bool,
    ) -> Result<(FlowViewUpdate, i64, String, i64), Box<dyn Error>> {
        // let start_step_id = StepId(self.location.rr_ticks.0);
        // db.calls[call_key].step_id;
        // let mut path_buf = &PathBuf::from(&self.location.path);
        let mut iter_step_id = StepId(self.location.rr_ticks.0);

        // later location updated after move to first step!
        let mut flow_view_update = FlowViewUpdate::new(self.location.clone());

        let mut step_count = 0;
        let mut before_first_move = true;
        // let tracked_call_key_result = self.call_key_from(&self.location);
        let mut tracked_call_key = NO_KEY;
        let mut max_seen_ticks: i64 = 0;
        let mut call_entry_path = String::new();
        let mut call_entry_line: i64 = 0;

        // Stall detection for forward-only (non-materialized / MCR streaming)
        // replay. Materialized traces delimit the active call via `call_key`
        // changes; MCR locations carry only a frame-depth call key, and a
        // line-granularity `Step{Next}` over a function's epilogue (the
        // closing `}` / return sequence) can single-step many instructions
        // that all map to the SAME source line and SAME call depth before the
        // function actually returns. Without a stall guard the flow walker
        // re-issues `Step{Next}` up to STEP_COUNT_LIMIT (10000) times on that
        // one line, which makes `ct/load-flow` take far longer than the DAP
        // client's flow-event timeout. When the same (line, call_key) repeats
        // for `MAX_NONPROGRESSING_STEPS` consecutive steps we treat the
        // function body as exhausted and finish the flow — the values for
        // every distinct source line in the call have already been captured.
        const MAX_NONPROGRESSING_STEPS: i64 = 8;
        let mut last_seen_line: i64 = -1;
        let mut nonprogressing_steps: i64 = 0;
        // Steps the walk visited, whether or not they were rendered. `step_count`
        // counts only RENDERED steps, so it cannot bound a walk that is skipping
        // foreign-file steps (see `step_belongs_to_window_file`).
        let mut walked_steps: i64 = 0;
        let mut progress_clock = ProgressClock::start();
        // How many steps this window declined because they came from another
        // file. Reported once at the end so the skipping is visible rather than
        // a silent difference in the step count.
        let mut foreign_file_steps: i64 = 0;
        // match tracked_call_key_result {
        //     Ok(call_key) => {
        //         tracked_call_key = call_key;
        //     }
        //     Err(e) => {
        //         error!("call key parse error: {e:?}");
        //         return Err(e);
        //     }
        // }

        self.cut_at_the_source = self.trace_kind == TraceKind::Recreator && replay.load_stop_position().is_some();
        self.stop_position = None;
        info!("flow loop: values cut at the source: {}", self.cut_at_the_source);
        loop {
            if let Some(newer_seq) = self.flow_preloader.cancel.as_ref().and_then(|c| c.superseded_by()) {
                info!("  break flow: superseded by ct/load-flow {newer_seq}");
                break;
            }
            // let (step_id, progressing) = if first {
            //     first = false;
            //     self.find_first_step(iter_step_id, replay)
            // } else {
            //     self.find_next_step(iter_step_id, replay)
            // };
            let (step_id, progressing, move_error) = if before_first_move {
                before_first_move = false;
                if already_at_entry {
                    (replay.current_step_id(), true, false)
                } else {
                    self.move_to_first_step(iter_step_id, replay)?
                }
            } else {
                self.move_to_next_step(iter_step_id, replay)
            };

            if move_error {
                // A walk that could not reach its first step has walked
                // nothing, and an empty window is not "this call ran no
                // lines": the client would draw nothing at the stop and never
                // ask again. It is the flow's failure, so a client can retry.
                if self.mode == FlowMode::Call && step_count == 0 && flow_view_update.steps.is_empty() {
                    return Err(format!(
                        "the flow could not reach its first step: the replay did not get to {}:{} (rr ticks {})",
                        self.location.path, self.location.line, self.location.rr_ticks.0
                    )
                    .into());
                }
                info!("move error: break flow");
                break;
            }

            iter_step_id = step_id;
            // THE WALK'S OWN LOADER, NOT THE PRELOADER'S — see the
            // re-derivation below.
            //
            // `load_location` takes `&mut ExprLoader` and is called once per
            // step of the flow walk; handing it the preloader's own loader
            // would need a mutable borrow that `CallFlowPreloader` (which holds
            // `&'a FlowPreloader`) does not have, so it gets
            // `walk_expr_loader`, which it fills on the first step and reuses
            // on every later one (see the field for why that matters: a fresh
            // loader per step re-parsed the file on every step).
            //
            // That loader is built without the trace's context, and
            // `load_location` loads the step's RECORDED path into it, so the
            // function boundaries it derives can fall through to the
            // trace-record heuristic (`use_trace_function_boundaries`,
            // `trace_reader.rs`). The window's extent is therefore taken from
            // the preloader's loader instead, below.
            let new_location = match self.next_step_location.take() {
                Some(location) => location,
                None => replay.load_location(&mut self.walk_expr_loader)?,
            };
            if step_count == 0 {
                self.location = new_location.clone();

                // THE FLOW WINDOW'S DECLARED EXTENT, RE-DERIVED FROM THE
                // POPULATED LOADER. This is the fix.
                //
                // WHAT WAS WRONG. `step_count == 0` is the first step after
                // `move_to_first_step` widened to the ENCLOSING CALL'S ENTRY,
                // so this assignment is what sets the extent the frontend
                // draws. Taken from the walk's loader above, it fell through
                // to the trace-record derivation, which computes:
                //
                //   function_first = FunctionRecord.line
                //   function_last  = max line over the CONTIGUOUS run of steps
                //                    carrying this call_key, starting here
                //
                // Both halves are unsound for this purpose. The trace format
                // has NO function end line at all
                // (`codetracer_trace_types::FunctionRecord` is `path_id`,
                // `line`, `name` — nothing else), so `function_last` is a
                // heuristic; and the run it scans ENDS AT THE FIRST CALLEE,
                // because a call's steps are not contiguous once it calls out.
                //
                // MEASURED, on `test-programs/noir_space_ship/src/shield.nr`.
                // `iterate_asteroids` spans lines 1..20 and its flow window
                // covers lines 1..18, and the extent it declared was `0..6`:
                // `0` because the Noir recorder emits the declaration line as
                // 0, and `6` because line 6 calls `calculate_damage`, which
                // ends the contiguous run five lines into a twenty-line
                // function. `0..6` describes neither the body nor the covered
                // set — it is a fact about nothing, which is exactly how it
                // read as an unfilled field and sent a debugging effort after
                // the wrong thing.
                //
                // `src/db-backend/test-programs/noir_loop/src/main.nr` shows
                // the other failure of the same heuristic: a 17-line `main`
                // declared `0..593`, because the recorder emits one trailing
                // step at line 593 and the max-line scan swallowed it.
                //
                // WHY TREE-SITTER IS THE RIGHT SOURCE AND IS AVAILABLE HERE.
                // `FlowPreloader::load` has already called
                // `self.expr_loader.load_file(...)` for this path, so the
                // preloader's loader holds the parsed AST under the path the
                // window is keyed by — the walk's loader need not. `get_first_last_fn_lines`
                // takes `&self`, so the shared borrow this type already holds
                // is enough. The AST knows the function's real end line, which
                // is precisely the thing the trace format cannot store.
                //
                // GUARDED, SO NOTHING REGRESSES. The override applies only when
                // tree-sitter returned a sane range (`first > 0` and
                // `last >= first`). A language with no grammar, a file that
                // failed to parse, or a step outside any function all leave
                // `(-1, -1)` or a degenerate pair and keep TODAY'S values
                // exactly — so this can improve the extent and cannot empty it.
                let (ts_first, ts_last) = self.flow_preloader.expr_loader.get_first_last_fn_lines(&self.location);
                if ts_first > 0 && ts_last >= ts_first {
                    info!(
                        "  flow window extent: tree-sitter {}..{} replaces trace-record {}..{}",
                        ts_first, ts_last, self.location.function_first, self.location.function_last
                    );
                    self.location.function_first = ts_first;
                    self.location.function_last = ts_last;
                } else {
                    info!(
                        "  flow window extent: no tree-sitter range for {}:{} — keeping trace-record {}..{}",
                        self.location.path,
                        self.location.line,
                        self.location.function_first,
                        self.location.function_last
                    );
                }

                tracked_call_key = self.call_key_from(&new_location)?;
                call_entry_path = new_location.path.clone();
                call_entry_line = new_location.line;
                flow_view_update.location = self.location.clone();
            }

            // Per-step diagnostics in this walk are `trace!`, below the
            // browser's log level: there every log line is a worker console
            // message, and a call flow walks up to `STEP_COUNT_LIMIT` steps
            // on every move — at `info!` they were ~90,000 messages per flow.
            trace!(
                "  location for step count {}: {}:{}",
                step_count, new_location.path, new_location.line
            );

            // Forward-only stall guard (see MAX_NONPROGRESSING_STEPS above).
            // Only applies to non-materialized traces; materialized traces
            // already terminate precisely via call_key changes.
            if self.trace_kind != TraceKind::Materialized && self.mode == FlowMode::Call {
                if new_location.line == last_seen_line {
                    nonprogressing_steps += 1;
                    if nonprogressing_steps >= MAX_NONPROGRESSING_STEPS {
                        info!(
                            "  flow: line {} repeated {} times without progress — finishing flow",
                            new_location.line, nonprogressing_steps
                        );
                        break;
                    }
                } else {
                    nonprogressing_steps = 0;
                    last_seen_line = new_location.line;
                }
            }

            let new_call_key = match self.call_key_from(&new_location) {
                Ok(call_key) => call_key,
                Err(e) => {
                    error!("error when parsing call key: stopping flow preload: {e:?}");
                    break;
                }
            };

            if self.mode == FlowMode::Call && tracked_call_key != new_call_key || !progressing {
                let mut load_return_value = false;

                // for now return value loading not working well for RR!
                //   should be fixed/improved in ct-native-replay
                if self.trace_kind == TraceKind::Materialized {
                    replay.step(Action::StepIn, false)?; // hopefully go back to the end of our original function
                    let return_location = replay.load_location(&mut self.walk_expr_loader)?;
                    // maybe this can be improved with a limited loop/jump to return/exit of call in the future
                    if let Ok(return_call_key) = self.call_key_from(&return_location)
                        && return_call_key == tracked_call_key
                    {
                        flow_view_update = self.add_return_value(flow_view_update, replay);
                        load_return_value = true;
                    }
                }
                if !load_return_value {
                    warn!("we can't load return value");
                }
                if tracked_call_key != new_call_key {
                    info!(
                        "  a different call key now: tracked is: {:?} new is: {:?}",
                        tracked_call_key, new_call_key
                    );
                    // The call is over, so every loop of it was left: a loop
                    // that is the call's last statement settles here.
                    let path_buf = PathBuf::from(&self.location.path);
                    flow_view_update = self.settle_header_returns(flow_view_update, None, &path_buf);
                    flow_view_update = self.fold_exit_checks(flow_view_update, None, &path_buf);
                }
                if !progressing {
                    info!("  not progressing in stepping anymore");
                }
                info!("  break flow!");
                break;
            }

            max_seen_ticks = max_seen_ticks.max(new_location.rr_ticks.0).max(step_id.0);

            if step_count >= STEP_COUNT_LIMIT as i64 {
                info!("  break flow because of step count limit");
                break;
            }

            // A step from ANOTHER FILE is walked over, not rendered. See
            // `step_belongs_to_window_file` for what this guard is for and what
            // it cost not to have it.
            //
            // Deliberately after the `call_key` termination check: a foreign
            // step still delimits the call exactly as before, so the walk ends
            // where it always did. Only the PUSH is skipped, which is the whole
            // change — `process_loops` and `log_expressions` are skipped with
            // it, so a loop in another file can no longer be merged into this
            // window's loop table either.
            //
            // `FlowMode::Diff` is exempt: a diff flow is explicitly a view over
            // several call keys and its multi-file behaviour is not this
            // guard's subject.
            if self.mode == FlowMode::Call && !step_belongs_to_window_file(&self.location.path, &new_location.path) {
                foreign_file_steps += 1;
                self.foreign_steps_since_last_step = true;
                if foreign_file_steps == 1 {
                    info!(
                        "  flow: skipping step from {}:{} — the window is a view of {}; \
                         a line may only be rendered against the file it came from",
                        new_location.path, new_location.line, self.location.path
                    );
                }
                // Skipped steps do not advance `step_count`, so the
                // `STEP_COUNT_LIMIT` guard above cannot see them. Bound the walk
                // itself as well, or a trace that spends its whole call in
                // other files would walk without limit.
                walked_steps += 1;
                progress_clock.tick(self.flow_preloader.progress.as_ref(), walked_steps);
                if walked_steps >= STEP_COUNT_LIMIT as i64 {
                    info!("  break flow because of walked step limit while skipping foreign-file steps");
                    break;
                }
                continue;
            }
            walked_steps += 1;
            progress_clock.tick(self.flow_preloader.progress.as_ref(), walked_steps);

            let events = self.load_step_flow_events(replay, step_id);
            // for now not sending last step id for line visit
            // but this flow step object *can* contain info about several actual steps
            // e.g. events from some of the next steps on the same line visit
            // one can analyze the step id of the next step, or we can add this info to the object
            let line = new_location.line;
            // An rr replay's step id is the location's rr ticks, which the
            // location just loaded already carries; asking the replay again
            // is one more worker round trip per step (twice, with the one
            // `process_loops` gets below).
            let step_id_here = if self.trace_kind == TraceKind::Recreator {
                StepId(new_location.rr_ticks.0)
            } else {
                replay.current_step_id()
            };
            flow_view_update.steps.push(FlowStep::new(
                line,
                step_count,
                step_id_here,
                Iteration(0),
                LoopId(0),
                events,
            ));
            flow_view_update.relevant_step_count.push(line as usize);
            flow_view_update.add_step_count(line, step_count);
            trace!("  process loops");
            let path_buf = &PathBuf::from(&new_location.path);
            // Both helpers take the update by value and hand it back, so it is
            // MOVED through them. Cloning it here copied every step walked so
            // far — values included — on every step: quadratic in the walk,
            // and a large share of a loop-heavy function's flow time.
            flow_view_update = self.process_loops(
                flow_view_update,
                Position(new_location.line),
                step_id_here,
                path_buf,
                step_count,
            );
            self.foreign_steps_since_last_step = false;
            flow_view_update = self.log_expressions(
                flow_view_update,
                Position(new_location.line),
                replay,
                step_id,
                &new_location,
            );
            step_count += 1;
        }
        if foreign_file_steps > 0 {
            info!(
                "  flow: {} step(s) of this call executed in other files and were not rendered \
                 into the {} window ({} step(s) were)",
                foreign_file_steps, self.location.path, step_count
            );
        }
        let path_buf = &PathBuf::from(&self.location.path);
        // TODO: maybe not true for diff flow, we can have multiple files/paths there
        flow_view_update.comment_lines = self.flow_preloader.expr_loader.get_comment_positions(path_buf);
        // Detect lone `if` branches skipped inside loop iterations when the
        // debugger stepped on surrounding lines of the iteration without
        // landing on the `if` header line itself (e.g. Noir stepping 22 -> 26
        // past `if note.is_active { ... }` on lines 23..=25).
        self.record_skipped_loop_lone_ifs(&mut flow_view_update, path_buf);
        // THE FILE-WIDE SWEEP, over the branches the walk NEVER OBSERVED TO RUN.
        //
        // The check list used to be `branches_taken[0][0]` alone — the table of
        // conditionals outside every loop — so a conditional the walk entered
        // on every pass of a LOOP was invisible to it and got stamped
        // `NotTaken` here anyway. `observed_branch_lines` is what that check
        // list was always meant to be; see its own note for the measurement,
        // and for what it deliberately still does not fix (the sweep after a
        // truncated walk).
        let observed = flow_view_update.observed_branch_lines();
        flow_view_update.add_branches(
            0,
            self.flow_preloader.expr_loader.final_branch_load(path_buf, &observed),
        );
        // If a conditional inside a loop was recorded `NotTaken` on loop passes
        // and NEVER observed `Taken` anywhere in the window, promote that
        // `NotTaken` to `branches_taken[0][0]` as well so window-level views
        // still dim it even before a loop iteration is selected.
        let mut always_declined_in_loops: HashMap<usize, BranchState> = HashMap::default();
        for iterations in flow_view_update.branches_taken.iter().skip(1) {
            for taken in iterations {
                for (&header, &state) in &taken.table {
                    if state == BranchState::NotTaken && !observed.contains_key(&header) {
                        always_declined_in_loops.insert(header, BranchState::NotTaken);
                    }
                }
            }
        }
        if !always_declined_in_loops.is_empty() {
            flow_view_update.add_branches(0, always_declined_in_loops);
        }
        // WHERE EACH ARM IS, alongside whether it ran.
        //
        // Shipped so the renderer can dim the interior of an arm the run
        // declined instead of dimming every line it has no step for — the
        // difference between a claim about the PROGRAM and a claim about how
        // far this window's walk got. See `BranchExtent` in `task.rs` and
        // `Omniscience-Flow.md` § *Dimming means "the run did not take this
        // branch"*.
        //
        // After the two `add_branches` calls, not before: those decide which
        // headers carry a state, and an extent is only ever read by joining it
        // to one. Independent of them in fact — an arm occupies the same lines
        // whatever ran — so the order is for the reader, not for correctness.
        flow_view_update.add_branch_extents(self.flow_preloader.expr_loader.branch_extents(path_buf));
        Ok((flow_view_update, max_seen_ticks, call_entry_path, call_entry_line))
    }

    /// Read what follows a visit of a loop's header from its body (see
    /// [`LoopPassMarks`]), for every loop whose last drawn step was one.
    /// When the walk leaves the loop after such a visit, and within the same
    /// entry another one was followed by the body, the header marks every
    /// pass: each run of passes between two header visits since the entry
    /// was one pass, split by the backward-jump rule at a statement written
    /// over several lines, and is folded back into its first pass.
    ///
    /// `line` is the step after such a visit; `None` when the walk left the
    /// call, which leaves every loop of it. Only a call flow settles: a diff
    /// flow's steps come from several files, whose line numbers do not say
    /// whether a step is in this loop, so its passes stay as the
    /// backward-jump rule cuts them.
    fn settle_header_returns(
        &mut self,
        mut flow_view_update: FlowViewUpdate,
        line: Option<Position>,
        path_buf: &PathBuf,
    ) -> FlowViewUpdate {
        if self.mode != FlowMode::Call {
            return flow_view_update;
        }
        let pending: Vec<usize> = self
            .loop_pass_marks
            .iter()
            .filter(|(_, marks)| marks.return_pending)
            .map(|(idx, _)| *idx)
            .collect();
        for idx in pending {
            let first = flow_view_update.loops[idx].first;
            let last = flow_view_update.loops[idx].last.0;
            let body_first = self
                .flow_preloader
                .expr_loader
                .loop_body_first(first, path_buf)
                .map_or(first.0 + 1, |body_first| body_first.0);
            if line.is_some_and(|line| first.0 <= line.0 && line.0 < body_first) {
                // Still the header's own lines: the same visit.
                continue;
            }
            let Some(marks) = self.loop_pass_marks.get_mut(&idx) else {
                continue;
            };
            marks.return_pending = false;
            if line.is_some_and(|line| body_first <= line.0 && line.0 <= last) {
                marks.return_then_body = true;
                continue;
            }
            if !marks.return_then_body || marks.header_comes_back {
                continue;
            }
            // The walk left the loop: the header marks every pass.
            marks.header_comes_back = true;
            let mut bounds = vec![marks.entry_pass];
            bounds.append(&mut marks.return_passes);
            let end = flow_view_update.loop_iteration_steps[idx].len();
            // The later runs first, so the earlier ones' indices still hold.
            for k in (0..bounds.len()).rev() {
                let run_last = bounds.get(k + 1).map_or(end - 1, |next| next - 1);
                Self::merge_pass_range(
                    &mut flow_view_update,
                    &mut self.pending_branches,
                    idx,
                    bounds[k],
                    run_last,
                );
            }
        }
        flow_view_update
    }

    /// Fold the check that ended a loop into the round before it.
    ///
    /// A loop with a header (`loop_header_lines`) steps on it once
    /// more when the loop ends: CPython's `for` asks for the next item, a
    /// `while` tests its condition. That visit opens a pass holding nothing
    /// but the header's lines, and stopped after the loop the window selects
    /// it: the body lines, which it did not run, showed nothing where the
    /// last round's values belong. Once the walk leaves the loop (`line`
    /// outside it, or `None` when it left the call), such a last pass goes
    /// back into the round before it. Not when the visit that opened it
    /// entered the loop: a loop that ran zero rounds keeps its one pass, and
    /// an entry never joins an earlier entry's round. A loop without a header
    /// (a Ruby block or loop, registered at its first statement) has no such
    /// check: a pass that ran only its first line is a round. Only a call
    /// flow folds, for the reason `settle_header_returns` gives.
    fn fold_exit_checks(
        &mut self,
        mut flow_view_update: FlowViewUpdate,
        line: Option<Position>,
        path_buf: &PathBuf,
    ) -> FlowViewUpdate {
        if self.mode != FlowMode::Call {
            return flow_view_update;
        }
        for idx in 1..flow_view_update.loops.len() {
            let first = flow_view_update.loops[idx].first.0;
            let last = flow_view_update.loops[idx].last.0;
            if line.is_some_and(|line| first <= line.0 && line.0 <= last) {
                continue;
            }
            let Some(header) = self
                .flow_preloader
                .expr_loader
                .loop_header_lines(Position(first), path_buf)
            else {
                continue;
            };
            let Some(exit) = flow_view_update.loop_iteration_steps[idx].len().checked_sub(1) else {
                continue;
            };
            let entry = self.loop_pass_marks.get(&idx).map_or(0, |marks| marks.entry_pass);
            if self.loop_pass_marks.get(&idx).is_some_and(|marks| marks.exit_taken_out) {
                continue;
            }
            let only_header = flow_view_update.loop_iteration_steps[idx][exit]
                .table
                .keys()
                .all(|&l| header.contains(&(l as i64)));
            if exit > entry && only_header {
                info!("    take the exit check of loop {idx} out of the loop");
                Self::move_exit_check_out(&mut flow_view_update, &mut self.pending_branches, idx, exit);
                self.loop_pass_marks.entry(idx).or_default().exit_taken_out = true;
            }
        }
        flow_view_update
    }

    /// Take the check that ended loop `idx`, its last pass `exit`, out of the
    /// loop: it is no round of the loop, so the loop keeps a pass per round
    /// that ran. Its steps and branch states go to where the walk was when
    /// the loop ended: the round of the innermost loop around `idx` that is
    /// running, or outside every loop. A branch state already seen `Taken`
    /// there is not overridden. Its lines enter no table: a pass's table
    /// holds only the lines whose innermost loop is the pass's own, so no
    /// round of the loop around shows the check as one of its values
    /// (`flow_layout.beforeItsLoopEnded` holds it back until the debugger has
    /// passed it).
    fn move_exit_check_out(
        flow_view_update: &mut FlowViewUpdate,
        pending_branches: &mut [PendingBranch],
        idx: usize,
        exit: usize,
    ) {
        if exit == 0 || exit + 1 != flow_view_update.loop_iteration_steps[idx].len() {
            return;
        }
        let (first, last) = (flow_view_update.loops[idx].first.0, flow_view_update.loops[idx].last.0);
        let outer = flow_view_update
            .loops
            .iter()
            .enumerate()
            .skip(1)
            .filter(|(k, lp)| {
                *k != idx && lp.first.0 <= first && last <= lp.last.0 && lp.last.0 - lp.first.0 > last - first
            })
            .min_by_key(|(_, lp)| lp.last.0 - lp.first.0)
            .map(|(k, _)| k);
        let (outer_idx, outer_base) = outer.map_or((0, LoopId(0)), |k| (k, flow_view_update.loops[k].base.clone()));
        let outer_pass = flow_view_update.loop_iteration_steps[outer_idx].len() - 1;
        flow_view_update.loop_iteration_steps[idx].remove(exit);
        let branches = flow_view_update.branches_taken[idx].remove(exit);
        flow_view_update.loops[idx].rr_ticks_for_iterations.truncate(exit);
        flow_view_update.loops[idx].iteration = Iteration(exit as i64 - 1);
        let base = flow_view_update.loops[idx].base.clone();
        let mut moved = vec![];
        for step in flow_view_update.steps.iter_mut() {
            if step.r#loop == base && step.iteration.0 == exit as i64 {
                step.r#loop = outer_base.clone();
                step.iteration = Iteration(outer_pass as i64);
                moved.push(step.step_count.clone());
            }
        }
        flow_view_update.loops[idx].step_counts.retain(|c| !moved.contains(c));
        if outer_idx > 0 {
            flow_view_update.loops[outer_idx].step_counts.extend(moved);
        }
        let target = &mut flow_view_update.branches_taken[outer_idx][outer_pass];
        for (line, state) in branches.table {
            if target.table.get(&line) != Some(&BranchState::Taken) {
                target.table.insert(line, state);
            }
        }
        for pending in pending_branches.iter_mut() {
            if pending.cell == (idx, exit) {
                pending.cell = (outer_idx, outer_pass);
            }
        }
    }

    /// Fold passes `into + 1 ..= last` of loop `idx` back into pass `into`,
    /// and renumber the passes after them.
    ///
    /// Used when the recording has shown that the loop's header marks its
    /// passes: a pass the backward-jump rule opened between two header
    /// visits was one statement over several lines. Its lines go back into
    /// `into` (a line met in both keeps the later step, as within one pass);
    /// so do its branch states, except that a state inferred later never
    /// overrides a branch seen `Taken`. Every step, pass tick and pending
    /// branch verdict that named a folded pass names `into`, and those that
    /// named a later pass name it by its new number.
    fn merge_pass_range(
        flow_view_update: &mut FlowViewUpdate,
        pending_branches: &mut [PendingBranch],
        idx: usize,
        into: usize,
        last: usize,
    ) {
        if last <= into || last >= flow_view_update.loop_iteration_steps[idx].len() {
            return;
        }
        info!("    merge passes {}..={last} of loop {idx} into {into}", into + 1);
        let removed = last - into;
        let folded: Vec<LoopIterationSteps> = flow_view_update.loop_iteration_steps[idx]
            .drain(into + 1..=last)
            .collect();
        for pass in folded {
            flow_view_update.loop_iteration_steps[idx][into]
                .table
                .extend(pass.table);
        }
        let folded: Vec<BranchesTaken> = flow_view_update.branches_taken[idx].drain(into + 1..=last).collect();
        for pass in folded {
            let target = &mut flow_view_update.branches_taken[idx][into];
            for (line, state) in pass.table {
                if target.table.get(&line) != Some(&BranchState::Taken) {
                    target.table.insert(line, state);
                }
            }
            target.extents.extend(pass.extents);
        }
        flow_view_update.loops[idx]
            .rr_ticks_for_iterations
            .drain(into + 1..=last);
        flow_view_update.loops[idx].iteration = Iteration(flow_view_update.loops[idx].iteration.0 - removed as i64);
        let renumber = |pass: usize| -> usize {
            if pass <= into {
                pass
            } else if pass <= last {
                into
            } else {
                pass - removed
            }
        };
        let loop_base = flow_view_update.loops[idx].base.clone();
        for step in flow_view_update.steps.iter_mut() {
            if step.r#loop == loop_base && step.iteration.0 > into as i64 {
                step.iteration = Iteration(renumber(step.iteration.0 as usize) as i64);
            }
        }
        for pending in pending_branches.iter_mut() {
            if pending.cell.0 == idx {
                pending.cell.1 = renumber(pending.cell.1);
            }
        }
    }

    fn innermost_loop_index(loops: &[Loop], line: Position) -> Option<usize> {
        loops
            .iter()
            .enumerate()
            .skip(1)
            .filter(|(_, lp)| lp.first.0 <= line.0 && line.0 <= lp.last.0)
            .min_by_key(|(_, lp)| lp.last.0 - lp.first.0)
            .map(|(idx, _)| idx)
    }

    #[allow(clippy::unwrap_used)]
    fn process_loops(
        &mut self,
        mut flow_view_update: FlowViewUpdate,
        line: Position,
        step_id: StepId,
        path_buf: &PathBuf,
        step_count: i64,
    ) -> FlowViewUpdate {
        flow_view_update = self.settle_header_returns(flow_view_update, Some(line), path_buf);
        flow_view_update = self.fold_exit_checks(flow_view_update, Some(line), path_buf);
        if let Some(loop_shape) = self.flow_preloader.expr_loader.get_loop_shape(line, path_buf) {
            info!("  loop shape {:?}", loop_shape);
            if loop_shape.first.0 == line.0 {
                let existing_idx = flow_view_update
                    .loops
                    .iter()
                    .enumerate()
                    .skip(1)
                    .find(|(_, lp)| lp.first.0 == line.0)
                    .map(|(idx, _)| idx);
                let prev_step_line = flow_view_update.steps.iter().rev().nth(1).map(|s| s.position.0);
                let body_first = self
                    .flow_preloader
                    .expr_loader
                    .loop_body_first(loop_shape.first, path_buf)
                    .map_or(loop_shape.first.0 + 1, |body_first| body_first.0);
                // A header written over several lines can be met again before
                // the body runs (`10, 11, 10` for `for k in range(\n n):`),
                // and a recorder can report the header line twice in a row.
                // Coming back from the header's own lines, it is still the
                // pass the first visit opened. Not so when steps of another
                // file came between (a body that is a macro's or template's
                // expansion): each such visit is a pass.
                let still_on_header = !self.foreign_steps_since_last_step
                    && prev_step_line.is_some_and(|prev| loop_shape.first.0 <= prev && prev < body_first);
                if let Some(idx) = existing_idx.filter(|_| !still_on_header) {
                    // From the body, or from outside the loop (an entry).
                    let from_body = prev_step_line
                        .is_some_and(|prev| body_first <= prev && prev <= flow_view_update.loops[idx].last.0);
                    let mut marks = self.loop_pass_marks.remove(&idx).unwrap_or_default();
                    flow_view_update.loops[idx].iteration.inc();
                    flow_view_update.loop_iteration_steps[idx].push(LoopIterationSteps::default());
                    flow_view_update.branches_taken[idx].push(BranchesTaken::default());
                    flow_view_update.loops[idx]
                        .rr_ticks_for_iterations
                        .push(RRTicks(step_id.0));
                    let opened = flow_view_update.loop_iteration_steps[idx].len() - 1;
                    if !from_body {
                        marks.entry_pass = opened;
                        marks.return_passes.clear();
                        marks.return_then_body = false;
                        marks.return_pending = false;
                        marks.exit_taken_out = false;
                    } else if !marks.header_comes_back {
                        marks.return_passes.push(opened);
                        marks.return_pending = true;
                    }
                    self.loop_pass_marks.insert(idx, marks);
                    info!("    add iteration");
                } else if existing_idx.is_some() {
                    info!("    header again before the body: same pass");
                } else {
                    // A loop is named by its POSITION in this update's `loops`,
                    // which is what a step's `loop`, `loop_iteration_steps` and
                    // `branches_taken` are indexed by, here and in the renderer.
                    // The shape's own id numbers the loops of the whole function
                    // as the parser met them. The two agree only while every loop
                    // before this one ran in this window, and the shape ids
                    // restart only at a function node. A Pascal program's main
                    // block is not one, so its loops continued the procedures'
                    // count (10..13 against five loops), and a loop in an untaken
                    // branch shifts every later id.
                    let position = flow_view_update.loops.len() as i64;
                    flow_view_update.loops.push(Loop {
                        base: LoopId(position),
                        base_iteration: Iteration(0),
                        internal: vec![],
                        first: loop_shape.first,
                        last: loop_shape.last,
                        registered_line: loop_shape.first,
                        iteration: Iteration(0),
                        step_counts: vec![StepCount(step_count)],
                        rr_ticks_for_iterations: vec![RRTicks(step_id.0)],
                    });
                    self.active_loops.push(loop_shape.first);
                    flow_view_update
                        .loop_iteration_steps
                        .push(vec![LoopIterationSteps::default()]);
                    flow_view_update.branches_taken.push(vec![BranchesTaken::default()]);
                    info!("    add an active loop");
                }
            }
        }

        if let Some(idx) = Self::innermost_loop_index(&flow_view_update.loops, line) {
            // A loop whose header the recorder does not step on again (PHP
            // 8.x `foreach` jumps from the end of its body straight back to
            // its first body line; a `do` loop tests at its end) has no other
            // mark of a new pass than a backward jump onto a line the pass
            // has already run, and without it the passes paint over each
            // other. A statement over several lines makes the same jump
            // (CPython reports a call over lines 5..7 as `5, 6, 7, 5`), so
            // the rule holds only until the recording shows that the header
            // marks every pass (`settle_header_returns`), which folds back
            // the passes the rule opened since the loop's entry; from there
            // on the header alone marks a pass.
            let is_header = flow_view_update.loops[idx].first.0 == line.0;
            let header_comes_back = self.loop_pass_marks.get(&idx).is_some_and(|m| m.header_comes_back);
            if !is_header && !header_comes_back && idx < flow_view_update.loop_iteration_steps.len() {
                let already_visited_in_iter = flow_view_update.loop_iteration_steps[idx]
                    .last()
                    .map(|st| st.table.contains_key(&(line.0 as usize)))
                    .unwrap_or(false);
                let prev_step_line = flow_view_update.steps.iter().rev().nth(1).map(|s| s.position.0);
                let jumped_back = prev_step_line.is_some_and(|prev| prev > line.0);
                if already_visited_in_iter && jumped_back {
                    flow_view_update.loops[idx].iteration.inc();
                    flow_view_update.loop_iteration_steps[idx].push(LoopIterationSteps::default());
                    flow_view_update.branches_taken[idx].push(BranchesTaken::default());
                    flow_view_update.loops[idx]
                        .rr_ticks_for_iterations
                        .push(RRTicks(step_id.0));
                    info!("    add iteration (body wrap-around)");
                }
            }
            let iter_num = flow_view_update.loops[idx].iteration.0;
            let loop_base = flow_view_update.loops[idx].base.clone();
            flow_view_update.steps.last_mut().unwrap().iteration = Iteration(iter_num);
            flow_view_update.steps.last_mut().unwrap().r#loop = loop_base.clone();
            if idx < flow_view_update.loop_iteration_steps.len() {
                flow_view_update.loops[idx].step_counts.push(StepCount(step_count));
                flow_view_update.loop_iteration_steps[idx]
                    .last_mut()
                    .unwrap()
                    .table
                    .insert(line.0 as usize, step_count as usize);
                flow_view_update.add_branches(
                    loop_base.0,
                    self.flow_preloader.expr_loader.load_branch_for_position(line, path_buf),
                );
                trace!("    add branch for position {:?} {:?}", path_buf.display(), line);
            }
        } else {
            flow_view_update.loop_iteration_steps[0][0]
                .table
                .insert(line.0 as usize, step_count as usize);
            flow_view_update.add_branches(
                0,
                self.flow_preloader.expr_loader.load_branch_for_position(line, path_buf),
            );
            trace!("    add branch for position {:?} {:?}", path_buf.display(), line);
        }
        // AFTER the loop bookkeeping above, because both halves of this need
        // the cell indices it has just settled: the verdicts being resolved are
        // written into the cells RECORDED WITH THEM, and a header registered
        // here is registered against the pass this step belongs to.
        self.resolve_pending_branches(&mut flow_view_update, line, path_buf);
        self.register_pending_branch(&flow_view_update, line, path_buf);
        // `debug!`, not `info!`: the table grows with the walk, so formatting
        // all of it on every step is quadratic, and the replay server logs
        // `info!` unconditionally.
        trace!("    branches taken {:?}", flow_view_update.branches_taken);
        flow_view_update
    }

    /// Decide every conditional awaiting its next step, now that `line` is it.
    ///
    /// Three outcomes, and the middle one is why this is not a one-liner:
    ///
    /// * `line` is inside the arm — the arm was entered. Nothing is written:
    ///   `load_branch_for_position` reports the `Taken` from the body line, and
    ///   two producers writing one fact is two chances to disagree about it.
    /// * `line` is the header again — a multi-step condition, or a loop header
    ///   that is also a conditional. Still pending; the test's outcome has not
    ///   been observed yet.
    /// * anything else — the test was evaluated and control went elsewhere.
    ///   `NotTaken`, in the cell of the pass that evaluated it, UNLESS that cell
    ///   already holds an observed `Taken` for the same header; see the guard
    ///   below for why an inference must lose to a sighting.
    ///
    /// A step in another FILE decides nothing and leaves the branch pending;
    /// see `PendingBranch::path`.
    fn resolve_pending_branches(&mut self, flow_view_update: &mut FlowViewUpdate, line: Position, path_buf: &PathBuf) {
        let mut still_pending: Vec<PendingBranch> = vec![];
        for pending in std::mem::take(&mut self.pending_branches) {
            if &pending.path != path_buf {
                still_pending.push(pending);
                continue;
            }
            if line.0 >= pending.first_line && line.0 <= pending.last_line {
                continue;
            }
            if line.0 == pending.header_line {
                still_pending.push(pending);
                continue;
            }
            // AN INFERENCE MAY NOT OVERWRITE AN OBSERVATION, and this guard is
            // what keeps the rule from ever painting red over an arm that ran.
            //
            // The verdict below is inferred from where the NEXT step landed.
            // A `Taken` already in the same cell was written by
            // `load_branch_for_position` from a step INSIDE the arm — a
            // sighting, not an inference. When the two disagree the sighting
            // wins, exactly as `flow_line_rule.branchStateAnywhere` decides it
            // on the rendering side.
            //
            // They disagree whenever the walk lands on the header line a SECOND
            // time after the arm has already run, which line-granularity replay
            // does: `MAX_NONPROGRESSING_STEPS` above exists because a native
            // trace can report several consecutive steps against one source
            // line. Measured on the step list `[3, 4, 3, 6]` over
            // `if a == 1 {` at line 3 with its body at line 4 — without this
            // guard the re-registered pending resolves against line 6 and
            // rewrites a correct `Taken` into `NotTaken`
            // (`tests/flow_branch_state_test.rs`, *a header line the walk
            // revisits after its arm ran keeps `Taken`*).
            //
            // The cost is one-directional and it is the safe direction: a
            // conditional evaluated twice within ONE cell, entered and then
            // declined, keeps the `Taken` and reports nothing about the second
            // evaluation. That under-informs; the alternative misinforms.
            if flow_view_update.branch_state_at(pending.cell, pending.header_line as usize) == Some(BranchState::Taken)
            {
                info!(
                    "    branch at {} was evaluated again and its arm ({}..{}) was not re-entered; \
                     keeping the observed Taken in branches_taken{:?}",
                    pending.header_line, pending.first_line, pending.last_line, pending.cell
                );
                continue;
            }
            info!(
                "    branch at {} was evaluated and its arm ({}..{}) was NOT entered; \
                 recording NotTaken in branches_taken{:?}",
                pending.header_line, pending.first_line, pending.last_line, pending.cell
            );
            flow_view_update.set_branch_state(pending.cell, pending.header_line as usize, BranchState::NotTaken);
        }
        self.pending_branches = still_pending;
    }

    /// If `line` carries a conditional's header, note that its test was just
    /// evaluated and that the next step decides the outcome.
    ///
    /// A header whose arm the grammar could not locate registers nothing, so a
    /// language with no `branches_body` node names produces no claim rather
    /// than a claim over a guessed span. A header already pending is not
    /// re-registered: a condition spanning several steps is one evaluation.
    fn register_pending_branch(&mut self, flow_view_update: &FlowViewUpdate, line: Position, path_buf: &PathBuf) {
        let Some(extent) = self.flow_preloader.expr_loader.branch_extent_at_header(line, path_buf) else {
            return;
        };
        if self
            .pending_branches
            .iter()
            .any(|p| p.header_line == line.0 && &p.path == path_buf)
        {
            return;
        }
        let loop_id = Self::innermost_loop_index(&flow_view_update.loops, line)
            .map(|idx| flow_view_update.loops[idx].base.0)
            .unwrap_or(0);
        self.pending_branches.push(PendingBranch {
            path: path_buf.clone(),
            header_line: line.0,
            first_line: extent.first_line as i64,
            last_line: extent.last_line as i64,
            cell: flow_view_update.branch_cell(loop_id),
        });
    }

    /// Record `(header_line, NotTaken)` in `branches_taken[loop][iter]` for a
    /// lone `if` inside a loop iteration whose body did not execute while
    /// surrounding lines of that iteration DID execute, even if the debugger
    /// never emitted a source step on the `if` header line itself.
    ///
    /// `register_pending_branch` only fires when a step lands on the `if`
    /// header line; recorders such as Noir routinely step directly across
    /// surrounding lines (`22 -> 26`) when skipping `if note.is_active { ... }`
    /// on lines `23..=25`, leaving `branches_taken[loop][iter]` silent.
    fn record_skipped_loop_lone_ifs(&self, flow_view_update: &mut FlowViewUpdate, path_buf: &PathBuf) {
        if flow_view_update.loops.len() <= 1 {
            return;
        }
        let branches = self.flow_preloader.expr_loader.locatable_branches(path_buf);
        if branches.is_empty() {
            return;
        }

        let loop_spans: Vec<(i64, i64)> = flow_view_update.loops.iter().map(|l| (l.first.0, l.last.0)).collect();

        for (loop_idx, &(loop_first_i64, loop_last_i64)) in loop_spans.iter().enumerate().skip(1) {
            if loop_idx >= flow_view_update.loop_iteration_steps.len()
                || loop_idx >= flow_view_update.branches_taken.len()
            {
                continue;
            }
            let Ok(loop_first) = usize::try_from(loop_first_i64) else {
                continue;
            };
            let Ok(loop_last) = usize::try_from(loop_last_i64) else {
                continue;
            };
            let loop_span = loop_last_i64 - loop_first_i64;

            // Branches whose innermost enclosing loop is `loop_idx`.
            let mut in_loop: Vec<(usize, crate::task::BranchExtent, bool)> = branches
                .iter()
                .copied()
                .filter(|&(header, extent, _)| {
                    if header <= loop_first || extent.last_line > loop_last {
                        return false;
                    }
                    let h_i64 = header as i64;
                    let last_i64 = extent.last_line as i64;
                    !loop_spans.iter().enumerate().skip(1).any(|(other_idx, &(of, ol))| {
                        other_idx != loop_idx && of < h_i64 && last_i64 <= ol && (ol - of) < loop_span
                    })
                })
                .collect();
            in_loop.sort_by_key(|&(header, _, _)| header);

            let iter_count = flow_view_update.loop_iteration_steps[loop_idx]
                .len()
                .min(flow_view_update.branches_taken[loop_idx].len());

            for &(header, extent, is_lone_if) in &in_loop {
                if !is_lone_if {
                    continue;
                }
                // Any enclosing branch within the same loop: if one exists,
                // this inner lone `if` was only evaluated on passes where the
                // enclosing arm actually ran.
                let enclosing_headers: Vec<usize> = in_loop
                    .iter()
                    .filter(|&&(other_header, other_ext, _)| {
                        other_header != header && other_ext.first_line <= header && header <= other_ext.last_line
                    })
                    .map(|&(other_header, _, _)| other_header)
                    .collect();

                let ever_has_step_after = flow_view_update.loop_iteration_steps[loop_idx]
                    .iter()
                    .take(iter_count)
                    .any(|it| it.table.keys().any(|&l| l > extent.last_line));
                let ever_taken_in_loop = flow_view_update.branches_taken[loop_idx]
                    .iter()
                    .take(iter_count)
                    .any(|bt| bt.table.get(&header) == Some(&BranchState::Taken));

                for iter_idx in 0..iter_count {
                    if flow_view_update.branches_taken[loop_idx][iter_idx]
                        .table
                        .contains_key(&header)
                    {
                        continue;
                    }
                    if !enclosing_headers.iter().all(|eh| {
                        flow_view_update.branches_taken[loop_idx][iter_idx].table.get(eh) == Some(&BranchState::Taken)
                    }) {
                        continue;
                    }
                    let iter_lines = &flow_view_update.loop_iteration_steps[loop_idx][iter_idx].table;
                    let body_ran = iter_lines
                        .keys()
                        .any(|&l| l >= extent.first_line && l <= extent.last_line);
                    if body_ran {
                        continue;
                    }
                    let has_before = iter_lines.keys().any(|&l| l < header);
                    let has_after = iter_lines.keys().any(|&l| l > extent.last_line);
                    let has_body_before = iter_lines.keys().any(|&l| l > loop_first && l < header);
                    if (has_before && has_after) || (!ever_has_step_after && has_body_before && ever_taken_in_loop) {
                        flow_view_update.set_branch_state((loop_idx, iter_idx), header, BranchState::NotTaken);
                    }
                }
            }
        }
    }

    fn to_flow_event(&self, event: &DbRecordEvent) -> FlowEvent {
        FlowEvent {
            kind: event.kind,
            text: event.content.clone(),
            rr_ticks: event.step_id.0,
            metadata: event.metadata.clone(),
        }
    }

    fn load_step_flow_events(&self, replay: &mut dyn ReplaySession, step_id: StepId) -> Vec<FlowEvent> {
        // load not only exactly this step, but for the whole step line "visit":
        // include events for next steps for this visit, because we don't process those steps in flow
        // otherwise, but we do something like a `next`
        let exact = false;
        let step_events = replay.load_step_events(step_id, exact);
        let flow_events = step_events.iter().map(|event| self.to_flow_event(event)).collect();
        // info!("flow events: {flow_events:?}");
        #[allow(clippy::let_and_return)] // useful to have the variable for debugging/logging
        flow_events
    }

    /// Load the value `value_name` has at the replay's CURRENT step, the way
    /// the flow shows a variable a line mentions. For Nim it also tries the
    /// compiler's disambiguated spellings (`_pN`, `_N`, mangled globals).
    /// One name's value for the flow: cut to the preview at the worker when
    /// the walk cuts at the source (`cut_at_the_source`), whole otherwise.
    fn load_one_flow_value(
        &self,
        replay: &mut dyn ReplaySession,
        name: &str,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        if self
            .flow_preloader
            .cancel
            .as_ref()
            .and_then(|c| c.superseded_by())
            .is_some()
        {
            return Err("superseded".into());
        }
        if self.cut_at_the_source {
            replay.load_value_limited(
                name,
                Some(LOAD_FLOW_VALUE_RR_DEPTH_LIMIT),
                Some(FLOW_VALUE_COUNT_BUDGET as usize),
                self.lang,
            )
        } else {
            replay.load_value(name, Some(LOAD_FLOW_VALUE_RR_DEPTH_LIMIT), self.lang)
        }
    }

    /// Keep what `ct/load-flow-value-elements` needs to serve the rest of
    /// `preview`, `name`'s value on step `key_step` (`after`: its value after
    /// that step's line), loaded at step `at_step`'s stop. A walk that cuts at
    /// the source keeps the stop's position, to load the value there whole on
    /// demand; otherwise it keeps the uncut value it loaded (`whole`).
    #[allow(clippy::too_many_arguments)]
    fn keep_the_rest(
        &mut self,
        replay: &mut dyn ReplaySession,
        held_back: &mut crate::value_budget::HeldBackValues,
        at_step: i64,
        key_step: i64,
        after: bool,
        name: &str,
        preview: &Value,
        whole: Option<&Value>,
        location: &Location,
    ) {
        if self.cut_at_the_source {
            if !value_budget::is_cut(preview) {
                return;
            }
            let stop = match &self.stop_position {
                Some((step, stop)) if *step == at_step => stop.clone(),
                _ => {
                    let stop = replay.load_stop_position().map(|position| {
                        let mut stop = location.clone();
                        stop.replay_position = position;
                        stop
                    });
                    self.stop_position = Some((at_step, stop.clone()));
                    stop
                }
            };
            // Without a position nothing is kept: what was loaded is the
            // preview, not the value, and the popup says it cannot load more.
            if let Some(stop) = stop {
                held_back.keep_position(key_step, after, name, &stop);
            }
            return;
        }
        if let Some(whole) = whole {
            held_back.keep(key_step, after, name, whole);
        }
    }

    fn load_flow_value(
        &mut self,
        replay: &mut dyn ReplaySession,
        value_name: &str,
        location: &Location,
    ) -> Result<ValueRecordWithType, Box<dyn Error>> {
        if self
            .flow_preloader
            .cancel
            .as_ref()
            .and_then(|c| c.superseded_by())
            .is_some()
        {
            return Err("superseded".into());
        }
        // Try loading the value with the original name first
        let value_result = self.load_one_flow_value(replay, value_name);

        if self
            .flow_preloader
            .cancel
            .as_ref()
            .and_then(|c| c.superseded_by())
            .is_some()
        {
            return Err("superseded".into());
        }

        // Check if we need to try alternate names (either error or "not found" value)
        let needs_alternate_names = self.lang == Lang::Nim
            && match &value_result {
                Err(_) => true,
                Ok(v) => v.is_not_found(),
            };

        // For Nim, try alternate naming strategies if the original name fails
        if needs_alternate_names {
            let mut found_value = None;
            let mut found_spelling: Option<String> = None;

            // The spelling this name was found under earlier in the walk.
            if let Some(spelling) = self.nim_spellings.get(value_name).cloned()
                && let Ok(value) = self.load_one_flow_value(replay, &spelling)
                && !value.is_not_found()
            {
                found_value = Some(value);
            }

            // Strategy 1: Try _pN suffixes for parameters (Nim 2.x uses _p0, _p1, etc.)
            for suffix in (0..=5).take_while(|_| found_value.is_none()) {
                let param_name = format!("{}_p{}", value_name, suffix);
                if let Ok(value) = self.load_one_flow_value(replay, &param_name)
                    && !value.is_not_found()
                {
                    info!(
                        "    found Nim param via suffixed name: {} -> {}",
                        value_name, param_name
                    );
                    found_value = Some(value);
                    found_spelling = Some(param_name);
                    break;
                }
            }

            // Strategy 2: Try _N suffixes for local variables (Nim 2.2+ uses _1.._5;
            // Nimony uses `<mangledBase>_0`..`_5`, e.g. `myQ_var_0`, `x_0`).
            if found_value.is_none() {
                for suffixed_name in nim_mangling::nimony_local_candidates(value_name, 5) {
                    if let Ok(value) = self.load_one_flow_value(replay, &suffixed_name)
                        && !value.is_not_found()
                    {
                        info!(
                            "    found Nim/Nimony local via suffixed name: {} -> {}",
                            value_name, suffixed_name
                        );
                        found_value = Some(value);
                        found_spelling = Some(suffixed_name);
                        break;
                    }
                }
            }

            if found_value.is_none() && nim_mangling::mangle_nimony_ident(value_name) != value_name {
                // Classic Nim 2.2+ preserves underscores in locals (`my_var_1`),
                // whereas Nimony mangled them to `myQ_var_0` above.
                for suffix in 1..=5 {
                    let suffixed_name = format!("{}_{}", value_name, suffix);
                    if let Ok(value) = self.load_one_flow_value(replay, &suffixed_name)
                        && !value.is_not_found()
                    {
                        info!(
                            "    found Nim local via suffixed name: {} -> {}",
                            value_name, suffixed_name
                        );
                        found_value = Some(value);
                        found_spelling = Some(suffixed_name);
                        break;
                    }
                }
            }

            // Strategy 3: Try mangled names across Nim 1.6 (ROT13), Nim 2.x (direct),
            // and Nimony (V3_Nimony) styles.
            if found_value.is_none() {
                let path = Path::new(&location.path);
                if let Some(mut iter) = nim_mangling::MangledNameDualIterator::new(value_name, path, 20) {
                    while let Some(mangled_name) = iter.next_candidate() {
                        if let Ok(value) = self.load_one_flow_value(replay, mangled_name)
                            && !value.is_not_found()
                        {
                            // Copy name only on success (to release borrow before calling iter methods)
                            let matched_name = mangled_name.to_string();
                            info!(
                                "    found Nim global via mangled name: {} -> {} (style: {:?})",
                                value_name,
                                matched_name,
                                iter.current_style()
                            );
                            // Record successful style for future lookups
                            iter.record_success();
                            found_value = Some(value);
                            found_spelling = Some(matched_name);
                            break;
                        }
                    }
                }
            }

            if let Some(spelling) = found_spelling {
                self.nim_spellings.insert(value_name.to_string(), spelling);
            }
            found_value.ok_or_else(|| -> Box<dyn Error> { "not found".into() })
        } else {
            value_result
        }
    }

    #[allow(clippy::unwrap_used)]
    fn log_expressions(
        &mut self,
        mut flow_view_update: FlowViewUpdate,
        line: Position,
        replay: &mut dyn ReplaySession,
        step_id: StepId,
        location: &Location,
    ) -> FlowViewUpdate {
        let mut expr_order: Vec<String> = vec![];
        let mut variable_map: HashMap<String, Value> = HashMap::default();
        // The uncut values behind the previews in `variable_map`.
        let mut whole_map: HashMap<String, Value> = HashMap::default();
        #[allow(clippy::unwrap_used)]
        let this_step = flow_view_update.steps.last().unwrap().step_count.0;

        // for value_record in &db.variables[step_id] {
        //     variable_map.insert(
        //         db.variable_names[value_record.variable_id].clone(),
        //         value_record.clone(),
        //     );
        // }

        // for (variable_id, place) in &db.variable_cells[step_id] {
        //     let value_record = db.load_value_for_place(*place, step_id);
        //     let full_value_record = FullValueRecord {
        //         variable_id: *variable_id,
        //         value: value_record,
        //     };
        //     let name = db.variable_name(*variable_id);
        //     variable_map.insert(name.clone(), full_value_record);
        // }

        if let Some(var_list) = self.flow_preloader.get_var_list(line, location) {
            info!("  log expressions: {:?}", var_list.clone());
            for value_name in &var_list {
                let final_value = self.load_flow_value(replay, value_name, location);

                if let Ok(value) = final_value {
                    // if variable_map.contains_key(value_name) {
                    let (ct_value, whole) = flow_ct_value(&value);
                    flow_view_update
                        .steps
                        .last_mut()
                        .unwrap()
                        .before_values
                        .insert(value_name.clone(), ct_value.clone());
                    self.keep_the_rest(
                        replay,
                        &mut flow_view_update.held_back,
                        this_step,
                        this_step,
                        false,
                        value_name,
                        &ct_value,
                        whole.as_ref(),
                        location,
                    );
                    if let Some(whole) = whole {
                        whole_map.insert(value_name.clone(), whole);
                    }
                    info!("    insert in variables_map {}", value_name);
                    variable_map.insert(value_name.clone(), ct_value);
                }
                expr_order.push(value_name.clone());
            }

            flow_view_update.steps.last_mut().unwrap().expr_order = expr_order.clone();
        } else {
            // Fallback: when tree-sitter has no grammar for this language (e.g. Cairo,
            // Circom, Leo, Tolk, MASM), load variable names directly from the trace data.
            // DB-based traces embed variable names at each step, so we can use load_locals()
            // instead of the static source analysis.
            trace!(
                " no tree-sitter var list for line {:?} at step {:?} — trying trace-embedded variables",
                line, step_id
            );
            if let Ok(locals) = replay.load_locals(CtLoadLocalsArguments {
                rr_ticks: 0,
                count_budget: 100,
                min_count_limit: 0,
                lang: self.lang,
                watch_expressions: vec![],
                depth_limit: -1, // NO_DEPTH_LIMIT
            }) {
                for local in &locals {
                    // Nim emits locals/parameters into DWARF under disambiguated
                    // names (`a_p0`, `sum_1`, …) rather than their source spelling.
                    // When the flow walker falls back to trace-embedded locals
                    // (e.g. it is stopped on inlined Nim runtime code such as
                    // `system.nim`, which has no tree-sitter var list), de-suffix
                    // those names back to the source identifier so the flow
                    // overlay surfaces `a`/`sum` instead of `a_p0`/`sum_1`. The
                    // helper returns `None` for compiler temporaries and for
                    // languages whose locals are not suffixed (C/C++/…), so this
                    // is a no-op everywhere except genuine Nim source variables.
                    let value_name = if self.lang == Lang::Nim {
                        // Drop Nim/Nimony compiler temporaries (`X60*`, `LENGC_ERR_*`,
                        // `LENGC_OVF_*`, `colontmp*`, `nimErr_`, …) so Flow pills stay clean,
                        // while demangling locals/params/globals and passing LLVM `was` names through.
                        let Some(recovered) = nim_mangling::recover_nim_local_name(&local.expression) else {
                            continue;
                        };
                        recovered
                    } else {
                        local.expression.clone()
                    };
                    let (ct_value, whole) = flow_ct_value(&local.value);
                    flow_view_update
                        .steps
                        .last_mut()
                        .unwrap()
                        .before_values
                        .insert(value_name.clone(), ct_value.clone());
                    if let Some(whole) = whole {
                        flow_view_update.held_back.keep(this_step, false, &value_name, &whole);
                        whole_map.insert(value_name.clone(), whole);
                    }
                    variable_map.insert(value_name.clone(), ct_value);
                    expr_order.push(value_name);
                }
                flow_view_update.steps.last_mut().unwrap().expr_order = expr_order.clone();
                trace!(
                    " loaded {} variables from trace data at step {:?}",
                    locals.len(),
                    step_id
                );
            }
        }

        // AFTER values of the previous line: every variable that line
        // mentions, read at THIS step — the first step at which the recording
        // holds what the previous line assigned. The flow walks with `next`, so
        // this step is in the same frame as the previous one (a step in another
        // frame ends the walk before it gets here).
        //
        // A name this line also mentions was just loaded here and is reused. A
        // name it does not mention is looked up on its own: filling after
        // values only from this line's names dropped every assignment whose
        // variable the next line happens not to use (`x = f()` followed by a
        // line without `x` never showed the value it assigned). A name with no
        // value here (out of scope, or not recorded) gets no after value rather
        // than a placeholder, except on a loop's header: what the check that
        // ended the loop left it as is read at the check's own last step, and
        // shown when it is not the value the line began with.
        //
        // Where the recorder writes a line's own result at the line's own step
        // (`STEP_HOLDS_ITS_LINES_RESULT`), this step's values are what THIS
        // line assigned, and the previous line would show the counter of a
        // round that has not begun. There a name gets an after value only when
        // it can be no other line's: the previous line assigns the name, its
        // own step holds no value for it, and this line's statement can give it
        // no new one.
        if self.last_step_id.0 >= 0 && flow_view_update.steps.len() >= 2 {
            let index = flow_view_update.steps.len() - 2;
            let previous_names = self.last_expr_order.clone();
            let previous_step = flow_view_update.steps[index].step_count.0;
            let own_lang = lang_from_context(Path::new(&location.path));
            let own_results = STEP_HOLDS_ITS_LINES_RESULT.contains(&own_lang);
            let source_of = |line: i64| -> Option<String> {
                self.flow_preloader
                    .expr_loader
                    .loaded_source_line(Path::new(&location.path), usize::try_from(line).ok()?)
                    .map(str::to_string)
            };
            let previous_line = flow_view_update.steps[index].position.0;
            let previous_first_step = StepId(flow_view_update.steps[index].rr_ticks.0);
            let on_loop_header = flow_view_update.loops.iter().skip(1).any(|l| {
                self.flow_preloader
                    .expr_loader
                    .loop_header_lines(l.first, &PathBuf::from(&location.path))
                    .is_some_and(|header| header.contains(&previous_line))
            });
            // Without the source text nothing can be told, and nothing is shown.
            let lines = own_results.then(|| {
                let above = if previous_line < line.0 { previous_line } else { 0 };
                (
                    source_of(previous_line).unwrap_or_default(),
                    statement_at(&source_of, line.0, above, own_lang),
                )
            });
            for variable in &previous_names {
                if let Some((previous_text, this_statement)) = &lines
                    && (flow_view_update.steps[index].before_values.contains_key(variable)
                        || !assigns(previous_text, variable)
                        || this_statement
                            .as_ref()
                            .is_none_or(|statement| may_assign(statement, variable, own_lang)))
                {
                    continue;
                }
                let value = match variable_map.get(variable) {
                    Some(value) => Some((value.clone(), whole_map.get(variable).cloned())),
                    None => match self.load_flow_value(replay, variable, location) {
                        Ok(value) if !value.is_not_found() => Some(flow_ct_value(&value)),
                        // The check that ended a loop raised the loop's own
                        // variable (`i++`), which no longer exists here.
                        _ if on_loop_header => replay
                            .load_value_where_the_line_ended(variable, previous_first_step)
                            .map(|value| flow_ct_value(&value))
                            .filter(|(value, _)| {
                                flow_view_update.steps[index].before_values.get(variable) != Some(value)
                            }),
                        _ => None,
                    },
                };
                if let Some((value, whole)) = value {
                    self.keep_the_rest(
                        replay,
                        &mut flow_view_update.held_back,
                        this_step,
                        previous_step,
                        true,
                        variable,
                        &value,
                        whole.as_ref(),
                        location,
                    );
                    flow_view_update.steps[index]
                        .after_values
                        .insert(variable.clone(), value);
                }
            }
        }

        self.last_step_id = step_id;
        self.last_expr_order = expr_order;
        flow_view_update
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_plain_assignment_is_told_from_other_lines() {
        for line in [
            "total = a + b;",
            "  let mut total: u64 = a == b;",
            "total += 1",
            "total <== a;",
            "total := a",
            "var total: int = f(a);",
        ] {
            assert!(assigns(line, "total"), "{line}");
        }
        for line in [
            "acc = acc + total;",
            "if total == a {",
            "while total <= a {",
            "total.x = a;",
            "(total, a) = f();",
            "for total in a {",
            "total => a",
            "a[total] = 1;",
        ] {
            assert!(!assigns(line, "total"), "{line}");
        }
    }

    #[test]
    fn a_statement_that_may_change_a_name_is_told_from_one_that_only_reads_it() {
        for (lang, statement) in [
            (Lang::Tolk, "total = a + b;"),
            (Lang::Tolk, "total += 1"),
            (Lang::Tolk, "total >>= 1;"),
            (Lang::Tolk, "var (a, total) = f();"),
            (Lang::Tolk, "add(mutate total, a);"),
            (Lang::Tolk, "total.storeUint(1, 8);"),
            (Lang::Circom, "total <== a;"),
            (Lang::Circom, "total <-- a >> 1;"),
            (Lang::Circom, "a ==> total;"),
            (Lang::Circom, "total++;"),
            (Lang::Circom, "--total;"),
            (Lang::Circom, "if (a == b) { total = 1; }"),
            (Lang::Cairo, "add(ref total, a);"),
            (Lang::Cairo, "total.append(3);"),
            (Lang::Cairo, "total.inner.append(3);"),
            (Lang::Cairo, "total[0].inner.append(3);"),
            (Lang::Cairo, "total\n    .append(3);"),
            (Lang::Cairo, "total.append (3);"),
            (Lang::Cairo, "total /* the list */ .append /* one */ (3);"),
            (Lang::Cairo, "total // the list\n    .append(3);"),
            (Lang::Cairo, "Option::Some(total) => 1,"),
            (Lang::Cairo, "for total in list {"),
            (Lang::Move, "total.push_back(3);"),
            (Lang::Move, "add(&mut total, a);"),
            (Lang::Move, "add(total, a);"),
            (Lang::Sway, "total.push(3);"),
            (Lang::Sway, "add(total, a);"),
            (Lang::Aiken, "let total <- f()"),
            (Lang::Elixir, "{a, total} = f()"),
            (Lang::Elixir, "with {:ok, total} <- f() do"),
            (Lang::Elixir, "{:ok, total} -> a"),
            (Lang::Erlang, "[total || total <- list]"),
            (Lang::Erlang, "<< <<total>> || <<total>> <= bin >>"),
        ] {
            assert!(may_assign(statement, "total", lang), "{lang:?}: {statement}");
        }
        for (lang, statement) in [
            (Lang::Tolk, "acc = acc + total;"),
            (Lang::Tolk, "var a: int = (total * 3) / b;"),
            (Lang::Tolk, "var a: int = f(total, b);"),
            (Lang::Circom, "acc <== total;"),
            (Lang::Circom, "acc <-- total >> 5;"),
            (Lang::Circom, "a = b * (total - 1);"),
            (Lang::Leo, "if total == a {"),
            (Lang::Leo, "while total <= a {"),
            (Lang::Cairo, "assert(total != a);"),
            (Lang::Cairo, "let a = totals.len();"),
            (Lang::Elixir, "rate = f(total)"),
            (Lang::Elixir, "x <- total"),
            (Lang::Move, "acc = acc + total;"),
            (Lang::Sway, "return total;"),
        ] {
            assert!(!may_assign(statement, "total", lang), "{lang:?}: {statement}");
        }
    }

    #[test]
    fn a_statement_is_read_over_all_its_lines() {
        let source = [
            "",
            "let a = f();",
            "a // the list",
            "",
            "    .push(3);",
            "g(",
            "    b,",
            "    &mut a,",
            ");",
            "let c =",
            "    a;",
            "done(a);",
        ];
        let source_of =
            |line: i64| -> Option<String> { source.get(usize::try_from(line).ok()?).map(|l| l.to_string()) };
        let at = |line: i64, after: i64| statement_at(&source_of, line, after, Lang::Move);
        assert_eq!(at(2, 1), Some(source[2..=4].join("\n")));
        assert_eq!(at(4, 1), Some(source[2..=4].join("\n")), "from its last line");
        assert_eq!(at(5, 4), Some(source[5..=8].join("\n")));
        assert_eq!(at(6, 4), Some(source[5..=8].join("\n")), "from an argument's line");
        assert_eq!(at(9, 8), Some(source[9..=10].join("\n")));
        assert_eq!(at(11, 10), Some("done(a);".to_string()), "the file's last line");
        assert_eq!(at(12, 11), None, "no such line");
        let commented = |line: i64| {
            (1..=2)
                .contains(&line)
                .then(|| ["a /* the", "list */ .push(3);"][line as usize - 1].to_string())
        };
        assert_eq!(
            statement_at(&commented, 1, 0, Lang::Move),
            None,
            "a comment over two lines"
        );
        assert_eq!(
            statement_at(&commented, 2, 0, Lang::Move),
            None,
            "a comment that began above"
        );
    }

    /// The statement that line `at` of `source` is part of, both counted from 1.
    fn statement_in(source: &str, at: i64, lang: Lang) -> Option<String> {
        let lines: Vec<&str> = source.lines().collect();
        let source_of = |line: i64| -> Option<String> {
            let index = usize::try_from(line - 1).ok()?;
            lines.get(index).map(|text| text.to_string())
        };
        statement_at(&source_of, at, 0, lang)
    }

    #[test]
    fn a_statement_goes_on_to_the_end_of_its_braces_and_strings() {
        for (lang, before, statement, below) in [
            (Lang::Elixir, "b = 1", "%{\n  a: v\n} = f()", "c = 2"),
            (Lang::Elixir, "b = 1", "%{\n  # the list\n  a: v\n} = f()", "c = 2"),
            (
                Lang::Elixir,
                "b = 1",
                "with {:ok, a} <- f(),\n     {:ok, v} <- g(a) do",
                "a",
            ),
            (Lang::Elixir, "b = 1", "g(\"#{b})\",\n  v)", "c = 2"),
            (Lang::Erlang, "f() ->", "#{a :=\n  V} = g(')'),", "c."),
            (Lang::Cairo, "b = 1;", "let P {\n    v,\n} = f();", "c = 2;"),
            (Lang::Cairo, "b = 1;", "if let P {\n    v,\n} = f() {", "c = 2;"),
            (Lang::Cairo, "b = 1;", "g(\")\",\n    ref v);", "c = 2;"),
            (Lang::Cairo, "b = 1;", "g(')',\n    ref v);", "c = 2;"),
            (Lang::Cairo, "b = 1;", "g(\"(\", v);", "c = 2;"),
            (Lang::Cairo, "b = 1;", "g(\"//\",\n    ref v);", "c = 2;"),
            (
                Lang::Cairo,
                "b = 1;",
                "let p = P {\n    a: g(ref v),\n    b: 1,\n};",
                "c = 2;",
            ),
            (Lang::Tolk, "b = 1;", "g({\n    a: v,\n}, mutate v);", "c = 2;"),
            (
                Lang::Move,
                "b = 1;",
                "let P {\n    a: Q {\n        v,\n    },\n} = f();",
                "c = 2;",
            ),
        ] {
            let source = format!("{before}\n{statement}\n{below}\n");
            for at in 2..2 + statement.lines().count() as i64 {
                let read = statement_in(&source, at, lang);
                assert_eq!(read.as_deref(), Some(statement), "{lang:?}, from line {at}");
            }
        }
    }

    /// The braces of a block hold statements of their own. Were they read as
    /// one, a line above the block would lose a right value to any line in it.
    #[test]
    fn a_statement_does_not_take_in_the_block_it_opens() {
        for (lang, header) in [
            (Lang::Move, "if (total < a) {"),
            (Lang::Move, "while (total < a) {"),
            (Lang::Move, "loop {"),
            (Lang::Sway, "if total < a {"),
            (Lang::Sway, "while total < a\n    && a < b {"),
            (Lang::Sway, "match total {"),
            (Lang::Cairo, "if total < a {"),
            (Lang::Cairo, "while total != a {"),
            (Lang::Cairo, "loop {"),
            (Lang::Cairo, "let b = if total < a {"),
            (Lang::Tolk, "if (total < a) {"),
            (Lang::Tolk, "while (total < a) {"),
            (Lang::Tolk, "if (\n    total < a\n) {"),
            (Lang::Tolk, "do {"),
            (Lang::Leo, "if total < a {"),
            (Lang::Leo, "for i: u8 in 0u8..4u8 {"),
            (Lang::Circom, "if (total < a) {"),
            (Lang::Circom, "while (total < a) {"),
            (Lang::Circom, "for (var i = 0; i < 4; i++) {"),
            (Lang::Aiken, "when total is {"),
        ] {
            let source = format!("b = 1;\n{header}\n    total = 1;\n    c = 2;\n}}\nd = 3;\n");
            let lines = header.lines().count() as i64;
            for at in 2..2 + lines {
                let read = statement_in(&source, at, lang);
                assert_eq!(read.as_deref(), Some(header), "{lang:?}, from line {at}");
                assert!(!may_assign(header, "total", lang) || (lang == Lang::Move && header.contains('(')));
            }
            for (at, own) in [(2, "    total = 1;"), (3, "    c = 2;"), (4, "}"), (5, "d = 3;")] {
                let read = statement_in(&source, at + lines, lang);
                assert_eq!(read.as_deref(), Some(own), "{lang:?}, {header}");
            }
        }
        let source = "if a {\n    b = 1;\n} else {\n    c = 2;\n}\n";
        assert_eq!(statement_in(source, 3, Lang::Leo).as_deref(), Some("} else {"));
        assert_eq!(statement_in(source, 4, Lang::Leo).as_deref(), Some("    c = 2;"));
    }

    #[test]
    fn a_statement_with_a_string_that_cannot_be_read_safely_is_none() {
        for (lang, statement) in [
            (Lang::Move, "g(b\")\", v);"),
            (Lang::Move, "g(x\"00\", v);"),
            (Lang::Move, "g('a', v);"),
            (Lang::Sway, "g(\"\\\")\", v);"),
            (Lang::Sway, "g(\"a"),
            (Lang::Tolk, "g(\"\"\"a\"\"\", v);"),
            (Lang::Tolk, "g(`)`, v);"),
            (Lang::Elixir, "g(~s(a), v)"),
            (Lang::Elixir, "g(~r/[)]/, v)"),
            (Lang::Elixir, "g(?), v)"),
            (Lang::Elixir, "g(\"#{h(\")\")}\", v)"),
            (Lang::Erlang, "g($\", V),"),
            (Lang::Erlang, "g($), V),"),
        ] {
            let source = format!("b = 1\n{statement}\nc = 2\n");
            assert_eq!(statement_in(&source, 2, lang), None, "{lang:?}: {statement}");
        }
        for (lang, statement) in [
            (Lang::Elixir, "b = valid?(v)"),
            (Lang::Elixir, "g(\"it's #{v}\")"),
            (Lang::Elixir, "g(v) # it's \"open"),
            (Lang::Erlang, "g(V), % it's $\" open"),
            (Lang::Move, "b = v; // it's \"open"),
            (Lang::Aiken, "g(@\"a)\", #\"00\")"),
        ] {
            let source = format!("b = 1\n{statement}\nc = b\"a\"\n");
            assert_eq!(
                statement_in(&source, 2, lang).as_deref(),
                Some(statement),
                "{lang:?}: {statement}"
            );
        }
    }

    /// A 10 x 9 x 9 integer array: the Pascal sudoku's `boards`.
    fn boards_record() -> ValueRecordWithType {
        let typ = |kind: TypeKind, name: &str| TypeRecord {
            kind,
            lang_type: name.to_string(),
            specific_info: TypeSpecificInfo::None,
        };
        let row = |b: i64, r: i64| ValueRecordWithType::Sequence {
            len: None,
            elements: (0..9)
                .map(|c| ValueRecordWithType::Int {
                    i: b * 100 + r * 10 + c,
                    typ: typ(TypeKind::Int, "Integer"),
                })
                .collect(),
            is_slice: false,
            typ: typ(TypeKind::Array, "TRow"),
        };
        let board = |b: i64| ValueRecordWithType::Sequence {
            len: None,
            elements: (0..9).map(|r| row(b, r)).collect(),
            is_slice: false,
            typ: typ(TypeKind::Array, "TBoard"),
        };
        ValueRecordWithType::Sequence {
            len: None,
            elements: (0..10).map(board).collect(),
            is_slice: false,
            typ: typ(TypeKind::Array, "array[0..9] of TBoard"),
        }
    }

    /// A flow sends a value on every step that mentions it, so a large array
    /// in a loop body must go out as a preview: its first elements, its full
    /// length, and a bounded payload, not the whole value on every pass.
    #[test]
    #[allow(clippy::expect_used)]
    fn a_large_array_in_the_flow_is_a_bounded_preview() {
        let record = boards_record();
        let whole = serde_json::to_string(&to_ct_value(&record)).expect("serialise").len();
        let (value, kept) = flow_ct_value(&record);
        let preview = serde_json::to_string(&value).expect("serialise").len();
        assert_eq!(
            kept,
            Some(to_ct_value(&record)),
            "the uncut value is kept beside the preview"
        );
        assert!(whole > 20_000, "the whole value is the large one: {whole} bytes");
        assert!(
            preview <= 6_144,
            "a flow value is capped: {preview} bytes (the whole value is {whole})"
        );
        // The first boards, rows and cells, each cut collection saying how
        // long it really is.
        assert_eq!((value.elements.len(), value.elements_total), (4, 10));
        let first_board = &value.elements[0];
        assert_eq!((first_board.elements.len(), first_board.elements_total), (1, 9));
        let row = &first_board.elements[0];
        assert_eq!((row.elements.len(), row.elements_total), (1, 9));
        assert_eq!(row.elements[0].i, "0", "the elements kept are the first ones");
        // 900 passes of a loop that mentions it, before and after: the old
        // flow sent `whole` bytes on each, now at most `preview`.
        assert!(2 * 900 * preview < 12_000_000, "900 passes stay under 12 MB");
    }
    use crate::task::{
        Breakpoint, CallLine, CtLoadLocalsArguments, Events, HistoryResultWithRecord, LoadHistoryArg, ProgramEvent,
        VariableWithRecord,
    };
    use crate::value::ValueRecordWithType;

    #[derive(Debug)]
    struct MockReplay {
        calls: Vec<String>,
        current_location: Location,
        call_entry_location: Location,
        current_step_id: StepId,
        /// When set, the replay worker this double stands in for has died:
        /// every seek fails and `worker_death` reports this text, as
        /// `RecreatorReplaySession::without_respawn_after_worker_death` does.
        death: Option<String>,
        /// When non-empty, the positions a forward `next` walks through, in
        /// order: `step(Next, true)` moves to the next one and
        /// `load_location` reports the current one (see `scripted`). Empty
        /// for the doubles that only seek.
        script: Vec<Location>,
        script_index: usize,
        /// How often the walk asked for the current step id, which on a
        /// replayed trace is a location query to the worker.
        step_id_reads: usize,
        /// A worker slower than the read timeout: a seek fails as a timed-out
        /// query does, unless the session waits on a busy worker
        /// (`set_waits_on_busy_motions`).
        slow_seeks: bool,
        /// A worker that never gets there: every seek fails, waited on or not.
        unreachable: bool,
        /// Whether the session currently waits on a busy worker.
        waits_on_busy: bool,
        /// The seeks made while the session waited on a busy worker.
        waited_seeks: Vec<String>,
        /// A `next` slower than the read timeout: it fails as a timed-out
        /// query does, unless the session waits on a busy worker.
        slow_steps: bool,
        /// Optional temporary breakpoint for `Action::Continue` in scripted tests.
        active_bp: Option<(String, i64)>,
    }

    impl MockReplay {
        fn new(current_location: Location, call_entry_location: Location) -> Self {
            Self {
                current_step_id: StepId(current_location.rr_ticks.0),
                current_location,
                call_entry_location,
                calls: vec![],
                death: None,
                script: vec![],
                script_index: 0,
                step_id_reads: 0,
                slow_seeks: false,
                unreachable: false,
                waits_on_busy: false,
                waited_seeks: vec![],
                slow_steps: false,
                active_bp: None,
            }
        }

        /// The error a seek gets from a worker that has not answered in time
        /// (`RecreatorReplaySession::dispatch_replay_query`), if this one does.
        fn seek_failure(&self, query: &str) -> Option<Box<dyn Error>> {
            if self.unreachable || (self.slow_seeks && !self.waits_on_busy) {
                return Some(
                    format!(
                        "dispatch_replay_query timed out (configured timeout Some(10s); elapsed 10.2s) \
                         waiting for worker flow[1] pid Some(4242) response to: {query}"
                    )
                    .into(),
                );
            }
            None
        }

        /// A replay that starts at `script[0]`, which is also the entry of
        /// the call, and walks the rest of `script` one `next` at a time. Its
        /// lines name no variable it knows and record no events.
        fn scripted(script: Vec<Location>) -> Self {
            let mut replay = Self::new(script[0].clone(), script[0].clone());
            replay.script = script;
            replay
        }
    }

    impl ReplaySession for MockReplay {
        fn load_location(&mut self, _expr_loader: &mut ExprLoader) -> Result<Location, Box<dyn Error>> {
            self.calls.push("load_location".to_string());
            if !self.script.is_empty() {
                return Ok(self.script[self.script_index].clone());
            }
            Ok(self.current_location.clone())
        }

        fn run_to_entry(&mut self) -> Result<(), Box<dyn Error>> {
            unimplemented!()
        }

        fn load_events(&mut self) -> Result<Events, Box<dyn Error>> {
            unimplemented!()
        }

        fn step(&mut self, action: Action, forward: bool) -> Result<bool, Box<dyn Error>> {
            assert!(
                !self.script.is_empty() && forward && matches!(action, Action::Next | Action::Continue),
                "only a scripted double walks, and only forward with `next`/`continue`: {action:?} forward={forward}"
            );
            if action == Action::Continue {
                self.calls.push("continue".to_string());
                if let Some((ref bp_path, bp_line)) = self.active_bp {
                    for idx in (self.script_index + 1)..self.script.len() {
                        if self.script[idx].path == *bp_path && self.script[idx].line == bp_line {
                            self.script_index = idx;
                            self.current_step_id = StepId(self.script[idx].rr_ticks.0);
                            return Ok(true);
                        }
                    }
                }
                return Ok(false);
            }
            self.calls.push("next".to_string());
            if self.slow_steps && !self.waits_on_busy {
                return Err(
                    "dispatch_replay_query timed out (configured timeout Some(10s); elapsed 10.1s) \
                            waiting for worker flow[1] pid Some(4242) response to: Step"
                        .into(),
                );
            }
            if self.script_index + 1 >= self.script.len() {
                return Err("the scripted walk has no further position".into());
            }
            self.script_index += 1;
            self.current_step_id = StepId(self.script[self.script_index].rr_ticks.0);
            Ok(true)
        }

        fn load_locals(&mut self, _arg: CtLoadLocalsArguments) -> Result<Vec<VariableWithRecord>, Box<dyn Error>> {
            assert!(!self.script.is_empty(), "only a scripted double's walk reads locals");
            Ok(vec![])
        }

        fn load_value(
            &mut self,
            expression: &str,
            _depth_limit: Option<usize>,
            _lang: Lang,
        ) -> Result<ValueRecordWithType, Box<dyn Error>> {
            // A scripted walk's lines name no variable it knows: the flow
            // shows no value for them, as for a name a replay cannot load.
            assert!(!self.script.is_empty(), "only a scripted double's walk loads values");
            Err(format!("the scripted walk knows no variable `{expression}`").into())
        }

        fn load_return_value(
            &mut self,
            _depth_limit: Option<usize>,
            _lang: Lang,
        ) -> Result<ValueRecordWithType, Box<dyn Error>> {
            unimplemented!()
        }

        fn load_step_events(&mut self, _step_id: StepId, _exact: bool) -> Vec<DbRecordEvent> {
            // As `RecreatorReplaySession` answers: a replayed trace records no
            // per-step events for the flow.
            assert!(!self.script.is_empty(), "only a scripted double's walk reads events");
            vec![]
        }

        fn load_callstack(&mut self) -> Result<Vec<CallLine>, Box<dyn Error>> {
            unimplemented!()
        }

        fn load_history(
            &mut self,
            _arg: &LoadHistoryArg,
        ) -> Result<(Vec<HistoryResultWithRecord>, i64), Box<dyn Error>> {
            unimplemented!()
        }

        fn add_breakpoint(
            &mut self,
            path: &str,
            line: i64,
            _column: Option<i64>,
            _condition: Option<String>,
        ) -> Result<Breakpoint, Box<dyn Error>> {
            self.active_bp = Some((path.to_string(), line));
            Ok(Breakpoint {
                id: 1,
                enabled: true,
                column: None,
                condition: None,
            })
        }

        fn delete_breakpoint(&mut self, _breakpoint: &Breakpoint) -> Result<bool, Box<dyn Error>> {
            self.active_bp = None;
            Ok(true)
        }

        fn delete_breakpoints(&mut self) -> Result<bool, Box<dyn Error>> {
            unimplemented!()
        }

        fn toggle_breakpoint(&mut self, _breakpoint: &Breakpoint) -> Result<Breakpoint, Box<dyn Error>> {
            unimplemented!()
        }

        fn enable_breakpoints(&mut self) -> Result<(), Box<dyn Error>> {
            unimplemented!()
        }

        fn disable_breakpoints(&mut self) -> Result<(), Box<dyn Error>> {
            unimplemented!()
        }

        fn jump_to(&mut self, step_id: StepId) -> Result<bool, Box<dyn Error>> {
            self.calls.push(format!("jump_to:{}", step_id.0));
            self.current_step_id = step_id;
            Ok(true)
        }

        fn jump_to_call(&mut self, location: &Location) -> Result<Location, Box<dyn Error>> {
            self.calls.push(format!("jump_to_call:{}", location.rr_ticks.0));
            if self.waits_on_busy {
                self.waited_seeks.push(format!("jump_to_call:{}", location.rr_ticks.0));
            }
            if let Some(death) = &self.death {
                return Err(death.clone().into());
            }
            if let Some(failure) = self.seek_failure("JumpToCall") {
                return Err(failure);
            }
            self.current_step_id = StepId(self.call_entry_location.rr_ticks.0);
            Ok(self.call_entry_location.clone())
        }

        fn event_jump(&mut self, _event: &ProgramEvent) -> Result<bool, Box<dyn Error>> {
            unimplemented!()
        }

        fn callstack_jump(&mut self, _depth: usize) -> Result<(), Box<dyn Error>> {
            unimplemented!()
        }

        fn location_jump(&mut self, location: &Location) -> Result<(), Box<dyn Error>> {
            self.calls.push(format!("location_jump:{}", location.rr_ticks.0));
            if self.waits_on_busy {
                self.waited_seeks.push(format!("location_jump:{}", location.rr_ticks.0));
            }
            if let Some(death) = &self.death {
                return Err(death.clone().into());
            }
            if let Some(failure) = self.seek_failure("LocationJump") {
                return Err(failure);
            }
            self.current_step_id = StepId(location.rr_ticks.0);
            Ok(())
        }

        fn tracepoint_jump(&mut self, _event: &ProgramEvent) -> Result<(), Box<dyn Error>> {
            unimplemented!()
        }

        fn evaluate_call_expression(
            &mut self,
            _call_expression: &str,
            _lang: Lang,
        ) -> Result<ValueRecordWithType, Box<dyn Error>> {
            unimplemented!()
        }

        fn current_step_id(&mut self) -> StepId {
            self.step_id_reads += 1;
            if !self.script.is_empty() {
                return StepId(self.script[self.script_index].rr_ticks.0);
            }
            self.current_step_id
        }

        fn worker_death(&self) -> Option<String> {
            self.death.clone()
        }

        fn set_waits_on_busy_motions(&mut self, on: bool) {
            self.waits_on_busy = on;
        }

        fn as_any_mut(&mut self) -> &mut dyn std::any::Any {
            self
        }
    }

    fn make_location(line: i64, rr_ticks: i64, event: i64) -> Location {
        Location {
            path: "example.py".to_string(),
            line,
            rr_ticks: RRTicks(rr_ticks),
            event,
            ..Location::default()
        }
    }

    /// STRICT — this test double must NOT claim it can answer
    /// value-change watchpoints.
    ///
    /// `ReplaySession::has_per_step_values` defaults to `false`, so a
    /// backend has to OPT IN to claiming it keeps a per-step variable
    /// value table.  `MaterializedReplaySession` is the only
    /// implementation in the tree that does; `MockReplay` here,
    /// `EmulatorReplaySession` and `RecreatorReplaySession` all inherit
    /// the refusal.
    ///
    /// The default points that way deliberately.  The watchpoint
    /// feature was broken for its whole life precisely because a test
    /// double — the daemon's mock DAP backend — answered
    /// `verified: true` for a command the real backend could not
    /// handle at all.  A capability that defaults to "yes" makes that
    /// mistake silent and free; one that defaults to "no" makes it a
    /// visible line of code someone has to write.
    ///
    /// If this test ever needs `MockReplay` to answer watchpoints, the
    /// honest fix is to implement `set_watchpoints` on it too, not to
    /// flip the flag.
    #[test]
    fn the_flow_test_double_does_not_claim_it_can_answer_watchpoints() {
        let mock = MockReplay::new(make_location(15, 42, 0), make_location(10, 17, 0));
        assert!(
            !mock.has_per_step_values(),
            "a test double that claims a capability the component it stands in for lacks is \
             how watchpoints stayed broken through every test in the tree"
        );
        assert!(!mock.knows_variable("anything"));
    }
    #[test]
    fn materialized_call_body_entry_guard_accepts_only_line_only_source_locations() {
        assert!(should_seek_materialized_call_body_from_line_only_location(
            &make_location(1, 0, 0)
        ));
        assert!(!should_seek_materialized_call_body_from_line_only_location(
            &make_location(-1, 42, 0)
        ));
        assert!(!should_seek_materialized_call_body_from_line_only_location(
            &make_location(-1, 0, 0)
        ));
        assert!(!should_seek_materialized_call_body_from_line_only_location(
            &make_location(0, 0, 0)
        ));
    }

    /// The flow window's file predicate, pinned in both directions.
    ///
    /// The end-to-end proof that this guard closes the frame-contamination
    /// defect is `tests/javascript_hcr_ctfs_integration.rs`
    /// (`assert_flow_window_is_index_js_only`), which drives a real recording
    /// through the real walk: the `index.js` window went from 169 steps —
    /// 76 of them `mymodule.js` lines, with `index.js:13` reported 24 times for
    /// a loop that runs 12 — to exactly the 93 the file's own control flow
    /// dictates.
    ///
    /// What is asserted HERE is the comparison rule itself, because it is the
    /// part with a wrong answer that would be invisible: too strict and real
    /// steps vanish from the window; too loose and two different files are
    /// merged, which is the defect this exists to prevent.
    #[test]
    fn a_flow_step_belongs_to_the_window_only_when_it_names_the_same_file() {
        // The normal case: the trace interns each path once, so the window's
        // path and the step's path are the same bytes.
        assert!(step_belongs_to_window_file("/tmp/p/index.js", "/tmp/p/index.js"));

        // Different files in the same directory are NEVER the same file. This
        // is the direction that must not be relaxed: `mymodule.js:13` landing
        // in the `index.js` window is precisely the defect.
        assert!(!step_belongs_to_window_file("/tmp/p/index.js", "/tmp/p/mymodule.js"));
        assert!(!step_belongs_to_window_file("/tmp/p/index.js", "/tmp/p/mymodule_v2.js"));

        // Same basename, different directory: also not the same file.
        assert!(!step_belongs_to_window_file("/tmp/a/index.js", "/tmp/b/index.js"));

        // The nim shape from the other side of the same defect: a stdlib file
        // whose line numbers exceed the user file's length.
        assert!(!step_belongs_to_window_file(
            "/home/u/proj/example.nim",
            "/nix/store/abc-nim/lib/system.nim"
        ));

        // Two spellings of ONE file compare equal, so a `./` in a recorded path
        // cannot empty a window.
        assert!(step_belongs_to_window_file("/tmp/p/index.js", "/tmp/p/./index.js"));
        assert!(step_belongs_to_window_file("./index.js", "index.js"));

        // `..` is deliberately not resolved (it is unsound across symlinks), so
        // a path carrying one only matches itself — the conservative direction.
        assert!(step_belongs_to_window_file(
            "/tmp/p/../p/index.js",
            "/tmp/p/../p/index.js"
        ));
        assert!(!step_belongs_to_window_file("/tmp/p/../p/index.js", "/tmp/p/index.js"));
    }

    #[test]
    fn materialized_call_flow_widens_to_enclosing_call_entry() {
        // Regression guard for the Omniscience loop controls (#562/#593/#595).
        //
        // `FlowMode::Call` must return the window of the ENCLOSING CALL, not the
        // window starting at the current statement — for materialized traces
        // exactly as for RR ones (see `rr_call_flow_starts_from_enclosing_call_entry_after_location_seek`,
        // which asserts the same call sequence for the RR branch).
        //
        // If this window instead started at the caller-supplied step, every
        // loop iteration before the cursor would fall outside it, and the
        // frontend's iteration counter/slider would silently re-base on each
        // move ("0 from 10" -> "0 from 8" -> "0 from 6").
        let flow_preloader = FlowPreloader::reading_host();
        let request_location = make_location(15, 42, 0);
        let current_location = request_location.clone();
        let call_entry_location = make_location(10, 17, 0);
        let mut replay = MockReplay::new(current_location, call_entry_location);
        let mut preloader = CallFlowPreloader::new(
            &flow_preloader,
            request_location,
            HashSet::new(),
            HashSet::new(),
            FlowMode::Call,
            TraceKind::Materialized,
        );

        let Ok((step_id, progressing, move_error)) = preloader.move_to_first_step(StepId(42), &mut replay) else {
            todo!()
        };

        // StepId(17) is `call_entry_location.rr_ticks`: the flow starts at the
        // enclosing call entry, not at the requested step 42.
        assert_eq!(step_id, StepId(17));
        assert!(progressing);
        assert!(!move_error);
        assert_eq!(replay.calls, vec!["jump_to:42", "load_location", "jump_to_call:42"]);
    }

    #[test]
    fn rr_call_flow_starts_from_enclosing_call_entry_after_location_seek() {
        let flow_preloader = FlowPreloader::reading_host();
        let request_location = make_location(21, 84, 7);
        let current_location = request_location.clone();
        let call_entry_location = make_location(19, 64, 7);
        let mut replay = MockReplay::new(current_location, call_entry_location);
        let mut preloader = CallFlowPreloader::new(
            &flow_preloader,
            request_location,
            HashSet::new(),
            HashSet::new(),
            FlowMode::Call,
            TraceKind::Recreator,
        );

        let Ok((step_id, progressing, move_error)) = preloader.move_to_first_step(StepId(84), &mut replay) else {
            todo!()
        };

        assert_eq!(step_id, StepId(64));
        assert!(progressing);
        assert!(!move_error);
        assert_eq!(
            replay.calls,
            vec!["location_jump:84", "load_location", "jump_to_call:84"]
        );
    }

    /// The guard's rule, in both directions: only a location without a source
    /// position is refused.
    #[test]
    fn replayed_call_flow_refusal_refuses_only_locations_without_a_source_position() {
        assert_eq!(replayed_call_flow_refusal(&make_location(21, 84, 7)), None);
        // A line-only location (no ticks, no event) still has a position.
        assert_eq!(replayed_call_flow_refusal(&make_location(5, 0, 0)), None);

        let mut end_of_trace = make_location(-1, 50140, 0);
        end_of_trace.path = "<unknown>".to_string();
        // line -1 has no source position.
        let refusal = replayed_call_flow_refusal(&end_of_trace);
        assert!(
            refusal
                .as_deref()
                .is_some_and(|r| r.contains("<unknown>:-1") && r.contains("no source position")),
            "the refusal must name the location and the reason: {refusal:?}"
        );
        assert!(replayed_call_flow_refusal(&make_location(0, 12, 3)).is_some());

        let mut no_path = make_location(12, 84, 7);
        no_path.path.clear();
        assert!(replayed_call_flow_refusal(&no_path).is_some());
    }

    /// A call flow at the end-of-trace location of an rr recording is refused
    /// before the worker is asked anything. Sending the worker there is what
    /// killed it: the seek's tick is past the last event, rr refuses it, and
    /// the native backend used to `stepi` LLDB into a crash regardless.
    #[test]
    fn a_replayed_call_flow_at_the_end_of_the_trace_is_refused_before_any_query() {
        let flow_preloader = FlowPreloader::reading_host();
        let mut end_of_trace = make_location(-1, 50140, 0);
        end_of_trace.path = "<unknown>".to_string();
        let mut replay = MockReplay::new(end_of_trace.clone(), make_location(19, 64, 7));
        let mut preloader = CallFlowPreloader::new(
            &flow_preloader,
            end_of_trace.clone(),
            HashSet::new(),
            HashSet::new(),
            FlowMode::Call,
            TraceKind::Recreator,
        );

        let update = preloader.load_flow(end_of_trace, &mut replay);

        assert!(update.error, "expected an error update, got {update:?}");
        assert!(
            update.error_message.contains("no source position"),
            "got: {}",
            update.error_message
        );
        assert!(update.view_updates.is_empty());
        assert!(
            replay.calls.is_empty(),
            "the worker must not be driven toward a location it cannot reach: {:?}",
            replay.calls
        );
    }

    /// A flow whose worker died is an error naming the worker, not the short
    /// "successful" flow the walk makes of its failed seeks.
    ///
    /// Here the death makes `location_jump` and its `jump_to_call` fallback
    /// fail, so the walk stops before its first step and, unchecked, returns an
    /// empty flow with `error: false` — the shape of "this call has no
    /// variables".
    #[test]
    fn a_flow_whose_worker_died_is_an_error_naming_the_worker() {
        let flow_preloader = FlowPreloader::reading_host();
        let request_location = make_location(21, 84, 7);
        let mut replay = MockReplay::new(request_location.clone(), make_location(19, 64, 7));
        let death = "the `flow` replay worker (index 1, pid 4242) died while answering LocationJump: \
                     it closed its connection without answering; the process ended with signal: 11 \
                     (SIGSEGV) (core dumped)";
        replay.death = Some(death.to_string());
        let mut preloader = CallFlowPreloader::new(
            &flow_preloader,
            request_location.clone(),
            HashSet::new(),
            HashSet::new(),
            FlowMode::Call,
            TraceKind::Recreator,
        );

        let update = preloader.load_flow(request_location, &mut replay);

        assert!(
            update.error,
            "a dead worker's flow must be an error update, got {update:?}"
        );
        assert!(
            update.error_message.contains(death),
            "the error must carry the death as reported: {}",
            update.error_message
        );
        assert!(update.view_updates.is_empty());
    }

    /// The positions of a call in `sudoku.pas`'s `main`, for the walks below:
    /// the stop at line 97 (rr ticks 481) is the call's entry, then two more
    /// lines, then a position in another call, which ends the walk.
    fn pascal_main_walk() -> Vec<Location> {
        let at = |line: i64, ticks: i64, key: &str| Location {
            path: "/src/sudoku.pas".to_string(),
            line,
            rr_ticks: RRTicks(ticks),
            key: key.to_string(),
            ..Location::default()
        };
        vec![at(97, 481, "0"), at(98, 482, "0"), at(99, 483, "0"), at(30, 490, "1")]
    }

    /// A call flow whose replay never reaches the stop is an error, not an
    /// empty window.
    ///
    /// Both seeks of the walk's first move fail here as timed-out queries do
    /// (no worker died, so `worker_death` has nothing to report). The walk
    /// used to break before its first step and deliver an empty window with
    /// `error: false`: the desktop took it as the stop's flow, drew nothing,
    /// and never asked again, so `main`'s flow in the Pascal sudoku solver
    /// never appeared.
    #[test]
    fn a_call_flow_that_cannot_reach_its_stop_is_an_error_not_an_empty_window() {
        let walk = pascal_main_walk();
        let request = walk[0].clone();
        let flow_preloader = FlowPreloader::reading_host();
        let mut replay = MockReplay::scripted(walk);
        replay.unreachable = true;
        let mut preloader = CallFlowPreloader::new(
            &flow_preloader,
            request.clone(),
            HashSet::new(),
            HashSet::new(),
            FlowMode::Call,
            TraceKind::Recreator,
        );

        let update = preloader.load_flow(request, &mut replay);

        assert!(
            update.error,
            "an unreachable stop must be an error update, got {update:?}"
        );
        assert!(
            update.error_message.contains("could not reach its first step")
                && update.error_message.contains("/src/sudoku.pas:97"),
            "the error must say where the walk could not get: {}",
            update.error_message
        );
        assert!(update.view_updates.is_empty(), "no window: {:?}", update.view_updates);
    }

    /// The seeks of the walk's first move wait for a worker that is slow
    /// but working, and the walk then draws the call.
    ///
    /// A side replay's worker starts fresh for each flow and replays from the
    /// start of the recording to the stop, which on a loaded host takes
    /// longer than the read timeout. Cut off at the timeout, both seeks
    /// failed and the flow came back empty. The walk's per-step queries keep
    /// the plain timeout.
    #[test]
    fn the_first_moves_seeks_wait_for_a_slow_worker() {
        let walk = pascal_main_walk();
        let request = walk[0].clone();
        let flow_preloader = FlowPreloader::reading_host();
        let mut replay = MockReplay::scripted(walk);
        replay.slow_seeks = true;
        let mut preloader = CallFlowPreloader::new(
            &flow_preloader,
            request.clone(),
            HashSet::new(),
            HashSet::new(),
            FlowMode::Call,
            TraceKind::Recreator,
        );

        let update = preloader.load_flow(request, &mut replay);

        assert!(!update.error, "the walk must succeed: {}", update.error_message);
        assert_eq!(
            replay.waited_seeks,
            vec!["location_jump:481", "jump_to_call:481"],
            "the seek to the stop and the widening to its call wait on the worker: {:?}",
            replay.calls
        );
        assert!(!replay.waits_on_busy, "the wait must end with the first move");
        assert_eq!(
            update.view_updates[0]
                .steps
                .iter()
                .map(|step| step.position.0)
                .collect::<Vec<_>>(),
            vec![97, 98, 99],
            "the walk draws the call's lines"
        );
    }

    /// A `next` that computes for longer than the read timeout (a step over
    /// a long call) is waited for, and the walk goes on past it.
    ///
    /// Cut off at the timeout, the walk of `main` in the Pascal sudoku solver
    /// ended at the step over `SolveSudoku` on every run, so its flow was
    /// always truncated. (That a stalled worker is still replaced at the
    /// timeout is `replay_worker_busy_query_test`'s.)
    #[test]
    fn a_walk_waits_for_a_long_step_and_goes_on_past_it() {
        let walk = pascal_main_walk();
        let request = walk[0].clone();
        let flow_preloader = FlowPreloader::reading_host();
        let mut replay = MockReplay::scripted(walk);
        replay.slow_steps = true;
        let mut preloader = CallFlowPreloader::new(
            &flow_preloader,
            request.clone(),
            HashSet::new(),
            HashSet::new(),
            FlowMode::Call,
            TraceKind::Recreator,
        );

        let update = preloader.load_flow(request, &mut replay);

        assert!(!update.error, "the walk must succeed: {}", update.error_message);
        assert_eq!(
            update.view_updates[0]
                .steps
                .iter()
                .map(|step| step.position.0)
                .collect::<Vec<_>>(),
            vec![97, 98, 99],
            "every line of the call is walked, past the slow steps: {:?}",
            replay.calls
        );
        assert!(!replay.waits_on_busy, "the wait must end with each step");
    }

    /// A replayed call flow reads each walked position from the worker once.
    ///
    /// Every read is a round trip to the debugger driving the recording. The
    /// walk used to read the location after each `next` and again at the top
    /// of the loop, and the step id twice more for the same position: on the
    /// flow of `print_board` in the Rust sudoku solver that was 1414 of 2930
    /// worker queries (codetracer-pm issue
    /// `2026-11-15-mcr-rust-sudoku-load-flow-takes-19-to-48-seconds`).
    #[test]
    fn a_replayed_call_flow_reads_each_walked_position_once() {
        let at = |line: i64, ticks: i64, key: &str| Location {
            path: "/src/main.rs".to_string(),
            line,
            rr_ticks: RRTicks(ticks),
            key: key.to_string(),
            ..Location::default()
        };
        // The call's entry, three more lines of it, then a position in
        // another call, which ends the walk.
        let script = vec![
            at(1, 10, "0"),
            at(2, 11, "0"),
            at(3, 12, "0"),
            at(4, 13, "0"),
            at(9, 14, "1"),
        ];
        let request = script[2].clone();
        let flow_preloader = FlowPreloader::reading_host();
        let mut replay = MockReplay::scripted(script);
        let mut preloader = CallFlowPreloader::new(
            &flow_preloader,
            request.clone(),
            HashSet::new(),
            HashSet::new(),
            FlowMode::Call,
            TraceKind::Recreator,
        );

        let update = preloader.load_flow(request, &mut replay);

        assert!(!update.error, "the walk must succeed: {}", update.error_message);
        let steps = &update.view_updates[0].steps;
        assert_eq!(
            steps.iter().map(|step| step.position.0).collect::<Vec<_>>(),
            vec![1, 2, 3, 4],
            "the walk renders the call's four lines and stops at the other call"
        );
        let location_reads = replay.calls.iter().filter(|call| *call == "load_location").count();
        let nexts = replay.calls.iter().filter(|call| *call == "next").count();
        assert_eq!(nexts, 4, "one `next` per step after the entry: {:?}", replay.calls);
        // One read to resolve the stop the seek landed on, then one per
        // position the walk reached: the entry and each `next`.
        assert_eq!(
            location_reads,
            1 + 1 + nexts,
            "each walked position is read once: {:?}",
            replay.calls
        );
        // On a replayed (rr) trace a step's id is the rr ticks of the
        // location just read, so the walk asks the replay for no step id at
        // all, and each step still carries its own position's ticks.
        assert_eq!(replay.step_id_reads, 0, "no step-id read on a replayed trace");
        assert_eq!(
            steps.iter().map(|step| step.rr_ticks.0).collect::<Vec<_>>(),
            vec![10, 11, 12, 13],
            "each step's id is its own position's rr ticks"
        );
    }

    /// Bug #6: Forward-only MCR flow workers start at the FIRST call to a
    /// function (`zigzagDecode` at tick 5554 in test 1) even when the debugger
    /// is stopped inside a LATER call (tick 5570 in test 2). The preloader
    /// must advance past calls whose max observed tick stays below the target
    /// stop's tick so inline Flow matches `VARIABLES` at the stop.
    #[test]
    fn forward_only_native_flow_advances_past_earlier_calls_to_target_ticks() {
        let at = |line: i64, ticks: i64, key: &str| Location {
            path: "/proj/src/codec_runtime.nim".to_string(),
            line,
            rr_ticks: RRTicks(ticks),
            key: key.to_string(),
            ..Location::default()
        };
        // Call #1 (tick 5554), return to caller, Call #2 (tick 5554), return to caller,
        // Call #3 (tick 5570 — the active stop!), return to caller.
        let script = vec![
            at(27, 5554, "6"),
            at(34, 5554, "6"),
            at(85, 5554, "5"), // caller between Call #1 and Call #2
            at(27, 5554, "6"),
            at(34, 5554, "6"),
            at(86, 5561, "5"), // caller between Call #2 and Call #3
            at(27, 5570, "6"),
            at(28, 5570, "6"),
            at(34, 5570, "6"),
            at(85, 5570, "5"), // caller after Call #3
        ];
        let request = at(34, 5570, "6");
        let flow_preloader = FlowPreloader::reading_host();
        let mut replay = MockReplay::scripted(script);
        let mut preloader = CallFlowPreloader::new(
            &flow_preloader,
            request.clone(),
            HashSet::new(),
            HashSet::new(),
            FlowMode::Call,
            TraceKind::Recreator,
        );

        let update = preloader.load_flow(request, &mut replay);

        assert!(!update.error, "the walk must succeed: {}", update.error_message);
        let steps = &update.view_updates[0].steps;
        assert_eq!(
            steps.iter().map(|step| step.position.0).collect::<Vec<_>>(),
            vec![27, 28, 34],
            "walked Call #3 (not Call #1 or #2): {:?}",
            replay.calls
        );
        assert_eq!(
            steps.iter().map(|step| step.rr_ticks.0).collect::<Vec<_>>(),
            vec![5570, 5570, 5570],
            "all rendered steps belong to the call at target tick 5570"
        );
    }

    /// A loop with a call over lines 4..6 in its body, for the walks below.
    const PASS_LOOP_SOURCE: &str = "def f(n):\n    t = 0\n    for i in range(n):\n        t = max(\n            t,\n            i)\n        t += 1\n    return t\n";

    /// Walk `lines` (a line of `f.py`, or `None` for a step in another file)
    /// as one call of `f`, and return the passes of its loop: per pass, the
    /// lines it holds.
    fn loop_passes_of_walk(lines: &[Option<i64>]) -> Vec<Vec<usize>> {
        loop_passes_of_walk_in(PASS_LOOP_SOURCE, 3, lines)
    }

    /// `loop_passes_of_walk` over `source`, for the loop whose header is at
    /// line `header`. Every step drawn in that loop must name a pass that
    /// holds its line, and the loop's pass counter its last pass.
    fn loop_passes_of_walk_in(source_text: &str, header: i64, lines: &[Option<i64>]) -> Vec<Vec<usize>> {
        loop_passes_of_walk_in_file("f.py", source_text, header, lines)
    }

    /// `loop_passes_of_walk_in` with the source saved as `file_name`, whose
    /// extension names its language.
    fn loop_passes_of_walk_in_file(
        file_name: &str,
        source_text: &str,
        header: i64,
        lines: &[Option<i64>],
    ) -> Vec<Vec<usize>> {
        loop_tables_of_walk_in_file(file_name, source_text, header, lines)
            .into_iter()
            .map(|table| table.into_keys().collect())
            .collect()
    }

    /// Each pass's table of the loop at line `header`: line, and the place in
    /// `lines` of the step the table names for it.
    fn loop_tables_of_walk_in_file(
        file_name: &str,
        source_text: &str,
        header: i64,
        lines: &[Option<i64>],
    ) -> Vec<std::collections::BTreeMap<usize, i64>> {
        loop_tables_and_steps_of_walk_in_file(file_name, source_text, header, lines).0
    }

    /// Per pass of the loop whose header is `header`, the walk steps that
    /// belong to it, in order.
    fn loop_steps_of_walk_in_file(
        file_name: &str,
        source_text: &str,
        header: i64,
        lines: &[Option<i64>],
    ) -> Vec<Vec<i64>> {
        loop_tables_and_steps_of_walk_in_file(file_name, source_text, header, lines).1
    }

    #[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::type_complexity)]
    fn loop_tables_and_steps_of_walk_in_file(
        file_name: &str,
        source_text: &str,
        header: i64,
        lines: &[Option<i64>],
    ) -> (Vec<std::collections::BTreeMap<usize, i64>>, Vec<Vec<i64>>) {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join(file_name);
        let other = dir.path().join("g.py");
        std::fs::write(&source, source_text).unwrap();
        std::fs::write(&other, "def g():\n    pass\n").unwrap();
        let at = |path: &Path, line: i64, ticks: i64, key: &str| Location {
            path: path.to_string_lossy().into_owned(),
            line,
            rr_ticks: RRTicks(ticks),
            key: key.to_string(),
            ..Location::default()
        };
        let mut walk: Vec<Location> = lines
            .iter()
            .enumerate()
            .map(|(i, line)| match line {
                Some(line) => at(&source, *line, 100 + i as i64, "0"),
                None => at(&other, 2, 100 + i as i64, "0"),
            })
            .collect();
        walk.push(at(&source, 1, 100 + lines.len() as i64, "1"));
        let request = walk[0].clone();
        let mut flow_preloader = FlowPreloader::reading_host();
        flow_preloader
            .expr_loader
            .load_file(&source)
            .expect("the source parses");
        let mut replay = MockReplay::scripted(walk);
        let mut preloader = CallFlowPreloader::new(
            &flow_preloader,
            request.clone(),
            HashSet::new(),
            HashSet::new(),
            FlowMode::Call,
            TraceKind::Recreator,
        );
        let update = preloader.load_flow(request, &mut replay);
        assert!(!update.error, "{}", update.error_message);
        let view = &update.view_updates[0];
        let idx = view
            .loops
            .iter()
            .position(|l| l.first.0 == header)
            .unwrap_or_else(|| panic!("the loop at line {header} is registered: {:?}", view.loops));
        assert_eq!(
            view.loop_iteration_steps[idx].len(),
            view.loops[idx].rr_ticks_for_iterations.len(),
            "one pass tick per pass"
        );
        assert_eq!(
            view.loop_iteration_steps[idx].len(),
            view.branches_taken[idx].len(),
            "one branch table per pass"
        );
        assert_eq!(
            view.loops[idx].iteration.0 as usize,
            view.loop_iteration_steps[idx].len() - 1,
            "the pass counter names the last pass"
        );
        // Every step, of any loop or of none, names a pass that holds its
        // line, except the check that ended a loop: it lies on that loop's
        // lines, belongs to the round of the loop around it or to none, and
        // is in no table.
        for step in &view.steps {
            let innermost = CallFlowPreloader::innermost_loop_index(&view.loops, step.position).unwrap_or(0);
            if view.loops[innermost].base != step.r#loop {
                assert!(
                    view.loop_iteration_steps
                        .iter()
                        .flatten()
                        .all(|pass| pass.table.get(&(step.position.0 as usize)) != Some(&(step.step_count.0 as usize))),
                    "the check that ended a loop, step {}, is in no table",
                    step.step_count.0
                );
                continue;
            }
            let k = view
                .loops
                .iter()
                .position(|l| l.base == step.r#loop)
                .unwrap_or_else(|| panic!("step {} names a loop the flow has", step.step_count.0));
            let pass = step.iteration.0 as usize;
            assert!(
                view.loop_iteration_steps[k]
                    .get(pass)
                    .is_some_and(|table| table.table.contains_key(&(step.position.0 as usize))),
                "step {} on line {} names pass {pass} of loop {k}, which does not hold its line: {:?}",
                step.step_count.0,
                step.position.0,
                view.loop_iteration_steps[k]
            );
        }
        let tables = view.loop_iteration_steps[idx]
            .iter()
            .map(|pass| {
                pass.table
                    .iter()
                    .map(|(&line, &step_count)| {
                        let step = view
                            .steps
                            .iter()
                            .find(|step| step.step_count.0 == step_count as i64)
                            .unwrap_or_else(|| panic!("the table names step {step_count}, which the flow has"));
                        (line, step.rr_ticks.0 - 100)
                    })
                    .collect()
            })
            .collect();
        let steps = (0..view.loop_iteration_steps[idx].len())
            .map(|pass| {
                view.steps
                    .iter()
                    .filter(|step| step.r#loop == view.loops[idx].base && step.iteration.0 == pass as i64)
                    .map(|step| step.rr_ticks.0 - 100)
                    .collect()
            })
            .collect();
        (tables, steps)
    }

    /// A header the recorder steps on at every pass marks the passes, and a
    /// call over several lines (`4, 5, 6, 4`, as CPython reports it) stays
    /// in its pass.
    #[test]
    fn a_statement_over_several_lines_stays_in_its_pass_when_the_header_marks_passes() {
        let pass = [Some(3), Some(4), Some(5), Some(6), Some(4), Some(7)];
        let walk: Vec<Option<i64>> = [&pass[..], &pass[..], &[Some(3), Some(8)][..]].concat();
        assert_eq!(
            loop_passes_of_walk(&walk),
            vec![vec![3, 4, 5, 6, 7], vec![3, 4, 5, 6, 7]],
            "two passes; the exit visit is no pass"
        );
    }

    /// A header the recorder steps on only on the way in and on the way out
    /// does not mark passes: the backward jump does, and the exit visit, the
    /// one time the walk comes back to the header from the body, must not
    /// fold the passes together.
    #[test]
    fn a_header_stepped_only_on_entry_and_exit_leaves_the_passes_apart() {
        let walk = [3, 4, 7, 4, 7, 4, 7, 3, 8].map(Some);
        assert_eq!(
            loop_passes_of_walk(&walk),
            vec![vec![3, 4, 7], vec![4, 7], vec![4, 7]],
            "three passes; the exit visit is no pass"
        );
    }

    /// A header met again after steps of another file (a body that is a
    /// macro's or template's expansion) opens a pass at each visit; a header
    /// reported twice in a row with nothing between is one visit.
    #[test]
    fn a_header_met_again_after_another_files_steps_is_a_new_pass() {
        let walk = [Some(3), None, Some(3), None, Some(3), Some(8)];
        // Each visit after another file's steps enters the loop again, so the
        // last one is not folded into the round before: the body ran in the
        // other file, and this file has no body line to show.
        assert_eq!(
            loop_passes_of_walk(&walk),
            vec![vec![3], vec![3], vec![3]],
            "every visit after another file's steps is its own pass"
        );
        let walk = [3, 3, 4, 7, 3, 3, 4, 7, 3, 8].map(Some);
        assert_eq!(
            loop_passes_of_walk(&walk),
            vec![vec![3, 4, 7], vec![3, 4, 7]],
            "a doubled header is one visit"
        );
    }

    /// A loop that is the first statement of an enclosing loop's body, under
    /// a recorder that steps on a header only on the way in: the enclosing
    /// loop's next pass begins on the inner header, which looks like a visit
    /// from the inner body. The walk never leaves the inner loop right after
    /// one, so nothing marks the header as marking passes, and the inner
    /// loop's real passes (opened by the backward jump) stay apart.
    #[test]
    fn an_enclosing_loops_next_pass_on_an_inner_header_leaves_the_inner_passes_apart() {
        let source = "def f(n):\n    t = 0\n    for i in range(n):\n        for j in range(n):\n            t = max(\n                t,\n                j)\n            t += 1\n    return t\n";
        let inner_pass = [5, 6, 7, 8];
        let mut walk = vec![3, 4];
        for outer in 0..3 {
            if outer > 0 {
                walk.push(4);
            }
            walk.extend(inner_pass);
            walk.extend(inner_pass);
        }
        walk.push(9);
        let walk: Vec<Option<i64>> = walk.into_iter().map(Some).collect();
        let passes = loop_passes_of_walk_in(source, 4, &walk);
        assert_eq!(
            passes,
            vec![
                vec![4, 5, 6, 7, 8],
                vec![5, 6, 7, 8],
                vec![4, 5, 6, 7, 8],
                vec![5, 6, 7, 8],
                vec![4, 5, 6, 7, 8],
                vec![5, 6, 7, 8],
            ],
            "two inner passes for each of three outer passes"
        );
    }

    /// A loop that is its call's last statement: the walk leaves the call
    /// right after the header's exit visit, which is as good as a line after
    /// the loop.
    #[test]
    fn a_loop_that_ends_its_call_still_keeps_a_statement_in_its_pass() {
        let pass = [Some(3), Some(4), Some(5), Some(6), Some(4), Some(7)];
        let walk: Vec<Option<i64>> = [&pass[..], &pass[..], &[Some(3)][..]].concat();
        assert_eq!(
            loop_passes_of_walk(&walk),
            vec![vec![3, 4, 5, 6, 7], vec![3, 4, 5, 6, 7]],
            "two passes; the exit visit is no pass"
        );
    }

    /// An inner loop under a recorder that steps on every header at every
    /// pass: its exit visit is followed by the enclosing loop's header, and
    /// a call over several lines stays in its pass in both entries.
    #[test]
    fn an_inner_loop_keeps_a_statement_in_its_pass_when_its_header_marks_passes() {
        let source = "def f(n):\n    t = 0\n    for i in range(n):\n        for j in range(n):\n            t = max(\n                t,\n                j)\n            t += 1\n    return t\n";
        let inner_pass = [5, 6, 7, 5, 8];
        let mut walk = vec![3];
        for _outer in 0..2 {
            walk.push(4);
            walk.extend(inner_pass);
            walk.push(4);
            walk.extend(inner_pass);
            walk.extend([4, 3]);
        }
        walk.push(9);
        let walk: Vec<Option<i64>> = walk.into_iter().map(Some).collect();
        assert_eq!(
            loop_passes_of_walk_in(source, 4, &walk),
            vec![
                vec![4, 5, 6, 7, 8],
                vec![4, 5, 6, 7, 8],
                vec![4, 5, 6, 7, 8],
                vec![4, 5, 6, 7, 8],
            ],
            "per entry: two passes; the exit visits are no passes"
        );
    }

    /// The check that ends a loop is no round of it, and a loop that ran zero
    /// rounds keeps its one pass.
    #[test]
    fn the_check_that_ends_a_loop_is_no_round() {
        let source = "def f(n):\n    t = 0\n    while t < n:\n        t += 1\n    return t\n";
        assert_eq!(
            loop_passes_of_walk_in(source, 3, &[3, 4, 3, 4, 3, 5].map(Some)),
            vec![vec![3, 4], vec![3, 4]],
            "two rounds; the last check is no round"
        );
        assert_eq!(
            loop_passes_of_walk_in(source, 3, &[3, 5].map(Some)),
            vec![vec![3]],
            "zero rounds: the one check stays a pass"
        );
    }

    /// The round's table keeps the check it began with: stopped there, the
    /// header shows that check, not the later one that ended the loop.
    #[test]
    fn the_last_round_keeps_its_own_check_in_its_table() {
        let source = "def f(n):\n    t = 0\n    while t < n:\n        t += 1\n    return t\n";
        let tables = loop_tables_of_walk_in_file("f.py", source, 3, &[3, 4, 3, 4, 3, 5].map(Some));
        assert_eq!(tables.len(), 2, "two rounds");
        assert_eq!(
            tables[1].get(&3),
            Some(&2),
            "line 3 in the last round: its own check, walk step 2, not 4"
        );
        assert_eq!(tables[1].get(&4), Some(&3));
        let source = "def f(n):\n    t = 0\n    while (t < 9 and\n           t < n):\n        t += 1\n    return t\n";
        let tables = loop_tables_of_walk_in_file("f.py", source, 3, &[3, 4, 5, 3, 4, 5, 3, 4, 6].map(Some));
        assert_eq!(tables.len(), 2, "two rounds, over a header of two lines");
        assert_eq!(tables[1].get(&3), Some(&3));
        assert_eq!(tables[1].get(&4), Some(&4), "the second header line too");
    }

    /// A header line only the check that ended the loop reached (`or`
    /// short-circuits in every round): that check is no round either, so the
    /// loop counts the rounds that ran and no round holds that line.
    #[test]
    fn a_header_line_only_the_exit_check_reached_stays_out_of_the_round() {
        let source = "def f(n):\n    t = 0\n    while (t < n or\n           t < 0):\n        t += 1\n    return t\n";
        assert_eq!(
            loop_passes_of_walk_in(source, 3, &[3, 5, 3, 5, 3, 4, 6].map(Some)),
            vec![vec![3, 5], vec![3, 5]],
            "two rounds; line 4, which only the check that ended the loop ran, in neither table"
        );
    }

    /// An inner loop entered again in the next pass of its enclosing loop:
    /// the check that ends each entry is no round of it, and an entry that
    /// runs zero rounds never joins an earlier entry's round.
    #[test]
    fn an_entry_that_runs_zero_rounds_keeps_its_own_pass() {
        let source = "def f(a):\n    for i in a:\n        for j in range(i):\n            t = j\n    return 0\n";
        assert_eq!(
            loop_passes_of_walk_in(source, 3, &[2, 3, 4, 3, 4, 3, 2, 3, 2, 5].map(Some)),
            vec![vec![3, 4], vec![3, 4], vec![3]],
            "the first entry's two rounds, then the second entry's zero"
        );
    }

    /// The check that ends an inner loop belongs to the round of the loop
    /// around it in which it ran, not to the outer loop's last round.
    #[test]
    fn an_inner_loops_ending_check_is_in_the_outer_round_it_ran_in() {
        let source = "def f(a):\n    for i in a:\n        for j in range(i):\n            t = j\n    return 0\n";
        let walk = [2, 3, 4, 3, 4, 3, 2, 3, 4, 3, 2, 5].map(Some);
        assert_eq!(
            loop_passes_of_walk_in(source, 3, &walk),
            vec![vec![3, 4], vec![3, 4], vec![3, 4]],
            "the inner loop: two rounds, then one"
        );
        let outer = loop_steps_of_walk_in_file("f.py", source, 2, &walk);
        assert_eq!(outer.len(), 2, "two outer rounds");
        assert!(
            outer[0].contains(&5),
            "the first entry's ending check, in the first outer round: {outer:?}"
        );
        assert!(
            outer[1].contains(&9),
            "the second entry's ending check, in the second outer round: {outer:?}"
        );
        let tables = loop_tables_of_walk_in_file("f.py", source, 2, &walk);
        assert!(
            tables.iter().all(|table| !table.contains_key(&3)),
            "no outer round's table holds the inner loop's line: {tables:?}"
        );
    }

    /// A Ruby loop is registered at its first statement and has no header:
    /// a round that ran only that statement (`next if`) is a round, not the
    /// check that ended the loop.
    #[test]
    fn a_ruby_round_that_ran_only_its_first_statement_stays_a_round() {
        let source = "def f(n)\n  t = 0\n  n.times do |i|\n    next if i.even?\n    t = i\n  end\n  t\nend\n";
        assert_eq!(
            loop_passes_of_walk_in_file("f.rb", source, 4, &[3, 4, 5, 4, 5, 4, 7].map(Some)),
            vec![vec![4, 5], vec![4, 5], vec![4]],
            "three rounds; the last ran only its first statement"
        );
    }
}
