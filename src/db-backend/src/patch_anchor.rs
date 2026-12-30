//! Patch-anchored source locations for external tracepoints and correlation markers.
//!
//! Canonical specs:
//! - `codetracer-specs/spec/GUI/Debugging-Features/Breakpoints-And-Tracepoints.md`
//!   (§"Patch-Anchored External Tracepoints (`.codetracer/tracepoints.patch`)")
//! - `codetracer-specs/spec/GUI/Debugging-Features/Correlation-Markers.md`
//!   (§2.3, §2.3a)
//!
//! # Overview
//!
//! External `.codetracer/tracepoints.patch` and `.codetracer/correlation-markers.patch`
//! files store instrumentation as standard unified-diff hunks (`--- a/<path>`,
//! `+++ b/<path>`, `@@ -old,n +new,m @@`) applied **purely in-memory** against
//! recorded source files. Nothing on disk or inside `meta_dat/sources/` is ever
//! modified.
//!
//! Each hunk (or TOML context-anchor entry) resolves through a deterministic
//! four-stage cascade:
//!
//! 1. **Exact full context match** (`before` + `anchor` + `after`), disambiguated
//!    by strictly closest `line_hint` (or `Ambiguous` when equidistant / no hint).
//! 2. **Whitespace-normalized context match**, collapsing indentation and internal
//!    whitespace runs.
//! 3. **Fuzzy context match**, matching the `anchor` line together with a strict
//!    majority of surrounding context lines above a similarity threshold
//!    (`score >= 0.60`), tie-broken by closest `line_hint`.
//! 4. **Explicit drift refusal (`Unmatched`)** — resolution **never** silently
//!    falls back to a stale raw line number.

use serde::{Deserialize, Serialize};

/// Minimum overall similarity score required for Stage 3 (fuzzy) anchoring.
pub const FUZZY_SCORE_THRESHOLD: f64 = 0.60;

/// Minimum similarity required for a non-empty `anchor` line itself in Stage 3.
const FUZZY_ANCHOR_LINE_THRESHOLD: f64 = 0.75;

/// Minimum similarity for a single context line to count as "matched" in Stage 3.
const FUZZY_CONTEXT_LINE_THRESHOLD: f64 = 0.80;

/// Maximum extra line slack allowed when matching surrounding context lines in
/// Stage 3 (handles 1-2 lines inserted or removed right next to the anchor).
const FUZZY_CONTEXT_SLACK: usize = 2;

/// Maximum context lines retained on each side when building a [`ContextAnchor`]
/// from a unified-diff hunk so anchors remain focused and resilient.
const MAX_HUNK_CONTEXT_LINES: usize = 5;

/// Context-based anchor describing where an external tracepoint or correlation
/// marker attaches inside a source file.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ContextAnchor {
    /// Preceding source lines (top to bottom) immediately before the anchor.
    #[serde(default)]
    pub before: Vec<String>,
    /// Optional target statement line itself. When `Some`, resolution attaches
    /// directly to this line; when `None`, resolution attaches to the first
    /// line of `after` (or the last line of `before` when `after` is empty).
    #[serde(default)]
    pub anchor: Option<String>,
    /// Following source lines (top to bottom) immediately after the anchor.
    #[serde(default)]
    pub after: Vec<String>,
    /// Optional enclosing function hint (from `@@ ... @@ <fn>` or TOML `function`).
    #[serde(default)]
    pub function_hint: Option<String>,
    /// Optional 1-based line hint from when the overlay was authored. Used only
    /// to disambiguate duplicate windows and compute `Shifted` deltas — never
    /// as a silent fallback when context no longer matches.
    #[serde(default)]
    pub line_hint: Option<usize>,
}

impl ContextAnchor {
    /// Returns `true` when at least one `before`, `anchor`, or `after` line is set.
    pub fn has_context(&self) -> bool {
        !self.before.is_empty() || self.anchor.is_some() || !self.after.is_empty()
    }
}

/// Result of resolving a [`ContextAnchor`] against a target file's source lines.
#[derive(Debug, Clone, PartialEq)]
pub enum AnchorResolution {
    /// Unique exact (or whitespace-normalized) match at the expected line.
    Exact { line: usize },
    /// Unique exact (or whitespace-normalized) match that shifted from
    /// `original_line` to `resolved_line` (`delta = resolved_line - original_line`).
    Shifted {
        original_line: usize,
        resolved_line: usize,
        delta: isize,
    },
    /// Resolved via fuzzy context matching with normalized score in `0.0..=1.0`.
    Fuzzy {
        original_line: usize,
        resolved_line: usize,
        score: f64,
    },
    /// Multiple candidate lines tied equally; cannot safely attach.
    Ambiguous { candidates: Vec<usize> },
    /// Code was deleted or refactored past threshold; refuses stale-line fallback.
    Unmatched { reason: String },
}

impl AnchorResolution {
    /// Returns the resolved 1-based line number for successful resolutions
    /// (`Exact`, `Shifted`, `Fuzzy`), or `None` for drift (`Ambiguous`, `Unmatched`).
    pub fn resolved_line(&self) -> Option<usize> {
        match self {
            Self::Exact { line } => Some(*line),
            Self::Shifted { resolved_line, .. } => Some(*resolved_line),
            Self::Fuzzy { resolved_line, .. } => Some(*resolved_line),
            Self::Ambiguous { .. } | Self::Unmatched { .. } => None,
        }
    }

