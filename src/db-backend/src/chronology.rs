//! Unified High-Level Chronology / Event Log classification and span merging.
//!
//! HTTP requests, on-chain transactions, P2P/gossipsub messages, runtime
//! errors, custom blessed-HTML events, and low-level I/O events all flow into
//! ONE chronological stream (`ProgramEvent`) tagged with [`EventImportance`]
//! (`high_level` | `detail`), [`EventCategory`], optional `schema_id`,
//! structured `fields`, and optional `custom_html`.
//!
//! Zero per-project configuration is required: capturing/recording layers that
//! emit `web-request` spans, `tx`/`on-chain-tx` spans, `EventLogKind::EvmEvent`,
//! `EventLogKind::Error`, libp2p gossipsub / correlation markers, or metadata
//! carrying `importance: "high_level"` / `customHtml` are automatically
//! promoted to [`EventImportance::HighLevel`].

use std::collections::HashMap;

use codetracer_trace_types::EventLogKind;
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::Value as JsonValue;

use crate::ctfs_trace_reader::span_stream::{SPAN_TYPE_PROCESS, SPAN_TYPE_WEB_REQUEST, SpanRecord, SpanStatus};
use crate::task::ProgramEvent;

/// Well-known high-level span types in addition to `SPAN_TYPE_WEB_REQUEST`.
pub const SPAN_TYPE_HTTP: &str = "http";
pub const SPAN_TYPE_TX: &str = "tx";
pub const SPAN_TYPE_ON_CHAIN_TX: &str = "on-chain-tx";
pub const SPAN_TYPE_BLOCKCHAIN_TX: &str = "blockchain-tx";
pub const SPAN_TYPE_EVM_TX: &str = "evm-tx";
pub const SPAN_TYPE_P2P: &str = "p2p";
pub const SPAN_TYPE_GOSSIPSUB: &str = "gossipsub";
pub const SPAN_TYPE_LIBP2P: &str = "libp2p";

/// Semantic importance tier of a chronology entry.
///
/// Defaults to [`EventImportance::Detail`] so legacy traces and plain I/O rows
/// stay backward-compatible while high-level milestones surface cleanly in the
/// `High-level` view.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum EventImportance {
    HighLevel,
    #[default]
    Detail,
}

impl EventImportance {
    pub fn parse_str(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "high_level" | "high-level" | "highlevel" | "high" => Some(Self::HighLevel),
            "detail" | "low_level" | "low-level" | "all" => Some(Self::Detail),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::HighLevel => "high_level",
            Self::Detail => "detail",
        }
    }
}

/// High-level category chip / filter bucket for a chronology entry.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum EventCategory {
    #[default]
    Io,
    Http,
    Tx,
    P2p,
    Error,
    Trace,
    Process,
    Custom,
}

impl EventCategory {
    pub fn parse_str(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "io" | "std" | "file" | "filesystem" | "network" => Some(Self::Io),
            "http" | "web" | "web-request" | "request" => Some(Self::Http),
            "tx" | "evm" | "blockchain" | "on-chain" | "on_chain" | "transaction" => Some(Self::Tx),
            "p2p" | "gossipsub" | "libp2p" | "correlation" | "marker" | "message" => Some(Self::P2p),
            "error" | "errors" | "err" => Some(Self::Error),
            "trace" | "tracepoint" => Some(Self::Trace),
            "process" | "proc" | "exec" => Some(Self::Process),
            "custom" | "plugin" | "user" => Some(Self::Custom),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Io => "io",
            Self::Http => "http",
            Self::Tx => "tx",
            Self::P2p => "p2p",
            Self::Error => "error",
            Self::Trace => "trace",
            Self::Process => "process",
            Self::Custom => "custom",
        }
    }
}

