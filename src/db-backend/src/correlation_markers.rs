//! M25 — Correlation markers (tracepoint-based; no protocol shims).
//!
//! Canonical spec:
//! [`codetracer-specs/GUI/Debugging-Features/Correlation-Markers.md`].
//! Milestone catalogue: M25 in
//! [`codetracer-specs/Planned-Features/Value-Origin-Tracking.milestones.org`].
//!
//! # What this module owns
//!
//! - The [`MarkerDecl`] / [`MarkerDirection`] schema (§1 of the spec).
//!   The marker rides on the existing tracepoint event mechanism —
//!   **no new `TraceLowLevelEvent` variant is introduced**. The marker
//!   metadata travels alongside the tracepoint payload as
//!   `correlation_marker_id` + the marker fields.
//! - The comment scanner (§3.1) — turns a per-language `codetracer:`
//!   comment line into a `MarkerDecl`. The grammar itself is
//!   language-agnostic; per-language behaviour is the comment prefix
//!   the host language uses (table in §2.1 of the spec).
//! - The TOML authoring path (§2.3) — `.codetracer/correlation-markers.toml`
//!   produces the same [`MarkerDecl`] shape as the comment path.
//!
//! # What this module does NOT own
//!
//! - The hidden-tracepoint registration / source-location indexing
//!   work lives in [`crate::event_db`] (extended with a
//!   `(source_location, step)` lookup) and the production tracepoint
//!   evaluator. M25 reaches into the event_db via `MarkerPayload` —
//!   see [`MarkerPayload::encode`] for the on-the-wire shape.
//! - The pairing index (§3.3) lives in
//!   [`crate::correlation_index`]; it consumes `MarkerEventView`s
//!   built from cached tracepoint firings.
//! - The Event Log surface (§5) ships in M25b.
//!
//! # Per-language comment prefix table (spec §2.1)
//!
//! M25 ships the Python prefix end-to-end. The full per-language
//! table lives in [`LANGUAGE_COMMENT_PREFIXES`] so each subsequent
//! language addition is a 1-row change rather than a code-shape
//! change.

#![allow(clippy::expect_used)]

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::patch_anchor::{AnchorResolution, ContextAnchor, parse_unified_diff, resolve_context_anchor};

/// Direction of a correlation marker. Spec §2: send-side fires before
/// a value crosses a boundary; recv-side fires when it lands on the
/// other side. Two markers pair when they share `(boundary_id, key)`
/// with opposite directions.
///
/// Phase-2 Sequence Diagram primitives:
/// - `Milestone`: project-configured point-in-time divider (e.g. epoch/slot/phase
///   boundary) rendered as a full-width horizontal divider across all lifelines.
/// - `SpanStart` / `SpanEnd`: paired lifeline activation / computational span
///   boundaries correlated by `(recording_id, boundary_id, key)`.
/// - `Note`: compact inline point annotation pinned to one participant lifeline.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MarkerDirection {
    Send,
    Recv,
    Milestone,
    SpanStart,
    SpanEnd,
    Note,
}

impl MarkerDirection {
    /// Parse the `<direction>` token from a comment line or TOML
    /// entry. Spec §2.1 mandates lower-case `send` / `recv` / `milestone` /
    /// `span_start` / `span_end` / `note`; the parser is strict so a
    /// misspelled `Send` (capitalised) hits the skip-and-diagnose path rather
    /// than silently turning into a `Send` marker.
    pub fn parse(token: &str) -> Option<Self> {
        match token {
            "send" => Some(Self::Send),
            "recv" => Some(Self::Recv),
            "milestone" => Some(Self::Milestone),
            "span_start" => Some(Self::SpanStart),
            "span_end" => Some(Self::SpanEnd),
            "note" => Some(Self::Note),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Send => "send",
            Self::Recv => "recv",
            Self::Milestone => "milestone",
            Self::SpanStart => "span_start",
            Self::SpanEnd => "span_end",
            Self::Note => "note",
        }
    }

    /// Opposite-direction counterpart used by the pairing index when
    /// looking up the other side of a (boundary_id, key) match.
    /// `Milestone` and `Note` are unpaired point markers and map to themselves.
    pub fn opposite(self) -> Self {
        match self {
            Self::Send => Self::Recv,
            Self::Recv => Self::Send,
            Self::Milestone => Self::Milestone,
            Self::SpanStart => Self::SpanEnd,
            Self::SpanEnd => Self::SpanStart,
            Self::Note => Self::Note,
        }
    }

    /// Whether the `key` field is optional for this marker direction.
    pub fn allows_empty_key(self) -> bool {
        matches!(self, Self::Milestone | Self::Note | Self::SpanStart | Self::SpanEnd)
    }
}

/// Optional render hint per spec §5.2. Currently accepted spellings:
/// `text`, `json`, `hex`, `summary:<n>`. We keep the spec form as a
/// `String` so M25b's Event Log renderer (which owns the actual
/// rendering rules) can re-parse without coupling.
pub type MarkerFormatSpec = String;

/// Function-relative placement for TOML markers (`at = "entry" | "return"`),
/// per spec §2.3.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MarkerAttachmentPoint {
    Entry,
    Return,
}

impl MarkerAttachmentPoint {
    pub fn parse(token: &str) -> Option<Self> {
        match token {
            "entry" => Some(Self::Entry),
            "return" => Some(Self::Return),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Entry => "entry",
            Self::Return => "return",
        }
    }
}

/// Delivery semantics declared in `.codetracer/correlation-markers.toml` (§2.3)
/// for streaming undelivered-message detection.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DeliveryMode {
    #[default]
    PointToPoint,
    Multicast,
    FireAndForget,
}

impl DeliveryMode {
    pub fn parse(token: &str) -> Option<Self> {
        match token {
            "point_to_point" => Some(Self::PointToPoint),
            "multicast" => Some(Self::Multicast),
            "fire_and_forget" => Some(Self::FireAndForget),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::PointToPoint => "point_to_point",
            Self::Multicast => "multicast",
            Self::FireAndForget => "fire_and_forget",
        }
    }
}

/// Explicit delivery contract attached to a correlation marker (spec §2.3).
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct DeliveryContract {
    #[serde(default)]
    pub delivery: DeliveryMode,
    #[serde(default)]
    pub expected_roles: Vec<String>,
    #[serde(default)]
    pub timeout_ms: Option<u64>,
}

/// One declared correlation marker — the output of the scanner per
/// spec §3.1.  Source-location-keyed; the marker's hidden tracepoint
/// is registered at `(location.path, location.line)` by the M25
/// integration layer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MarkerDecl {
    pub boundary_id: String,
    pub direction: MarkerDirection,
    pub key_text: String,
    /// Optional separate display payload (§3.4). When `None` the
    /// renderer falls back to the key value.
    pub show_text: Option<String>,
    pub description: Option<String>,
    pub format: Option<MarkerFormatSpec>,
    pub location: MarkerLocation,
    /// Optional function-relative attachment point (`entry` / `return`) from TOML §2.3.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<MarkerAttachmentPoint>,
    /// Optional drift-resistant context anchor from TOML §2.3 or patch overlay §2.3a.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_anchor: Option<ContextAnchor>,
    /// Optional delivery contract (`delivery`, `expected_roles`, `timeout_ms`) from TOML §2.3.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delivery_contract: Option<DeliveryContract>,
}

/// Source-location pin for a [`MarkerDecl`]. Kept as a separate type
/// from [`crate::task::SourceLocation`] so the marker schema can
/// evolve (e.g. carrying a column or a function name from the TOML
/// path) without touching every tracepoint consumer.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MarkerLocation {
    pub path: String,
    pub line: usize,
}

impl MarkerLocation {
    pub fn new(path: impl Into<String>, line: usize) -> Self {
        Self {
            path: path.into(),
            line,
        }
    }
}

/// Payload embedded in a tracepoint firing for a hidden marker
/// tracepoint. Stored as JSON inside the existing
/// `ProgramEvent.metadata` slot — the marker rides on the existing
/// tracepoint event mechanism per spec §1.  M25b decodes this back to
/// a `MarkerEventView` for the Event Log surface; M29 decodes the
/// same payload for the cross-process origin chain.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MarkerPayload {
    /// Stable id of the originating `MarkerDecl`. Indexes into the
    /// scanner's emitted list; the index is also the
    /// `correlation_marker_id` in the Event Log surface.
    pub marker_id: usize,
    pub boundary_id: String,
    pub direction: MarkerDirection,
    /// Textual form of the `key=<expr>` declaration. Kept alongside
    /// the evaluated `key_value` so diagnostics can show "key
    /// `envelope.id`" rather than just the value.
    pub key_text: String,
    pub key_value: String,
    /// Textual form of the optional `show=<expr>` declaration.
    pub show_text: Option<String>,
    /// Evaluated `show=<expr>` value. `None` means show falls back to
    /// the key value per spec §3.4.
    pub show_value: Option<String>,
    pub description: Option<String>,
    pub format: Option<MarkerFormatSpec>,
}

impl MarkerPayload {
    /// Encode the payload as a JSON string suitable for stashing into
    /// the tracepoint event's `metadata` slot. The decode side
    /// ([`MarkerPayload::decode`]) is the canonical inverse and is
    /// exercised in the test suite.
    pub fn encode(&self) -> String {
        serde_json::to_string(self).unwrap_or_default()
    }

    /// Decode a marker payload from the tracepoint event metadata
    /// slot. Returns `None` when the slot is empty or carries a non-
    /// marker payload — the consumer treats `None` as "not a marker
    /// firing" and falls through to ordinary tracepoint handling.
    pub fn decode(metadata: &str) -> Option<Self> {
        if metadata.is_empty() {
            return None;
        }
        serde_json::from_str(metadata).ok()
    }
}

