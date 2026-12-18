//! Declarative Sequence Diagram named configurations (`.codetracer/sequence-diagrams/<name>.toml`)
//! and structured query parser (`status:late`, `kind:span`, `duration>500ms`, etc.).
//!
//! Zero new crate dependencies: built directly on `serde` + `toml`.

use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// Severity level for SLA rules and header anomaly counters.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SlaSeverity {
    #[default]
    Info,
    Warn,
    Error,
}

impl SlaSeverity {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Info => "info",
            Self::Warn => "warn",
            Self::Error => "error",
        }
    }
}

/// Which primitive kind an SLA rule applies to (`span`, `message`, or `any`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SlaRuleKind {
    #[default]
    Any,
    Span,
    Message,
}

/// Relative-to-milestone deadline constraint (e.g. `start_deadline_after = { milestone = "eth-slot", max_ms = 200 }`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MilestoneDeadline {
    pub milestone: String,
    pub max_ms: u64,
}

fn default_rule_severity() -> SlaSeverity {
    SlaSeverity::Warn
}

fn default_show_stepper() -> bool {
    true
}

/// Declarative timing / SLA rule evaluated incrementally in O(1) as milestones,
/// spans, and messages stream into `StreamingSequenceModel`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SlaRuleConfig {
    pub boundary: String,
    #[serde(default)]
    pub kind: SlaRuleKind,
    #[serde(default)]
    pub max_duration_ms: Option<u64>,
    #[serde(default)]
    pub start_deadline_after: Option<MilestoneDeadline>,
    #[serde(default)]
    pub end_deadline_after: Option<MilestoneDeadline>,
    #[serde(default = "default_rule_severity")]
    pub severity: SlaSeverity,
    #[serde(default)]
    pub color: Option<String>,
    #[serde(default)]
    pub label: Option<String>,
}

/// Declarative quick-jump counter chip rendered in the Sequence Diagram header.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HeaderCounterConfig {
    pub id: String,
    pub label: String,
    pub query: String,
    #[serde(default)]
    pub severity: SlaSeverity,
    #[serde(default = "default_show_stepper")]
    pub show_stepper: bool,
}

/// Optional visual grouping of lifelines (e.g. "Consensus Layer", "Execution Layer").
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LifelineGroupConfig {
    pub name: String,
    #[serde(default)]
    pub members: Vec<String>,
}

/// Named `.codetracer/sequence-diagrams/<name>.toml` configuration preset.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct SequenceDiagramConfig {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub include_boundaries: Vec<String>,
    #[serde(default)]
    pub lifeline_order: Vec<String>,
    #[serde(default)]
    pub lifeline_groups: Vec<LifelineGroupConfig>,
    #[serde(default)]
    pub rules: Vec<SlaRuleConfig>,
    #[serde(default)]
    pub header_counters: Vec<HeaderCounterConfig>,
}

/// Discovered config file with its stable slug `id` (filename stem) and path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoadedSequenceDiagramConfig {
    pub id: String,
    pub path: PathBuf,
    pub config: SequenceDiagramConfig,
}

/// Error returned when parsing a `.codetracer/sequence-diagrams/<name>.toml` file fails.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SequenceDiagramConfigError {
    Parse(String),
    Validation(String),
}

impl std::fmt::Display for SequenceDiagramConfigError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Parse(msg) => write!(f, "sequence diagram config parse error: {msg}"),
            Self::Validation(msg) => write!(f, "sequence diagram config validation error: {msg}"),
        }
    }
}

impl std::error::Error for SequenceDiagramConfigError {}

/// Parse a `.codetracer/sequence-diagrams/<name>.toml` document.
pub fn parse_sequence_diagram_config(
    toml_text: &str,
    fallback_id: &str,
) -> Result<SequenceDiagramConfig, SequenceDiagramConfigError> {
    let mut cfg: SequenceDiagramConfig =
        toml::from_str(toml_text).map_err(|e| SequenceDiagramConfigError::Parse(e.to_string()))?;
    if cfg.name.trim().is_empty() {
        cfg.name = fallback_id.to_string();
    }
    for rule in &cfg.rules {
        if rule.boundary.trim().is_empty() {
            return Err(SequenceDiagramConfigError::Validation(
                "SLA rule is missing non-empty `boundary`".to_string(),
            ));
        }
    }
    for counter in &cfg.header_counters {
        if counter.id.trim().is_empty() || counter.label.trim().is_empty() {
            return Err(SequenceDiagramConfigError::Validation(
                "header counter requires non-empty `id` and `label`".to_string(),
            ));
        }
    }
    Ok(cfg)
}