    /// Returns `true` when resolution attached to a concrete line.
    pub fn is_resolved(&self) -> bool {
        self.resolved_line().is_some()
    }
}

/// One parsed insertion group from a unified-diff `.patch` file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PatchHunk {
    /// Target file path with leading `a/` or `b/` stripped.
    pub path: String,
    /// Context anchor built from the hunk's surrounding ` ` lines and header.
    pub anchor: ContextAnchor,
    /// Lines inserted by `+` in this hunk group (leading `+` stripped).
    pub added_lines: Vec<String>,
    /// 1-based line number in the patch document where this hunk started.
    pub patch_line: usize,
}

/// Error returned when a unified-diff `.patch` document is syntactically invalid.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PatchParseError {
    MalformedHunkHeader { line: usize, content: String },
    HunkBeforeFileHeader { line: usize },
}

impl PatchParseError {
    pub fn line(&self) -> usize {
        match self {
            Self::MalformedHunkHeader { line, .. } | Self::HunkBeforeFileHeader { line } => *line,
        }
    }
}

impl std::fmt::Display for PatchParseError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::MalformedHunkHeader { line, content } => {
                write!(f, "patch line {line}: malformed unified-diff hunk header `{content}`")
            }
            Self::HunkBeforeFileHeader { line } => {
                write!(
                    f,
                    "patch line {line}: hunk header appeared before `---`/`+++` file header"
                )
            }
        }
    }
}

impl std::error::Error for PatchParseError {}

// ---------------------------------------------------------------------------
// Unified-diff parser
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
enum RawHunkLine {
    /// Unchanged context line (` `) with its 1-based line number in the old file.
    Context { old_line: usize, text: String },
    /// Deleted old-file line (`-`) with its 1-based line number in the old file.
    Deleted { old_line: usize, text: String },
    /// Inserted line (`+`) positioned immediately before `old_line` in the old file.
    Added { old_line: usize, text: String },
}

#[derive(Debug)]
struct ActiveHunk {
    path: String,
    patch_line: usize,
    function_hint: Option<String>,
    old_cursor: usize,
    old_remaining: usize,
    new_remaining: usize,
    lines: Vec<RawHunkLine>,
}

/// Parse a unified-diff `.patch` string into in-memory [`PatchHunk`] entries.
///
/// Handles standard `git diff` and `diff -u` output across multiple files and
/// multiple insertion blocks inside a single hunk. Purely in-memory: performs
/// no filesystem I/O.
pub fn parse_unified_diff(patch_text: &str) -> Result<Vec<PatchHunk>, PatchParseError> {
    let mut out: Vec<PatchHunk> = Vec::new();
    let mut old_path: Option<String> = None;
    let mut new_path: Option<String> = None;
    let mut active: Option<ActiveHunk> = None;

    for (idx, raw_line) in patch_text.lines().enumerate() {
        let patch_line = idx + 1;
        // Normalize CRLF endings cleanly.
        let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);

        // If we are inside an active hunk that still expects lines according
        // to its `@@ -old,old_count +new,new_count @@` header, consume body
        // lines before interpreting `---`/`+++` as new file headers.
        if let Some(hunk) = active.as_mut() {
            let expecting_body = hunk.old_remaining > 0 || hunk.new_remaining > 0;
            let starts_new_section = line.starts_with("diff --git ") || line.starts_with("@@ ");
            if !starts_new_section && expecting_body {
                if line.starts_with('\\') {
                    // `\ No newline at end of file` — metadata marker, no line consumed.
                    continue;
                }
                if let Some(rest) = line.strip_prefix(' ') {
                    let old_line = hunk.old_cursor;
                    hunk.old_cursor += 1;
                    hunk.old_remaining = hunk.old_remaining.saturating_sub(1);
                    hunk.new_remaining = hunk.new_remaining.saturating_sub(1);
                    hunk.lines.push(RawHunkLine::Context {
                        old_line,
                        text: rest.to_string(),
                    });
                    continue;
                }
                if let Some(rest) = line.strip_prefix('+') {
                    let old_line = hunk.old_cursor;
                    hunk.new_remaining = hunk.new_remaining.saturating_sub(1);
                    hunk.lines.push(RawHunkLine::Added {
                        old_line,
                        text: rest.to_string(),
                    });
                    continue;
                }
                if let Some(rest) = line.strip_prefix('-') {
                    let old_line = hunk.old_cursor;
                    hunk.old_cursor += 1;
                    hunk.old_remaining = hunk.old_remaining.saturating_sub(1);
                    hunk.lines.push(RawHunkLine::Deleted {
                        old_line,
                        text: rest.to_string(),
                    });
                    continue;
                }
                if line.is_empty() {
                    // Many editors strip the leading space on blank context lines.
                    let old_line = hunk.old_cursor;
                    hunk.old_cursor += 1;
                    hunk.old_remaining = hunk.old_remaining.saturating_sub(1);
                    hunk.new_remaining = hunk.new_remaining.saturating_sub(1);
                    hunk.lines.push(RawHunkLine::Context {
                        old_line,
                        text: String::new(),
                    });
                    continue;
                }
            }
            // Hunk finished (counts reached 0 or new section header arrived).
            if let Some(done) = active.take() {
                flush_active_hunk(done, &mut out);
            }
        }

        if line.starts_with("diff --git ") {
            old_path = None;
            new_path = None;
            continue;
        }
        if let Some(rest) = line.strip_prefix("--- ") {
            old_path = parse_diff_path(rest);
            continue;
        }
        if let Some(rest) = line.strip_prefix("+++ ") {
            new_path = parse_diff_path(rest);
            continue;
        }
        if line.starts_with("@@ ") {
            let target_path = new_path
                .clone()
                .or_else(|| old_path.clone())
                .ok_or(PatchParseError::HunkBeforeFileHeader { line: patch_line })?;
            let (old_start, old_count, new_count, function_hint) = parse_hunk_header(line, patch_line)?;
            active = Some(ActiveHunk {
                path: target_path,
                patch_line,
                function_hint,
                old_cursor: old_start.max(1),
                old_remaining: old_count,
                new_remaining: new_count,
                lines: Vec::new(),
            });
            continue;
        }
        // Ignore git preamble lines (`index ...`, `new file mode ...`, blank separators).
    }

    if let Some(done) = active.take() {
        flush_active_hunk(done, &mut out);
    }

    Ok(out)
}