/// Per-language comment prefix table from spec §2.1. The marker
/// grammar itself is language-agnostic; this table is the only
/// language-aware piece of the scanner. M25 ships the Python prefix
/// end-to-end (the spec-mandated primary path) and the table is
/// trivially extensible to the other languages — each new row is one
/// entry here plus a per-language test row in
/// `test_marker_comment_scanner`.
pub const LANGUAGE_COMMENT_PREFIXES: &[(&str, &[&str])] = &[
    // Languages whose comments start with `#` (Python, Ruby, shell,
    // YAML, TOML, Nim's hash-comment dialect). M25 ships Python end-
    // to-end; the others fall out trivially because the marker
    // grammar is language-agnostic once the comment is identified.
    ("py", &["#"]),
    ("rb", &["#"]),
    ("sh", &["#"]),
    ("bash", &["#"]),
    ("yaml", &["#"]),
    ("yml", &["#"]),
    ("toml", &["#"]),
    // Languages whose comments start with `//` (C, C++, Rust, Go,
    // Java, Swift, JavaScript, TypeScript). Nim accepts both `#` and
    // `//` in the spec but the table only handles the `#` form here
    // because the rest of the Nim toolchain treats `//` as a
    // mathematical operator; consumers wanting both spellings emit
    // the `#` form via [`MarkerDecl`] and rely on Nim's `#` parser.
    ("c", &["//"]),
    ("h", &["//"]),
    ("cc", &["//"]),
    ("cpp", &["//"]),
    ("cxx", &["//"]),
    ("hpp", &["//"]),
    ("rs", &["//"]),
    ("go", &["//"]),
    ("cs", &["//"]),
    ("java", &["//"]),
    ("swift", &["//"]),
    ("js", &["//"]),
    ("mjs", &["//"]),
    ("jsx", &["//"]),
    ("ts", &["//"]),
    ("tsx", &["//"]),
    ("nim", &["#"]),
    // HTML / XML
    ("html", &["<!--"]),
    ("htm", &["<!--"]),
    ("xml", &["<!--"]),
    // Erlang / Elixir
    ("erl", &["%"]),
    ("ex", &["#"]),
    ("exs", &["#"]),
    // Pascal / Ada
    ("pas", &["//"]),
    ("pp", &["//"]),
    ("adb", &["--"]),
    ("ads", &["--"]),
];

/// Return the list of comment-prefix tokens for a path. Used by the
/// scanner to decide which lines to feed to the marker grammar.
pub fn comment_prefixes_for_path(path: &Path) -> &'static [&'static str] {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    for (extension, prefixes) in LANGUAGE_COMMENT_PREFIXES {
        if *extension == ext.as_str() {
            return prefixes;
        }
    }
    // Default to no prefixes — the scanner skips files whose
    // extension is unknown. Skip-and-diagnose at the caller.
    &[]
}

/// Errors raised by [`MarkerDecl::parse_comment`] when a line claims
/// to be a `codetracer:` marker but its body cannot be parsed. The
/// scanner translates these into per-file diagnostics surfaced in the
/// session-load banner; well-formed markers in the same file
/// continue to load.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MarkerParseError {
    /// The line is not a `codetracer:` clause (no marker tag,
    /// non-marker comment, etc). Used as the "skip silently" signal.
    NotAMarker,
    MissingDirection,
    UnknownDirection(String),
    MissingBoundaryId,
    UnterminatedQuotedString,
    MissingKeyField,
    UnknownField(String),
    MalformedField(String),
    /// Informational diagnostic: context anchor shifted cleanly across edits.
    AnchorShifted {
        original_line: usize,
        resolved_line: usize,
        delta: isize,
    },
    /// Soft warning: context anchor matched fuzzily (score in thousandths, e.g. 750 = 75.0%).
    AnchorFuzzy {
        original_line: usize,
        resolved_line: usize,
        score_millis: u16,
    },
    /// Drift error: multiple candidate lines matched equally; marker skipped.
    AnchorAmbiguous {
        candidates: Vec<usize>,
    },
    /// Drift error: target code was deleted/refactored beyond threshold; marker skipped.
    AnchorUnmatched {
        reason: String,
    },
    /// Unified-diff patch syntax error.
    PatchParse(String),
    /// Patch hunk referenced a source file unavailable via `source_lookup`.
    MissingSourceFile(String),
}

impl std::fmt::Display for MarkerParseError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotAMarker => write!(f, "not a codetracer marker comment"),
            Self::MissingDirection => write!(f, "marker missing direction (`send` or `recv`)"),
            Self::UnknownDirection(t) => write!(f, "marker has unknown direction `{t}`"),
            Self::MissingBoundaryId => write!(f, "marker missing quoted boundary id"),
            Self::UnterminatedQuotedString => write!(f, "marker has unterminated quoted string"),
            Self::MissingKeyField => write!(f, "marker missing mandatory `key=` field"),
            Self::UnknownField(n) => write!(f, "marker has unknown field `{n}`"),
            Self::MalformedField(detail) => write!(f, "marker has malformed field: {detail}"),
            Self::AnchorShifted {
                original_line,
                resolved_line,
                delta,
            } => write!(
                f,
                "context anchor shifted by {delta:+} lines (line {original_line} -> {resolved_line})"
            ),
            Self::AnchorFuzzy {
                original_line,
                resolved_line,
                score_millis,
            } => write!(
                f,
                "context anchor resolved via fuzzy match ({:.1}%, line {original_line} -> {resolved_line})",
                f64::from(*score_millis) / 10.0
            ),
            Self::AnchorAmbiguous { candidates } => {
                write!(f, "context anchor is ambiguous across lines {candidates:?}")
            }
            Self::AnchorUnmatched { reason } => write!(f, "context anchor drifted (unmatched): {reason}"),
            Self::PatchParse(msg) => write!(f, "patch parse error: {msg}"),
            Self::MissingSourceFile(path) => write!(f, "patch target source file not found: `{path}`"),
        }
    }
}

impl std::error::Error for MarkerParseError {}

impl MarkerDecl {
    /// Parse a single marker comment line against the marker grammar
    /// from spec §2.1:
    ///
    /// ```text
    /// <prefix> codetracer: <direction> "<boundary_id>" <field>*
    /// ```
    ///
    /// `line` is the **raw source line**; `prefix` is the comment
    /// lead-in for the host language (`#`, `//`, `--`, `<!--`, `%`).
    /// The body parser is language-agnostic — once the comment
    /// boundary is identified the grammar is the same for every
    /// language. Returns `Err(NotAMarker)` when the line is not a
    /// `codetracer:` clause at all (silent skip); other variants
    /// carry diagnostic detail surfaced in the session-load banner
    /// per spec §9.
    pub fn parse_comment(line: &str, prefix: &str, location: MarkerLocation) -> Result<Self, MarkerParseError> {
        let trimmed = line.trim();
        // Identify the comment prefix at the start of the trimmed line.
        let after_prefix = trimmed.strip_prefix(prefix).ok_or(MarkerParseError::NotAMarker)?;
        let body = after_prefix.trim_start();
        // For HTML-style multi-line comments, allow the `-->` close.
        let body = body.trim_end_matches("-->").trim_end_matches("*/").trim();
        let body = body
            .strip_prefix("codetracer:")
            .ok_or(MarkerParseError::NotAMarker)?
            .trim();
        parse_marker_body(body, location)
    }
}

/// Parse the body of a `codetracer:` clause — everything after the
/// `codetracer:` keyword. Public so the TOML loader can reuse the
/// field parser for the `key=<expr>` / `show=<expr>` / `desc=…` /
/// `format=…` fields. (The TOML loader does field-by-field assembly
/// directly, but parameterising the field parser keeps the grammar a
/// single source of truth.)
pub(crate) fn parse_marker_body(body: &str, location: MarkerLocation) -> Result<MarkerDecl, MarkerParseError> {
    let mut tokens = Tokenizer::new(body);

    let direction_tok = tokens.next_token()?.ok_or(MarkerParseError::MissingDirection)?;
    let direction = MarkerDirection::parse(&direction_tok)
        .ok_or_else(|| MarkerParseError::UnknownDirection(direction_tok.clone()))?;

    let boundary_id = tokens.next_quoted()?.ok_or(MarkerParseError::MissingBoundaryId)?;

    let mut key_text: Option<String> = None;
    let mut show_text: Option<String> = None;
    let mut description: Option<String> = None;
    let mut format: Option<MarkerFormatSpec> = None;

    while let Some((name, value)) = tokens.next_field()? {
        match name.as_str() {
            "key" => key_text = Some(value),
            "show" => show_text = Some(value),
            "desc" | "description" => description = Some(value),
            "format" => format = Some(value),
            other => return Err(MarkerParseError::UnknownField(other.to_string())),
        }
    }

    let key_text = match key_text {
        Some(k) => k,
        None if direction.allows_empty_key() => String::new(),
        None => return Err(MarkerParseError::MissingKeyField),
    };

    Ok(MarkerDecl {
        boundary_id,
        direction,
        key_text,
        show_text,
        description,
        format,
        location,
        at: None,
        context_anchor: None,
        delivery_contract: None,
    })
}

/// Hand-rolled tokenizer for the marker body. We deliberately avoid
/// pulling in `nom` / `combine` / `regex` here — the grammar is small
/// and a focused tokenizer keeps the diagnostic surface tight.
struct Tokenizer<'a> {
    rest: &'a str,
}

impl<'a> Tokenizer<'a> {
    fn new(rest: &'a str) -> Self {
        Self { rest }
    }

    fn skip_ws(&mut self) {
        self.rest = self.rest.trim_start();
    }

    fn next_token(&mut self) -> Result<Option<String>, MarkerParseError> {
        self.skip_ws();
        if self.rest.is_empty() {
            return Ok(None);
        }
        let end = self
            .rest
            .find(|c: char| c.is_whitespace() || c == '"' || c == '=')
            .unwrap_or(self.rest.len());
        let tok = self.rest[..end].to_string();
        self.rest = &self.rest[end..];
        Ok(Some(tok))
    }

    fn next_quoted(&mut self) -> Result<Option<String>, MarkerParseError> {
        self.skip_ws();
        if !self.rest.starts_with('"') {
            return Ok(None);
        }
        self.rest = &self.rest[1..];
        let end = self.rest.find('"').ok_or(MarkerParseError::UnterminatedQuotedString)?;
        let value = self.rest[..end].to_string();
        self.rest = &self.rest[end + 1..];
        Ok(Some(value))
    }