/// Built-in default header counters used when no preset defines `[[header_counters]]`.
pub fn default_header_counters() -> Vec<HeaderCounterConfig> {
    vec![
        HeaderCounterConfig {
            id: "undelivered".to_string(),
            label: "Undelivered".to_string(),
            query: "status:undelivered".to_string(),
            severity: SlaSeverity::Error,
            show_stepper: true,
        },
        HeaderCounterConfig {
            id: "late".to_string(),
            label: "Late / SLA".to_string(),
            query: "status:late".to_string(),
            severity: SlaSeverity::Warn,
            show_stepper: true,
        },
        HeaderCounterConfig {
            id: "milestones".to_string(),
            label: "Milestones".to_string(),
            query: "kind:milestone".to_string(),
            severity: SlaSeverity::Info,
            show_stepper: true,
        },
    ]
}

/// Discover all valid `.codetracer/sequence-diagrams/*.toml` presets across
/// the given root directories in priority order (first root wins on duplicate id).
pub fn discover_sequence_diagram_configs(roots: &[&Path]) -> Vec<LoadedSequenceDiagramConfig> {
    let mut out = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();

    for root in roots {
        let dir = root.join(".codetracer").join("sequence-diagrams");
        if !dir.is_dir() {
            continue;
        }
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        let mut paths: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.is_file() && p.extension().and_then(|e| e.to_str()) == Some("toml"))
            .collect();
        paths.sort();

        for path in paths {
            let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
                continue;
            };
            let id = stem.to_string();
            if seen_ids.contains(&id) {
                continue;
            }
            let Ok(raw) = fs::read_to_string(&path) else {
                continue;
            };
            let Ok(config) = parse_sequence_diagram_config(&raw, &id) else {
                continue;
            };
            seen_ids.insert(id.clone());
            out.push(LoadedSequenceDiagramConfig { id, path, config });
        }
    }

    out.sort_by(|a, b| a.id.cmp(&b.id));
    out
}

/// Look up a discovered config by slug `id` or display `name` (case-insensitive).
pub fn find_sequence_diagram_config<'a>(
    configs: &'a [LoadedSequenceDiagramConfig],
    selector: &str,
) -> Option<&'a LoadedSequenceDiagramConfig> {
    let needle = selector.trim();
    if needle.is_empty() || needle.eq_ignore_ascii_case("default") {
        return None;
    }
    configs
        .iter()
        .find(|c| c.id.eq_ignore_ascii_case(needle) || c.config.name.eq_ignore_ascii_case(needle))
}