fn parse_diff_path(raw: &str) -> Option<String> {
    // GNU `diff -u` appends `\t<timestamp>`; strip anything after the first tab.
    let token = raw.split('\t').next().unwrap_or(raw).trim();
    if token.is_empty() || token == "/dev/null" {
        return None;
    }
    let stripped = token
        .strip_prefix("a/")
        .or_else(|| token.strip_prefix("b/"))
        .unwrap_or(token);
    Some(stripped.to_string())
}

/// Parse `@@ -old_start[,old_count] +new_start[,new_count] @@[ optional_hint]`.
fn parse_hunk_header(line: &str, patch_line: usize) -> Result<(usize, usize, usize, Option<String>), PatchParseError> {
    let malformed = || PatchParseError::MalformedHunkHeader {
        line: patch_line,
        content: line.to_string(),
    };
    let after_open = line.strip_prefix("@@ ").ok_or_else(malformed)?;
    let close_idx = after_open.find(" @@").ok_or_else(malformed)?;
    let range_spec = after_open[..close_idx].trim();
    let tail = after_open[close_idx + 3..].trim();
    let function_hint = if tail.is_empty() { None } else { Some(tail.to_string()) };

    let mut parts = range_spec.split_whitespace();
    let old_part = parts.next().ok_or_else(malformed)?;
    let new_part = parts.next().ok_or_else(malformed)?;

    let (old_start, old_count) =
        parse_range_pair(old_part.strip_prefix('-').ok_or_else(malformed)?).ok_or_else(malformed)?;
    let (_new_start, new_count) =
        parse_range_pair(new_part.strip_prefix('+').ok_or_else(malformed)?).ok_or_else(malformed)?;

    Ok((old_start, old_count, new_count, function_hint))
}

fn parse_range_pair(spec: &str) -> Option<(usize, usize)> {
    if let Some((start_s, count_s)) = spec.split_once(',') {
        let start = start_s.parse::<usize>().ok()?;
        let count = count_s.parse::<usize>().ok()?;
        Some((start, count))
    } else {
        let start = spec.parse::<usize>().ok()?;
        Some((start, 1))
    }
}

/// Split an [`ActiveHunk`] into one [`PatchHunk`] per contiguous group of `+`
/// lines, building each group's [`ContextAnchor`] from the surrounding old-file
/// context lines.
fn flush_active_hunk(hunk: ActiveHunk, out: &mut Vec<PatchHunk>) {
    let lines = &hunk.lines;
    let mut i = 0;
    while i < lines.len() {
        let RawHunkLine::Added { old_line, .. } = &lines[i] else {
            i += 1;
            continue;
        };
        let group_start = i;
        let group_old_line = *old_line;
        let mut added_lines: Vec<String> = Vec::new();
        while i < lines.len() {
            if let RawHunkLine::Added { text, .. } = &lines[i] {
                added_lines.push(text.clone());
                i += 1;
            } else {
                break;
            }
        }
        let group_end = i;

        // Collect up to MAX_HUNK_CONTEXT_LINES old-file lines before this group.
        let mut before: Vec<String> = lines[..group_start]
            .iter()
            .filter_map(|l| match l {
                RawHunkLine::Context { text, .. } | RawHunkLine::Deleted { text, .. } => Some(text.clone()),
                RawHunkLine::Added { .. } => None,
            })
            .collect();
        if before.len() > MAX_HUNK_CONTEXT_LINES {
            let trim_at = before.len() - MAX_HUNK_CONTEXT_LINES;
            before.drain(..trim_at);
        }

        // Collect up to MAX_HUNK_CONTEXT_LINES old-file lines after this group.
        let mut after_all: Vec<String> = lines[group_end..]
            .iter()
            .filter_map(|l| match l {
                RawHunkLine::Context { text, .. } | RawHunkLine::Deleted { text, .. } => Some(text.clone()),
                RawHunkLine::Added { .. } => None,
            })
            .take(MAX_HUNK_CONTEXT_LINES)
            .collect();

        let (anchor_line, after, line_hint) = if !after_all.is_empty() {
            let first = after_all.remove(0);
            (Some(first), after_all, Some(group_old_line))
        } else {
            // Insertion at the very end of the hunk (no trailing context):
            // attach to the last preceding context line.
            let last_before_line = group_old_line.saturating_sub(1).max(1);
            (None, Vec::new(), Some(last_before_line))
        };

        out.push(PatchHunk {
            path: hunk.path.clone(),
            anchor: ContextAnchor {
                before,
                anchor: anchor_line,
                after,
                function_hint: hunk.function_hint.clone(),
                line_hint,
            },
            added_lines,
            patch_line: hunk.patch_line,
        });
    }
}