/// Optional query filter sent with `ct/event-load` for unified chronology presets.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct ChronologyFilter {
    /// When `Some(EventImportance::HighLevel)`, keep only high-level rows.
    /// When `None`, keep both `HighLevel` and `Detail`.
    pub importance: Option<EventImportance>,
    /// Empty means all categories.
    pub categories: Vec<EventCategory>,
    /// Optional exact `schema_id` (e.g. `"http"` or `"tx"`). Empty / `None` means any.
    pub schema_id: Option<String>,
}

impl ChronologyFilter {
    pub fn is_active(&self) -> bool {
        self.importance.is_some()
            || !self.categories.is_empty()
            || self.schema_id.as_deref().is_some_and(|s| !s.is_empty())
    }

    pub fn matches(&self, event: &ProgramEvent) -> bool {
        if let Some(EventImportance::HighLevel) = self.importance
            && event.importance != EventImportance::HighLevel
        {
            return false;
        }
        if !self.categories.is_empty() && !self.categories.contains(&event.category) {
            return false;
        }
        if let Some(schema) = self.schema_id.as_deref().filter(|s| !s.is_empty())
            && !event.schema_id.eq_ignore_ascii_case(schema)
        {
            return false;
        }
        true
    }
}

fn upsert_field(fields: &mut Vec<(String, String)>, key: &str, value: String) {
    if value.is_empty() {
        return;
    }
    if let Some((_, existing)) = fields.iter_mut().find(|(k, _)| k == key) {
        *existing = value;
    } else {
        fields.push((key.to_string(), value));
    }
}

fn json_str<'a>(obj: &'a serde_json::Map<String, JsonValue>, keys: &[&str]) -> Option<&'a str> {
    for key in keys {
        if let Some(s) = obj.get(*key).and_then(JsonValue::as_str)
            && !s.is_empty()
        {
            return Some(s);
        }
    }
    None
}

fn json_i64(obj: &serde_json::Map<String, JsonValue>, keys: &[&str]) -> Option<i64> {
    for key in keys {
        if let Some(v) = obj.get(*key) {
            if let Some(n) = v.as_i64() {
                return Some(n);
            }
            if let Some(s) = v.as_str()
                && let Ok(n) = s.trim().parse::<i64>()
            {
                return Some(n);
            }
        }
    }
    None
}

fn http_status_tone(code: i64, span_status: SpanStatus) -> &'static str {
    match code {
        200..=299 => "success",
        300..=399 => "redirect",
        400..=499 => "warning",
        500..=599 => "error",
        _ => match span_status {
            SpanStatus::Ok => "success",
            SpanStatus::Error => "error",
            SpanStatus::Unknown => "neutral",
        },
    }
}

fn tx_status_tone(label: &str, span_status: SpanStatus) -> &'static str {
    let lower = label.trim().to_ascii_lowercase();
    if lower.contains("revert") || lower.contains("fail") || lower.contains("err") || lower == "0" {
        "error"
    } else if lower.contains("pend") || lower.contains("warn") {
        "warning"
    } else if lower.contains("ok") || lower.contains("success") || lower.contains("confirm") || lower == "1" {
        "success"
    } else {
        match span_status {
            SpanStatus::Ok => "success",
            SpanStatus::Error => "error",
            SpanStatus::Unknown => "neutral",
        }
    }
}

