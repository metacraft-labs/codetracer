//! Scale benchmark (100,000 streamed edges) and real 6-client Ethereum trace
//! integration tests for [`db_backend::sequence_diagram::StreamingSequenceModel`].
//!
//! Lives in `tests/` (not `src/`) so microsecond benchmark timing (`Instant::now`)
//! stays outside wasm32-compiled library modules per `wall_clock_sweep_test.rs`.

#![allow(clippy::unwrap_used, clippy::expect_used, clippy::panic)]

use std::collections::HashMap;
use std::path::Path;
use std::time::Instant;

use db_backend::correlation_markers::{MarkerDirection, MarkerPayload};
use db_backend::sequence_diagram::{
    MAX_WINDOW_COUNT, SequenceDiagramJumpMatchArgs, SequenceDiagramLoadArgs, SequenceDiagramStatsArgs,
    SequenceEdgeKind, SequenceMarkerInput, SequenceParticipant, SlaStatus, StreamingSequenceModel,
    extract_log_timestamp_ns, load_topology_languages, participant_from_trace_entry,
};
use db_backend::sequence_diagram_config::{
    LoadedSequenceDiagramConfig, discover_sequence_diagram_configs, find_sequence_diagram_config,
    parse_sequence_diagram_config,
};
use db_backend::session_manifest::SessionManifest;

fn make_payload(
    marker_id: usize,
    boundary: &str,
    direction: MarkerDirection,
    key: &str,
    show: Option<&str>,
) -> MarkerPayload {
    MarkerPayload {
        marker_id,
        boundary_id: boundary.to_string(),
        direction,
        key_text: "key".to_string(),
        key_value: key.to_string(),
        show_text: show.map(|_| "val".to_string()),
        show_value: show.map(String::from),
        description: Some(format!("{boundary}_{key}")),
        format: Some("text".to_string()),
    }
}

fn make_participants(specs: &[(&str, &str, &str, &str)]) -> Vec<SequenceParticipant> {
    specs
        .iter()
        .enumerate()
        .map(|(i, &(id, label, lang, role))| SequenceParticipant {
            index: i,
            process_id: id.to_string(),
            label: label.to_string(),
            language: lang.to_string(),
            role: role.to_string(),
            edge_count: 0,
        })
        .collect()
}

