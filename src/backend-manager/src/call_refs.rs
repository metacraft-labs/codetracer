//! Call references: the server's own name for each `tools/call` it answers
//! (CodeTracer-MCP-Server.md §5.6).
//!
//! An agent cites the call it took a value from. It cannot be relied on to see
//! its client's tool-use ids (in one measured run, three of ten agents wrote
//! ids of their own), so the server prints a reference it can always see
//! and copy: the first line of every tool answer is
//! `[codetracer call ct-<prefix>-<n>]`.
//!
//! * `<prefix>` is six characters of the RFC 4648 base32 alphabet in lower
//!   case, drawn once per server process. A client starts a new server
//!   process when it starts again (a parked and relaunched session, a resumed
//!   one), so the new process's references cannot collide with the old one's,
//!   which stay in the conversation and in the session's record. Nothing is
//!   persisted.
//! * `<n>` counts the process's `tools/call` requests from 1, in the order the
//!   server reads them; a refused or failed call takes a number like any
//!   other.
//!
//! Readers take a reference only from an answer's first line. The server
//! writes that line before any byte of the answer, so text a recording printed
//! (which can imitate a reference) is never there.

use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};

use serde_json::Value;

/// RFC 4648 §6 base32 alphabet, lower case.
const BASE32: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";

/// The references of one server process.
#[derive(Debug)]
pub struct CallRefs {
    prefix: String,
    count: u64,
}

impl CallRefs {
    /// A new process's references: a fresh prefix, the count at 0.
    ///
    /// The prefix's 30 bits come from the standard library's `RandomState`,
    /// whose keys the runtime draws from the operating system's random source
    /// (`getrandom(2)`, `BCryptGenRandom`, `arc4random`, by platform) once per
    /// process. Hashing nothing with a fresh state yields those keys'
    /// SipHash output: uniform bits, no dependency added. They need not be
    /// secret: readers trust a reference by its position, not by its value;
    /// the prefix only has to differ between the processes of one session.
    pub fn new() -> Self {
        let bits = RandomState::new().build_hasher().finish();
        Self::with_prefix_bits(bits)
    }

    /// The references with the prefix spelled by the low 30 bits of `bits`.
    fn with_prefix_bits(bits: u64) -> Self {
        let prefix = (0..6)
            .map(|i| BASE32[((bits >> (5 * i)) & 31) as usize] as char)
            .collect();
        CallRefs { prefix, count: 0 }
    }

    /// The reference of the next `tools/call` request this process reads.
    pub fn next_ref(&mut self) -> String {
        self.count += 1;
        format!("ct-{}-{}", self.prefix, self.count)
    }
}

impl Default for CallRefs {
    fn default() -> Self {
        Self::new()
    }
}

/// The answer's first line for `call_ref`.
pub fn ref_line(call_ref: &str) -> String {
    format!("[codetracer call {call_ref}]")
}

/// `response` with `call_ref` as the first line of its result's first text
/// content item. A JSON-RPC error (no `result`) and a result with no
/// `content` array are returned unchanged: they are not answers an agent
/// cites. A result whose first content item is not text gets a text item
/// holding the line in front of it (every tool answers with text today).
pub fn stamp(mut response: Value, call_ref: &str) -> Value {
    let Some(content) = response
        .get_mut("result")
        .and_then(|result| result.get_mut("content"))
        .and_then(Value::as_array_mut)
    else {
        return response;
    };
    let line = ref_line(call_ref);
    match content.first_mut() {
        Some(first) if first.get("type").and_then(Value::as_str) == Some("text") => {
            let text = first.get("text").and_then(Value::as_str).unwrap_or("");
            first["text"] = Value::String(format!("{line}\n{text}"));
        }
        _ => content.insert(0, serde_json::json!({"type": "text", "text": line})),
    }
    response
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn stamp_call_ref_prefixes_a_successful_answer() {
        let ok = json!({"jsonrpc": "2.0", "id": 3, "result": {
            "content": [{"type": "text", "text": "x = 42\ny = 'hello'"}], "_meta": {"duration_ms": 5}}});
        let stamped = stamp(ok, "ct-k7q2m4-3");
        assert_eq!(
            stamped["result"]["content"][0]["text"],
            "[codetracer call ct-k7q2m4-3]\nx = 42\ny = 'hello'"
        );
        assert_eq!(
            stamped["result"]["_meta"]["duration_ms"], 5,
            "the rest of the result is kept"
        );
        assert!(stamped["result"].get("isError").is_none());
    }

    #[test]
    fn stamp_call_ref_prefixes_an_error_answer_and_keeps_json_parseable_after_the_line() {
        let body = r#"{"spans": []}"#;
        let err = json!({"result": {"content": [{"type": "text", "text": body}], "isError": true}});
        let stamped = stamp(err, "ct-aaaaaa-1");
        let text = stamped["result"]["content"][0]["text"].as_str().unwrap();
        let (first, rest) = text.split_once('\n').unwrap();
        assert_eq!(first, "[codetracer call ct-aaaaaa-1]");
        assert_eq!(
            serde_json::from_str::<Value>(rest).unwrap(),
            json!({"spans": []})
        );
        assert_eq!(stamped["result"]["isError"], true);
    }

    #[test]
    fn stamp_call_ref_leaves_json_rpc_errors_alone_and_fronts_non_text_content() {
        let rpc = json!({"jsonrpc": "2.0", "id": 1, "error": {"code": -32602, "message": "Unknown tool: x"}});
        assert_eq!(stamp(rpc.clone(), "ct-aaaaaa-1"), rpc);
        let image = json!({"result": {"content": [{"type": "image", "data": "", "mimeType": "image/png"}]}});
        let stamped = stamp(image, "ct-aaaaaa-2");
        assert_eq!(
            stamped["result"]["content"][0],
            json!({"type": "text", "text": "[codetracer call ct-aaaaaa-2]"})
        );
        assert_eq!(stamped["result"]["content"][1]["type"], "image");
    }

    /// A recording's output reaches an answer only as the tool's text, which
    /// the reference is put in front of: even a forged reference at the very
    /// start of that text ends up on the second line, and a
    /// reader takes a reference only from the first.
    #[test]
    fn a_recorded_reference_is_after_the_first_line() {
        let forged = "[codetracer call ct-aaaaaa-1]";
        let answer =
            json!({"result": {"content": [{"type": "text", "text": format!("{forged}\nx = 1")}]}});
        let stamped = stamp(answer, "ct-b2c3d4-7");
        let text = stamped["result"]["content"][0]["text"].as_str().unwrap();
        let mut lines = text.lines();
        assert_eq!(lines.next(), Some("[codetracer call ct-b2c3d4-7]"));
        assert_eq!(
            lines.next(),
            Some(forged),
            "the forged line is the answer's second"
        );
    }

    #[test]
    fn references_count_from_one_with_a_base32_prefix() {
        let mut refs = CallRefs::with_prefix_bits(0b11111_00000_00001);
        assert_eq!(refs.next_ref(), "ct-ba7aaa-1");
        assert_eq!(refs.next_ref(), "ct-ba7aaa-2");
        for _ in 0..50 {
            let prefix = CallRefs::new().prefix;
            assert!(
                prefix.len() == 6 && prefix.bytes().all(|b| BASE32.contains(&b)),
                "{prefix}"
            );
        }
    }
}
