//! Multi-process session manifest parsing, purely in-memory patch-anchored
//! marker/tracepoint resolution, recording source lookup, macro sourcemap /
//! generated-code queries, and branch coverage aggregation for the Python API
//! bridge (`python-api/codetracer/session.py` & `trace.py`).
//!
//! Nothing in this module ever mutates source files on disk or recording
//! containers. All patch overlays and correlation markers are held strictly in
//! memory in [`crate::python_bridge::PyBridgeState`].

use std::collections::{BTreeMap, HashMap, HashSet};
use std::io::Read;
use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::meta_dat;
use crate::session::{HostSourceReads, SessionKey};

// ---------------------------------------------------------------------------
// Multi-process session.toml manifest metadata
// ---------------------------------------------------------------------------

/// One `[[trace]]` entry parsed from a multi-process `session.toml`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ManifestTraceEntry {
    pub recording_id: String,
    pub path: PathBuf,
    pub role: String,
    pub default_thread_prefix: String,
}

/// Minimal parsed `session.toml` manifest (mirrors `db-backend/src/session_manifest.rs`).
#[derive(Debug, Clone)]
pub struct SessionManifestInfo {
    pub version: u32,
    pub traces: Vec<ManifestTraceEntry>,
    pub base_dir: PathBuf,
}

impl SessionManifestInfo {
    /// Load and parse a `session.toml` file from disk.
    pub fn load(manifest_path: &Path) -> Result<Self, String> {
        let text = std::fs::read_to_string(manifest_path)
            .map_err(|e| format!("cannot read session manifest {}: {e}", manifest_path.display()))?;
        let base_dir = manifest_path
            .parent()
            .map(Path::to_path_buf)
            .unwrap_or_else(|| PathBuf::from("."));
        Self::parse(&text, base_dir)
    }

    /// Parse `session.toml` content with the given base directory for resolving
    /// relative `[[trace]].path` entries.
    pub fn parse(text: &str, base_dir: PathBuf) -> Result<Self, String> {
        #[derive(Default)]
        enum Section {
            #[default]
            Root,
            Trace,
            Other,
        }

        let mut section = Section::Root;
        let mut version: u32 = 1;
        let mut traces: Vec<ManifestTraceEntry> = Vec::new();
        let mut cur_id: Option<String> = None;
        let mut cur_path: Option<String> = None;
        let mut cur_role: Option<String> = None;
        let mut cur_prefix: Option<String> = None;

        let flush_trace = |traces: &mut Vec<ManifestTraceEntry>,
                           cur_id: &mut Option<String>,
                           cur_path: &mut Option<String>,
                           cur_role: &mut Option<String>,
                           cur_prefix: &mut Option<String>| {
            if cur_id.is_some() || cur_path.is_some() || cur_role.is_some() {
                let idx = traces.len();
                let role = cur_role
                    .take()
                    .unwrap_or_else(|| format!("proc-{idx}"));
                let recording_id = cur_id.take().unwrap_or_else(|| role.clone());
                let path = PathBuf::from(cur_path.take().unwrap_or_default());
                let default_thread_prefix = cur_prefix.take().unwrap_or_else(|| role.clone());
                traces.push(ManifestTraceEntry {
                    recording_id,
                    path,
                    role,
                    default_thread_prefix,
                });
            }
        };

        for raw_line in text.lines() {
            let line = strip_toml_comment(raw_line).trim();
            if line.is_empty() {
                continue;
            }
            if line == "[[trace]]" {
                flush_trace(
                    &mut traces,
                    &mut cur_id,
                    &mut cur_path,
                    &mut cur_role,
                    &mut cur_prefix,
                );
                section = Section::Trace;
                continue;
            }
            if line.starts_with('[') && line.ends_with(']') {
                flush_trace(
                    &mut traces,
                    &mut cur_id,
                    &mut cur_path,
                    &mut cur_role,
                    &mut cur_prefix,
                );
                section = Section::Other;
                continue;
            }
            let Some((raw_key, raw_val)) = line.split_once('=') else {
                continue;
            };
            let key = raw_key.trim();
            let val = raw_val.trim();
            match section {
                Section::Root => {
                    if key == "version"
                        && let Ok(v) = val.parse::<u32>()
                    {
                        version = v;
                    }
                }
                Section::Trace => {
                    let parsed = unquote_toml_string(val);
                    match key {
                        "recording_id" => cur_id = Some(parsed),
                        "path" => cur_path = Some(parsed),
                        "role" => {
                            let canonical = if parsed == "frontend" {
                                "frontend-js".to_string()
                            } else {
                                parsed
                            };
                            cur_role = Some(canonical);
                        }
                        "default_thread_prefix" => cur_prefix = Some(parsed),
                        _ => {}
                    }
                }
                Section::Other => {}
            }
        }
        flush_trace(
            &mut traces,
            &mut cur_id,
            &mut cur_path,
            &mut cur_role,
            &mut cur_prefix,
        );

        if traces.is_empty() {
            return Err("session manifest contains no [[trace]] entries".to_string());
        }
        Ok(Self {
            version,
            traces,
            base_dir,
        })
    }

    /// Resolve a trace entry's path relative to `self.base_dir`.
    pub fn resolved_trace_path(&self, entry: &ManifestTraceEntry) -> PathBuf {
        let joined = if entry.path.is_absolute() {
            entry.path.clone()
        } else {
            self.base_dir.join(&entry.path)
        };
        std::fs::canonicalize(&joined).unwrap_or(joined)
    }
}

fn strip_toml_comment(line: &str) -> &str {
    let mut in_quotes = false;
    let mut escape = false;
    for (idx, ch) in line.char_indices() {
        if escape {
            escape = false;
            continue;
        }
        if ch == '\\' && in_quotes {
            escape = true;
            continue;
        }
        if ch == '"' {
            in_quotes = !in_quotes;
        } else if ch == '#' && !in_quotes {
            return &line[..idx];
        }
    }
    line
}

fn unquote_toml_string(val: &str) -> String {
    let trimmed = val.trim();
    if trimmed.len() >= 2
        && ((trimmed.starts_with('"') && trimmed.ends_with('"'))
            || (trimmed.starts_with('\'') && trimmed.ends_with('\'')))
    {
        trimmed[1..trimmed.len() - 1]
            .replace("\\\"", "\"")
            .replace("\\\\", "\\")
    } else {
        trimmed.to_string()
    }
}