#[test]
fn scale_100k_streamed_edges_sub_500us_median_window_fetch() {
    const TOTAL_EDGES: usize = 100_000;
    let participants = make_participants(&[
        ("p0", "Nimbus", "Nim", "nimbus-cl"),
        ("p1", "Prysm", "Go", "prysm-cl"),
        ("p2", "Lighthouse", "Rust", "lighthouse-cl"),
        ("p3", "Geth", "Go", "geth-el-0"),
    ]);
    let mut model = StreamingSequenceModel::new(participants, HashMap::new());
    let topics = ["block-gossip", "attestation-gossip", "engine-new-payload", "engine-fcu"];
    let pids = ["p0", "p1", "p2", "p3"];

    for i in 0..TOTAL_EDGES {
        let topic = topics[i & 3];
        let sender = pids[i & 3];
        let recv = pids[(i + 1) & 3];
        let key = format!("k{i}");
        let ts = 1_000_000_000 + (i as u64) * 1_000;
        model.push_marker_event(SequenceMarkerInput::new(
            sender,
            i as i64,
            i as i64,
            Some(ts),
            "",
            0,
            make_payload(i * 2, topic, MarkerDirection::Send, &key, None),
        ));
        model.push_marker_event(SequenceMarkerInput::new(
            recv,
            i as i64,
            i as i64,
            Some(ts + 500),
            "",
            0,
            make_payload(i * 2 + 1, topic, MarkerDirection::Recv, &key, None),
        ));
    }
    model.finalize_stream();
    assert_eq!(model.total_edge_count(), TOTAL_EDGES);

    // Verify hard server-side cap on 100k edges.
    let capped = model.query(
        &SequenceDiagramLoadArgs {
            start_index: Some(50_000),
            count: Some(99_999),
            ..Default::default()
        },
        None,
    );
    assert_eq!(capped.edges.len(), MAX_WINDOW_COUNT);
    assert_eq!(capped.total_count, TOTAL_EDGES);

    // Benchmark 101 windowed slice fetches (scroll + anchored playhead + topic slice).
    let mut latencies_us: Vec<u128> = Vec::with_capacity(101);
    for trial in 0..101usize {
        let start = (trial * 973) % (TOTAL_EDGES - 60);
        let args = if trial % 3 == 0 {
            SequenceDiagramLoadArgs {
                start_index: Some(start),
                count: Some(60),
                active_process_id: Some("p0".to_string()),
                active_tick: Some(start as i64),
                anchor_to_current_step: Some(true),
                ..Default::default()
            }
        } else if trial % 3 == 1 {
            SequenceDiagramLoadArgs {
                start_index: Some(start % 20_000),
                count: Some(60),
                topic_filter: Some(vec!["block-gossip".to_string()]),
                ..Default::default()
            }
        } else {
            SequenceDiagramLoadArgs {
                start_index: Some(start),
                count: Some(60),
                ..Default::default()
            }
        };
        let t0 = Instant::now();
        let resp = model.query(&args, None);
        let dt = t0.elapsed().as_micros();
        assert!(!resp.edges.is_empty() && resp.edges.len() <= MAX_WINDOW_COUNT);
        latencies_us.push(dt);
    }
    latencies_us.sort_unstable();
    let median_us = latencies_us[latencies_us.len() / 2];
    let p99_us = latencies_us[(latencies_us.len() * 99) / 100];
    eprintln!(
        "[100k-edge benchmark] median={median_us}us p99={p99_us}us max={}us",
        latencies_us[latencies_us.len() - 1]
    );
    assert!(
        median_us < 500,
        "expected median 100k-edge window fetch < 500us, got {median_us}us"
    );
}