// ---------------------------------------------------------------------------
// Structured query parser shared by `search`/`query` and `[[header_counters]]`
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum QueryStatusFilter {
    Late,
    LateStart,
    Slow,
    MissedDeadline,
    Anomaly,
    Ok,
    Undelivered,
    Pending,
    Delivered,
    InFlight,
    External,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum QueryKindFilter {
    Span,
    Message,
    Matched,
    Multicast,
    Unmatched,
    Milestone,
    Note,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum QueryDurationOp {
    Gt,
    Gte,
    Lt,
    Lte,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct QueryDurationFilter {
    pub op: QueryDurationOp,
    pub threshold_us: u64,
}

impl QueryDurationFilter {
    pub fn matches_us(self, duration_us: Option<u64>) -> bool {
        let Some(us) = duration_us else {
            return false;
        };
        match self.op {
            QueryDurationOp::Gt => us > self.threshold_us,
            QueryDurationOp::Gte => us >= self.threshold_us,
            QueryDurationOp::Lt => us < self.threshold_us,
            QueryDurationOp::Lte => us <= self.threshold_us,
        }
    }
}

/// Fast-path index hint when a structured query maps cleanly to a single
/// incrementally maintained posting list on `StreamingSequenceModel`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FastPostingHint {
    Undelivered,
    Late,
    Slow,
    Milestones,
    Spans,
    Notes,
    Topic(String),
}

/// Parsed structured search query supporting:
/// - `status:late|late_start|slow|missed|missed_deadline|anomaly|sla|ok|undelivered|pending|delivered|in_flight|external`
/// - `kind:span|message|matched|multicast|unmatched|milestone|note`
/// - `boundary:<id>` / `topic:<id>`
/// - `participant:<name>` / `client:<name>`
/// - `duration>500ms`, `duration>=1s`, `duration<200us`, `latency>50ms`
/// - Free-text terms (case-insensitive substring match across label/key/topic/participant/detail/badge)
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct ParsedSequenceQuery {
    pub statuses: Vec<QueryStatusFilter>,
    pub kinds: Vec<QueryKindFilter>,
    pub topics: Vec<String>,
    pub participants: Vec<String>,
    pub durations: Vec<QueryDurationFilter>,
    pub text_terms: Vec<String>,
}

impl ParsedSequenceQuery {
    pub fn parse(raw: &str) -> Self {
        let mut parsed = Self::default();
        for token in split_query_tokens(raw) {
            let trimmed = token.trim();
            if trimmed.is_empty() {
                continue;
            }
            if let Some(dur) = parse_duration_expr(trimmed) {
                parsed.durations.push(dur);
                continue;
            }
            if let Some((prefix, val)) = trimmed.split_once(':') {
                let p_lower = prefix.to_ascii_lowercase();
                let v_trimmed = val.trim().trim_matches('"');
                if v_trimmed.is_empty() {
                    continue;
                }
                match p_lower.as_str() {
                    "status" | "sla" => {
                        if let Some(st) = parse_status_filter(v_trimmed) {
                            parsed.statuses.push(st);
                        } else {
                            parsed.text_terms.push(trimmed.to_ascii_lowercase());
                        }
                        continue;
                    }
                    "kind" | "type" => {
                        if let Some(k) = parse_kind_filter(v_trimmed) {
                            parsed.kinds.push(k);
                        } else {
                            parsed.text_terms.push(trimmed.to_ascii_lowercase());
                        }
                        continue;
                    }
                    "topic" | "boundary" => {
                        parsed.topics.push(v_trimmed.to_ascii_lowercase());
                        continue;
                    }
                    "participant" | "client" | "process" => {
                        parsed.participants.push(v_trimmed.to_ascii_lowercase());
                        continue;
                    }
                    _ => {}
                }
            }
            parsed.text_terms.push(trimmed.trim_matches('"').to_ascii_lowercase());
        }
        parsed
    }

    pub fn is_empty(&self) -> bool {
        self.statuses.is_empty()
            && self.kinds.is_empty()
            && self.topics.is_empty()
            && self.participants.is_empty()
            && self.durations.is_empty()
            && self.text_terms.is_empty()
    }

    /// If this query consists of a single predicate backed by an incremental
    /// posting list, return the hint so `StreamingSequenceModel::query` can
    /// slice in O(count) without scanning all N edges.
    pub fn fast_posting_hint(&self) -> Option<FastPostingHint> {
        let count = self.statuses.len()
            + self.kinds.len()
            + self.topics.len()
            + self.participants.len()
            + self.durations.len()
            + self.text_terms.len();
        if count != 1 {
            return None;
        }
        if let Some(&st) = self.statuses.first() {
            return match st {
                QueryStatusFilter::Undelivered => Some(FastPostingHint::Undelivered),
                QueryStatusFilter::Late => Some(FastPostingHint::Late),
                QueryStatusFilter::Slow => Some(FastPostingHint::Slow),
                _ => None,
            };
        }
        if let Some(&k) = self.kinds.first() {
            return match k {
                QueryKindFilter::Milestone => Some(FastPostingHint::Milestones),
                QueryKindFilter::Span => Some(FastPostingHint::Spans),
                QueryKindFilter::Note => Some(FastPostingHint::Notes),
                _ => None,
            };
        }
        if let Some(topic) = self.topics.first() {
            return Some(FastPostingHint::Topic(topic.clone()));
        }
        None
    }
}

fn split_query_tokens(raw: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut in_quotes = false;

    for ch in raw.chars() {
        match ch {
            '"' => {
                in_quotes = !in_quotes;
                current.push(ch);
            }
            c if c.is_whitespace() && !in_quotes => {
                if !current.is_empty() {
                    tokens.push(std::mem::take(&mut current));
                }
            }
            c => current.push(c),
        }
    }
    if !current.is_empty() {
        tokens.push(current);
    }
    tokens
}

fn parse_status_filter(val: &str) -> Option<QueryStatusFilter> {
    match val.to_ascii_lowercase().as_str() {
        "late" => Some(QueryStatusFilter::Late),
        "late_start" | "late-start" => Some(QueryStatusFilter::LateStart),
        "slow" => Some(QueryStatusFilter::Slow),
        "missed" | "missed_deadline" | "missed-deadline" => Some(QueryStatusFilter::MissedDeadline),
        "anomaly" | "sla" | "violation" => Some(QueryStatusFilter::Anomaly),
        "ok" => Some(QueryStatusFilter::Ok),
        "undelivered" => Some(QueryStatusFilter::Undelivered),
        "pending" => Some(QueryStatusFilter::Pending),
        "delivered" => Some(QueryStatusFilter::Delivered),
        "in_flight" | "in-flight" | "inflight" | "in_flight_at_trace_end" => Some(QueryStatusFilter::InFlight),
        "external" => Some(QueryStatusFilter::External),
        _ => None,
    }
}

fn parse_kind_filter(val: &str) -> Option<QueryKindFilter> {
    match val.to_ascii_lowercase().as_str() {
        "span" | "activation" => Some(QueryKindFilter::Span),
        "message" | "msg" | "arrow" => Some(QueryKindFilter::Message),
        "matched" => Some(QueryKindFilter::Matched),
        "multicast" => Some(QueryKindFilter::Multicast),
        "unmatched" => Some(QueryKindFilter::Unmatched),
        "milestone" | "divider" => Some(QueryKindFilter::Milestone),
        "note" => Some(QueryKindFilter::Note),
        _ => None,
    }
}

fn parse_duration_expr(token: &str) -> Option<QueryDurationFilter> {
    let lower = token.to_ascii_lowercase();
    let rest = lower
        .strip_prefix("duration")
        .or_else(|| lower.strip_prefix("latency"))
        .or_else(|| lower.strip_prefix("dur"))?;

    let (op, num_unit) = if let Some(r) = rest.strip_prefix(">=") {
        (QueryDurationOp::Gte, r)
    } else if let Some(r) = rest.strip_prefix("<=") {
        (QueryDurationOp::Lte, r)
    } else if let Some(r) = rest.strip_prefix('>') {
        (QueryDurationOp::Gt, r)
    } else if let Some(r) = rest.strip_prefix('<') {
        (QueryDurationOp::Lt, r)
    } else {
        return None;
    };

    let threshold_us = parse_duration_to_us(num_unit)?;
    Some(QueryDurationFilter { op, threshold_us })
}

fn parse_duration_to_us(raw: &str) -> Option<u64> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    let (num_str, multiplier_us): (&str, f64) = if let Some(n) = s.strip_suffix("ms") {
        (n, 1_000.0)
    } else if let Some(n) = s.strip_suffix("us") {
        (n, 1.0)
    } else if let Some(n) = s.strip_suffix("µs") {
        (n, 1.0)
    } else if let Some(n) = s.strip_suffix("ns") {
        (n, 0.001)
    } else if let Some(n) = s.strip_suffix('s') {
        (n, 1_000_000.0)
    } else {
        // Default unit: milliseconds when bare number is provided
        (s, 1_000.0)
    };
    let val: f64 = num_str.trim().parse().ok()?;
    if !val.is_finite() || val < 0.0 {
        return None;
    }
    Some((val * multiplier_us).round() as u64)
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]
mod tests {
    use super::*;

    #[test]
    fn parse_named_sequence_diagram_config_with_rules_and_counters() {
        let toml_text = r##"
name = "Ethereum Honest Validator"
description = "Slot-relative SLA rules for validator duties and Engine API"
include_boundaries = ["eth-slot", "produce-block", "engine-new-payload"]
lifeline_order = ["nimbus-cl", "prysm-cl", "geth-el-0"]

[[lifeline_groups]]
name = "Consensus Layer"
members = ["nimbus-cl", "prysm-cl"]

[[rules]]
boundary = "produce-block"
kind = "span"
max_duration_ms = 500
start_deadline_after = { milestone = "eth-slot", max_ms = 200 }
end_deadline_after = { milestone = "eth-slot", max_ms = 4000 }
severity = "error"
color = "#ef4444"
label = "LATE START"

[[rules]]
boundary = "engine-new-payload"
kind = "message"
max_duration_ms = 250
severity = "warn"
label = "SLOW"

[[header_counters]]
id = "undelivered"
label = "Undelivered"
query = "status:undelivered"
severity = "error"
show_stepper = true

[[header_counters]]
id = "slow-spans"
label = "Slow >500ms"
query = "kind:span duration>500ms"
severity = "warn"
show_stepper = true
"##;
        let cfg = parse_sequence_diagram_config(toml_text, "eth-honest-validator").expect("config parses");
        assert_eq!(cfg.name, "Ethereum Honest Validator");
        assert_eq!(cfg.include_boundaries.len(), 3);
        assert_eq!(cfg.lifeline_order, vec!["nimbus-cl", "prysm-cl", "geth-el-0"]);
        assert_eq!(cfg.lifeline_groups.len(), 1);
        assert_eq!(cfg.rules.len(), 2);
        assert_eq!(cfg.rules[0].kind, SlaRuleKind::Span);
        assert_eq!(cfg.rules[0].max_duration_ms, Some(500));
        assert_eq!(
            cfg.rules[0].start_deadline_after,
            Some(MilestoneDeadline {
                milestone: "eth-slot".to_string(),
                max_ms: 200,
            })
        );
        assert_eq!(cfg.rules[0].severity, SlaSeverity::Error);
        assert_eq!(cfg.header_counters.len(), 2);
        assert_eq!(cfg.header_counters[1].query, "kind:span duration>500ms");
    }

    #[test]
    fn parse_structured_query_tokens_and_duration_units() {
        let q = ParsedSequenceQuery::parse("kind:span status:late duration>500ms topic:produce-block nimbus");
        assert_eq!(q.kinds, vec![QueryKindFilter::Span]);
        assert_eq!(q.statuses, vec![QueryStatusFilter::Late]);
        assert_eq!(
            q.durations,
            vec![QueryDurationFilter {
                op: QueryDurationOp::Gt,
                threshold_us: 500_000,
            }]
        );
        assert_eq!(q.topics, vec!["produce-block"]);
        assert_eq!(q.text_terms, vec!["nimbus"]);
        assert!(q.fast_posting_hint().is_none());

        let fast_late = ParsedSequenceQuery::parse("status:late");
        assert_eq!(fast_late.fast_posting_hint(), Some(FastPostingHint::Late));

        let fast_ms = ParsedSequenceQuery::parse("kind:milestone");
        assert_eq!(fast_ms.fast_posting_hint(), Some(FastPostingHint::Milestones));

        let dur_sec = ParsedSequenceQuery::parse("latency>=1.5s duration<250us");
        assert_eq!(dur_sec.durations.len(), 2);
        assert_eq!(dur_sec.durations[0].threshold_us, 1_500_000);
        assert_eq!(dur_sec.durations[1].threshold_us, 250);
    }

    #[test]
    fn discover_configs_from_dot_codetracer_directory() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let cfg_dir = tmp.path().join(".codetracer").join("sequence-diagrams");
        fs::create_dir_all(&cfg_dir).expect("mkdir");
        fs::write(
            cfg_dir.join("eth-honest-validator.toml"),
            r#"
name = "Honest Validator"
[[header_counters]]
id = "late"
label = "Late Starts"
query = "status:late"
severity = "warn"
"#,
        )
        .expect("write config");

        let found = discover_sequence_diagram_configs(&[tmp.path()]);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].id, "eth-honest-validator");
        assert_eq!(found[0].config.name, "Honest Validator");
        assert!(find_sequence_diagram_config(&found, "eth-honest-validator").is_some());
        assert!(find_sequence_diagram_config(&found, "Honest Validator").is_some());
        assert!(find_sequence_diagram_config(&found, "default").is_none());
    }
}