    fn next_field(&mut self) -> Result<Option<(String, String)>, MarkerParseError> {
        self.skip_ws();
        if self.rest.is_empty() {
            return Ok(None);
        }
        let eq_pos = self.rest.find('=').ok_or_else(|| {
            MarkerParseError::MalformedField(format!("expected `name=value`, found `{}`", self.rest.trim_end()))
        })?;
        let name = self.rest[..eq_pos].trim().to_string();
        self.rest = &self.rest[eq_pos + 1..];
        if name.is_empty() {
            return Err(MarkerParseError::MalformedField("empty field name".to_string()));
        }
        // Value may be quoted (`desc="..."`) or unquoted (`key=msg.id`).
        let value = if self.rest.starts_with('"') {
            self.next_quoted()?
                .ok_or_else(|| MarkerParseError::MalformedField(format!("missing value for `{name}`")))?
        } else {
            self.skip_ws();
            // Unquoted values are terminated by whitespace or the
            // next `<name>=` token. We walk forward until the next
            // whitespace + `=` shape to absorb expressions like
            // `msg.id + 1`.
            let mut end = self.rest.len();
            let bytes = self.rest.as_bytes();
            let mut i = 0;
            while i < bytes.len() {
                let c = bytes[i] as char;
                if c.is_whitespace() {
                    // Peek ahead: if we see `<name>=` after the
                    // whitespace, this value terminates.
                    let after = self.rest[i..].trim_start();
                    if after.is_empty() {
                        end = i;
                        break;
                    }
                    // Look for `<ident>=` to decide if this whitespace
                    // ends the current value.
                    let ident_end = after
                        .find(|ch: char| !(ch.is_alphanumeric() || ch == '_'))
                        .unwrap_or(after.len());
                    if ident_end > 0 && after[ident_end..].starts_with('=') {
                        end = i;
                        break;
                    }
                }
                i += 1;
            }
            let value = self.rest[..end].trim().to_string();
            self.rest = &self.rest[end..];
            value
        };
        Ok(Some((name, value)))
    }
}

// ---------------------------------------------------------------------------
// Comment scanner
// ---------------------------------------------------------------------------

/// One diagnostic emitted by the scanner when a `codetracer:` clause
/// fails to parse. Surfaced in the session-load banner per spec §9.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MarkerDiagnostic {
    pub path: PathBuf,
    pub line: usize,
    pub error: MarkerParseError,
}

/// Output of [`scan_file_for_markers`] / [`MarkerScanner::scan`] —
/// the markers that parsed cleanly plus any per-line diagnostics.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct ScanResult {
    pub markers: Vec<MarkerDecl>,
    pub diagnostics: Vec<MarkerDiagnostic>,
}

impl ScanResult {
    pub fn merge(&mut self, other: ScanResult) {
        self.markers.extend(other.markers);
        self.diagnostics.extend(other.diagnostics);
    }
}

/// Scan a single source file for `codetracer:` marker comments. Uses
/// the per-language comment prefix table from spec §2.1 to identify
/// candidate lines, then runs the language-agnostic marker grammar.
///
/// One marker per parsed clause — spec §2.1 allows multiple markers
/// on the same source line (e.g. a synchronous round-trip that's
/// both a send-side and a recv-side boundary).
pub fn scan_file_for_markers(path: &Path, source: &str) -> ScanResult {
    let prefixes = comment_prefixes_for_path(path);
    if prefixes.is_empty() {
        return ScanResult::default();
    }
    let mut out = ScanResult::default();
    for (lineno_zero, raw_line) in source.lines().enumerate() {
        let line_number = lineno_zero + 1;
        // A single source line can carry multiple comments — e.g.
        // `code(); // codetracer: send "x" key=a /* codetracer: recv "y" key=b */`.
        // For the M25 surface we handle one marker per comment block;
        // additional `codetracer:` clauses on the same line repeat the
        // prefix detection on the residue.
        for prefix in prefixes {
            // Find the comment lead-in on this line, repeat for
            // multiple `<prefix> codetracer:` clauses on the same
            // line (spec §2.1 allows this).
            let mut residue = raw_line;
            while let Some(idx) = residue.find(prefix) {
                let candidate = &residue[idx..];
                let location = MarkerLocation::new(path.to_string_lossy().into_owned(), line_number);
                match MarkerDecl::parse_comment(candidate, prefix, location.clone()) {
                    Ok(decl) => out.markers.push(decl),
                    Err(MarkerParseError::NotAMarker) => {
                        // Plain comment — silent skip per spec.
                    }
                    Err(err) => {
                        out.diagnostics.push(MarkerDiagnostic {
                            path: path.to_path_buf(),
                            line: line_number,
                            error: err,
                        });
                    }
                }
                // Move past the prefix to look for further
                // `codetracer:` clauses on the same line.
                let advance = idx + prefix.len();
                if advance >= residue.len() {
                    break;
                }
                residue = &residue[advance..];
            }
        }
    }
    out
}

// ---------------------------------------------------------------------------
// TOML authoring path (spec §2.3)
// ---------------------------------------------------------------------------

/// On-disk TOML schema for `.codetracer/correlation-markers.toml`.
/// Mirrors the comment grammar field-for-field (per spec §2.3) and adds
/// optional context-anchor fields (`before`, `anchor`, `after`, `line_hint`,
/// `at`) plus delivery contracts (`delivery`, `expected_roles`, `timeout_ms`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct TomlMarkerFile {
    #[serde(default, rename = "marker")]
    markers: Vec<TomlMarker>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct TomlMarker {
    /// Either `function` or `path` identifies the source location.
    #[serde(default)]
    function: Option<String>,
    #[serde(default)]
    path: Option<String>,
    #[serde(default)]
    line: Option<usize>,
    /// Optional 1-based line hint for context-anchor disambiguation and shift
    /// delta reporting (§2.3).
    #[serde(default)]
    line_hint: Option<usize>,
    /// Context lines immediately preceding the target statement (§2.3).
    #[serde(default)]
    before: Vec<String>,
    /// Target statement line for drift-resistant context anchoring (§2.3).
    #[serde(default)]
    anchor: Option<String>,
    /// Context lines immediately following the target statement (§2.3).
    #[serde(default)]
    after: Vec<String>,
    /// Optional function-relative placement (`"entry"` | `"return"`).
    #[serde(default)]
    at: Option<String>,
    /// Direction (`"send"` | `"recv"` | `"milestone"`). May be omitted when
    /// `kind = "milestone"` is specified.
    #[serde(default)]
    direction: Option<String>,
    /// Optional marker kind alias (e.g. `kind = "milestone"`).
    #[serde(default)]
    kind: Option<String>,
    boundary_id: String,
    #[serde(default)]
    key: Option<String>,
    #[serde(default)]
    show: Option<String>,
    #[serde(default)]
    desc: Option<String>,
    #[serde(default)]
    format: Option<String>,
    /// Delivery contract mode: `"point_to_point"` | `"multicast"` | `"fire_and_forget"`.
    #[serde(default)]
    delivery: Option<String>,
    /// Expected recipient recording roles for `point_to_point` / `multicast`.
    #[serde(default)]
    expected_roles: Vec<String>,
    /// Optional streaming delivery deadline in milliseconds.
    #[serde(default)]
    timeout_ms: Option<u64>,
}

/// Errors emitted by [`parse_toml_markers`] / [`MarkerScanner::load_toml`].
/// The session-load layer surfaces these the same way it surfaces
/// comment-scanner diagnostics.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TomlMarkerError {
    Parse(String),
    MissingLocation(String),
    UnknownDirection(String),
}

impl std::fmt::Display for TomlMarkerError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Parse(msg) => write!(f, "correlation-markers.toml parse failure: {msg}"),
            Self::MissingLocation(b) => write!(f, "correlation-markers.toml marker `{b}` has no path+line"),
            Self::UnknownDirection(d) => write!(f, "correlation-markers.toml marker has unknown direction `{d}`"),
        }
    }
}

impl std::error::Error for TomlMarkerError {}

/// Parse a `.codetracer/correlation-markers.toml` document into `MarkerDecl`s.
/// Supports both legacy `path` + `line` / `function` declarations and §2.3
/// context-anchor (`before`, `anchor`, `after`, `line_hint`, `at`) and
/// delivery-contract (`delivery`, `expected_roles`, `timeout_ms`) fields.
pub fn parse_toml_markers(text: &str) -> Result<Vec<MarkerDecl>, TomlMarkerError> {
    let parsed: TomlMarkerFile = toml::from_str(text).map_err(|e| TomlMarkerError::Parse(e.to_string()))?;
    let mut markers = Vec::with_capacity(parsed.markers.len());
    for entry in parsed.markers {
        markers.push(toml_marker_into_decl(entry)?);
    }
    Ok(markers)
}