/// Optional `topology.json` language hints beside `session.toml` (used by
/// multi-client Ethereum sessions such as `recorded-session-verified/`).
pub fn load_topology_languages(base_dir: &Path) -> HashMap<String, String> {
    let mut out = HashMap::new();
    let topo_path = base_dir.join("topology.json");
    let Ok(text) = std::fs::read_to_string(&topo_path) else {
        return out;
    };
    let Ok(val) = serde_json::from_str::<Value>(&text) else {
        return out;
    };
    let nodes = val
        .get("clients")
        .or_else(|| val.get("nodes"))
        .or_else(|| val.get("processes"))
        .and_then(Value::as_array);
    if let Some(arr) = nodes {
        for item in arr {
            let lang = item
                .get("language")
                .or_else(|| item.get("lang"))
                .and_then(Value::as_str)
                .unwrap_or("");
            if lang.is_empty() {
                continue;
            }
            for key_field in ["role", "name", "id", "recording_id", "recordingId"] {
                if let Some(k) = item.get(key_field).and_then(Value::as_str)
                    && !k.is_empty()
                {
                    out.insert(k.to_string(), lang.to_string());
                }
            }
        }
    }
    out
}

/// Check whether a trace path looks like a native RR / TTD / MCR trace that
/// benefits from `ct-native-replay`.
pub fn trace_path_needs_native_replay(path: &Path) -> bool {
    if path.join("rr").is_dir() || path.join("ttd-trace-manifest.json").is_file() {
        return true;
    }
    // Direct RR recording directory (e.g. `cl_0_nimbus` with `version`, `events`, `mmaps`).
    if path.is_dir()
        && path.join("version").is_file()
        && path.join("events").is_file()
        && path.join("mmaps").is_file()
    {
        return true;
    }
    if path.extension().is_some_and(|ext| ext == "ct" || ext == "run") {
        return true;
    }
    false
}

// ---------------------------------------------------------------------------
// Multi-process session runtime state (stored in PyBridgeState)
// ---------------------------------------------------------------------------

/// One loaded process member inside a multi-process session.
#[derive(Debug, Clone)]
pub struct MultiProcessMember {
    pub slot: u8,
    pub role: String,
    pub display_name: String,
    pub recording_id: String,
    pub trace_path: PathBuf,
    pub composed_thread_id: i64,
    pub thread_ids: Vec<i64>,
    pub language: String,
    pub source_files: Vec<String>,
    pub total_events: u64,
    pub initial_location: Value,
}

/// Active multi-process session owned by the daemon.
#[derive(Debug, Clone)]
pub struct MultiProcessSession {
    pub session_key: SessionKey,
    pub session_id: String,
    pub manifest_path: Option<PathBuf>,
    pub base_dir: PathBuf,
    pub backend_id: usize,
    pub members: Vec<MultiProcessMember>,
    pub active_slot: u8,
}

impl MultiProcessSession {
    pub fn active_member(&self) -> Option<&MultiProcessMember> {
        self.members
            .iter()
            .find(|m| m.slot == self.active_slot)
            .or_else(|| self.members.first())
    }

    pub fn find_member(&self, role_or_id: &str) -> Option<&MultiProcessMember> {
        self.members.iter().find(|m| {
            m.role == role_or_id
                || m.recording_id == role_or_id
                || m.display_name == role_or_id
        })
    }

    pub fn to_open_response_body(&self) -> Value {
        let active_role = self
            .active_member()
            .map(|m| m.role.clone())
            .unwrap_or_default();
        let processes: Vec<Value> = self
            .members
            .iter()
            .map(|m| {
                let path_str = m.trace_path.to_string_lossy().to_string();
                json!({
                    "role": m.role,
                    "name": m.display_name,
                    "processId": m.recording_id,
                    "recordingId": m.recording_id,
                    "recording_id": m.recording_id,
                    "path": path_str,
                    "tracePath": path_str,
                    "language": m.language,
                    "command": "",
                    "totalEvents": m.total_events,
                    "isActive": m.slot == self.active_slot,
                    "sourceFiles": m.source_files,
                    "initialLocation": m.initial_location,
                    "backendId": self.backend_id,
                    "threadIds": m.thread_ids,
                })
            })
            .collect();
        json!({
            "sessionId": self.session_id,
            "session_id": self.session_id,
            "sessionPath": self.session_key.trace_path.to_string_lossy(),
            "activeRole": active_role,
            "active_role": active_role,
            "backendId": self.backend_id,
            "processes": processes,
        })
    }
}

/// Fast route from a member trace's `SessionKey` back to its owning
/// multi-process `SessionHandler` backend and composed DAP thread id.
#[derive(Debug, Clone)]
pub struct MemberRoute {
    pub parent_session_key: SessionKey,
    pub backend_id: usize,
    pub slot: u8,
    pub composed_thread_id: i64,
    pub role: String,
    pub recording_id: String,
}

/// Purely in-memory correlation marker registered via `ct/py-apply-marker-patch`
/// or `ct/py-add-correlation-marker`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OverlayMarker {
    pub marker_id: String,
    pub path: String,
    pub resolved_line: usize,
    pub direction: String,
    pub boundary_id: String,
    pub key: String,
    pub show: Option<String>,
    pub desc: Option<String>,
    pub format: Option<String>,
    pub role: Option<String>,
}

// ---------------------------------------------------------------------------
// Default DAP Location builder (matches db-backend `task::Location` verbatim)
// ---------------------------------------------------------------------------

/// Build a valid camelCase `task::Location` JSON object for `ct/load-history`
/// and `ct/load-step-lines` (every non-default field required by db-backend is
/// populated).
pub fn default_dap_location(rr_ticks: i64) -> Value {
    json!({
        "path": "",
        "line": 0,
        "functionName": "",
        "highLevelPath": "",
        "highLevelLine": 0,
        "highLevelFunctionName": "",
        "lowLevelPath": "",
        "lowLevelLine": 0,
        "rrTicks": rr_ticks,
        "functionFirst": 0,
        "functionLast": 0,
        "event": 0,
        "expression": "",
        "offset": 0,
        "error": false,
        "callstackDepth": 0,
        "originatingInstructionAddress": 0,
        "key": "",
        "globalCallKey": "",
        "missingPath": false,
        "replayPosition": "",
        "endOfTrace": false,
    })
}

// ---------------------------------------------------------------------------
// Recording source lookup (respects HostSourceReads, never mutates disk)
// ---------------------------------------------------------------------------