// ---------------------------------------------------------------------------
// Context-hunk anchor resolver (4-stage deterministic cascade)
// ---------------------------------------------------------------------------

/// Resolve a [`ContextAnchor`] against `source_lines` (0-indexed slice; returned
/// line numbers are 1-based) using the deterministic 4-stage cascade:
///
/// 1. Exact full context match (`before` + `anchor` + `after`).
/// 2. Whitespace-normalized full context match.
/// 3. Fuzzy context match (`anchor` + strict majority of surrounding context
///    with overall score >= [`FUZZY_SCORE_THRESHOLD`]).
/// 4. Explicit drift refusal (`AnchorResolution::Unmatched`) — never silently
///    falls back to a stale raw `line_hint`.
pub fn resolve_context_anchor<S: AsRef<str>>(source_lines: &[S], anchor: &ContextAnchor) -> AnchorResolution {
    if !anchor.has_context() {
        return AnchorResolution::Unmatched {
            reason: "empty context anchor (no before, anchor, or after lines)".to_string(),
        };
    }
    if source_lines.is_empty() {
        return AnchorResolution::Unmatched {
            reason: "target source file is empty".to_string(),
        };
    }

    // Build contiguous pattern slice and the target line offset inside it.
    let mut pattern: Vec<&str> =
        Vec::with_capacity(anchor.before.len() + usize::from(anchor.anchor.is_some()) + anchor.after.len());
    for b in &anchor.before {
        pattern.push(b.as_str());
    }
    let target_offset = if let Some(a) = &anchor.anchor {
        pattern.push(a.as_str());
        for af in &anchor.after {
            pattern.push(af.as_str());
        }
        anchor.before.len()
    } else if !anchor.after.is_empty() {
        for af in &anchor.after {
            pattern.push(af.as_str());
        }
        anchor.before.len()
    } else {
        // Only `before` is non-empty: attach to its last line.
        anchor.before.len().saturating_sub(1)
    };

    // Stage 1: Exact full context match.
    if pattern.len() <= source_lines.len() {
        let mut exact_candidates: Vec<usize> = Vec::new();
        for start in 0..=(source_lines.len() - pattern.len()) {
            let matched = pattern
                .iter()
                .enumerate()
                .all(|(offset, pat)| source_lines[start + offset].as_ref() == *pat);
            if matched {
                exact_candidates.push(start + target_offset + 1);
            }
        }
        if !exact_candidates.is_empty() {
            return finalize_exact_or_shifted(exact_candidates, anchor.line_hint);
        }
    }

    // Stage 2: Whitespace-normalized full context match.
    let norm_source: Vec<String> = source_lines.iter().map(|l| normalize_ws(l.as_ref())).collect();
    let norm_pattern: Vec<String> = pattern.iter().map(|l| normalize_ws(l)).collect();

    if norm_pattern.len() <= norm_source.len() {
        let mut ws_candidates: Vec<usize> = Vec::new();
        for start in 0..=(norm_source.len() - norm_pattern.len()) {
            let matched = norm_pattern
                .iter()
                .enumerate()
                .all(|(offset, pat)| norm_source[start + offset] == *pat);
            if matched {
                ws_candidates.push(start + target_offset + 1);
            }
        }
        if !ws_candidates.is_empty() {
            return finalize_exact_or_shifted(ws_candidates, anchor.line_hint);
        }
    }

    // Stage 3: Fuzzy context match.
    if let Some(fuzzy_res) = resolve_fuzzy(&norm_source, anchor) {
        return fuzzy_res;
    }

    // Stage 4: Loud drift refusal — NEVER silently fall back to line_hint.
    let hint_desc = match anchor.line_hint {
        Some(h) => format!("line_hint={h}"),
        None => "no line_hint".to_string(),
    };
    let anchor_desc = match &anchor.anchor {
        Some(a) => format!("anchor=`{}`", a.trim()),
        None => format!(
            "before={} lines, after={} lines",
            anchor.before.len(),
            anchor.after.len()
        ),
    };
    AnchorResolution::Unmatched {
        reason: format!(
            "context anchor drifted ({anchor_desc}, {hint_desc}): no exact, whitespace-normalized, or fuzzy match found"
        ),
    }
}

fn finalize_exact_or_shifted(candidates: Vec<usize>, line_hint: Option<usize>) -> AnchorResolution {
    match disambiguate_by_hint(&candidates, line_hint) {
        Some(resolved_line) => match line_hint {
            Some(orig) if orig != resolved_line => AnchorResolution::Shifted {
                original_line: orig,
                resolved_line,
                delta: resolved_line as isize - orig as isize,
            },
            _ => AnchorResolution::Exact { line: resolved_line },
        },
        None => AnchorResolution::Ambiguous { candidates },
    }
}