/// Parse a `.codetracer/correlation-markers.toml` document and resolve any
/// context-anchored markers in memory against `source_lookup`.
///
/// Markers without `before`/`anchor`/`after` pass through with their declared
/// `location`. Markers with context anchors resolve through
/// [`resolve_context_anchor`]: `Shifted` / `Fuzzy` update `location.line` and
/// emit an informational/warning diagnostic; `Ambiguous` / `Unmatched` emit a
/// drift diagnostic and skip the marker rather than attaching to a stale line.
pub fn resolve_toml_markers<F>(
    text: &str,
    source_lookup: F,
) -> Result<(Vec<MarkerDecl>, Vec<MarkerDiagnostic>), TomlMarkerError>
where
    F: Fn(&str) -> Option<String>,
{
    let raw_decls = parse_toml_markers(text)?;
    let mut resolved = Vec::with_capacity(raw_decls.len());
    let mut diagnostics = Vec::new();
    let mut source_cache: HashMap<String, Option<String>> = HashMap::new();

    for mut decl in raw_decls {
        let Some(anchor) = decl.context_anchor.clone() else {
            resolved.push(decl);
            continue;
        };

        let path_key = decl.location.path.clone();
        let source_opt = source_cache
            .entry(path_key.clone())
            .or_insert_with(|| source_lookup(&path_key));

        let Some(source_text) = source_opt.as_deref() else {
            diagnostics.push(MarkerDiagnostic {
                path: PathBuf::from(&path_key),
                line: anchor.line_hint.unwrap_or(decl.location.line),
                error: MarkerParseError::MissingSourceFile(path_key),
            });
            continue;
        };

        let source_lines: Vec<&str> = source_text.lines().collect();
        match resolve_context_anchor(&source_lines, &anchor) {
            AnchorResolution::Exact { line } => {
                decl.location.line = line;
                resolved.push(decl);
            }
            AnchorResolution::Shifted {
                original_line,
                resolved_line,
                delta,
            } => {
                decl.location.line = resolved_line;
                diagnostics.push(MarkerDiagnostic {
                    path: PathBuf::from(&path_key),
                    line: resolved_line,
                    error: MarkerParseError::AnchorShifted {
                        original_line,
                        resolved_line,
                        delta,
                    },
                });
                resolved.push(decl);
            }
            AnchorResolution::Fuzzy {
                original_line,
                resolved_line,
                score,
            } => {
                decl.location.line = resolved_line;
                diagnostics.push(MarkerDiagnostic {
                    path: PathBuf::from(&path_key),
                    line: resolved_line,
                    error: MarkerParseError::AnchorFuzzy {
                        original_line,
                        resolved_line,
                        score_millis: score_to_millis(score),
                    },
                });
                resolved.push(decl);
            }
            AnchorResolution::Ambiguous { candidates } => {
                diagnostics.push(MarkerDiagnostic {
                    path: PathBuf::from(&path_key),
                    line: anchor.line_hint.unwrap_or(decl.location.line),
                    error: MarkerParseError::AnchorAmbiguous { candidates },
                });
            }
            AnchorResolution::Unmatched { reason } => {
                diagnostics.push(MarkerDiagnostic {
                    path: PathBuf::from(&path_key),
                    line: anchor.line_hint.unwrap_or(decl.location.line),
                    error: MarkerParseError::AnchorUnmatched { reason },
                });
            }
        }
    }

    Ok((resolved, diagnostics))
}

fn toml_marker_into_decl(m: TomlMarker) -> Result<MarkerDecl, TomlMarkerError> {
    let raw_direction = match (m.direction.as_deref(), m.kind.as_deref()) {
        (Some(dir), None) => dir.to_string(),
        (None, Some(kind)) => kind.to_string(),
        (Some(dir), Some(kind)) => {
            let kind_is_direction = MarkerDirection::parse(kind).is_some();
            if kind_is_direction && dir != kind {
                return Err(TomlMarkerError::Parse(format!(
                    "marker `{}` has conflicting `direction = \"{dir}\"` and `kind = \"{kind}\"`",
                    m.boundary_id
                )));
            }
            if !kind_is_direction && kind != "correlation" && kind != "span" {
                return Err(TomlMarkerError::UnknownDirection(kind.to_string()));
            }
            dir.to_string()
        }
        (None, None) => {
            return Err(TomlMarkerError::Parse(format!(
                "marker `{}` is missing `direction` (or `kind`)",
                m.boundary_id
            )));
        }
    };
    let direction =
        MarkerDirection::parse(&raw_direction).ok_or(TomlMarkerError::UnknownDirection(raw_direction))?;
    let key_text = match m.key {
        Some(k) => k,
        None if direction.allows_empty_key() => String::new(),
        None => {
            return Err(TomlMarkerError::Parse(format!(
                "marker `{}` is missing required `key` field",
                m.boundary_id
            )));
        }
    };
    let path = m
        .path
        .clone()
        .or_else(|| m.function.clone())
        .ok_or_else(|| TomlMarkerError::MissingLocation(m.boundary_id.clone()))?;
    let at = match m.at.as_deref() {
        None => None,
        Some(raw) => Some(MarkerAttachmentPoint::parse(raw).ok_or_else(|| {
            TomlMarkerError::Parse(format!(
                "marker `{}` has unknown `at` value `{raw}` (expected `entry` or `return`)",
                m.boundary_id
            ))
        })?),
    };
    let delivery_mode = match m.delivery.as_deref() {
        None => None,
        Some(raw) => Some(DeliveryMode::parse(raw).ok_or_else(|| {
            TomlMarkerError::Parse(format!(
                "marker `{}` has unknown `delivery` value `{raw}` (expected `point_to_point`, `multicast`, or `fire_and_forget`)",
                m.boundary_id
            ))
        })?),
    };
    let delivery_contract = if delivery_mode.is_some() || !m.expected_roles.is_empty() || m.timeout_ms.is_some() {
        Some(DeliveryContract {
            delivery: delivery_mode.unwrap_or_default(),
            expected_roles: m.expected_roles,
            timeout_ms: m.timeout_ms,
        })
    } else {
        None
    };
    let context_anchor = if !m.before.is_empty() || m.anchor.is_some() || !m.after.is_empty() {
        Some(ContextAnchor {
            before: m.before,
            anchor: m.anchor,
            after: m.after,
            function_hint: m.function.clone(),
            line_hint: m.line_hint.or(m.line),
        })
    } else {
        None
    };
    // When `function` is the only locator, line defaults to 1 — the
    // session-load layer that owns the §3.1 source resolution
    // upgrades this to the function's entry line through the
    // existing function-index lookup.
    let line = m.line.or(m.line_hint).unwrap_or(1);
    Ok(MarkerDecl {
        boundary_id: m.boundary_id,
        direction,
        key_text,
        show_text: m.show,
        description: m.desc,
        format: m.format,
        location: MarkerLocation::new(path, line),
        at,
        context_anchor,
        delivery_contract,
    })
}

// ---------------------------------------------------------------------------
// Unified-diff patch overlay path (spec §2.3a)
// ---------------------------------------------------------------------------

/// Parse a `.codetracer/correlation-markers.patch` or `.codetracer/tracepoints.patch`
/// overlay **purely in-memory**, resolve each hunk's [`ContextAnchor`] against
/// `source_lookup`, and parse each inserted `+` comment line through
/// [`MarkerDecl::parse_comment`].
///
/// Returns `(markers, diagnostics)`:
/// - `Exact` hunks emit markers with no anchor diagnostic.
/// - `Shifted` hunks emit markers at `resolved_line` plus an informational
///   [`MarkerParseError::AnchorShifted`] diagnostic.
/// - `Fuzzy` hunks emit markers at `resolved_line` plus a soft
///   [`MarkerParseError::AnchorFuzzy`] warning.
/// - `Ambiguous` and `Unmatched` hunks are **skipped** (never silently falling
///   back to a stale raw line number) and emit explicit drift diagnostics.
pub fn load_patch_markers<F>(patch_text: &str, source_lookup: F) -> (Vec<MarkerDecl>, Vec<MarkerDiagnostic>)
where
    F: Fn(&str) -> Option<String>,
{
    let mut markers: Vec<MarkerDecl> = Vec::new();
    let mut diagnostics: Vec<MarkerDiagnostic> = Vec::new();

    let hunks = match parse_unified_diff(patch_text) {
        Ok(h) => h,
        Err(err) => {
            diagnostics.push(MarkerDiagnostic {
                path: PathBuf::from("<patch>"),
                line: err.line(),
                error: MarkerParseError::PatchParse(err.to_string()),
            });
            return (markers, diagnostics);
        }
    };

    let mut source_cache: HashMap<String, Option<String>> = HashMap::new();

    for hunk in hunks {
        let path_key = hunk.path.clone();
        let source_opt = source_cache
            .entry(path_key.clone())
            .or_insert_with(|| source_lookup(&path_key));

        let Some(source_text) = source_opt.as_deref() else {
            diagnostics.push(MarkerDiagnostic {
                path: PathBuf::from(&path_key),
                line: hunk.anchor.line_hint.unwrap_or(hunk.patch_line),
                error: MarkerParseError::MissingSourceFile(path_key),
            });
            continue;
        };

        let source_lines: Vec<&str> = source_text.lines().collect();
        let resolved_line = match resolve_context_anchor(&source_lines, &hunk.anchor) {
            AnchorResolution::Exact { line } => line,
            AnchorResolution::Shifted {
                original_line,
                resolved_line,
                delta,
            } => {
                diagnostics.push(MarkerDiagnostic {
                    path: PathBuf::from(&path_key),
                    line: resolved_line,
                    error: MarkerParseError::AnchorShifted {
                        original_line,
                        resolved_line,
                        delta,
                    },
                });
                resolved_line
            }
            AnchorResolution::Fuzzy {
                original_line,
                resolved_line,
                score,
            } => {
                diagnostics.push(MarkerDiagnostic {
                    path: PathBuf::from(&path_key),
                    line: resolved_line,
                    error: MarkerParseError::AnchorFuzzy {
                        original_line,
                        resolved_line,
                        score_millis: score_to_millis(score),
                    },
                });
                resolved_line
            }
            AnchorResolution::Ambiguous { candidates } => {
                diagnostics.push(MarkerDiagnostic {
                    path: PathBuf::from(&path_key),
                    line: hunk.anchor.line_hint.unwrap_or(hunk.patch_line),
                    error: MarkerParseError::AnchorAmbiguous { candidates },
                });
                continue;
            }
            AnchorResolution::Unmatched { reason } => {
                diagnostics.push(MarkerDiagnostic {
                    path: PathBuf::from(&path_key),
                    line: hunk.anchor.line_hint.unwrap_or(hunk.patch_line),
                    error: MarkerParseError::AnchorUnmatched { reason },
                });
                continue;
            }
        };

        let prefixes = comment_prefixes_for_path(Path::new(&path_key));
        for added in &hunk.added_lines {
            for prefix in prefixes {
                let mut residue = added.as_str();
                while let Some(idx) = residue.find(prefix) {
                    let candidate = &residue[idx..];
                    let location = MarkerLocation::new(path_key.clone(), resolved_line);
                    match MarkerDecl::parse_comment(candidate, prefix, location) {
                        Ok(mut decl) => {
                            decl.context_anchor = Some(hunk.anchor.clone());
                            markers.push(decl);
                        }
                        Err(MarkerParseError::NotAMarker) => {}
                        Err(err) => {
                            diagnostics.push(MarkerDiagnostic {
                                path: PathBuf::from(&path_key),
                                line: resolved_line,
                                error: err,
                            });
                        }
                    }
                    let advance = idx + prefix.len();
                    if advance >= residue.len() {
                        break;
                    }
                    residue = &residue[advance..];
                }
            }
        }
    }

    (markers, diagnostics)
}