/// Read a recorded source file for a trace or multi-process session.
///
/// Lookup order:
/// 1. Recording-owned copies under `<trace_dir>/files/` (via `ct_open_beneath`,
///    refusing symlink escapes).
/// 2. Bundled source members inside the trace's `.ct` CTFS container (if any).
/// 3. If `host_reads.is_allowed()`, read-only lookup under `base_dir` /
///    `trace_dir` / recorded path on disk.
pub fn read_source_for_roots(
    requested_path: &str,
    trace_roots: &[PathBuf],
    known_source_files: &[String],
    host_reads: HostSourceReads,
) -> Option<(String, String)> {
    let req_norm = normalize_rel_path(requested_path);
    let candidate_paths = collect_candidate_paths(requested_path, &req_norm, known_source_files);

    // 1. Check `<root>/files/` recording copies first (always allowed).
    for root in trace_roots {
        let dir = if root.is_file() {
            root.parent().unwrap_or(root)
        } else {
            root.as_path()
        };
        let files_dir = dir.join("files");
        if files_dir.is_dir() {
            for cand in &candidate_paths {
                if let Some(text) = read_beneath_safe(&files_dir, Path::new(cand)) {
                    return Some((cand.clone(), text));
                }
            }
            // Suffix scan inside `files/` for relative paths like `src/api.py`.
            if let Some((matched, text)) = find_suffix_beneath(&files_dir, &req_norm) {
                return Some((matched, text));
            }
        }
    }

    // 2. Check `.ct` CTFS container bundled sources (always allowed).
    for root in trace_roots {
        if let Some(ct_path) = locate_ct_container(root)
            && let Some((matched, text)) = read_source_from_ctfs(&ct_path, &candidate_paths, &req_norm)
        {
            return Some((matched, text));
        }
    }

    // 3. Host read-only fallback ONLY when `HostSourceReads::Allowed`.
    if host_reads.is_allowed() {
        for cand in &candidate_paths {
            let p = Path::new(cand);
            if p.is_file()
                && let Ok(text) = std::fs::read_to_string(p)
            {
                return Some((cand.clone(), text));
            }
        }
        for root in trace_roots {
            let dir = if root.is_file() {
                root.parent().unwrap_or(root)
            } else {
                root.as_path()
            };
            let joined = dir.join(&req_norm);
            if joined.is_file()
                && let Ok(text) = std::fs::read_to_string(&joined)
            {
                return Some((joined.to_string_lossy().to_string(), text));
            }
        }
    }

    None
}

fn normalize_rel_path(raw: &str) -> String {
    let trimmed = raw
        .trim()
        .strip_prefix("a/")
        .or_else(|| raw.trim().strip_prefix("b/"))
        .or_else(|| raw.trim().strip_prefix("./"))
        .unwrap_or(raw.trim());
    trimmed.replace('\\', "/")
}

fn collect_candidate_paths(
    requested_path: &str,
    req_norm: &str,
    known_source_files: &[String],
) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    let mut push = |s: String| {
        if !s.is_empty() && seen.insert(s.clone()) {
            out.push(s);
        }
    };
    push(requested_path.to_string());
    push(req_norm.to_string());
    for known in known_source_files {
        let kn = known.replace('\\', "/");
        if kn == req_norm
            || kn.ends_with(&format!("/{req_norm}"))
            || req_norm.ends_with(&format!("/{kn}"))
        {
            push(known.clone());
        }
    }
    out
}

fn read_beneath_safe(root: &Path, recorded: &Path) -> Option<String> {
    let mut rel = PathBuf::new();
    for comp in recorded.components() {
        if let Component::Normal(seg) = comp {
            rel.push(seg);
        }
    }
    if rel.as_os_str().is_empty() {
        return None;
    }
    let mut file = ct_open_beneath::open_beneath(root, &rel).ok()?;
    let mut text = String::new();
    file.read_to_string(&mut text).ok()?;
    Some(text)
}

fn find_suffix_beneath(files_dir: &Path, req_norm: &str) -> Option<(String, String)> {
    let mut stack = vec![PathBuf::new()];
    let mut visited = 0usize;
    while let Some(rel_dir) = stack.pop() {
        if visited > 2048 {
            break;
        }
        let abs_dir = if rel_dir.as_os_str().is_empty() {
            files_dir.to_path_buf()
        } else {
            files_dir.join(&rel_dir)
        };
        let Ok(entries) = std::fs::read_dir(&abs_dir) else {
            continue;
        };
        for entry in entries.flatten() {
            visited += 1;
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            if ft.is_symlink() {
                continue;
            }
            let next_rel = rel_dir.join(entry.file_name());
            if ft.is_dir() {
                stack.push(next_rel);
            } else if ft.is_file() {
                let rel_str = next_rel.to_string_lossy().replace('\\', "/");
                if (rel_str == req_norm || rel_str.ends_with(&format!("/{req_norm}")))
                    && let Ok(mut f) = ct_open_beneath::open_beneath(files_dir, &next_rel)
                {
                    let mut text = String::new();
                    if f.read_to_string(&mut text).is_ok() {
                        return Some((rel_str, text));
                    }
                }
            }
        }
    }
    None
}

fn locate_ct_container(path: &Path) -> Option<PathBuf> {
    if path.is_file() && path.extension().is_some_and(|e| e == "ct") {
        return Some(path.to_path_buf());
    }
    if path.is_dir() {
        let trace_ct = path.join("trace.ct");
        if trace_ct.is_file() {
            return Some(trace_ct);
        }
        if let Ok(entries) = std::fs::read_dir(path) {
            for entry in entries.flatten() {
                let p = entry.path();
                if p.is_file() && p.extension().is_some_and(|e| e == "ct") {
                    return Some(p);
                }
            }
        }
    }
    None
}

fn read_source_from_ctfs(
    ct_path: &Path,
    candidates: &[String],
    req_norm: &str,
) -> Option<(String, String)> {
    let ctfs = meta_dat::CtfsFile::open(ct_path).ok()?;
    // Probe common CTFS source member paths: `sources/<path>`, `files/<path>`,
    // and bare `<path>`.
    for cand in candidates {
        let trimmed = cand.trim_start_matches('/');
        for member_name in [
            format!("sources/{trimmed}"),
            format!("files/{trimmed}"),
            trimmed.to_string(),
        ] {
            if let Ok(Some(bytes)) = meta_dat::read_ctfs_internal_file(&ctfs, &member_name)
                && let Ok(text) = String::from_utf8(bytes)
            {
                return Some((cand.clone(), text));
            }
        }
    }
    // Also probe by basename if `req_norm` has no directory prefix.
    if !req_norm.contains('/') {
        for prefix in ["sources/", "files/"] {
            let member_name = format!("{prefix}{req_norm}");
            if let Ok(Some(bytes)) = meta_dat::read_ctfs_internal_file(&ctfs, &member_name)
                && let Ok(text) = String::from_utf8(bytes)
            {
                return Some((req_norm.to_string(), text));
            }
        }
    }
    None
}

// ---------------------------------------------------------------------------
// Purely in-memory 4-stage patch/context anchor resolver
// (mirrors `src/db-backend/src/patch_anchor.rs` verbatim)
// ---------------------------------------------------------------------------

pub const FUZZY_SCORE_THRESHOLD: f64 = 0.60;
const FUZZY_ANCHOR_LINE_THRESHOLD: f64 = 0.75;
const FUZZY_CONTEXT_LINE_THRESHOLD: f64 = 0.80;
const FUZZY_CONTEXT_SLACK: usize = 2;
const MAX_HUNK_CONTEXT_LINES: usize = 5;

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ContextAnchor {
    #[serde(default)]
    pub before: Vec<String>,
    #[serde(default)]
    pub anchor: Option<String>,
    #[serde(default)]
    pub after: Vec<String>,
    #[serde(default, alias = "functionHint")]
    pub function_hint: Option<String>,
    #[serde(default, alias = "lineHint")]
    pub line_hint: Option<usize>,
}