/// Automatically classify a [`ProgramEvent`] into its [`EventImportance`],
/// [`EventCategory`], `schema_id`, structured `fields`, and optional
/// `custom_html`, preserving any explicit metadata hints.
pub fn classify_program_event(event: &mut ProgramEvent) {
    let semantic_lower = event.semantic_kind.to_ascii_lowercase();

    // 1. Base classification from EventLogKind + semantic_kind.
    if semantic_lower == "http" || semantic_lower == "web-request" || semantic_lower.starts_with("http.") {
        event.importance = EventImportance::HighLevel;
        event.category = EventCategory::Http;
        if event.schema_id.is_empty() {
            event.schema_id = "http".to_string();
        }
    } else if event.kind == EventLogKind::EvmEvent
        || semantic_lower == "tx"
        || semantic_lower.starts_with("tx.")
        || semantic_lower.starts_with("evm")
        || semantic_lower.starts_with("on-chain")
        || semantic_lower.starts_with("blockchain")
    {
        event.importance = EventImportance::HighLevel;
        event.category = EventCategory::Tx;
        if event.schema_id.is_empty() {
            event.schema_id = "tx".to_string();
        }
        if event.semantic_kind.is_empty() {
            event.semantic_kind = "tx".to_string();
        }
    } else if semantic_lower.contains("p2p")
        || semantic_lower.contains("gossipsub")
        || semantic_lower.contains("libp2p")
        || semantic_lower.contains("correlation")
    {
        event.importance = EventImportance::HighLevel;
        event.category = EventCategory::P2p;
        if event.schema_id.is_empty() {
            event.schema_id = "p2p".to_string();
        }
    } else {
        match event.kind {
            EventLogKind::Error => {
                event.importance = EventImportance::HighLevel;
                event.category = EventCategory::Error;
                if event.status_label.is_empty() {
                    event.status_label = "ERROR".to_string();
                }
                if event.status_tone.is_empty() {
                    event.status_tone = "error".to_string();
                }
            }
            EventLogKind::TraceLogEvent => {
                event.category = EventCategory::Trace;
            }
            EventLogKind::Exec | EventLogKind::ChangeDir | EventLogKind::ReadEnv | EventLogKind::WriteEnv => {
                event.category = EventCategory::Process;
            }
            _ => {
                event.category = EventCategory::Io;
            }
        }
    }

    // 2. Inspect optional JSON metadata for explicit high-level annotations,
    // correlation markers, tx/http structured fields, or custom blessed HTML.
    let trimmed = event.metadata.trim();
    if trimmed.starts_with('{')
        && let Ok(JsonValue::Object(obj)) = serde_json::from_str::<JsonValue>(trimmed)
    {
        if obj.get("highLevel").and_then(JsonValue::as_bool) == Some(true)
            || obj.get("high_level").and_then(JsonValue::as_bool) == Some(true)
        {
            event.importance = EventImportance::HighLevel;
        }
        if let Some(imp) = json_str(&obj, &["importance"]).and_then(EventImportance::parse_str) {
            event.importance = imp;
        }
        if let Some(cat) = json_str(&obj, &["category"]).and_then(EventCategory::parse_str) {
            event.category = cat;
        }
        if let Some(schema) = json_str(&obj, &["schemaId", "schema_id"]) {
            event.schema_id = schema.to_string();
        }
        if let Some(proc_name) = json_str(&obj, &["processName", "process_name", "process"]) {
            event.process_name = proc_name.to_string();
        }
        if let Some(html) = json_str(&obj, &["customHtml", "custom_html", "blessedHtml", "blessed_html"]) {
            event.custom_html = html.to_string();
            event.importance = EventImportance::HighLevel;
            if event.category == EventCategory::Io || event.category == EventCategory::Trace {
                event.category = EventCategory::Custom;
            }
            if event.schema_id.is_empty() {
                event.schema_id = "custom".to_string();
            }
        }
        if let Some(status) = json_str(&obj, &["status", "statusLabel", "status_label", "tx.status"]) {
            event.status_label = status.to_string();
        }
        if let Some(tone) = json_str(&obj, &["statusTone", "status_tone", "tone"]) {
            event.status_tone = tone.to_string();
        }
        if let Some(dur) = json_i64(&obj, &["durationMs", "duration_ms", "http.duration_ms"]) {
            event.duration_ms = dur;
        }
        if let Some(size) = json_i64(&obj, &["responseSize", "response_size", "http.response_size"]) {
            event.response_size = size;
        }

        // Correlation marker payload -> auto-promote to HighLevel P2p.
        if obj.contains_key("boundaryId") || obj.contains_key("boundary_id") {
            event.importance = EventImportance::HighLevel;
            if event.category == EventCategory::Trace || event.category == EventCategory::Io {
                event.category = EventCategory::P2p;
            }
            if event.schema_id.is_empty() {
                event.schema_id = "p2p".to_string();
            }
            if let Some(b) = json_str(&obj, &["boundaryId", "boundary_id"]) {
                upsert_field(&mut event.fields, "p2p.topic", b.to_string());
            }
            if let Some(d) = json_str(&obj, &["direction"]) {
                upsert_field(&mut event.fields, "p2p.direction", d.to_string());
            }
            if let Some(k) = json_str(&obj, &["keyValue", "key_value"]) {
                upsert_field(&mut event.fields, "p2p.key", k.to_string());
            }
        }

        // Structured tx fields from metadata.
        for (target_key, aliases) in [
            ("tx.chain", &["tx.chain", "chain"][..]),
            ("tx.contract", &["tx.contract", "tx.target", "contract", "to"][..]),
            ("tx.call", &["tx.call", "tx.method", "call", "method", "function"][..]),
            ("tx.status", &["tx.status", "status"][..]),
            ("tx.gas", &["tx.gas", "tx.fee", "gasUsed", "gas_used", "gas"][..]),
            ("tx.hash", &["tx.hash", "txHash", "tx_hash", "hash"][..]),
        ] {
            if let Some(v) = json_str(&obj, aliases) {
                upsert_field(&mut event.fields, target_key, v.to_string());
            } else if target_key == "tx.gas"
                && let Some(n) = json_i64(&obj, aliases)
            {
                upsert_field(&mut event.fields, target_key, n.to_string());
            }
        }

        // Explicit `fields` object.
        if let Some(JsonValue::Object(fields_obj)) = obj.get("fields") {
            for (k, v) in fields_obj {
                let text = match v {
                    JsonValue::String(s) => s.clone(),
                    JsonValue::Null => continue,
                    other => other.to_string(),
                };
                upsert_field(&mut event.fields, k, text);
            }
        }
    }

    // 3. Finalize status tone for tx events if status_label was provided.
    if event.category == EventCategory::Tx {
        if event.status_label.is_empty() {
            if let Some((_, st)) = event.fields.iter().find(|(k, _)| k == "tx.status") {
                event.status_label = st.clone();
            } else if event.content.to_ascii_lowercase().contains("revert") {
                event.status_label = "REVERTED".to_string();
            } else {
                event.status_label = "OK".to_string();
            }
        }
        if event.status_tone.is_empty() {
            event.status_tone = tx_status_tone(&event.status_label, SpanStatus::Unknown).to_string();
        }
    }

    if event.start_geid == 0 && event.direct_location_rr_ticks > 0 {
        event.start_geid = event.direct_location_rr_ticks;
    }
}