fn score_to_millis(score: f64) -> u16 {
    let clamped = (score * 1000.0).round().clamp(0.0, 1000.0);
    clamped as u16
}

/// Scanner facade combining the comment-path and TOML-path inputs
/// per spec §3.1. Inputs are loaded in priority order:
///
///   1. `meta_dat/sources/` inside the trace bundle (self-contained
///      traces);
///   2. The active workspace as resolved by the manifest;
///   3. The recorded absolute paths the trace carries.
///
/// M25's surface here exposes the comment + TOML loaders as pure
/// functions; the session-load integrator owns walking the three
/// candidate roots, picking the highest-priority match per file, and
/// feeding the results to the hidden-tracepoint registration layer.
pub struct MarkerScanner;

impl MarkerScanner {
    /// Walk the on-disk roots in priority order and return all
    /// markers discovered + per-file diagnostics. Path priority
    /// matches spec §3.1 — duplicates between roots are resolved by
    /// taking the first matching file.
    pub fn scan_roots(roots: &[&Path]) -> ScanResult {
        let mut combined = ScanResult::default();
        // We dedupe per relative path so the same source file picked
        // up from two roots is scanned only once (priority order).
        let mut seen: HashMap<PathBuf, ()> = HashMap::new();
        for root in roots {
            if !root.is_dir() {
                continue;
            }
            walk_dir(root, root, &mut seen, &mut combined);
        }
        combined
    }

    /// Convenience: scan a single file's contents. Used by the
    /// per-file integration path (when the integrator already knows
    /// which file to load) and by the tests.
    pub fn scan_text(path: &Path, source: &str) -> ScanResult {
        scan_file_for_markers(path, source)
    }

    /// Convenience: load + parse a TOML marker file from disk.
    pub fn load_toml(path: &Path) -> Result<Vec<MarkerDecl>, TomlMarkerError> {
        let text = fs::read_to_string(path).map_err(|e| TomlMarkerError::Parse(format!("read {path:?}: {e}")))?;
        parse_toml_markers(&text)
    }
}

fn walk_dir(root: &Path, dir: &Path, seen: &mut HashMap<PathBuf, ()>, out: &mut ScanResult) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            walk_dir(root, &path, seen, out);
            continue;
        }
        let rel = path.strip_prefix(root).unwrap_or(&path).to_path_buf();
        if seen.contains_key(&rel) {
            continue;
        }
        let Ok(source) = fs::read_to_string(&path) else {
            continue;
        };
        let result = scan_file_for_markers(&path, &source);
        if !result.markers.is_empty() || !result.diagnostics.is_empty() {
            seen.insert(rel, ());
            out.merge(result);
        }
    }
}

// ---------------------------------------------------------------------------
// Load-progress DAP event protocol (spec §3.2.1.2)
// ---------------------------------------------------------------------------

/// Body of `ct/markerLoadStarted` emitted exactly once when the
/// session-load marker pass begins. The Event Log surface (M25b)
/// uses this to render the "loading correlation markers…" banner.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarkerLoadStartedEvent {
    pub session_id: String,
    pub total_declared: usize,
}

/// Body of `ct/markerLoadProgress` — emitted **throttled** to one
/// event per 250 ms per session while hidden tracepoints fire into
/// the cache. The emitter ([`MarkerLoadProgressThrottle`]) enforces
/// the throttle so consumers don't have to.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarkerLoadProgressEvent {
    pub session_id: String,
    pub loaded: usize,
    pub total: usize,
}

/// Body of `ct/markerLoadCompleted` emitted exactly once when every
/// declared marker has finished evaluating across the session's
/// covered range.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarkerLoadCompletedEvent {
    pub session_id: String,
    pub final_loaded: usize,
    pub duration_ms: u64,
}

/// Throttle wrapper for the §3.2.1.2 progress event. Consumers call
/// [`MarkerLoadProgressThrottle::should_emit`] each time a marker
/// fires and only emit an event when the call returns `Some`. The
/// throttle interval is the spec-mandated 250 ms by default; M25
/// owns the emission side and uses this surface in
/// `session_handler::SessionHandler` once M25b's Event Log consumer
/// is wired.
///
/// We deliberately keep the throttle generic over a clock so unit
/// tests can drive it deterministically.
pub struct MarkerLoadProgressThrottle {
    /// Last instant at which an event was emitted, expressed as
    /// milliseconds since session start so tests can drive a
    /// monotonic virtual clock.
    last_emit_ms: Option<u64>,
    /// Spec-mandated throttle interval (250 ms by default).
    pub interval_ms: u64,
}

impl MarkerLoadProgressThrottle {
    pub fn new() -> Self {
        Self {
            last_emit_ms: None,
            interval_ms: 250,
        }
    }

    /// Decide whether an event should fire at `now_ms`. Returns
    /// `true` and updates the last-emit timestamp; returns `false`
    /// without state change when the previous event is within the
    /// throttle window.
    pub fn should_emit(&mut self, now_ms: u64) -> bool {
        match self.last_emit_ms {
            Some(last) if now_ms.saturating_sub(last) < self.interval_ms => false,
            _ => {
                self.last_emit_ms = Some(now_ms);
                true
            }
        }
    }
}

impl Default for MarkerLoadProgressThrottle {
    fn default() -> Self {
        Self::new()
    }
}

// ---------------------------------------------------------------------------
// M27 ↔ M25 bridge: WASM realm-boundary tokens as a `js-wasm-realm`
// correlation-marker family.
// ---------------------------------------------------------------------------
//
// Context: the M27 milestone (`codetracer-wasm-instrumenter`) emits
// realm-crossing events through `__ct_emit_realm_boundary(direction,
// fn_kind, fn_index, token)` in WASM-instrumented modules, paired with
// a JS-side emission whose JSON shape is
// `__ct.emit({kind: "RealmBoundary", token, direction: "enter"|"leave"})`.
// The audit at
// `codetracer-specs/Planned-Features/Cross-Tracer-Origin-Test.audit.md`
// (TCT-M2 — "PairIndex bridge") calls this out as a prerequisite for
// composing the M25 cross-process origin chain over WASM module
// boundaries.
//
// The existing [`MarkerPayload`] schema generalises cleanly to this
// case — every field has a sensible inhabitant for a realm-boundary
// firing — so the bridge is a thin adapter (parse the two wire shapes
// → produce a `MarkerPayload` with the spec's `boundary_id`) rather
// than a refactor. We deliberately keep both adapter functions in the
// same module as the rest of the marker schema so the constant is the
// single source of truth.

/// The boundary id used for every JS↔WASM realm-crossing pair. Spec:
/// the M25 ↔ M27 bridge family name.
///
/// All correlation marker firings produced by either side of a realm
/// crossing share this `boundary_id`; pairing is by `key_value` =
/// the monotonic correlation token.
pub const BOUNDARY_ID_JS_WASM_REALM: &str = "js-wasm-realm";

/// JS-side `direction` field values per the M27 wire shape.
pub const JS_REALM_DIRECTION_ENTER: &str = "enter";
pub const JS_REALM_DIRECTION_LEAVE: &str = "leave";

/// WASM-side `direction` argument values per the
/// `__ct_emit_realm_boundary` ABI documented in
/// `codetracer-wasm-instrumenter/crates/codetracer-wasm-instrumenter/src/hooks.rs`.
///
/// `0` = entering the foreign realm (the JS host) — fired at the call
/// site immediately before control leaves the WASM module.
/// `1` = leaving the foreign realm — fired at the return site
/// immediately after control re-enters the WASM module.
pub const WASM_REALM_DIRECTION_ENTER: i32 = 0;
pub const WASM_REALM_DIRECTION_LEAVE: i32 = 1;

/// Tag byte for a realm-boundary event in the M27 recorder-runtime
/// batch wire format. The reference encoder is `__ct_emit_realm_boundary`
/// in `codetracer-wasm-instrumenter/recorder-runtime/host_runtime.js`.
///
/// # Canonical wire shape (M27 → M25)
///
/// The recorder runtime packs every `__ct_emit_realm_boundary(direction,
/// fn_kind, fn_index, token)` call into a fixed 32-byte little-endian
/// slot inside the batch buffer it flushes through `onBatch(buf)` (the
/// embedder wires that callback to the M26 transport producer in the
/// browser or to a CTFS writer natively). The byte layout shared with
/// the producer:
///
/// ```text
///   offset 0  : u8  tag        (= 4 for realm_boundary)
///   offset 1  : u8  fn_kind    (0 = import, 1 = export)
///   offset 2  : u8  direction  (0 = enter foreign realm, 1 = leave)
///   offset 3  : u8  reserved
///   offset 4  : u32 fn_index   (little-endian)
///   offset 8  : u32 reserved
///   offset 12 : u32 reserved
///   offset 16 : u64 token      (little-endian, monotonic)
///   offset 24 : u64 reserved
/// ```
///
/// Bridge into `wasm_realm_marker_payload`: zero-extend the `direction`
/// and `fn_kind` bytes to `i32` (the WASM ABI's `i32` argument type),
/// pass the decoded `fn_index` as `u32` and the decoded `token` as
/// `u64`. The receiver-side helper [`decode_wasm_realm_event`] performs
/// the round-trip and is exercised by
/// `test_wasm_realm_event_wire_round_trips_into_marker_payload` in
/// `tests/correlation_markers_test.rs`.
pub const WASM_BATCH_TAG_REALM_BOUNDARY: u8 = 4;

/// Total size in bytes of one event slot in the M27 recorder-runtime
/// batch wire format. Pinned here so the receiver-side decoder shares
/// the constant with the test that pins the layout.
pub const WASM_BATCH_EVENT_SIZE_BYTES: usize = 32;