impl ContextAnchor {
    pub fn has_context(&self) -> bool {
        !self.before.is_empty() || self.anchor.is_some() || !self.after.is_empty()
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum AnchorResolution {
    Exact {
        line: usize,
    },
    Shifted {
        original_line: usize,
        resolved_line: usize,
        delta: isize,
    },
    Fuzzy {
        original_line: usize,
        resolved_line: usize,
        score: f64,
    },
    Ambiguous {
        candidates: Vec<usize>,
    },
    Unmatched {
        reason: String,
    },
}

impl AnchorResolution {
    pub fn resolved_line(&self) -> Option<usize> {
        match self {
            Self::Exact { line } => Some(*line),
            Self::Shifted { resolved_line, .. } => Some(*resolved_line),
            Self::Fuzzy { resolved_line, .. } => Some(*resolved_line),
            Self::Ambiguous { .. } | Self::Unmatched { .. } => None,
        }
    }

    pub fn status_str(&self) -> &'static str {
        match self {
            Self::Exact { .. } => "exact",
            Self::Shifted { .. } => "shifted",
            Self::Fuzzy { .. } => "fuzzy",
            Self::Ambiguous { .. } => "ambiguous",
            Self::Unmatched { .. } => "unmatched",
        }
    }

    /// Format this resolution as a Python-compatible `AnchorDiagnostic` JSON object.
    pub fn to_diagnostic_json(&self, path: &str, marker_id: Option<&str>) -> Value {
        match self {
            Self::Exact { line } => json!({
                "path": path,
                "status": "exact",
                "resolvedLine": line,
                "originalLine": line,
                "delta": 0,
                "score": Value::Null,
                "candidates": [],
                "reason": "",
                "hint": "",
                "markerId": marker_id,
            }),
            Self::Shifted {
                original_line,
                resolved_line,
                delta,
            } => json!({
                "path": path,
                "status": "shifted",
                "resolvedLine": resolved_line,
                "originalLine": original_line,
                "delta": delta,
                "score": Value::Null,
                "candidates": [],
                "reason": "",
                "hint": "",
                "markerId": marker_id,
            }),
            Self::Fuzzy {
                original_line,
                resolved_line,
                score,
            } => json!({
                "path": path,
                "status": "fuzzy",
                "resolvedLine": resolved_line,
                "originalLine": original_line,
                "delta": (*resolved_line as isize) - (*original_line as isize),
                "score": score,
                "candidates": [],
                "reason": "",
                "hint": "",
                "markerId": marker_id,
            }),
            Self::Ambiguous { candidates } => {
                let hint = format!(
                    "Disambiguate {path} by passing before=/after= context or line= matching one of candidate lines {candidates:?}."
                );
                json!({
                    "path": path,
                    "status": "ambiguous",
                    "resolvedLine": Value::Null,
                    "originalLine": Value::Null,
                    "delta": 0,
                    "score": Value::Null,
                    "candidates": candidates,
                    "reason": format!("multiple candidate lines matched equally in {path}"),
                    "hint": hint,
                    "markerId": Value::Null,
                })
            }
            Self::Unmatched { reason } => {
                let hint = format!(
                    "Anchor drifted in {path}; inspect recorded lines via trace.read_source({path:?}) and update anchor/before/after context."
                );
                json!({
                    "path": path,
                    "status": "unmatched",
                    "resolvedLine": Value::Null,
                    "originalLine": Value::Null,
                    "delta": 0,
                    "score": Value::Null,
                    "candidates": [],
                    "reason": reason,
                    "hint": hint,
                    "markerId": Value::Null,
                })
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PatchHunk {
    pub path: String,
    pub anchor: ContextAnchor,
    pub added_lines: Vec<String>,
    pub patch_line: usize,
}

#[derive(Debug, Clone)]
enum RawHunkLine {
    Context { text: String },
    Deleted { text: String },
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
pub fn parse_unified_diff(patch_text: &str) -> Result<Vec<PatchHunk>, String> {
    let mut out: Vec<PatchHunk> = Vec::new();
    let mut old_path: Option<String> = None;
    let mut new_path: Option<String> = None;
    let mut active: Option<ActiveHunk> = None;

    for (idx, raw_line) in patch_text.lines().enumerate() {
        let patch_line = idx + 1;
        let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);

        if let Some(hunk) = active.as_mut() {
            let expecting_body = hunk.old_remaining > 0 || hunk.new_remaining > 0;
            let starts_new_section = line.starts_with("diff --git ") || line.starts_with("@@ ");
            if !starts_new_section && expecting_body {
                if line.starts_with('\\') {
                    continue;
                }
                if let Some(rest) = line.strip_prefix(' ') {
                    hunk.old_cursor += 1;
                    hunk.old_remaining = hunk.old_remaining.saturating_sub(1);
                    hunk.new_remaining = hunk.new_remaining.saturating_sub(1);
                    hunk.lines.push(RawHunkLine::Context {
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
                    hunk.old_cursor += 1;
                    hunk.old_remaining = hunk.old_remaining.saturating_sub(1);
                    hunk.lines.push(RawHunkLine::Deleted {
                        text: rest.to_string(),
                    });
                    continue;
                }
                if line.is_empty() {
                    hunk.old_cursor += 1;
                    hunk.old_remaining = hunk.old_remaining.saturating_sub(1);
                    hunk.new_remaining = hunk.new_remaining.saturating_sub(1);
                    hunk.lines.push(RawHunkLine::Context {
                        text: String::new(),
                    });
                    continue;
                }
            }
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
                .ok_or_else(|| {
                    format!("patch line {patch_line}: hunk header appeared before `---`/`+++` file header")
                })?;
            let (old_start, old_count, new_count, function_hint) =
                parse_hunk_header(line, patch_line)?;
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
    }

    if let Some(done) = active.take() {
        flush_active_hunk(done, &mut out);
    }

    Ok(out)
}

fn parse_diff_path(raw: &str) -> Option<String> {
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

fn parse_hunk_header(
    line: &str,
    patch_line: usize,
) -> Result<(usize, usize, usize, Option<String>), String> {
    let malformed = || format!("patch line {patch_line}: malformed unified-diff hunk header `{line}`");
    let after_open = line.strip_prefix("@@ ").ok_or_else(malformed)?;
    let close_idx = after_open.find(" @@").ok_or_else(malformed)?;
    let range_spec = after_open[..close_idx].trim();
    let tail = after_open[close_idx + 3..].trim();
    let function_hint = if tail.is_empty() {
        None
    } else {
        Some(tail.to_string())
    };
    let mut parts = range_spec.split_whitespace();
    let old_part = parts.next().ok_or_else(malformed)?;
    let new_part = parts.next().ok_or_else(malformed)?;
    let (old_start, old_count) =
        parse_range_pair(old_part.strip_prefix('-').ok_or_else(malformed)?)
            .ok_or_else(malformed)?;
    let (_new_start, new_count) =
        parse_range_pair(new_part.strip_prefix('+').ok_or_else(malformed)?)
            .ok_or_else(malformed)?;
    Ok((old_start, old_count, new_count, function_hint))
}

fn parse_range_pair(spec: &str) -> Option<(usize, usize)> {
    if let Some((start_s, count_s)) = spec.split_once(',') {
        Some((start_s.parse::<usize>().ok()?, count_s.parse::<usize>().ok()?))
    } else {
        Some((spec.parse::<usize>().ok()?, 1))
    }
}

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

        let mut before: Vec<String> = lines[..group_start]
            .iter()
            .filter_map(|l| match l {
                RawHunkLine::Context { text, .. } | RawHunkLine::Deleted { text, .. } => {
                    Some(text.clone())
                }
                RawHunkLine::Added { .. } => None,
            })
            .collect();
        if before.len() > MAX_HUNK_CONTEXT_LINES {
            let trim_at = before.len() - MAX_HUNK_CONTEXT_LINES;
            before.drain(..trim_at);
        }

        let mut after_all: Vec<String> = lines[group_end..]
            .iter()
            .filter_map(|l| match l {
                RawHunkLine::Context { text, .. } | RawHunkLine::Deleted { text, .. } => {
                    Some(text.clone())
                }
                RawHunkLine::Added { .. } => None,
            })
            .take(MAX_HUNK_CONTEXT_LINES)
            .collect();

        let (anchor_line, after, line_hint) = if !after_all.is_empty() {
            let first = after_all.remove(0);
            (Some(first), after_all, Some(group_old_line))
        } else {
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

/// Deterministic 4-stage context anchor resolver (Exact -> WS-normalized ->
/// Fuzzy >= 0.60 -> Unmatched/Ambiguous refusal, NEVER silent stale-line fallback).
pub fn resolve_context_anchor<S: AsRef<str>>(
    source_lines: &[S],
    anchor: &ContextAnchor,
) -> AnchorResolution {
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

    let mut pattern: Vec<&str> = Vec::with_capacity(
        anchor.before.len() + usize::from(anchor.anchor.is_some()) + anchor.after.len(),
    );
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

    // Stage 4: Explicit drift refusal — never silently fall back to line_hint.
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
            _ => AnchorResolution::Exact {
                line: resolved_line,
            },
        },
        None => AnchorResolution::Ambiguous { candidates },
    }
}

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
        if context_total == 0 {
            return None;
        }
        for (idx, src_line) in norm_source.iter().enumerate() {
            let anchor_sim = normalized_line_similarity(src_line, target_anchor);
            if anchor_sim < FUZZY_ANCHOR_LINE_THRESHOLD {
                continue;
            }
            let (before_matched, before_sum) = match_before_context(norm_source, idx, &norm_before);
            let (after_matched, after_sum) =
                match_after_context(norm_source, idx + 1, &norm_after);
            let matched_context = before_matched + after_matched;
            if matched_context == 0 {
                continue;
            }
            let total_lines = context_total + 1;
            let matched_lines = 1 + matched_context;
            if matched_lines * 2 <= total_lines {
                continue;
            }
            let overall_score = (anchor_sim + before_sum + after_sum) / (total_lines as f64);
            if overall_score >= FUZZY_SCORE_THRESHOLD {
                scored.push((idx + 1, overall_score));
            }
        }
    } else {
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
                (idx + 1, norm_source.len())
            };
            let (before_matched, before_sum) =
                match_before_context(norm_source, before_end, &norm_before);
            let (after_matched, after_sum) =
                match_after_context(norm_source, after_start, &effective_after);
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

fn match_before_context(
    norm_source: &[String],
    before_end: usize,
    norm_before: &[String],
) -> (usize, f64) {
    if norm_before.is_empty() || before_end == 0 {
        return (0, 0.0);
    }
    let min_idx = before_end.saturating_sub(norm_before.len() + FUZZY_CONTEXT_SLACK);
    let mut upper = before_end;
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
            sim_sum += best_sim * 0.5;
            upper = upper.saturating_sub(1);
        }
    }
    (matched, sim_sum)
}

fn match_after_context(
    norm_source: &[String],
    after_start: usize,
    norm_after: &[String],
) -> (usize, f64) {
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
        for (pos, src_line) in norm_source.iter().enumerate().take(max_idx).skip(lower) {
            let sim = normalized_line_similarity(src_line, target);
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

fn normalize_ws(line: &str) -> String {
    line.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn normalized_line_similarity(a: &str, b: &str) -> f64 {
    if a == b {
        return 1.0;
    }
    if a.is_empty() || b.is_empty() {
        return 0.0;
    }
    let a_chars: Vec<char> = a.chars().collect();
    let b_chars: Vec<char> = b.chars().collect();
    let max_len = a_chars.len().max(b_chars.len());
    let dist = levenshtein(&a_chars, &b_chars);
    1.0 - (dist as f64 / max_len as f64)
}

fn levenshtein(a: &[char], b: &[char]) -> usize {
    let mut prev: Vec<usize> = (0..=b.len()).collect();
    let mut curr: Vec<usize> = vec![0; b.len() + 1];
    for (i, &ac) in a.iter().enumerate() {
        curr[0] = i + 1;
        for (j, &bc) in b.iter().enumerate() {
            let cost = usize::from(ac != bc);
            curr[j + 1] = (prev[j + 1] + 1).min(curr[j] + 1).min(prev[j] + cost);
        }
        std::mem::swap(&mut prev, &mut curr);
    }
    prev[b.len()]
}

// ---------------------------------------------------------------------------
// Patch added-line classification (@ct.send / @ct.recv / tracepoints)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PatchDirective {
    CorrelationMarker {
        direction: String,
        boundary_id: String,
        key: String,
        show: Option<String>,
        desc: Option<String>,
        format: Option<String>,
    },
    Tracepoint {
        expression: String,
    },
}

/// Parse an added line from a marker/tracepoint patch hunk.
///
/// Recognises `@ct.send(...)` / `@ct.recv(...)` correlation marker directives
/// inside any comment (`#`, `//`, `--`, `/*`) as well as `@ct.tracepoint(...)`
/// or `log(...)` expressions.
pub fn parse_patch_added_line(raw: &str) -> Option<PatchDirective> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    // Strip leading comment prefix if present.
    let body = trimmed
        .strip_prefix("//")
        .or_else(|| trimmed.strip_prefix('#'))
        .or_else(|| trimmed.strip_prefix("--"))
        .or_else(|| trimmed.strip_prefix("/*"))
        .unwrap_or(trimmed)
        .trim_end_matches("*/")
        .trim();

    if let Some(rest) = body
        .strip_prefix("@ct.send")
        .or_else(|| body.strip_prefix("@ct.recv"))
    {
        let direction = if body.starts_with("@ct.send") {
            "send"
        } else {
            "recv"
        };
        let inside = rest
            .trim()
            .strip_prefix('(')
            .and_then(|s| s.strip_suffix(')'))
            .unwrap_or(rest.trim());
        let (boundary_id, key, show, desc, format) = parse_marker_directive_args(inside);
        return Some(PatchDirective::CorrelationMarker {
            direction: direction.to_string(),
            boundary_id,
            key,
            show,
            desc,
            format,
        });
    }

    if let Some(rest) = body
        .strip_prefix("@ct.tracepoint")
        .or_else(|| body.strip_prefix("@ct.log"))
    {
        let expr = rest
            .trim()
            .strip_prefix('(')
            .and_then(|s| s.strip_suffix(')'))
            .unwrap_or(rest.trim())
            .trim();
        if !expr.is_empty() {
            return Some(PatchDirective::Tracepoint {
                expression: expr.to_string(),
            });
        }
    }

    if body.starts_with("log(") || !body.is_empty() {
        return Some(PatchDirective::Tracepoint {
            expression: body.to_string(),
        });
    }
    None
}

fn parse_marker_directive_args(
    inside: &str,
) -> (String, String, Option<String>, Option<String>, Option<String>) {
    let mut boundary_id = String::new();
    let mut key = String::new();
    let mut show = None;
    let mut desc = None;
    let mut format = None;
    let mut positional: Vec<String> = Vec::new();

    for part in split_top_level_commas(inside) {
        let p = part.trim();
        if p.is_empty() {
            continue;
        }
        if let Some((k, v)) = p.split_once('=') {
            let k = k.trim();
            let v = unquote_toml_string(v.trim());
            match k {
                "boundary" | "boundary_id" | "topic" => boundary_id = v,
                "key" => key = v,
                "show" => show = Some(v),
                "desc" | "description" => desc = Some(v),
                "format" => format = Some(v),
                _ => {}
            }
        } else {
            positional.push(unquote_toml_string(p));
        }
    }
    if boundary_id.is_empty() && !positional.is_empty() {
        boundary_id = positional.remove(0);
    }
    if key.is_empty() && !positional.is_empty() {
        key = positional.remove(0);
    }
    if boundary_id.is_empty() {
        boundary_id = "custom".to_string();
    }
    (boundary_id, key, show, desc, format)
}

fn split_top_level_commas(s: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let mut start = 0usize;
    let mut depth = 0usize;
    let mut in_quote: Option<char> = None;
    let mut escape = false;
    for (idx, ch) in s.char_indices() {
        if escape {
            escape = false;
            continue;
        }
        if let Some(q) = in_quote {
            if ch == '\\' {
                escape = true;
            } else if ch == q {
                in_quote = None;
            }
            continue;
        }
        match ch {
            '"' | '\'' => in_quote = Some(ch),
            '(' | '[' | '{' => depth += 1,
            ')' | ']' | '}' => depth = depth.saturating_sub(1),
            ',' if depth == 0 => {
                out.push(&s[start..idx]);
                start = idx + 1;
            }
            _ => {}
        }
    }
    out.push(&s[start..]);
    out
}

/// Extract a [`ContextAnchor`] from a daemon request's `anchorContext` / `line`
/// arguments.
pub fn context_anchor_from_args(args: &Value) -> Option<ContextAnchor> {
    let ctx = args.get("anchorContext").and_then(Value::as_object)?;
    let anchor = ctx
        .get("anchor")
        .and_then(Value::as_str)
        .map(str::to_string);
    let before = ctx
        .get("before")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();
    let after = ctx
        .get("after")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();
    let function_hint = ctx
        .get("functionHint")
        .or_else(|| ctx.get("function"))
        .and_then(Value::as_str)
        .map(str::to_string);
    let line_hint = ctx
        .get("lineHint")
        .or_else(|| args.get("line"))
        .and_then(Value::as_u64)
        .map(|v| v as usize);
    Some(ContextAnchor {
        before,
        anchor,
        after,
        function_hint,
        line_hint,
    })
}

// ---------------------------------------------------------------------------
// Schema-2 Macro Sourcemap & Generated Code queries
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct MacroPosition {
    #[serde(default)]
    file: String,
    #[serde(default)]
    line: i64,
    #[serde(default)]
    col: i64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct MacroExpansionRecord {
    #[serde(default)]
    path: String,
    #[serde(default)]
    first_line: i64,
    #[serde(default)]
    last_line: i64,
    #[serde(default = "default_macro_pos")]
    site: MacroPosition,
    #[serde(default)]
    name: String,
}

fn default_macro_pos() -> MacroPosition {
    MacroPosition {
        file: String::new(),
        line: 0,
        col: 0,
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct MacroSourcemapFile {
    #[serde(default)]
    schema: i64,
    #[serde(default)]
    expansions: Vec<MacroExpansionRecord>,
    #[serde(default)]
    expanded_filename: String,
    #[serde(default)]
    expanded_entries: HashMap<String, HashMap<String, i64>>,
}

fn load_macro_sourcemaps_from_dir(trace_path: &Path) -> Vec<(PathBuf, MacroSourcemapFile)> {
    let dir = if trace_path.is_file() {
        trace_path.parent().unwrap_or(trace_path)
    } else {
        trace_path
    };
    let mut out = Vec::new();
    let Ok(entries) = std::fs::read_dir(dir) else {
        return out;
    };
    for entry in entries.flatten() {
        let p = entry.path();
        if !p.is_file() {
            continue;
        }
        let fname = p
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("");
        if fname.starts_with("macro_sourcemap") && fname.ends_with(".json")
            && let Ok(text) = std::fs::read_to_string(&p)
            && let Ok(parsed) = serde_json::from_str::<MacroSourcemapFile>(&text)
            && parsed.schema == 2
        {
            out.push((dir.to_path_buf(), parsed));
        }
    }
    out
}

fn path_matches_loose(candidate: &str, requested: &str) -> bool {
    let c = candidate.replace('\\', "/");
    let r = requested.replace('\\', "/");
    c == r || c.ends_with(&format!("/{r}")) || r.ends_with(&format!("/{c}"))
}

/// Query macro expansions at `(path, line)` from schema-2 `macro_sourcemap*.json`.
///
/// Returns `Ok(Vec<Value>)` when a macro sourcemap exists for this trace, or
/// `Err(...)` when the trace carries no macro sourcemap at all.
pub fn query_macro_expansions(
    trace_path: &Path,
    path: &str,
    line: i64,
) -> Result<Vec<Value>, String> {
    let maps = load_macro_sourcemaps_from_dir(trace_path);
    if maps.is_empty() {
        return Err(format!(
            "no macro sourcemap available for trace {}",
            trace_path.display()
        ));
    }
    let mut expansions = Vec::new();
    for (dir, sm) in maps {
        let expanded_text = if !sm.expanded_filename.is_empty() {
            let p = Path::new(&sm.expanded_filename);
            let full = if p.is_absolute() {
                p.to_path_buf()
            } else {
                dir.join(p)
            };
            std::fs::read_to_string(full).ok()
        } else {
            None
        };
        let expanded_lines: Vec<&str> = expanded_text
            .as_deref()
            .map(|t| t.lines().collect())
            .unwrap_or_default();

        for (idx, exp) in sm.expansions.iter().enumerate() {
            let file_ok = path_matches_loose(&exp.site.file, path)
                || path_matches_loose(&exp.path, path);
            let line_ok = line <= 0 || exp.site.line == line;
            if !file_ok || !line_ok {
                continue;
            }
            let snippet = if !expanded_lines.is_empty() && exp.first_line > 0 {
                let start = (exp.first_line as usize).saturating_sub(1);
                let end = (exp.last_line.max(exp.first_line) as usize).min(expanded_lines.len());
                if start < end {
                    expanded_lines[start..end].join("\n")
                } else {
                    String::new()
                }
            } else {
                String::new()
            };
            expansions.push(json!({
                "name": exp.name,
                "callSite": {
                    "path": exp.site.file,
                    "line": exp.site.line,
                    "column": exp.site.col,
                },
                "expandedCode": snippet,
                "expandedLocation": {
                    "path": if exp.path.is_empty() { &sm.expanded_filename } else { &exp.path },
                    "line": exp.first_line,
                    "column": 0,
                },
                "depth": idx,
                "ticks": Value::Null,
            }));
        }
    }
    Ok(expansions)
}

/// Query generated code / sourcemap mapping for `(path, line)`.
pub fn query_generated_code(
    trace_path: &Path,
    path: &str,
    line: i64,
    language: &str,
) -> Result<Value, String> {
    let maps = load_macro_sourcemaps_from_dir(trace_path);
    for (dir, sm) in maps {
        for (orig_path, line_map) in &sm.expanded_entries {
            if !path_matches_loose(orig_path, path) {
                continue;
            }
            if let Some(&gen_line) = line_map.get(&line.to_string()) {
                let gen_path = if sm.expanded_filename.is_empty() {
                    orig_path.clone()
                } else {
                    sm.expanded_filename.clone()
                };
                let full_gen = {
                    let p = Path::new(&gen_path);
                    if p.is_absolute() {
                        p.to_path_buf()
                    } else {
                        dir.join(p)
                    }
                };
                let gen_text = std::fs::read_to_string(&full_gen)
                    .ok()
                    .and_then(|t| {
                        t.lines()
                            .nth((gen_line.max(1) as usize).saturating_sub(1))
                            .map(str::to_string)
                    })
                    .unwrap_or_default();
                return Ok(json!({
                    "sourceLocation": { "path": path, "line": line, "column": 0 },
                    "generatedPath": gen_path,
                    "generatedLine": gen_line,
                    "generatedText": gen_text,
                    "language": language,
                    "mappings": [{
                        "sourceLine": line,
                        "generatedLine": gen_line,
                    }],
                    "ticks": Value::Null,
                }));
            }
        }
    }

    Err(format!(
        "no sourcemap or generated code mapping available for {path}:{line}"
    ))
}

// ---------------------------------------------------------------------------
// Branch coverage computation over `ct/load-step-lines` results
// ---------------------------------------------------------------------------

/// Compute a `BranchCoverage` response body from a `ct/load-step-lines`
/// `results` array and optional recorded source text.
pub fn compute_branch_coverage(
    requested_path: &str,
    requested_function: Option<&str>,
    step_lines: &[Value],
    source_text: Option<&str>,
) -> Value {
    let mut line_hits: BTreeMap<usize, usize> = BTreeMap::new();
    let mut line_texts: BTreeMap<usize, String> = BTreeMap::new();

    for step in step_lines {
        let Some(loc) = step.get("location") else {
            continue;
        };
        let step_path = loc
            .get("path")
            .and_then(Value::as_str)
            .unwrap_or("");
        let hl_path = loc
            .get("highLevelPath")
            .and_then(Value::as_str)
            .unwrap_or("");
        let matches_path = (!step_path.is_empty() && path_matches_loose(step_path, requested_path))
            || (!hl_path.is_empty() && path_matches_loose(hl_path, requested_path));
        if !matches_path {
            continue;
        }
        if let Some(fn_filter) = requested_function {
            let fn_name = loc
                .get("functionName")
                .and_then(Value::as_str)
                .unwrap_or("");
            let hl_fn = loc
                .get("highLevelFunctionName")
                .and_then(Value::as_str)
                .unwrap_or("");
            if fn_name != fn_filter
                && hl_fn != fn_filter
                && !fn_name.ends_with(&format!("::{fn_filter}"))
            {
                continue;
            }
        }
        let line = loc
            .get("line")
            .and_then(Value::as_u64)
            .unwrap_or(0) as usize;
        if line > 0 {
            *line_hits.entry(line).or_insert(0) += 1;
            if let Some(src_line) = step.get("sourceLine").and_then(Value::as_str)
                && !src_line.is_empty()
                && src_line != "<not readable>"
            {
                line_texts
                    .entry(line)
                    .or_insert_with(|| src_line.to_string());
            }
        }
    }

    // Collect candidate conditional branch lines from recorded source text
    // (when available) or from executed step `sourceLine` text.
    let mut candidate_branches: BTreeMap<usize, String> = BTreeMap::new();
    if let Some(text) = source_text {
        for (idx, src_line) in text.lines().enumerate() {
            let line_no = idx + 1;
            if is_conditional_branch_line(src_line) {
                candidate_branches.insert(line_no, src_line.trim().to_string());
            }
        }
    }
    for (&line_no, src_line) in &line_texts {
        if is_conditional_branch_line(src_line) {
            candidate_branches
                .entry(line_no)
                .or_insert_with(|| src_line.trim().to_string());
        }
    }

    let mut branches: Vec<Value> = Vec::new();
    let mut missed_lines: Vec<usize> = Vec::new();
    let mut covered_branches: usize = 0;

    for (line_no, cond) in &candidate_branches {
        let cond_hits = line_hits.get(line_no).copied().unwrap_or(0);
        // Heuristic: the next line (`line_no + 1`) being executed indicates
        // the taken body ran at least once; hits on `line_no` without body
        // entry count as not-taken.
        let body_hits = line_hits.get(&(line_no + 1)).copied().unwrap_or(0);
        let taken_count = if body_hits > 0 {
            body_hits.min(cond_hits.max(1))
        } else if cond_hits > 0 && source_text.is_none() {
            cond_hits
        } else {
            0
        };
        let not_taken_count = cond_hits.saturating_sub(taken_count);
        if taken_count > 0 || cond_hits > 0 {
            covered_branches += 1;
        } else {
            missed_lines.push(*line_no);
        }
        branches.push(json!({
            "line": line_no,
            "branchId": format!("b-{line_no}"),
            "takenCount": taken_count,
            "notTakenCount": not_taken_count,
            "condition": cond,
        }));
    }

    json!({
        "path": requested_path,
        "function": requested_function,
        "totalBranches": branches.len(),
        "coveredBranches": covered_branches,
        "missedLines": missed_lines,
        "branches": branches,
    })
}

fn is_conditional_branch_line(line: &str) -> bool {
    let trimmed = line.trim();
    if trimmed.is_empty()
        || trimmed.starts_with('#')
        || trimmed.starts_with("//")
        || trimmed.starts_with("/*")
        || trimmed.starts_with('*')
    {
        return false;
    }
    for kw in ["if ", "if(", "elif ", "else if ", "else if(", "while ", "while(", "match ", "switch ", "case "] {
        if trimmed.starts_with(kw) {
            return true;
        }
    }
    false
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_recording_with_its_copy_answers_the_same_whatever_the_host_reads() {
        let dir = tempfile::tempdir().unwrap();
        let trace = dir.path().join("trace");
        std::fs::create_dir_all(trace.join("files/src")).unwrap();
        std::fs::write(trace.join("files/src/app.py"), "print('copy')\n").unwrap();
        let roots = vec![trace.clone()];
        let known = vec!["src/app.py".to_string()];
        let refused = read_source_for_roots("src/app.py", &roots, &known, HostSourceReads::Refused);
        let allowed = read_source_for_roots("src/app.py", &roots, &known, HostSourceReads::Allowed);
        assert_eq!(refused.as_ref().map(|(_, t)| t.as_str()), Some("print('copy')\n"));
        assert_eq!(refused, allowed);
    }

    #[test]
    fn a_recording_without_its_copy_is_read_from_the_host_only_when_allowed() {
        let dir = tempfile::tempdir().unwrap();
        let trace = dir.path().join("trace");
        std::fs::create_dir_all(&trace).unwrap();
        let host_file = dir.path().join("host/app.py");
        std::fs::create_dir_all(host_file.parent().unwrap()).unwrap();
        std::fs::write(&host_file, "print('host')\n").unwrap();
        let named = host_file.to_string_lossy().to_string();
        let roots = vec![trace];
        let known = vec![named.clone()];
        assert_eq!(read_source_for_roots(&named, &roots, &known, HostSourceReads::Refused), None);
        let allowed = read_source_for_roots(&named, &roots, &known, HostSourceReads::Allowed);
        assert_eq!(allowed.map(|(_, t)| t), Some("print('host')\n".to_string()));
    }

    #[test]
    fn parses_multi_client_session_toml() {
        let toml = r#"
version = 1

[[trace]]
recording_id = "01900000-0000-7000-8000-000000000001"
path = "./cl_0_nimbus"
role = "nimbus-cl"
default_thread_prefix = "cl_0_nimbus"

[[trace]]
recording_id = "01900000-0000-7000-8000-000000000002"
path = "./el_0_geth"
role = "geth-el-0"
default_thread_prefix = "el_0_geth"

[correlation]
correlation_index_mode = "eager"
"#;
        let info = SessionManifestInfo::parse(toml, PathBuf::from("/tmp/sess")).unwrap();
        assert_eq!(info.version, 1);
        assert_eq!(info.traces.len(), 2);
        assert_eq!(info.traces[0].role, "nimbus-cl");
        assert_eq!(
            info.traces[0].recording_id,
            "01900000-0000-7000-8000-000000000001"
        );
        assert_eq!(info.traces[1].role, "geth-el-0");
    }

    #[test]
    fn patch_anchor_exact_shifted_fuzzy_and_drift() {
        let source = vec![
            "fn process(x: i32) {",
            "    let a = x + 1;",
            "    if a > 10 {",
            "        send_request(a);",
            "    }",
            "    log_done(a);",
            "}",
        ];

        // Exact match.
        let exact_anchor = ContextAnchor {
            before: vec!["    if a > 10 {".to_string()],
            anchor: Some("        send_request(a);".to_string()),
            after: vec!["    }".to_string()],
            function_hint: Some("process".to_string()),
            line_hint: Some(4),
        };
        assert_eq!(
            resolve_context_anchor(&source, &exact_anchor),
            AnchorResolution::Exact { line: 4 }
        );

        // Shifted match (line_hint = 10 -> resolved line 4).
        let shifted_anchor = ContextAnchor {
            line_hint: Some(10),
            ..exact_anchor.clone()
        };
        assert_eq!(
            resolve_context_anchor(&source, &shifted_anchor),
            AnchorResolution::Shifted {
                original_line: 10,
                resolved_line: 4,
                delta: -6,
            }
        );

        // Unmatched drift (never silently falls back to line_hint!).
        let drifted = ContextAnchor {
            before: vec!["    completely_deleted_guard();".to_string()],
            anchor: Some("    nonexistent_call(z);".to_string()),
            after: vec!["    also_gone();".to_string()],
            function_hint: None,
            line_hint: Some(4),
        };
        assert!(matches!(
            resolve_context_anchor(&source, &drifted),
            AnchorResolution::Unmatched { .. }
        ));

        // Ambiguous duplicate lines with no hint.
        let dup_source = vec!["    emit();", "    work();", "    emit();"];
        let ambig = ContextAnchor {
            before: vec![],
            anchor: Some("    emit();".to_string()),
            after: vec![],
            function_hint: None,
            line_hint: None,
        };
        assert_eq!(
            resolve_context_anchor(&dup_source, &ambig),
            AnchorResolution::Ambiguous {
                candidates: vec![1, 3]
            }
        );
    }

    #[test]
    fn parses_unified_diff_and_directives() {
        let diff = "\
--- a/src/api.py
+++ b/src/api.py
@@ -2,4 +2,5 @@ def handle(req):
     user = req.user
+    # @ct.send(http, key=req.id, show=user)
     send_to_worker(req)
     return ok
";
        let hunks = parse_unified_diff(diff).unwrap();
        assert_eq!(hunks.len(), 1);
        assert_eq!(hunks[0].path, "src/api.py");
        assert_eq!(hunks[0].anchor.anchor.as_deref(), Some("    send_to_worker(req)"));
        assert_eq!(hunks[0].added_lines.len(), 1);

        let dir = parse_patch_added_line(&hunks[0].added_lines[0]).unwrap();
        assert_eq!(
            dir,
            PatchDirective::CorrelationMarker {
                direction: "send".to_string(),
                boundary_id: "http".to_string(),
                key: "req.id".to_string(),
                show: Some("user".to_string()),
                desc: None,
                format: None,
            }
        );
    }

    #[test]
    fn computes_branch_coverage_from_step_lines() {
        let source = "\
def check(x):
    if x > 0:
        return 1
    if x < -10:
        return -1
    return 0
";
        let steps = vec![
            json!({"location": {"path": "src/app.py", "line": 2, "functionName": "check"}, "sourceLine": "    if x > 0:"}),
            json!({"location": {"path": "src/app.py", "line": 3, "functionName": "check"}, "sourceLine": "        return 1"}),
        ];
        let cov = compute_branch_coverage("src/app.py", Some("check"), &steps, Some(source));
        assert_eq!(cov["totalBranches"], 2);
        assert_eq!(cov["coveredBranches"], 1);
        assert_eq!(cov["missedLines"], json!([4]));
    }
}