/// Convert a high-level [`SpanRecord`] (`web-request`, `tx`, `p2p`, or custom
/// high-level span) into a unified chronology [`ProgramEvent`].
///
/// Process descriptor spans (`"process"`) return `None` — they supply process
/// names for sibling spans via [`merge_chronology_events`].
pub fn program_event_from_span(
    span: &SpanRecord,
    index: usize,
    max_step: i64,
    process_name: &str,
) -> Option<ProgramEvent> {
    if span.span_type == SPAN_TYPE_PROCESS {
        return None;
    }

    let span_type_lower = span.span_type.to_ascii_lowercase();
    let is_http = span_type_lower == SPAN_TYPE_WEB_REQUEST || span_type_lower == SPAN_TYPE_HTTP;
    let is_tx = matches!(
        span_type_lower.as_str(),
        SPAN_TYPE_TX | SPAN_TYPE_ON_CHAIN_TX | SPAN_TYPE_BLOCKCHAIN_TX | SPAN_TYPE_EVM_TX
    );
    let is_p2p = matches!(
        span_type_lower.as_str(),
        SPAN_TYPE_P2P | SPAN_TYPE_GOSSIPSUB | SPAN_TYPE_LIBP2P
    );
    let custom_html = span
        .metadata_value("custom_html")
        .or_else(|| span.metadata_value("customHtml"))
        .or_else(|| span.metadata_value("blessed_html"))
        .unwrap_or("")
        .to_string();
    let explicit_high = span.metadata_value("importance").and_then(EventImportance::parse_str)
        == Some(EventImportance::HighLevel)
        || !custom_html.is_empty();

    if !is_http && !is_tx && !is_p2p && !explicit_high {
        return None;
    }

    let mut fields: Vec<(String, String)> = span.metadata.clone();
    let proc_label = if !process_name.is_empty() {
        process_name.to_string()
    } else {
        span.metadata_value("process.name")
            .or_else(|| span.metadata_value("process"))
            .unwrap_or("")
            .to_string()
    };

    let duration_ms = span
        .metadata_value("http.duration_ms")
        .or_else(|| span.metadata_value("duration_ms"))
        .and_then(|v| v.trim().parse::<i64>().ok())
        .unwrap_or_else(|| {
            if !span.is_open && span.end_wall_ns > span.start_wall_ns {
                ((span.end_wall_ns - span.start_wall_ns) / 1_000_000) as i64
            } else {
                0
            }
        });
    let response_size = span
        .metadata_value("http.response_size")
        .or_else(|| span.metadata_value("response_size"))
        .and_then(|v| v.trim().parse::<i64>().ok())
        .unwrap_or(0);

    let (kind, semantic_kind, category, schema_id, content, status_label, status_tone) = if is_http {
        let method = span.metadata_value("http.method").unwrap_or("GET").to_ascii_uppercase();
        let url = span
            .metadata_value("http.url")
            .unwrap_or(span.label.as_str())
            .to_string();
        let status_code = span
            .metadata_value("http.status_code")
            .and_then(|v| v.trim().parse::<i64>().ok())
            .unwrap_or(0);
        upsert_field(&mut fields, "http.method", method.clone());
        upsert_field(&mut fields, "http.url", url.clone());
        if status_code > 0 {
            upsert_field(&mut fields, "http.status_code", status_code.to_string());
        }
        if duration_ms > 0 {
            upsert_field(&mut fields, "http.duration_ms", duration_ms.to_string());
        }
        if response_size > 0 {
            upsert_field(&mut fields, "http.response_size", response_size.to_string());
        }
        let status_lbl = if span.is_open {
            "—".to_string()
        } else if status_code > 0 {
            status_code.to_string()
        } else {
            match span.status {
                SpanStatus::Ok => "OK".to_string(),
                SpanStatus::Error => "ERR".to_string(),
                SpanStatus::Unknown => "—".to_string(),
            }
        };
        let tone = if span.is_open {
            "neutral"
        } else {
            http_status_tone(status_code, span.status)
        };
        let summary = if url.is_empty() {
            span.label.clone()
        } else {
            format!("{method} {url}")
        };
        (
            EventLogKind::Socket,
            "http".to_string(),
            EventCategory::Http,
            "http".to_string(),
            summary,
            status_lbl,
            tone.to_string(),
        )
    } else if is_tx {
        let contract = span
            .metadata_value("tx.contract")
            .or_else(|| span.metadata_value("tx.target"))
            .unwrap_or("")
            .to_string();
        let call = span
            .metadata_value("tx.call")
            .or_else(|| span.metadata_value("tx.method"))
            .unwrap_or(span.label.as_str())
            .to_string();
        let status_lbl = if span.is_open {
            "PENDING".to_string()
        } else {
            span.metadata_value("tx.status")
                .map(str::to_string)
                .unwrap_or_else(|| match span.status {
                    SpanStatus::Ok => "OK".to_string(),
                    SpanStatus::Error => "REVERTED".to_string(),
                    SpanStatus::Unknown => "OK".to_string(),
                })
        };
        let tone = tx_status_tone(&status_lbl, span.status);
        let summary = if !call.is_empty() && !contract.is_empty() {
            format!("{call}({contract})")
        } else if !span.label.is_empty() {
            span.label.clone()
        } else {
            contract
        };
        (
            EventLogKind::EvmEvent,
            "tx".to_string(),
            EventCategory::Tx,
            "tx".to_string(),
            summary,
            status_lbl,
            tone.to_string(),
        )
    } else if is_p2p {
        let topic = span
            .metadata_value("p2p.topic")
            .or_else(|| span.metadata_value("topic"))
            .unwrap_or(span.label.as_str())
            .to_string();
        let status_lbl = span
            .metadata_value("p2p.direction")
            .unwrap_or(match span.status {
                SpanStatus::Error => "ERR",
                _ => "OK",
            })
            .to_string();
        let tone = match span.status {
            SpanStatus::Error => "error",
            SpanStatus::Ok => "info",
            SpanStatus::Unknown => "neutral",
        };
        (
            EventLogKind::Socket,
            "p2p".to_string(),
            EventCategory::P2p,
            "p2p".to_string(),
            topic,
            status_lbl,
            tone.to_string(),
        )
    } else {
        let status_lbl = span
            .metadata_value("status")
            .unwrap_or(match span.status {
                SpanStatus::Ok => "OK",
                SpanStatus::Error => "ERROR",
                SpanStatus::Unknown => "",
            })
            .to_string();
        let tone = span
            .metadata_value("tone")
            .unwrap_or(match span.status {
                SpanStatus::Ok => "success",
                SpanStatus::Error => "error",
                SpanStatus::Unknown => "neutral",
            })
            .to_string();
        let schema = span
            .metadata_value("schema_id")
            .unwrap_or(if span.span_type.is_empty() {
                "custom"
            } else {
                span.span_type.as_str()
            })
            .to_string();
        (
            EventLogKind::TraceLogEvent,
            schema.clone(),
            EventCategory::Custom,
            schema,
            span.label.clone(),
            status_lbl,
            tone,
        )
    };

    let step = span.start_step as i64;
    let effective_max = max_step.max(span.end_step as i64).max(step);
    Some(ProgramEvent {
        kind,
        semantic_kind,
        content,
        rr_event_id: usize::try_from(span.span_id).unwrap_or(index),
        high_level_path: span.external_path.clone(),
        high_level_line: 0,
        metadata: String::new(),
        bytes: usize::try_from(response_size.max(0)).unwrap_or(0),
        stdout: false,
        direct_location_rr_ticks: step,
        tracepoint_result_index: -1,
        event_index: index,
        base64_encoded: false,
        max_rr_ticks: effective_max,
        source_generation: 0,
        source_digest: String::new(),
        importance: EventImportance::HighLevel,
        category,
        schema_id,
        process_name: proc_label,
        span_id: span.span_id,
        duration_ms,
        response_size,
        status_label,
        status_tone,
        fields,
        custom_html,
        start_geid: step,
    })
}