/// Decode the four arguments of an `__ct_emit_realm_boundary` call from
/// a 32-byte slot inside a recorder-runtime batch buffer. Returns
/// `None` when the slot is not a realm-boundary event (tag != 4) or
/// when the buffer is too short — matching the skip-and-diagnose
/// contract of [`MarkerPayload::decode`].
///
/// The returned tuple feeds directly into [`wasm_realm_marker_payload`]:
/// the bridge is `(direction, fn_kind, fn_index, token)` with no
/// further transformation.
pub fn decode_wasm_realm_event(slot: &[u8]) -> Option<(i32, i32, u32, u64)> {
    if slot.len() < WASM_BATCH_EVENT_SIZE_BYTES {
        return None;
    }
    if slot[0] != WASM_BATCH_TAG_REALM_BOUNDARY {
        return None;
    }
    let fn_kind = slot[1] as i32;
    let direction = slot[2] as i32;
    let fn_index = u32::from_le_bytes([slot[4], slot[5], slot[6], slot[7]]);
    let token = u64::from_le_bytes([
        slot[16], slot[17], slot[18], slot[19], slot[20], slot[21], slot[22], slot[23],
    ]);
    Some((direction, fn_kind, fn_index, token))
}

/// JSON-line shape of a realm-boundary event as the M27 recorder
/// runtime ships it through the M26 producer (newline-delimited JSON
/// over the stream socket). The canonical encoder lives in
/// `codetracer-wasm-instrumenter/recorder-runtime/host_runtime.js`
/// (`decodeSlot` → tag 4 branch); the JSON shape is:
///
/// ```json
/// {"kind":"RealmBoundary","token":"<decimal>","direction":0|1,
///  "fn_kind":0|1,"fn_index":<u32>}
/// ```
///
/// `token` is a decimal **string** rather than a JSON number so values
/// above 2^53 survive a `serde_json` round-trip (JSON numbers are
/// IEEE-754 doubles and lose precision above that threshold; the
/// monotonic correlation token is a u64). The two `direction` /
/// `fn_kind` byte fields ride as plain JSON integers.
///
/// We deserialise into this intermediate struct rather than feeding
/// `serde_json::Value` into [`wasm_realm_marker_payload`] so the field
/// names + types are pinned by the schema. Drift in either direction
/// (browser runtime renames a field, or the consumer renames a
/// parameter) shows up at this boundary as a clean deserialisation
/// failure instead of a silently mis-paired event.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WasmRealmBoundaryWireEvent {
    /// Discriminator tag — fixed to `"RealmBoundary"` for this event.
    pub kind: String,
    /// Decimal-string-encoded u64 correlation token. The string
    /// representation matches the format
    /// [`wasm_realm_marker_payload`] uses for its `key_value`, so the
    /// pair index lookup is byte-for-byte exact.
    pub token: String,
    /// `0` = entering the foreign realm, `1` = leaving — same encoding
    /// as the WASM ABI's i32 direction argument.
    pub direction: u8,
    /// `0` = imported function (WASM → JS), `1` = exported function
    /// (JS → WASM).
    pub fn_kind: u8,
    /// Stable index within the import / export section.
    pub fn_index: u32,
}

/// Parse one JSON line emitted by the recorder runtime's M26 producer
/// (a single newline-delimited record off the stream socket) into the
/// 4-tuple [`wasm_realm_marker_payload`] consumes.
///
/// Returns `None` when the line is not a well-formed
/// `{"kind":"RealmBoundary", ...}` JSON object, when the `kind`
/// discriminator is not exactly `"RealmBoundary"`, or when the
/// `token` field cannot be parsed as a u64. Matches the
/// skip-and-diagnose contract of [`MarkerPayload::decode`].
pub fn parse_wasm_realm_event_json(line: &str) -> Option<(i32, i32, u32, u64)> {
    let event: WasmRealmBoundaryWireEvent = serde_json::from_str(line).ok()?;
    if event.kind != "RealmBoundary" {
        return None;
    }
    let token = event.token.parse::<u64>().ok()?;
    Some((event.direction as i32, event.fn_kind as i32, event.fn_index, token))
}

/// Convert a JS-side `__ct.emit({kind: "RealmBoundary", ...})` payload
/// into the marker payload that drops into the M25 pair index.
///
/// Pairing convention: the JS-side firing is the **Send** half (the
/// JS realm is the value-producer at the boundary that's relevant for
/// the cross-process origin chain — the WASM side is the consumer),
/// keyed by the monotonic correlation token rendered as decimal so
/// the `key_value` lookup in [`crate::correlation_index::PairIndex`]
/// matches byte-for-byte against the WASM-side counterpart.
///
/// `direction` is the spec wire spelling (`"enter"` or `"leave"`). It
/// only carries diagnostic value here — the pair index uses
/// `MarkerDirection`. We surface the original spelling in
/// `description` so the Event Log render can show "JS enter→WASM" /
/// "JS leave→WASM" without re-decoding the metadata slot.
///
/// Returns `None` when `direction` is neither `"enter"` nor `"leave"`
/// — the caller treats this as "not a realm-boundary marker" and
/// falls through to ordinary tracepoint handling, mirroring
/// [`MarkerPayload::decode`]'s contract.
pub fn js_realm_marker_payload(token: u64, direction: &str) -> Option<MarkerPayload> {
    let (direction_enum, wire_spelling) = match direction {
        JS_REALM_DIRECTION_ENTER => (MarkerDirection::Send, JS_REALM_DIRECTION_ENTER),
        JS_REALM_DIRECTION_LEAVE => (MarkerDirection::Send, JS_REALM_DIRECTION_LEAVE),
        _ => return None,
    };
    Some(MarkerPayload {
        marker_id: 0,
        boundary_id: BOUNDARY_ID_JS_WASM_REALM.to_string(),
        direction: direction_enum,
        key_text: "token".to_string(),
        key_value: token.to_string(),
        show_text: None,
        show_value: None,
        description: Some(format!("js {wire_spelling} wasm")),
        format: None,
    })
}

