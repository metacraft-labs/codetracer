//! The crate's pure helpers, through their public API: DAP message
//! encoding and framing, the text a value is shown as, the comparison helpers
//! the tracepoint tests are written with, and the flow-value readers.

use ct_dap_client::protocol::{from_json, to_json};
use ct_dap_client::test_support::{
    assert_tracepoint_results_match, parse_trace_output, terminal_events_to_string, FlowData,
};
use ct_dap_client::transport::{read_dap_message, write_dap_message};
use ct_dap_client::types::{
    ProgramEvent, Stop, StringAndValueTuple, TracepointResultsAggregate, TypeKind, Value as CtValue,
};
use ct_dap_client::{DapMessage, Event, ProtocolMessage, Request, Response};
use serde_json::{json, Value};

// === Messages and framing ===

#[test]
fn from_json_decodes_each_message_type_by_its_type_field() {
    let request = from_json(
        r#"{"seq":3,"type":"request","command":"runInTerminal","arguments":{"cwd":"/"}}"#,
    )
    .expect("a request");
    assert_eq!(
        request,
        DapMessage::Request(Request {
            base: ProtocolMessage {
                seq: 3,
                type_: "request".to_string()
            },
            command: "runInTerminal".to_string(),
            arguments: json!({ "cwd": "/" }),
        })
    );
    let response = from_json(
        r#"{"seq":4,"type":"response","request_seq":3,"success":false,"command":"launch","message":"no trace"}"#,
    )
    .expect("a response");
    assert_eq!(
        response,
        DapMessage::Response(Response {
            base: ProtocolMessage {
                seq: 4,
                type_: "response".to_string()
            },
            request_seq: 3,
            success: false,
            command: "launch".to_string(),
            message: Some("no trace".to_string()),
            body: Value::Null,
        })
    );
    let event = from_json(r#"{"seq":5,"type":"event","event":"stopped","body":{"threadId":1}}"#)
        .expect("an event");
    assert_eq!(
        event,
        DapMessage::Event(Event {
            base: ProtocolMessage {
                seq: 5,
                type_: "event".to_string()
            },
            event: "stopped".to_string(),
            body: json!({ "threadId": 1 }),
        })
    );
    assert!(
        from_json(r#"{"seq":6,"type":"notice"}"#).is_err(),
        "an unknown type is an error"
    );
}

#[test]
fn to_json_writes_a_message_from_json_reads_back() {
    let message = DapMessage::Request(Request {
        base: ProtocolMessage {
            seq: 9,
            type_: "request".to_string(),
        },
        command: "ct/step".to_string(),
        arguments: json!({ "action": 2, "reverse": true }),
    });
    let text = to_json(&message).expect("encode");
    let fields: Value = serde_json::from_str(&text).expect("the encoding is JSON");
    assert_eq!(
        fields,
        json!({ "seq": 9, "type": "request", "command": "ct/step",
                "arguments": { "action": 2, "reverse": true } })
    );
    assert_eq!(from_json(&text).expect("decode"), message);
}

/// The DAP base protocol frames each message as a `Content-Length` header
/// (the body's length in bytes), a blank line, and the JSON body.
#[test]
fn write_dap_message_frames_the_message_with_its_byte_length() {
    let message = DapMessage::Event(Event {
        base: ProtocolMessage {
            seq: 1,
            type_: "event".to_string(),
        },
        event: "output".to_string(),
        body: json!({ "output": "naïve → ✓" }),
    });
    let mut wire = Vec::new();
    write_dap_message(&mut wire, &message).expect("write");
    let text = String::from_utf8(wire.clone()).expect("UTF-8");
    let (header, body) = text.split_once("\r\n\r\n").expect("a header and a body");
    assert_eq!(header, format!("Content-Length: {}", body.len()));
    assert_eq!(
        serde_json::from_str::<Value>(body).expect("a JSON body"),
        json!({ "seq": 1, "type": "event", "event": "output", "body": { "output": "naïve → ✓" } })
    );
    assert_eq!(
        read_dap_message(&mut wire.as_slice()).expect("read it back"),
        message
    );
}

#[test]
fn read_dap_message_reads_consecutive_frames_of_every_type() {
    let frames = [
        json!({ "seq": 1, "type": "request", "command": "initialize", "arguments": {} }),
        json!({ "seq": 2, "type": "response", "request_seq": 1, "success": true, "command": "initialize" }),
        json!({ "seq": 3, "type": "event", "event": "initialized" }),
    ];
    let mut wire = Vec::new();
    for frame in &frames {
        let body = frame.to_string();
        // Header names are case-insensitive.
        wire.extend_from_slice(format!("content-length: {}\r\n\r\n{body}", body.len()).as_bytes());
    }
    let mut reader = wire.as_slice();
    assert!(
        matches!(read_dap_message(&mut reader), Ok(DapMessage::Request(r)) if r.command == "initialize")
    );
    assert!(
        matches!(read_dap_message(&mut reader), Ok(DapMessage::Response(r)) if r.request_seq == 1 && r.success)
    );
    assert!(
        matches!(read_dap_message(&mut reader), Ok(DapMessage::Event(e)) if e.event == "initialized")
    );
    assert!(
        read_dap_message(&mut reader).is_err(),
        "the end of the stream is an error"
    );
}

// === How a value is shown ===

fn value(kind: TypeKind, fill: impl FnOnce(&mut CtValue)) -> CtValue {
    let mut v = CtValue {
        kind,
        ..CtValue::default()
    };
    fill(&mut v);
    v
}

#[test]
fn text_repr_shows_each_scalar_kind_the_way_it_is_written() {
    let cases = [
        (value(TypeKind::Int, |v| v.i = "-42".into()), "-42"),
        (value(TypeKind::Float, |v| v.f = "1.5".into()), "1.5"),
        (value(TypeKind::String, |v| v.text = "hi".into()), "\"hi\""),
        (
            value(TypeKind::CString, |v| v.c_text = "c str".into()),
            "\"c str\"",
        ),
        (value(TypeKind::Char, |v| v.c = "x".into()), "'x'"),
        (value(TypeKind::Bool, |v| v.b = true), "true"),
        (value(TypeKind::Bool, |v| v.b = false), "false"),
        (value(TypeKind::Raw, |v| v.r = "0xdead".into()), "0xdead"),
        (
            value(TypeKind::Error, |v| v.msg = "boom".into()),
            "<error: boom>",
        ),
        (value(TypeKind::None, |_| ()), "nil"),
    ];
    for (v, shown) in cases {
        assert_eq!(v.text_repr(), shown, "{:?}", v.kind);
    }
    // A compound value has no scalar spelling: it is shown whole.
    let seq = value(TypeKind::Seq, |v| {
        v.elements = vec![value(TypeKind::Int, |e| e.i = "7".into())]
    });
    let shown = seq.text_repr();
    assert!(shown.contains("Seq") && shown.contains("\"7\""), "{shown}");
}

// === Tracepoint comparison helpers ===

#[test]
fn parse_trace_output_reads_label_value_pairs_from_trace_lines_only() {
    let parsed = parse_trace_output(
        "starting\nTRACE:a=1\nTRACE:b=x=y\n  TRACE:c=2\nTRACE:no-value\nTRACE:d=\n",
    );
    let pairs: Vec<(String, String)> = parsed.into_iter().map(|t| (t.label, t.value)).collect();
    assert_eq!(
        pairs,
        [
            ("a".to_string(), "1".to_string()),
            ("b".to_string(), "x=y".to_string()),
            ("d".to_string(), String::new()),
        ]
    );
}

#[test]
fn terminal_events_to_string_joins_the_stdout_events_only() {
    let events: Vec<ProgramEvent> = [
        ("TRACE:a=1\n", true),
        ("warning\n", false),
        ("TRACE:", true),
        ("b=2\n", true),
    ]
    .iter()
    .map(|(content, stdout)| ProgramEvent {
        content: content.to_string(),
        stdout: *stdout,
        ..ProgramEvent::default()
    })
    .collect();
    assert_eq!(terminal_events_to_string(&events), "TRACE:a=1\nTRACE:b=2\n");
    assert_eq!(terminal_events_to_string(&[]), "");
}

fn hits(locals: Vec<(&str, CtValue)>) -> TracepointResultsAggregate {
    TracepointResultsAggregate {
        session_id: 1,
        results: locals
            .into_iter()
            .enumerate()
            .map(|(index, (label, value))| Stop {
                tracepoint_id: 1,
                rr_ticks: index,
                locals: vec![StringAndValueTuple {
                    field0: label.to_string(),
                    field1: value,
                }],
                ..Stop::default()
            })
            .collect(),
        errors: Default::default(),
    }
}

/// The program prints a value with no quotes; each kind's value is compared
/// as that plain text.
#[test]
fn tracepoint_values_compare_as_the_plain_text_the_program_prints() {
    let results = hits(vec![
        ("i", value(TypeKind::Int, |v| v.i = "3".into())),
        ("f", value(TypeKind::Float, |v| v.f = "2.5".into())),
        ("s", value(TypeKind::String, |v| v.text = "hi".into())),
        (
            "cs",
            value(TypeKind::CString, |v| v.c_text = "c str".into()),
        ),
        ("ch", value(TypeKind::Char, |v| v.c = "x".into())),
        ("b", value(TypeKind::Bool, |v| v.b = true)),
        ("r", value(TypeKind::Raw, |v| v.r = "0xdead".into())),
        ("e", value(TypeKind::Error, |v| v.msg = "boom".into())),
        ("n", value(TypeKind::None, |_| ())),
    ]);
    let expected = parse_trace_output(
        "TRACE:i=3\nTRACE:f=2.5\nTRACE:s=hi\nTRACE:cs=c str\nTRACE:ch=x\nTRACE:b=true\nTRACE:r=0xdead\nTRACE:e=<error: boom>\nTRACE:n=nil\n",
    );
    assert_tracepoint_results_match(&results, &expected).expect("every value matches its line");
}

#[test]
fn tracepoint_results_that_differ_in_count_or_value_do_not_match() {
    let results = hits(vec![
        ("x", value(TypeKind::Int, |v| v.i = "1".into())),
        ("x", value(TypeKind::Int, |v| v.i = "2".into())),
    ]);
    let fewer = assert_tracepoint_results_match(&results, &parse_trace_output("TRACE:x=1\n"))
        .expect_err("two hits are not one");
    assert!(
        fewer
            .to_string()
            .contains("Expected 1 trace values but got 2"),
        "{fewer}"
    );
    let other =
        assert_tracepoint_results_match(&results, &parse_trace_output("TRACE:x=1\nTRACE:x=3\n"))
            .expect_err("the second hit is 2, not 3");
    assert!(other.to_string().contains("Mismatch at index 1"), "{other}");
    assert_tracepoint_results_match(&results, &parse_trace_output("TRACE:x=1\nTRACE:x=2\n"))
        .expect("the same hits match");
}

// === Flow values ===

#[test]
fn a_flow_value_is_loaded_unless_its_representation_is_none() {
    assert!(FlowData::is_value_loaded(&json!({ "r": "5", "i": "5" })));
    assert!(!FlowData::is_value_loaded(
        &json!({ "r": "<NONE>", "i": "" })
    ));
}

#[test]
fn extract_int_value_prefers_the_integer_field_and_falls_back_to_the_representation() {
    assert_eq!(
        FlowData::extract_int_value(&json!({ "i": "42", "r": "42 (int)" })),
        Some(42)
    );
    assert_eq!(
        FlowData::extract_int_value(&json!({ "i": "", "r": "-7" })),
        Some(-7)
    );
    assert_eq!(FlowData::extract_int_value(&json!({ "r": "7" })), Some(7));
    assert_eq!(
        FlowData::extract_int_value(&json!({ "i": "", "r": "<NONE>" })),
        None
    );
    assert_eq!(
        FlowData::extract_int_value(&json!({ "i": "", "r": "" })),
        None
    );
}