/// Merge recorded [`ProgramEvent`]s with high-level [`SpanRecord`]s in stable
/// chronological order, resolving process names from `process` descriptor spans.
pub fn merge_chronology_events(events: &[ProgramEvent], spans: &[SpanRecord], max_step: i64) -> Vec<ProgramEvent> {
    let mut process_names: HashMap<u64, String> = HashMap::new();
    for span in spans {
        if span.span_type == SPAN_TYPE_PROCESS {
            let name = span
                .metadata_value("process.role")
                .or_else(|| span.metadata_value("process.name"))
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| span.label.rsplit('/').next().unwrap_or(span.label.as_str()).to_string());
            if !name.is_empty() {
                process_names.insert(span.process_ord, name);
            }
        }
    }

    let mut existing_span_ids = std::collections::HashSet::new();
    let mut out: Vec<(i64, u8, usize, ProgramEvent)> = Vec::with_capacity(events.len() + spans.len());
    for (idx, ev) in events.iter().enumerate() {
        let mut cloned = ev.clone();
        classify_program_event(&mut cloned);
        if cloned.span_id > 0 {
            existing_span_ids.insert(cloned.span_id);
        }
        out.push((cloned.direct_location_rr_ticks, 0, idx, cloned));
    }

    for (idx, span) in spans.iter().enumerate() {
        if span.span_id > 0 && existing_span_ids.contains(&span.span_id) {
            continue;
        }
        let pname = process_names.get(&span.process_ord).map(String::as_str).unwrap_or("");
        if let Some(ev) = program_event_from_span(span, events.len() + idx, max_step, pname) {
            out.push((ev.direct_location_rr_ticks, 1, idx, ev));
        }
    }

    out.sort_by_key(|(tick, src, idx, _)| (*tick, *src, *idx));
    out.into_iter().map(|(_, _, _, ev)| ev).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auto_tags_evm_error_and_low_level_io() {
        let mut evm = ProgramEvent {
            kind: EventLogKind::EvmEvent,
            content: "executeBatch reverted".to_string(),
            metadata: r#"{"tx.contract":"0x9f002a","tx.call":"executeBatch","tx.status":"REVERTED","tx.gas":148000,"tx.hash":"0xabc123"}"#.to_string(),
            direct_location_rr_ticks: 120,
            ..ProgramEvent::default()
        };
        classify_program_event(&mut evm);
        assert_eq!(evm.importance, EventImportance::HighLevel);
        assert_eq!(evm.category, EventCategory::Tx);
        assert_eq!(evm.schema_id, "tx");
        assert_eq!(evm.status_label, "REVERTED");
        assert_eq!(evm.status_tone, "error");
        assert!(evm.fields.iter().any(|(k, v)| k == "tx.gas" && v == "148000"));

        let mut err = ProgramEvent {
            kind: EventLogKind::Error,
            content: "connection refused".to_string(),
            ..ProgramEvent::default()
        };
        classify_program_event(&mut err);
        assert_eq!(err.importance, EventImportance::HighLevel);
        assert_eq!(err.category, EventCategory::Error);

        let mut io = ProgramEvent {
            kind: EventLogKind::Write,
            stdout: true,
            content: "hello".to_string(),
            ..ProgramEvent::default()
        };
        classify_program_event(&mut io);
        assert_eq!(io.importance, EventImportance::Detail);
        assert_eq!(io.category, EventCategory::Io);
    }

    #[test]
    fn interleaves_http_and_onchain_tx_spans_chronologically() {
        let proc_be = SpanRecord {
            span_id: 1,
            process_ord: 0,
            span_type: SPAN_TYPE_PROCESS.to_string(),
            label: "/usr/bin/api-server".to_string(),
            metadata: vec![("process.role".to_string(), "backend".to_string())],
            ..SpanRecord::default()
        };
        let proc_evm = SpanRecord {
            span_id: 2,
            process_ord: 1,
            span_type: SPAN_TYPE_PROCESS.to_string(),
            label: "/usr/bin/anvil".to_string(),
            metadata: vec![("process.role".to_string(), "on-chain".to_string())],
            ..SpanRecord::default()
        };
        let http_span = SpanRecord {
            span_id: 10,
            process_ord: 0,
            status: SpanStatus::Ok,
            start_step: 40,
            end_step: 95,
            span_type: SPAN_TYPE_WEB_REQUEST.to_string(),
            label: "POST /api/settle".to_string(),
            metadata: vec![
                ("http.method".to_string(), "POST".to_string()),
                ("http.url".to_string(), "/api/settle".to_string()),
                ("http.status_code".to_string(), "200".to_string()),
                ("http.duration_ms".to_string(), "42".to_string()),
                ("http.response_size".to_string(), "512".to_string()),
            ],
            ..SpanRecord::default()
        };
        let tx_span = SpanRecord {
            span_id: 11,
            process_ord: 1,
            status: SpanStatus::Error,
            start_step: 65,
            end_step: 90,
            span_type: SPAN_TYPE_ON_CHAIN_TX.to_string(),
            label: "executeBatch".to_string(),
            metadata: vec![
                ("tx.contract".to_string(), "0x9f12..2a".to_string()),
                ("tx.call".to_string(), "executeBatch".to_string()),
                ("tx.status".to_string(), "REVERTED".to_string()),
                ("tx.gas".to_string(), "148000".to_string()),
                ("tx.hash".to_string(), "0xdeadbeef01".to_string()),
            ],
            ..SpanRecord::default()
        };
        let io_event = ProgramEvent {
            kind: EventLogKind::Write,
            stdout: true,
            content: "debug log".to_string(),
            direct_location_rr_ticks: 50,
            ..ProgramEvent::default()
        };

        let merged = merge_chronology_events(&[io_event], &[proc_be, proc_evm, tx_span, http_span], 100);
        assert_eq!(merged.len(), 3);
        assert_eq!(merged[0].category, EventCategory::Http);
        assert_eq!(merged[0].process_name, "backend");
        assert_eq!(merged[0].direct_location_rr_ticks, 40);
        assert_eq!(merged[0].duration_ms, 42);
        assert_eq!(merged[1].category, EventCategory::Io);
        assert_eq!(merged[1].importance, EventImportance::Detail);
        assert_eq!(merged[2].category, EventCategory::Tx);
        assert_eq!(merged[2].process_name, "on-chain");
        assert_eq!(merged[2].status_label, "REVERTED");
        assert_eq!(merged[2].status_tone, "error");

        let high_only = ChronologyFilter {
            importance: Some(EventImportance::HighLevel),
            ..Default::default()
        };
        let high_rows: Vec<&ProgramEvent> = merged.iter().filter(|e| high_only.matches(e)).collect();
        assert_eq!(high_rows.len(), 2);
        assert_eq!(high_rows[0].schema_id, "http");
        assert_eq!(high_rows[1].schema_id, "tx");
    }

    #[test]
    fn legacy_program_event_json_deserializes_backward_compatibly() -> Result<(), serde_json::Error> {
        let legacy_json = serde_json::json!({
            "kind": 0,
            "content": "hello world",
            "rrEventId": 1,
            "highLevelPath": "main.py",
            "highLevelLine": 7,
            "metadata": "",
            "bytes": 11,
            "stdout": true,
            "directLocationRRTicks": 12,
            "tracepointResultIndex": -1,
            "eventIndex": 0,
            "base64Encoded": false,
            "maxRRTicks": 20
        });
        let parsed: ProgramEvent = serde_json::from_value(legacy_json)?;
        assert_eq!(parsed.importance, EventImportance::Detail);
        assert_eq!(parsed.category, EventCategory::Io);
        assert!(parsed.schema_id.is_empty());
        assert!(parsed.custom_html.is_empty());
        Ok(())
    }

    #[test]
    fn custom_html_metadata_promotes_to_high_level_custom() {
        let mut custom = ProgramEvent {
            kind: EventLogKind::TraceLogEvent,
            content: "order settled".to_string(),
            metadata: r#"{"customHtml":"<div class=\"ct-bh-row\"><strong>Settled</strong> <code>$420</code></div>"}"#
                .to_string(),
            direct_location_rr_ticks: 88,
            ..ProgramEvent::default()
        };
        classify_program_event(&mut custom);
        assert_eq!(custom.importance, EventImportance::HighLevel);
        assert_eq!(custom.category, EventCategory::Custom);
        assert_eq!(custom.schema_id, "custom");
        assert!(custom.custom_html.contains("Settled"));
    }
}