/// Select the unique candidate strictly closest to `line_hint`. Returns `None`
/// when multiple candidates remain tied (equidistant or `line_hint` is `None`).
fn disambiguate_by_hint(candidates: &[usize], line_hint: Option<usize>) -> Option<usize> {
    if candidates.len() == 1 {
        return candidates.first().copied();
    }
    let hint = line_hint?;
    let min_dist = candidates.iter().map(|c| c.abs_diff(hint)).min()?;
    let mut best: Option<usize> = None;
    for &c in candidates {
        if c.abs_diff(hint) == min_dist {
            if best.is_some() {
                // Equidistant tie — ambiguous.
                return None;
            }
            best = Some(c);
        }
    }
    best
}

fn resolve_fuzzy(norm_source: &[String], anchor: &ContextAnchor) -> Option<AnchorResolution> {
    let norm_before: Vec<String> = anchor.before.iter().map(|s| normalize_ws(s)).collect();
    let norm_after: Vec<String> = anchor.after.iter().map(|s| normalize_ws(s)).collect();
    let norm_anchor = anchor.anchor.as_deref().map(normalize_ws);

    let has_non_empty_anchor = norm_anchor.as_deref().is_some_and(|a| !a.is_empty());
    let context_total = norm_before.len() + norm_after.len();

    let mut scored: Vec<(usize, f64)> = Vec::new();

    if let Some(ref target_anchor) = norm_anchor
        && has_non_empty_anchor
    {
        // A bare `anchor` with zero surrounding context that missed Stage 1 & 2
        // does not exist verbatim in the file — refuse fuzzy guessing so deleted
        // statements cannot attach to unrelated lines.
        if context_total == 0 {
            return None;
        }
        for (idx, src_line) in norm_source.iter().enumerate() {
            let anchor_sim = normalized_line_similarity(src_line, target_anchor);
            if anchor_sim < FUZZY_ANCHOR_LINE_THRESHOLD {
                continue;
            }
            let (before_matched, before_sum) = match_before_context(norm_source, idx, &norm_before);
            let (after_matched, after_sum) = match_after_context(norm_source, idx + 1, &norm_after);

            let matched_context = before_matched + after_matched;
            if matched_context == 0 {
                continue;
            }
            let total_lines = context_total + 1;
            let matched_lines = 1 + matched_context;
            // Require a strict majority of hunk lines (anchor + surrounding context).
            if matched_lines * 2 <= total_lines {
                continue;
            }

            let overall_score = (anchor_sim + before_sum + after_sum) / (total_lines as f64);
            if overall_score >= FUZZY_SCORE_THRESHOLD {
                scored.push((idx + 1, overall_score));
            }
        }
    } else {
        // No non-empty `anchor` line (e.g. `anchor: None` or blank target line):
        // match `before` and `after` around the attachment boundary.
        let mut effective_after = Vec::new();
        if let Some(blank) = norm_anchor {
            effective_after.push(blank);
        }
        effective_after.extend(norm_after);

        let total_lines = norm_before.len() + effective_after.len();
        let non_empty_total = norm_before
            .iter()
            .chain(effective_after.iter())
            .filter(|l| !l.is_empty())
            .count();
        if non_empty_total < 2 || total_lines == 0 {
            return None;
        }

        for idx in 0..norm_source.len() {
            let (before_end, after_start) = if !effective_after.is_empty() {
                (idx, idx)
            } else {
                // Only `before` is present; attachment is at `idx`, so `before`
                // ends at `idx + 1` (inclusive of `idx`).
                (idx + 1, norm_source.len())
            };
            let (before_matched, before_sum) = match_before_context(norm_source, before_end, &norm_before);
            let (after_matched, after_sum) = match_after_context(norm_source, after_start, &effective_after);

            let matched_lines = before_matched + after_matched;
            if matched_lines * 2 <= total_lines {
                continue;
            }
            let overall_score = (before_sum + after_sum) / (total_lines as f64);
            if overall_score >= FUZZY_SCORE_THRESHOLD {
                scored.push((idx + 1, overall_score));
            }
        }
    }

    if scored.is_empty() {
        return None;
    }

    let best_score = scored
        .iter()
        .map(|(_, s)| *s)
        .fold(0.0_f64, |acc, s| if s > acc { s } else { acc });

    let top_candidates: Vec<usize> = scored
        .iter()
        .filter(|(_, s)| (best_score - *s).abs() <= 1e-6)
        .map(|(line, _)| *line)
        .collect();

    match disambiguate_by_hint(&top_candidates, anchor.line_hint) {
        Some(resolved_line) => Some(AnchorResolution::Fuzzy {
            original_line: anchor.line_hint.unwrap_or(resolved_line),
            resolved_line,
            score: best_score,
        }),
        None => Some(AnchorResolution::Ambiguous {
            candidates: top_candidates,
        }),
    }
}