/// Convert a WASM-side `__ct_emit_realm_boundary(direction, fn_kind,
/// fn_index, token)` tuple into the marker payload that drops into
/// the M25 pair index.
///
/// Pairing convention (see [`js_realm_marker_payload`] for the
/// matching side): the WASM-side firing is the **Recv** half of the
/// pair so [`crate::correlation_index::PairIndex::counterparts_of`]
/// turns a JS Send into the WASM Recv that observes the same token.
///
/// `fn_kind` is the spec's import / export discriminator from the
/// instrumenter ABI:
/// - `0` = imported function (host call from WASM → JS)
/// - `1` = exported function (host call into WASM)
///
/// We surface both `fn_kind` and `fn_index` in `description` so a
/// reader of the Event Log can identify which WASM function the
/// crossing applied to without re-decoding the metadata.
///
/// Returns `None` when `direction` is neither `0` nor `1`, matching
/// the JS-side adapter's skip-and-diagnose contract.
pub fn wasm_realm_marker_payload(direction: i32, fn_kind: i32, fn_index: u32, token: u64) -> Option<MarkerPayload> {
    let wire_spelling = match direction {
        WASM_REALM_DIRECTION_ENTER => "enter",
        WASM_REALM_DIRECTION_LEAVE => "leave",
        _ => return None,
    };
    let kind_label = match fn_kind {
        0 => "import",
        1 => "export",
        _ => "unknown",
    };
    Some(MarkerPayload {
        marker_id: 0,
        boundary_id: BOUNDARY_ID_JS_WASM_REALM.to_string(),
        direction: MarkerDirection::Recv,
        key_text: "token".to_string(),
        key_value: token.to_string(),
        show_text: None,
        show_value: None,
        description: Some(format!("wasm {wire_spelling} {kind_label}#{fn_index}")),
        format: None,
    })
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests {
    use super::*;

    fn loc(line: usize) -> MarkerLocation {
        MarkerLocation::new("test.py", line)
    }

    #[test]
    fn parse_comment_python_send_minimal() {
        let line = r#"    # codetracer: send "order-processing" key=msg.id"#;
        let decl = MarkerDecl::parse_comment(line, "#", loc(7)).unwrap();
        assert_eq!(decl.direction, MarkerDirection::Send);
        assert_eq!(decl.boundary_id, "order-processing");
        assert_eq!(decl.key_text, "msg.id");
        assert!(decl.show_text.is_none());
        assert!(decl.description.is_none());
        assert!(decl.format.is_none());
        assert_eq!(decl.location.line, 7);
    }

    #[test]
    fn parse_comment_python_recv_full() {
        let line = r#"# codetracer: recv "envelope-flow" key=env.id show=env.body desc="Inbound" format=json"#;
        let decl = MarkerDecl::parse_comment(line, "#", loc(11)).unwrap();
        assert_eq!(decl.direction, MarkerDirection::Recv);
        assert_eq!(decl.key_text, "env.id");
        assert_eq!(decl.show_text.as_deref(), Some("env.body"));
        assert_eq!(decl.description.as_deref(), Some("Inbound"));
        assert_eq!(decl.format.as_deref(), Some("json"));
    }

    #[test]
    fn parse_comment_rejects_misspelled_direction() {
        let line = r#"# codetracer: Send "x" key=msg"#;
        match MarkerDecl::parse_comment(line, "#", loc(1)) {
            Err(MarkerParseError::UnknownDirection(d)) => assert_eq!(d, "Send"),
            other => panic!("unexpected: {other:?}"),
        }
    }

    #[test]
    fn parse_comment_skips_non_marker_comment() {
        let line = "# regular comment";
        match MarkerDecl::parse_comment(line, "#", loc(1)) {
            Err(MarkerParseError::NotAMarker) => {}
            other => panic!("unexpected: {other:?}"),
        }
    }

    #[test]
    fn parse_comment_requires_key_field() {
        let line = r#"# codetracer: send "x" show=msg.payload"#;
        match MarkerDecl::parse_comment(line, "#", loc(1)) {
            Err(MarkerParseError::MissingKeyField) => {}
            other => panic!("unexpected: {other:?}"),
        }
    }

    #[test]
    fn marker_payload_roundtrip() {
        let payload = MarkerPayload {
            marker_id: 7,
            boundary_id: "order".to_string(),
            direction: MarkerDirection::Send,
            key_text: "msg.id".to_string(),
            key_value: "42".to_string(),
            show_text: Some("msg.body".to_string()),
            show_value: Some("hello".to_string()),
            description: Some("test".to_string()),
            format: Some("json".to_string()),
        };
        let encoded = payload.encode();
        let decoded = MarkerPayload::decode(&encoded).unwrap();
        assert_eq!(decoded, payload);
    }

    #[test]
    fn comment_prefix_lookup_recognises_python() {
        let p = Path::new("foo.py");
        assert_eq!(comment_prefixes_for_path(p), &["#"]);
    }

    #[test]
    fn toml_path_round_trip() {
        let text = r#"
[[marker]]
direction = "send"
boundary_id = "order-processing"
path = "src/sender.py"
line = 42
key = "msg.id"
show = "msg.body"
desc = "Outbound"
format = "json"
"#;
        let decls = parse_toml_markers(text).unwrap();
        assert_eq!(decls.len(), 1);
        assert_eq!(decls[0].boundary_id, "order-processing");
        assert_eq!(decls[0].direction, MarkerDirection::Send);
        assert_eq!(decls[0].location.path, "src/sender.py");
        assert_eq!(decls[0].location.line, 42);
        assert_eq!(decls[0].key_text, "msg.id");
        assert_eq!(decls[0].show_text.as_deref(), Some("msg.body"));
        assert!(decls[0].at.is_none());
        assert!(decls[0].context_anchor.is_none());
        assert!(decls[0].delivery_contract.is_none());
    }

    #[test]
    fn toml_context_anchor_and_delivery_contract_round_trip() {
        let text = r#"
[[marker]]
path = "src/orders/dispatch.nim"
function = "sendMessage"
at = "entry"
line_hint = 12
before = [
  "let env = buildEnvelope(msg)",
]
anchor = "network.send(env)"
after = [
  "metrics.incSent(msg.kind)",
]
direction = "send"
boundary_id = "order-processing"
key = "msg.id"
show = "msg.body"
desc = "Outbound order"
format = "json"
delivery = "multicast"
expected_roles = ["worker-a", "worker-b"]
timeout_ms = 5000

[[marker]]
path = "src/orders/audit.py"
function = "emit_audit"
at = "return"
line = 9
direction = "send"
boundary_id = "audit-log"
key = "evt.id"
delivery = "fire_and_forget"
"#;
        let decls = parse_toml_markers(text).unwrap();
        assert_eq!(decls.len(), 2);

        let first = &decls[0];
        assert_eq!(first.at, Some(MarkerAttachmentPoint::Entry));
        let anchor = first.context_anchor.as_ref().expect("context_anchor");
        assert_eq!(anchor.before, vec!["let env = buildEnvelope(msg)"]);
        assert_eq!(anchor.anchor.as_deref(), Some("network.send(env)"));
        assert_eq!(anchor.after, vec!["metrics.incSent(msg.kind)"]);
        assert_eq!(anchor.line_hint, Some(12));
        assert_eq!(anchor.function_hint.as_deref(), Some("sendMessage"));

        let contract = first.delivery_contract.as_ref().expect("delivery_contract");
        assert_eq!(contract.delivery, DeliveryMode::Multicast);
        assert_eq!(contract.expected_roles, vec!["worker-a", "worker-b"]);
        assert_eq!(contract.timeout_ms, Some(5000));

        let second = &decls[1];
        assert_eq!(second.at, Some(MarkerAttachmentPoint::Return));
        assert!(second.context_anchor.is_none());
        let c2 = second.delivery_contract.as_ref().expect("delivery_contract");
        assert_eq!(c2.delivery, DeliveryMode::FireAndForget);
        assert!(c2.expected_roles.is_empty());
        assert_eq!(c2.timeout_ms, None);

        // Now resolve the context-anchored TOML marker against a shifted Nim source.
        let shifted_nim = "\
# extra header 1
# extra header 2
proc sendMessage(msg: Msg) =
  let env = buildEnvelope(msg)
  network.send(env)
  metrics.incSent(msg.kind)
";
        let (resolved, diags) = resolve_toml_markers(text, |p| match p {
            "src/orders/dispatch.nim" => Some(shifted_nim.to_string()),
            _ => None,
        })
        .unwrap();
        assert_eq!(resolved.len(), 2);
        assert_eq!(resolved[0].location.line, 5);
        assert_eq!(resolved[1].location.line, 9);
        assert_eq!(diags.len(), 1);
        assert_eq!(
            diags[0].error,
            MarkerParseError::AnchorShifted {
                original_line: 12,
                resolved_line: 5,
                delta: -7,
            }
        );
    }

    #[test]
    fn load_patch_markers_across_nim_rust_go_and_python() {
        let patch = "\
--- a/src/sender.nim
+++ b/src/sender.nim
@@ -2,3 +2,4 @@ proc sendOrder(order: Order) =
   let payload = encode(order)
+  # codetracer: send \"orders\" key=order.id show=payload
   socket.write(payload)
   inc sentCount
--- a/src/handler.rs
+++ b/src/handler.rs
@@ -2,3 +2,4 @@ fn on_order(frame: Frame) {
     let order = decode(&frame);
+    // codetracer: recv \"orders\" key=order.id desc=\"Rust receiver\"
     persist(&order);
     ack(order.id);
--- a/pkg/relay.go
+++ b/pkg/relay.go
@@ -2,3 +2,4 @@ func Forward(pkt Packet) {
 \tvalidate(pkt)
+\t// codetracer: send \"relay\" key=pkt.ID
 \ttransport.Push(pkt)
 \tmetrics.Count()
--- a/app/consumer.py
+++ b/app/consumer.py
@@ -2,3 +2,4 @@ def consume(msg):
     body = parse(msg)
+    # codetracer: recv \"relay\" key=msg.id show=body format=json
     store(body)
     return True
";
        let nim_src = "\
proc sendOrder(order: Order) =
  let payload = encode(order)
  socket.write(payload)
  inc sentCount
";
        let rs_src = "\
fn on_order(frame: Frame) {
    let order = decode(&frame);
    persist(&order);
    ack(order.id);
}
";
        let go_src = "\
func Forward(pkt Packet) {
\tvalidate(pkt)
\ttransport.Push(pkt)
\tmetrics.Count()
}
";
        let py_src = "\
def consume(msg):
    body = parse(msg)
    store(body)
    return True
";

        let (markers, diags) = load_patch_markers(patch, |path| match path {
            "src/sender.nim" => Some(nim_src.to_string()),
            "src/handler.rs" => Some(rs_src.to_string()),
            "pkg/relay.go" => Some(go_src.to_string()),
            "app/consumer.py" => Some(py_src.to_string()),
            _ => None,
        });

        assert!(diags.is_empty(), "unexpected diagnostics: {diags:?}");
        assert_eq!(markers.len(), 4);

        assert_eq!(markers[0].location, MarkerLocation::new("src/sender.nim", 3));
        assert_eq!(markers[0].direction, MarkerDirection::Send);
        assert_eq!(markers[0].boundary_id, "orders");
        assert_eq!(markers[0].key_text, "order.id");
        assert_eq!(markers[0].show_text.as_deref(), Some("payload"));

        assert_eq!(markers[1].location, MarkerLocation::new("src/handler.rs", 3));
        assert_eq!(markers[1].direction, MarkerDirection::Recv);
        assert_eq!(markers[1].boundary_id, "orders");
        assert_eq!(markers[1].description.as_deref(), Some("Rust receiver"));

        assert_eq!(markers[2].location, MarkerLocation::new("pkg/relay.go", 3));
        assert_eq!(markers[2].direction, MarkerDirection::Send);
        assert_eq!(markers[2].boundary_id, "relay");
        assert_eq!(markers[2].key_text, "pkt.ID");

        assert_eq!(markers[3].location, MarkerLocation::new("app/consumer.py", 3));
        assert_eq!(markers[3].direction, MarkerDirection::Recv);
        assert_eq!(markers[3].boundary_id, "relay");
        assert_eq!(markers[3].format.as_deref(), Some("json"));
    }

    #[test]
    fn load_patch_markers_handles_plus_250_and_minus_80_line_shifts() {
        let patch = "\
--- a/src/down.py
+++ b/src/down.py
@@ -1,4 +1,5 @@ def emit(msg):
 def emit(msg):
     env = build(msg)
+    # codetracer: send \"pipe\" key=env.id
     wire.send(env)
     return env.id
--- a/src/up.rs
+++ b/src/up.rs
@@ -101,4 +101,5 @@ fn recv(pkt: Pkt) {
 fn recv(pkt: Pkt) {
     let id = pkt.id;
+    // codetracer: recv \"pipe\" key=id
     handle(pkt);
     done();
";
        let mut down_lines: Vec<String> = (1..=250).map(|i| format!("# added header {i}")).collect();
        down_lines.push("def emit(msg):".into());
        down_lines.push("    env = build(msg)".into());
        down_lines.push("    wire.send(env)".into());
        down_lines.push("    return env.id".into());
        let down_src = down_lines.join("\n");

        let mut up_lines: Vec<String> = (1..=20).map(|i| format!("// top {i}")).collect();
        up_lines.push("fn recv(pkt: Pkt) {".into());
        up_lines.push("    let id = pkt.id;".into());
        up_lines.push("    handle(pkt);".into());
        up_lines.push("    done();".into());
        let up_src = up_lines.join("\n");

        let (markers, diags) = load_patch_markers(patch, |path| match path {
            "src/down.py" => Some(down_src.clone()),
            "src/up.rs" => Some(up_src.clone()),
            _ => None,
        });

        assert_eq!(markers.len(), 2);
        assert_eq!(markers[0].location, MarkerLocation::new("src/down.py", 253));
        assert_eq!(markers[1].location, MarkerLocation::new("src/up.rs", 23));

        assert_eq!(diags.len(), 2);
        assert_eq!(
            diags[0].error,
            MarkerParseError::AnchorShifted {
                original_line: 3,
                resolved_line: 253,
                delta: 250,
            }
        );
        assert_eq!(
            diags[1].error,
            MarkerParseError::AnchorShifted {
                original_line: 103,
                resolved_line: 23,
                delta: -80,
            }
        );
    }

    #[test]
    fn load_patch_markers_fuzzy_edit_and_unmatched_drift_refusal() {
        let patch = "\
--- a/src/service.nim
+++ b/src/service.nim
@@ -1,5 +1,6 @@ proc publish(evt: Event) =
 proc publish(evt: Event) =
   let key = evt.id
   oldLog(\"sending\", key)
+  # codetracer: send \"bus\" key=key
   bus.emit(evt)
   metrics.incSent()
--- a/src/deleted.py
+++ b/src/deleted.py
@@ -1,4 +1,5 @@ def removed_fn(x):
 def removed_fn(x):
     y = transform(x)
+    # codetracer: send \"gone\" key=y
     legacy_send(y)
     return y
";
        let nim_src = "\
proc publish(evt: Event) =
  let key = evt.id
  structuredTrace(\"dispatch\", key)
  bus.emit(evt)
  metrics.incSent()
";
        let rewritten_py = "\
def brand_new_entrypoint():
    cfg = load_defaults()
    run_loop(cfg)
    cleanup()
";

        let (markers, diags) = load_patch_markers(patch, |path| match path {
            "src/service.nim" => Some(nim_src.to_string()),
            "src/deleted.py" => Some(rewritten_py.to_string()),
            _ => None,
        });

        // Only the fuzzy-matched Nim marker loads; the deleted Python hunk MUST NOT
        // silently fall back to stale line 3.
        assert_eq!(markers.len(), 1);
        assert_eq!(markers[0].location, MarkerLocation::new("src/service.nim", 4));
        assert_eq!(markers[0].boundary_id, "bus");

        assert_eq!(diags.len(), 2);
        match &diags[0].error {
            MarkerParseError::AnchorFuzzy {
                original_line,
                resolved_line,
                score_millis,
            } => {
                assert_eq!(*original_line, 4);
                assert_eq!(*resolved_line, 4);
                assert!(*score_millis >= 600);
            }
            other => panic!("expected AnchorFuzzy, got {other:?}"),
        }
        match &diags[1].error {
            MarkerParseError::AnchorUnmatched { reason } => {
                assert!(reason.contains("legacy_send(y)"), "reason={reason}");
            }
            other => panic!("expected AnchorUnmatched, got {other:?}"),
        }
    }

    #[test]
    fn load_patch_markers_disambiguates_duplicates_with_line_hint_and_flags_ambiguous() {
        let dup_src = "\
fn one(id: u64) {
    prepare(id);
    send(id);
    finish(id);
}

fn two(id: u64) {
    prepare(id);
    send(id);
    finish(id);
}
";
        // Hunk near line 9 uniquely picks `two`.
        let patch_disambiguated = "\
--- a/src/dup.rs
+++ b/src/dup.rs
@@ -8,3 +8,4 @@ fn two(id: u64) {
     prepare(id);
+    // codetracer: send \"dup\" key=id
     send(id);
     finish(id);
";
        let (markers, diags) = load_patch_markers(patch_disambiguated, |_| Some(dup_src.to_string()));
        assert!(diags.is_empty(), "unexpected diagnostics: {diags:?}");
        assert_eq!(markers.len(), 1);
        assert_eq!(markers[0].location.line, 9);

        // Hunk at line 6 is equidistant (distance 3 from both line 3 and line 9) -> Ambiguous!
        let patch_equidistant = "\
--- a/src/dup.rs
+++ b/src/dup.rs
@@ -5,3 +5,4 @@
     prepare(id);
+    // codetracer: send \"dup\" key=id
     send(id);
     finish(id);
";
        let (markers_amb, diags_amb) = load_patch_markers(patch_equidistant, |_| Some(dup_src.to_string()));
        assert!(markers_amb.is_empty(), "ambiguous hunk must not attach");
        assert_eq!(diags_amb.len(), 1);
        assert_eq!(
            diags_amb[0].error,
            MarkerParseError::AnchorAmbiguous { candidates: vec![3, 9] }
        );
    }

    #[test]
    fn toml_and_patch_milestone_markers_parse_cleanly() {
        let toml_text = r#"
[[marker]]
boundary_id = "eth-slot"
direction = "milestone"
path = "beacon_chain/slot_clock.nim"
line = 42
key = "slot"
show = "Slot {slot} · Epoch {epoch}"
desc = "New beacon slot boundary"

[[marker]]
boundary_id = "phase-transition"
kind = "milestone"
path = "src/pipeline.rs"
line = 18
show = "Phase 2"
"#;
        let decls = parse_toml_markers(toml_text).expect("milestone TOML parses");
        assert_eq!(decls.len(), 2);
        assert_eq!(decls[0].direction, MarkerDirection::Milestone);
        assert_eq!(decls[0].boundary_id, "eth-slot");
        assert_eq!(decls[0].key_text, "slot");
        assert_eq!(decls[0].show_text.as_deref(), Some("Slot {slot} · Epoch {epoch}"));
        assert_eq!(decls[1].direction, MarkerDirection::Milestone);
        assert_eq!(decls[1].boundary_id, "phase-transition");
        assert_eq!(decls[1].key_text, "");
        assert_eq!(decls[1].show_text.as_deref(), Some("Phase 2"));

        let src = "\
proc onSlotStart(slot: uint64, epoch: uint64) =
  updateHead(slot)
  broadcastClock(slot)
";
        let patch = "\
--- a/beacon_chain/slot_clock.nim
+++ b/beacon_chain/slot_clock.nim
@@ -1,3 +1,4 @@ proc onSlotStart(slot: uint64, epoch: uint64) =
 proc onSlotStart(slot: uint64, epoch: uint64) =
+  # codetracer: milestone \"eth-slot\" key=slot show=\"Slot {slot} · Epoch {epoch}\"
   updateHead(slot)
   broadcastClock(slot)
";
        let (patch_markers, diags) = load_patch_markers(patch, |_| Some(src.to_string()));
        assert!(diags.is_empty(), "unexpected diagnostics: {diags:?}");
        assert_eq!(patch_markers.len(), 1);
        assert_eq!(patch_markers[0].direction, MarkerDirection::Milestone);
        assert_eq!(patch_markers[0].boundary_id, "eth-slot");
        assert_eq!(patch_markers[0].key_text, "slot");
        assert_eq!(
            patch_markers[0].show_text.as_deref(),
            Some("Slot {slot} · Epoch {epoch}")
        );
        assert_eq!(patch_markers[0].location.line, 2);
    }

    #[test]
    fn test_span_start_span_end_and_note_markers_across_toml_comment_and_patch() {
        // 1. TOML authoring path (`direction` and `kind` aliases)
        let toml_text = r#"
[[marker]]
boundary_id = "produce-block"
direction = "span_start"
path = "beacon_chain/validator.nim"
line = 100
key = "slot"
show = "Produce block slot={slot}"

[[marker]]
boundary_id = "produce-block"
direction = "span_end"
path = "beacon_chain/validator.nim"
line = 148
key = "slot"

[[marker]]
boundary_id = "fork-choice-note"
kind = "note"
path = "beacon_chain/fork_choice.nim"
line = 55
show = "Head updated to {head_root}"
"#;
        let decls = parse_toml_markers(toml_text).expect("span & note TOML parses");
        assert_eq!(decls.len(), 3);
        assert_eq!(decls[0].direction, MarkerDirection::SpanStart);
        assert_eq!(decls[0].direction.opposite(), MarkerDirection::SpanEnd);
        assert_eq!(decls[1].direction, MarkerDirection::SpanEnd);
        assert_eq!(decls[1].direction.opposite(), MarkerDirection::SpanStart);
        assert_eq!(decls[2].direction, MarkerDirection::Note);
        assert_eq!(decls[2].key_text, "");

        // 2. Comment scanner & patch overlay path
        let src = "\
proc produceBlock(slot: uint64) =
  let body = buildPayload(slot)
  publishBlock(body)
";
        let patch = "\
--- a/beacon_chain/validator.nim
+++ b/beacon_chain/validator.nim
@@ -1,3 +1,6 @@ proc produceBlock(slot: uint64) =
 proc produceBlock(slot: uint64) =
+  # codetracer: span_start \"produce-block\" key=slot show=\"Build slot={slot}\"
   let body = buildPayload(slot)
+  # codetracer: note \"builder-note\" show=\"Built local payload\"
   publishBlock(body)
+  # codetracer: span_end \"produce-block\" key=slot
";
        let (patch_markers, diags) = load_patch_markers(patch, |_| Some(src.to_string()));
        assert!(diags.is_empty(), "unexpected diagnostics: {diags:?}");
        assert_eq!(patch_markers.len(), 3);
        assert_eq!(patch_markers[0].direction, MarkerDirection::SpanStart);
        assert_eq!(patch_markers[1].direction, MarkerDirection::Note);
        assert_eq!(patch_markers[2].direction, MarkerDirection::SpanEnd);

        // 3. MarkerPayload JSON round-trip preserves snake_case directions
        for dir in [
            MarkerDirection::Send,
            MarkerDirection::Recv,
            MarkerDirection::Milestone,
            MarkerDirection::SpanStart,
            MarkerDirection::SpanEnd,
            MarkerDirection::Note,
        ] {
            let p = MarkerPayload {
                marker_id: 1,
                boundary_id: "b".to_string(),
                direction: dir,
                key_text: "k".to_string(),
                key_value: "v".to_string(),
                show_text: None,
                show_value: None,
                description: None,
                format: None,
            };
            let encoded = p.encode();
            let decoded = MarkerPayload::decode(&encoded).expect("decode payload");
            assert_eq!(decoded.direction, dir);
            assert!(encoded.contains(&format!("\"{}\"", dir.as_str())));
        }
    }
}