#[test]
fn real_6_client_ethereum_session_loads_all_clients_and_313_markers_windowed() {
    let session_path = Path::new("/tmp/eth-ct-demo/recorded-session-verified/session.toml");
    if !session_path.is_file() {
        eprintln!(
            "skipping real 6-client Ethereum trace check: {} absent",
            session_path.display()
        );
        return;
    }

    let manifest = SessionManifest::load(session_path).expect("load 6-client session.toml");
    assert_eq!(manifest.traces.len(), 6);

    let topo_langs = load_topology_languages(&manifest.base_dir);
    let participants: Vec<SequenceParticipant> = manifest
        .traces
        .iter()
        .enumerate()
        .map(|(idx, entry)| participant_from_trace_entry(idx, entry, &topo_langs))
        .collect();

    let expected_prefixes = [
        "cl_0_nimbus",
        "cl_1_prysm",
        "cl_2_lighthouse",
        "cl_3_lodestar",
        "el_0_geth",
        "el_2_geth",
    ];
    for (entry, expected) in manifest.traces.iter().zip(expected_prefixes.iter()) {
        assert_eq!(entry.default_thread_prefix, *expected);
    }

    let mut model = StreamingSequenceModel::new(participants, HashMap::new());
    let mut total_marker_firings = 0usize;

    for entry in &manifest.traces {
        let trace_dir = manifest.base_dir.join(&entry.path);
        let write_events = trace_dir.join("write_events.txt");
        let content =
            std::fs::read_to_string(&write_events).unwrap_or_else(|e| panic!("read {}: {e}", write_events.display()));
        for line in content.lines() {
            let mut groups = line.splitn(2, ' ');
            let Some(ev_name) = groups.next() else {
                continue;
            };
            if ev_name != "write" && ev_name != "read" {
                continue;
            }
            let data = groups.next().unwrap_or("");
            let tokens: Vec<&str> = data.splitn(8, ' ').collect();
            if tokens.len() != 8 {
                continue;
            }
            let Ok(rr_ticks) = tokens[0].parse::<i64>() else {
                continue;
            };
            let metadata = tokens[3];
            let Some(payload) = MarkerPayload::decode(metadata) else {
                continue;
            };
            let ts_ns = extract_log_timestamp_ns(tokens[7]);
            total_marker_firings += 1;
            model.push_marker_event(SequenceMarkerInput::new(
                entry.recording_id.0.clone(),
                rr_ticks,
                rr_ticks,
                ts_ns,
                "",
                0,
                payload,
            ));
        }
    }
    model.finalize_stream();

    assert_eq!(
        total_marker_firings, 313,
        "expected all 313 real Ethereum correlation markers"
    );
    assert_eq!(model.participant_count(), 6);
    assert!(
        model.total_edge_count() > 50,
        "expected projected multi-client sequence edges, got {}",
        model.total_edge_count()
    );

    let matched_count = model
        .edges()
        .iter()
        .filter(|e| e.kind == SequenceEdgeKind::Matched)
        .count();
    let multicast_count = model
        .edges()
        .iter()
        .filter(|e| e.kind == SequenceEdgeKind::Multicast)
        .count();
    let unmatched_count = model
        .edges()
        .iter()
        .filter(|e| e.kind == SequenceEdgeKind::Unmatched)
        .count();

    eprintln!(
        "[real 6-client eth trace] firings={total_marker_firings} edges={} matched={matched_count} multicast={multicast_count} unmatched={unmatched_count}",
        model.total_edge_count()
    );
    assert!(matched_count > 0, "expected 1:1 Engine API matched pairs");
    assert!(multicast_count > 0, "expected 1:N gossipsub multicast fan-outs");

    let t0 = Instant::now();
    let page = model.query(
        &SequenceDiagramLoadArgs {
            start_index: Some(0),
            count: Some(40),
            ..Default::default()
        },
        None,
    );
    let fetch_us = t0.elapsed().as_micros();
    eprintln!(
        "[real 6-client eth trace] windowed slice(0..40) fetched in {fetch_us}us; topics={:?}",
        page.topics
    );
    assert_eq!(page.participants.len(), 6);
    assert_eq!(page.participants[0].language, "Nim");
    assert_eq!(page.participants[1].language, "Go");
    assert_eq!(page.participants[2].language, "Rust");
    assert_eq!(page.participants[3].language, "TypeScript");
    assert_eq!(page.participants[4].language, "Go");
    assert_eq!(page.participants[5].language, "Go");
    assert_eq!(page.edges.len(), 40);
    assert!(page.has_more_after);
    assert!(!page.has_more_before);

    // Verify `.codetracer/sequence-diagrams/eth-honest-validator.toml` discovers, loads & evaluates cleanly!
    let configs = discover_sequence_diagram_configs(&[manifest.base_dir.as_path()]);
    let eth_cfg = find_sequence_diagram_config(&configs, "eth-honest-validator")
        .expect("eth-honest-validator.toml discovered in recorded-session-verified");
    assert_eq!(eth_cfg.config.name, "Ethereum Honest Validator");
    assert!(eth_cfg.config.rules.len() >= 3);
    assert!(eth_cfg.config.header_counters.len() >= 3);

    model.set_available_configs(configs.iter().map(|c| c.id.clone()).collect());
    model.apply_config(Some(eth_cfg));

    let cfg_page = model.query(
        &SequenceDiagramLoadArgs {
            start_index: Some(0),
            count: Some(40),
            ..Default::default()
        },
        None,
    );
    assert_eq!(cfg_page.active_config.as_deref(), Some("eth-honest-validator"));
    assert!(cfg_page.available_configs.iter().any(|c| c == "eth-honest-validator"));
    assert_eq!(cfg_page.header_counters.len(), eth_cfg.config.header_counters.len());
    assert!(cfg_page.total_count > 50);

    let stats = model.stats(&SequenceDiagramStatsArgs::default());
    assert_eq!(stats.active_config.as_deref(), Some("eth-honest-validator"));
    assert!(stats.total_edges > 50);
    assert!(!stats.boundary_stats.is_empty());
    eprintln!(
        "[real 6-client eth trace + eth-honest-validator.toml] total={} counters={:?} boundaries={}",
        stats.total_edges,
        cfg_page
            .header_counters
            .iter()
            .map(|c| (&c.id, c.count))
            .collect::<Vec<_>>(),
        stats.boundary_stats.len()
    );
}