/// Match `norm_before` lines in reverse order scanning upward above `before_end`
/// (exclusive), allowing up to [`FUZZY_CONTEXT_SLACK`] extra lines of drift.
fn match_before_context(norm_source: &[String], before_end: usize, norm_before: &[String]) -> (usize, f64) {
    if norm_before.is_empty() || before_end == 0 {
        return (0, 0.0);
    }
    let min_idx = before_end.saturating_sub(norm_before.len() + FUZZY_CONTEXT_SLACK);
    let mut upper = before_end; // exclusive upper bound
    let mut matched = 0usize;
    let mut sim_sum = 0.0_f64;

    for target in norm_before.iter().rev() {
        if upper <= min_idx {
            break;
        }
        let mut best_pos: Option<usize> = None;
        let mut best_sim = 0.0_f64;
        for pos in (min_idx..upper).rev() {
            let sim = normalized_line_similarity(&norm_source[pos], target);
            if sim > best_sim {
                best_sim = sim;
                best_pos = Some(pos);
                if (best_sim - 1.0).abs() <= f64::EPSILON {
                    break;
                }
            }
        }
        if best_sim >= FUZZY_CONTEXT_LINE_THRESHOLD
            && let Some(pos) = best_pos
        {
            matched += 1;
            sim_sum += best_sim;
            upper = pos;
        } else {
            // Partial credit only when not empty-matching; advance upper by 1
            // so earlier context lines can still align cleanly.
            sim_sum += best_sim * 0.5;
            upper = upper.saturating_sub(1);
        }
    }

    (matched, sim_sum)
}

/// Match `norm_after` lines in forward order scanning downward from `after_start`
/// (inclusive), allowing up to [`FUZZY_CONTEXT_SLACK`] extra lines of drift.
fn match_after_context(norm_source: &[String], after_start: usize, norm_after: &[String]) -> (usize, f64) {
    if norm_after.is_empty() || after_start >= norm_source.len() {
        return (0, 0.0);
    }
    let max_idx = (after_start + norm_after.len() + FUZZY_CONTEXT_SLACK).min(norm_source.len());
    let mut lower = after_start;
    let mut matched = 0usize;
    let mut sim_sum = 0.0_f64;

    for target in norm_after {
        if lower >= max_idx {
            break;
        }
        let mut best_pos: Option<usize> = None;
        let mut best_sim = 0.0_f64;
        for (pos, candidate) in norm_source.iter().enumerate().take(max_idx).skip(lower) {
            let sim = normalized_line_similarity(candidate, target);
            if sim > best_sim {
                best_sim = sim;
                best_pos = Some(pos);
                if (best_sim - 1.0).abs() <= f64::EPSILON {
                    break;
                }
            }
        }
        if best_sim >= FUZZY_CONTEXT_LINE_THRESHOLD
            && let Some(pos) = best_pos
        {
            matched += 1;
            sim_sum += best_sim;
            lower = pos + 1;
        } else {
            sim_sum += best_sim * 0.5;
            lower = (lower + 1).min(max_idx);
        }
    }

    (matched, sim_sum)
}

/// Collapse leading/trailing whitespace and internal whitespace runs to single spaces.
pub(crate) fn normalize_ws(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for (idx, word) in s.split_whitespace().enumerate() {
        if idx > 0 {
            out.push(' ');
        }
        out.push_str(word);
    }
    out
}

/// Deterministic character-bigram Sørensen-Dice similarity over already-normalized
/// strings, returning a score in `0.0..=1.0`.
fn normalized_line_similarity(a: &str, b: &str) -> f64 {
    if a == b {
        return 1.0;
    }
    if a.is_empty() || b.is_empty() {
        return 0.0;
    }
    let a_chars: Vec<char> = a.chars().collect();
    let b_chars: Vec<char> = b.chars().collect();
    if a_chars.len() < 2 || b_chars.len() < 2 {
        return if a_chars == b_chars { 1.0 } else { 0.0 };
    }

    let mut a_bigrams: Vec<(char, char)> = a_chars.windows(2).map(|w| (w[0], w[1])).collect();
    let mut b_bigrams: Vec<(char, char)> = b_chars.windows(2).map(|w| (w[0], w[1])).collect();
    a_bigrams.sort_unstable();
    b_bigrams.sort_unstable();

    let mut i = 0;
    let mut j = 0;
    let mut intersection = 0usize;
    while i < a_bigrams.len() && j < b_bigrams.len() {
        match a_bigrams[i].cmp(&b_bigrams[j]) {
            std::cmp::Ordering::Equal => {
                intersection += 1;
                i += 1;
                j += 1;
            }
            std::cmp::Ordering::Less => i += 1,
            std::cmp::Ordering::Greater => j += 1,
        }
    }

    (2.0 * intersection as f64) / ((a_bigrams.len() + b_bigrams.len()) as f64)
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests {
    use super::*;

    fn lines(text: &str) -> Vec<&str> {
        text.lines().collect()
    }

    #[test]
    fn parse_unified_diff_single_file_single_hunk() {
        let patch = "\
--- a/src/orders/dispatch.py
+++ b/src/orders/dispatch.py
@@ -14,4 +14,5 @@ def send_message(msg):
 def send_message(msg):
     envelope = build_envelope(msg)
+    # codetracer: send \"order-processing\" key=envelope.id
     network.send(envelope)
     return envelope.id
";
        let hunks = parse_unified_diff(patch).unwrap();
        assert_eq!(hunks.len(), 1);
        let h = &hunks[0];
        assert_eq!(h.path, "src/orders/dispatch.py");
        assert_eq!(
            h.anchor.before,
            vec!["def send_message(msg):", "    envelope = build_envelope(msg)"]
        );
        assert_eq!(h.anchor.anchor.as_deref(), Some("    network.send(envelope)"));
        assert_eq!(h.anchor.after, vec!["    return envelope.id"]);
        assert_eq!(h.anchor.function_hint.as_deref(), Some("def send_message(msg):"));
        assert_eq!(h.anchor.line_hint, Some(16));
        assert_eq!(
            h.added_lines,
            vec![r#"    # codetracer: send "order-processing" key=envelope.id"#]
        );
    }

    #[test]
    fn parse_unified_diff_multi_file_nim_rust_go_python() {
        let patch = "\
diff --git a/src/shield.nim b/src/shield.nim
--- a/src/shield.nim
+++ b/src/shield.nim
@@ -5,3 +5,4 @@ proc applyHit(ship: var Ship) =
   if damage > 0:
     ship.shield -= damage
+    # codetracer: send \"shield-hit\" key=ship.id show=damage
     checkAlive(ship)
diff --git a/src/worker.rs b/src/worker.rs
--- a/src/worker.rs
+++ b/src/worker.rs
@@ -20,3 +20,4 @@ fn handle(req: Request) {
     let id = req.id;
+    // codetracer: recv \"shield-hit\" key=id
     process(req);
     log_done(id);
diff --git a/pkg/relay.go b/pkg/relay.go
--- a/pkg/relay.go
+++ b/pkg/relay.go
@@ -10,3 +10,4 @@ func Relay(pkt Packet) {
 \tcheck(pkt)
+\t// codetracer: send \"relay\" key=pkt.Seq
 \tforward(pkt)
 \tmetrics.Inc()
";
        let hunks = parse_unified_diff(patch).unwrap();
        assert_eq!(hunks.len(), 3);
        assert_eq!(hunks[0].path, "src/shield.nim");
        assert_eq!(hunks[0].anchor.line_hint, Some(7));
        assert_eq!(hunks[1].path, "src/worker.rs");
        assert_eq!(hunks[1].anchor.line_hint, Some(21));
        assert_eq!(hunks[2].path, "pkg/relay.go");
        assert_eq!(hunks[2].anchor.line_hint, Some(11));
    }

    #[test]
    fn parse_unified_diff_multiple_insertion_groups_in_one_hunk() {
        let patch = "\
--- a/src/roundtrip.py
+++ b/src/roundtrip.py
@@ -1,5 +1,7 @@
 def roundtrip(req):
     wire = encode(req)
+    # codetracer: send \"rpc\" key=req.id
     resp = call_remote(wire)
+    # codetracer: recv \"rpc\" key=resp.id
     return decode(resp)
";
        let hunks = parse_unified_diff(patch).unwrap();
        assert_eq!(hunks.len(), 2);
        assert_eq!(hunks[0].anchor.line_hint, Some(3));
        assert_eq!(hunks[0].anchor.anchor.as_deref(), Some("    resp = call_remote(wire)"));
        assert_eq!(hunks[1].anchor.line_hint, Some(4));
        assert_eq!(hunks[1].anchor.anchor.as_deref(), Some("    return decode(resp)"));
    }

    #[test]
    fn resolve_exact_match_at_hinted_line() {
        let src = lines(
            "\
def send_message(msg):
    envelope = build_envelope(msg)
    network.send(envelope)
    return envelope.id
",
        );
        let anchor = ContextAnchor {
            before: vec![
                "def send_message(msg):".into(),
                "    envelope = build_envelope(msg)".into(),
            ],
            anchor: Some("    network.send(envelope)".into()),
            after: vec!["    return envelope.id".into()],
            function_hint: Some("def send_message(msg):".into()),
            line_hint: Some(3),
        };
        assert_eq!(
            resolve_context_anchor(&src, &anchor),
            AnchorResolution::Exact { line: 3 }
        );
    }

    #[test]
    fn resolve_shifted_plus_250_lines_down() {
        let mut src_owned: Vec<String> = (1..=250).map(|i| format!("# filler line {i}")).collect();
        src_owned.push("def send_message(msg):".into());
        src_owned.push("    envelope = build_envelope(msg)".into());
        src_owned.push("    network.send(envelope)".into());
        src_owned.push("    return envelope.id".into());

        let anchor = ContextAnchor {
            before: vec![
                "def send_message(msg):".into(),
                "    envelope = build_envelope(msg)".into(),
            ],
            anchor: Some("    network.send(envelope)".into()),
            after: vec!["    return envelope.id".into()],
            function_hint: None,
            line_hint: Some(3),
        };

        assert_eq!(
            resolve_context_anchor(&src_owned, &anchor),
            AnchorResolution::Shifted {
                original_line: 3,
                resolved_line: 253,
                delta: 250,
            }
        );
    }

    #[test]
    fn resolve_shifted_minus_80_lines_up() {
        let mut src_owned: Vec<String> = (1..=20).map(|i| format!("// header {i}")).collect();
        src_owned.push("fn dispatch(msg: Msg) {".into());
        src_owned.push("    let env = wrap(msg);".into());
        src_owned.push("    transport.send(env);".into());
        src_owned.push("    metrics.inc();".into());
        src_owned.push("}".into());

        let anchor = ContextAnchor {
            before: vec!["fn dispatch(msg: Msg) {".into(), "    let env = wrap(msg);".into()],
            anchor: Some("    transport.send(env);".into()),
            after: vec!["    metrics.inc();".into()],
            function_hint: Some("fn dispatch(msg: Msg) {".into()),
            line_hint: Some(103),
        };

        assert_eq!(
            resolve_context_anchor(&src_owned, &anchor),
            AnchorResolution::Shifted {
                original_line: 103,
                resolved_line: 23,
                delta: -80,
            }
        );
    }

    #[test]
    fn resolve_whitespace_normalized_reindented_block() {
        let src = lines(
            "\
if enabled:
        def send_message(msg):
            envelope =   build_envelope(msg)
            network.send(envelope)
            return envelope.id
",
        );
        let anchor = ContextAnchor {
            before: vec![
                "def send_message(msg):".into(),
                "  envelope = build_envelope(msg)".into(),
            ],
            anchor: Some("  network.send(envelope)".into()),
            after: vec!["  return envelope.id".into()],
            function_hint: None,
            line_hint: Some(3),
        };

        assert_eq!(
            resolve_context_anchor(&src, &anchor),
            AnchorResolution::Shifted {
                original_line: 3,
                resolved_line: 4,
                delta: 1,
            }
        );
    }

    #[test]
    fn resolve_fuzzy_partial_surrounding_edit() {
        let src = lines(
            "\
proc applyHit(ship: var Ship, asteroid: Asteroid) =
  let damage = computeDamage(asteroid)
  debugLog(\"taking hit\", damage)
  ship.shield -= damage
  if ship.shield <= 0:
    ship.destroy()
",
        );
        // Original patch had `if damage > 0:` before `ship.shield -= damage`,
        // which was edited to `debugLog("taking hit", damage)`.
        let anchor = ContextAnchor {
            before: vec![
                "  let damage = computeDamage(asteroid)".into(),
                "  if damage > 0:".into(),
            ],
            anchor: Some("  ship.shield -= damage".into()),
            after: vec!["  if ship.shield <= 0:".into(), "    ship.destroy()".into()],
            function_hint: Some("proc applyHit".into()),
            line_hint: Some(4),
        };

        match resolve_context_anchor(&src, &anchor) {
            AnchorResolution::Fuzzy {
                original_line,
                resolved_line,
                score,
            } => {
                assert_eq!(original_line, 4);
                assert_eq!(resolved_line, 4);
                assert!(score >= FUZZY_SCORE_THRESHOLD, "score={score}");
            }
            other => panic!("expected Fuzzy resolution, got {other:?}"),
        }
    }

    #[test]
    fn resolve_duplicate_context_disambiguated_by_line_hint() {
        let src = lines(
            "\
fn first() {
    let x = next_id();
    emit(x);
    done();
}

fn second() {
    let x = next_id();
    emit(x);
    done();
}
",
        );
        let anchor_second = ContextAnchor {
            before: vec!["    let x = next_id();".into()],
            anchor: Some("    emit(x);".into()),
            after: vec!["    done();".into()],
            function_hint: None,
            line_hint: Some(10),
        };
        assert_eq!(
            resolve_context_anchor(&src, &anchor_second),
            AnchorResolution::Shifted {
                original_line: 10,
                resolved_line: 9,
                delta: -1,
            }
        );

        // Without line_hint, duplicates must report Ambiguous.
        let anchor_no_hint = ContextAnchor {
            line_hint: None,
            ..anchor_second.clone()
        };
        assert_eq!(
            resolve_context_anchor(&src, &anchor_no_hint),
            AnchorResolution::Ambiguous { candidates: vec![3, 9] }
        );

        // Equidistant line_hint (6 is distance 3 from both 3 and 9) must report Ambiguous.
        let anchor_equidistant = ContextAnchor {
            line_hint: Some(6),
            ..anchor_second
        };
        assert_eq!(
            resolve_context_anchor(&src, &anchor_equidistant),
            AnchorResolution::Ambiguous { candidates: vec![3, 9] }
        );
    }

    #[test]
    fn resolve_deleted_or_refactored_code_returns_unmatched_never_stale_line() {
        let src = lines(
            "\
fn completely_new_pipeline() {
    let cfg = load_config();
    start_server(cfg);
    await_shutdown();
}
",
        );
        let anchor = ContextAnchor {
            before: vec!["def send_message(msg):".into(), "    env = wrap(msg)".into()],
            anchor: Some("    network.send(env)".into()),
            after: vec!["    return env.id".into()],
            function_hint: Some("def send_message".into()),
            line_hint: Some(3),
        };

        match resolve_context_anchor(&src, &anchor) {
            AnchorResolution::Unmatched { reason } => {
                assert!(reason.contains("network.send(env)"), "reason={reason}");
                assert!(reason.contains("line_hint=3"), "reason={reason}");
            }
            other => panic!("expected Unmatched (must never fall back to stale line 3), got {other:?}"),
        }
    }

    #[test]
    fn parse_unified_diff_rejects_malformed_hunk_header() {
        let bad = "\
--- a/foo.py
+++ b/foo.py
@@ not a valid range @@
+    # codetracer: send \"x\" key=a
";
        match parse_unified_diff(bad) {
            Err(PatchParseError::MalformedHunkHeader { line, .. }) => assert_eq!(line, 3),
            other => panic!("expected MalformedHunkHeader, got {other:?}"),
        }
    }
}