#[test]
fn scale_100k_mixed_spans_milestones_sla_and_counter_stepping_sub_500us() {
    const TOTAL_ITEMS: usize = 100_000;
    let participants = make_participants(&[
        ("p0", "Nimbus", "Nim", "nimbus-cl"),
        ("p1", "Prysm", "Go", "prysm-cl"),
        ("p2", "Lighthouse", "Rust", "lighthouse-cl"),
        ("p3", "Geth", "Go", "geth-el-0"),
    ]);

    let cfg_toml = r#"
name = "Scale Benchmark SLA"

[[rules]]
boundary = "produce-block"
kind = "span"
max_duration_ms = 500
start_deadline_after = { milestone = "eth-slot", max_ms = 200 }
severity = "error"
label = "LATE START"

[[header_counters]]
id = "late"
label = "Late Starts"
query = "status:late"
severity = "error"
show_stepper = true

[[header_counters]]
id = "slow"
label = "Slow >500ms"
query = "kind:span duration>500ms"
severity = "warn"
show_stepper = true

[[header_counters]]
id = "milestones"
label = "Slots"
query = "kind:milestone"
severity = "info"
show_stepper = true
"#;
    let parsed_cfg = parse_sequence_diagram_config(cfg_toml, "scale-sla").expect("parse cfg");
    let loaded = LoadedSequenceDiagramConfig {
        id: "scale-sla".to_string(),
        path: std::path::PathBuf::from("scale-sla.toml"),
        config: parsed_cfg,
    };

    let mut model = StreamingSequenceModel::with_config(participants, HashMap::new(), &loaded);
    let pids = ["p0", "p1", "p2", "p3"];

    // Stream 100,000 items: milestones every 100 rows, spans every 10 rows (with ~1% late/slow),
    // notes every 50 rows, and cross-process messages for the rest.
    let mut base_ts = 10_000_000_000u64;
    for i in 0..TOTAL_ITEMS {
        if i % 100 == 0 {
            base_ts += 12_000_000_000; // new slot every 12s
            model.push_marker_event(SequenceMarkerInput::new(
                "p0",
                i as i64,
                i as i64,
                Some(base_ts),
                "",
                0,
                make_payload(i * 2, "eth-slot", MarkerDirection::Milestone, &format!("{i}"), None),
            ));
        } else if i % 50 == 25 {
            model.push_marker_event(SequenceMarkerInput::new(
                pids[i & 3],
                i as i64,
                i as i64,
                Some(base_ts + 50_000_000),
                "",
                0,
                make_payload(
                    i * 2,
                    "fork-choice-note",
                    MarkerDirection::Note,
                    "",
                    Some("Head updated"),
                ),
            ));
        } else if i % 10 == 1 {
            // Every 100th span starts late (+350ms > 200ms); every 200th runs slow (650ms > 500ms)
            let start_offset_ns = if i % 100 == 1 { 350_000_000 } else { 40_000_000 };
            let dur_ns = if i % 200 == 11 { 650_000_000 } else { 80_000_000 };
            let start_ts = base_ts + start_offset_ns;
            let key = format!("sp{i}");
            model.push_marker_event(SequenceMarkerInput::new(
                "p0",
                i as i64,
                i as i64,
                Some(start_ts),
                "",
                0,
                make_payload(i * 2, "produce-block", MarkerDirection::SpanStart, &key, None),
            ));
            model.push_marker_event(SequenceMarkerInput::new(
                "p0",
                i as i64 + 1,
                i as i64 + 1,
                Some(start_ts + dur_ns),
                "",
                0,
                make_payload(i * 2 + 1, "produce-block", MarkerDirection::SpanEnd, &key, None),
            ));
        } else {
            let sender = pids[i & 3];
            let recv = pids[(i + 1) & 3];
            let key = format!("m{i}");
            let ts = base_ts + ((i % 100) as u64) * 1_000_000;
            model.push_marker_event(SequenceMarkerInput::new(
                sender,
                i as i64,
                i as i64,
                Some(ts),
                "",
                0,
                make_payload(i * 2, "block-gossip", MarkerDirection::Send, &key, None),
            ));
            model.push_marker_event(SequenceMarkerInput::new(
                recv,
                i as i64,
                i as i64,
                Some(ts + 500_000),
                "",
                0,
                make_payload(i * 2 + 1, "block-gossip", MarkerDirection::Recv, &key, None),
            ));
        }
    }
    model.finalize_stream();
    assert_eq!(model.total_edge_count(), TOTAL_ITEMS);

    let first_resp = model.query(&SequenceDiagramLoadArgs::default(), None);
    let late_counter = first_resp
        .header_counters
        .iter()
        .find(|c| c.id == "late")
        .expect("late counter");
    let slow_counter = first_resp
        .header_counters
        .iter()
        .find(|c| c.id == "slow")
        .expect("slow counter");
    let ms_counter = first_resp
        .header_counters
        .iter()
        .find(|c| c.id == "milestones")
        .expect("milestones counter");
    assert_eq!(late_counter.count, 1_000);
    assert_eq!(slow_counter.count, 500);
    assert_eq!(ms_counter.count, 1_000);

    // Benchmark 101 mixed queries: window slices, structured anomaly queries, and O(log N) counter stepping!
    let mut query_latencies_us: Vec<u128> = Vec::with_capacity(101);
    let mut step_latencies_us: Vec<u128> = Vec::with_capacity(101);
    let mut cursor = 0usize;
    for trial in 0..101usize {
        let start = (trial * 973) % (TOTAL_ITEMS - 60);
        let args = if trial % 4 == 0 {
            SequenceDiagramLoadArgs {
                start_index: Some(start),
                count: Some(60),
                cursor_index: Some(start),
                ..Default::default()
            }
        } else if trial % 4 == 1 {
            SequenceDiagramLoadArgs {
                start_index: Some(0),
                count: Some(60),
                query: Some("status:late".to_string()),
                ..Default::default()
            }
        } else if trial % 4 == 2 {
            SequenceDiagramLoadArgs {
                start_index: Some(0),
                count: Some(60),
                query: Some("kind:span duration>500ms".to_string()),
                ..Default::default()
            }
        } else {
            SequenceDiagramLoadArgs {
                start_index: Some(0),
                count: Some(60),
                query: Some("kind:milestone".to_string()),
                ..Default::default()
            }
        };
        let t0 = Instant::now();
        let resp = model.query(&args, None);
        let dt = t0.elapsed().as_micros();
        assert!(!resp.edges.is_empty() && resp.edges.len() <= MAX_WINDOW_COUNT);
        query_latencies_us.push(dt);

        let ts0 = Instant::now();
        let step_resp = model.jump_match(&SequenceDiagramJumpMatchArgs {
            counter_id: Some("late".to_string()),
            from_index: Some(cursor),
            direction: Some("next".to_string()),
            ..Default::default()
        });
        let sdt = ts0.elapsed().as_micros();
        assert!(step_resp.found);
        assert_eq!(
            step_resp.edge.as_ref().map(|e| e.sla_status),
            Some(SlaStatus::LateStart)
        );
        cursor = step_resp.target_index.unwrap_or(0);
        step_latencies_us.push(sdt);
    }

    query_latencies_us.sort_unstable();
    step_latencies_us.sort_unstable();
    let q_median = query_latencies_us[query_latencies_us.len() / 2];
    let q_p99 = query_latencies_us[(query_latencies_us.len() * 99) / 100];
    let s_median = step_latencies_us[step_latencies_us.len() / 2];
    let s_p99 = step_latencies_us[(step_latencies_us.len() * 99) / 100];
    eprintln!(
        "[100k Phase-2 spans+milestones+SLA benchmark] query median={q_median}us p99={q_p99}us | counter-step median={s_median}us p99={s_p99}us"
    );
    assert!(
        q_median < 500,
        "expected median 100k Phase-2 window fetch < 500us, got {q_median}us"
    );
    assert!(
        s_median < 100,
        "expected median 100k O(log N) counter step < 100us, got {s_median}us"
    );
}
