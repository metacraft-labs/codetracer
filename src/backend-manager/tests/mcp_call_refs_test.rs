//! Every answer to a `tools/call` begins with the server's own reference for
//! the call (CodeTracer-MCP-Server.md §5.6, "Call references").
//!
//! An agent cites the call it took a value from by this reference,
//! because it cannot be relied on to see its client's tool-use ids: in one
//! measured run three of ten agents wrote ids of their own. A reader of a
//! citation takes a reference only from
//! an answer's first line, so these tests pin what the server writes there:
//!
//! * every advertised tool's answer, error answers included, begins with
//!   `[codetracer call ct-<prefix>-<n>]` and a line feed;
//! * `<n>` counts the process's `tools/call` requests from 1, and two server
//!   processes draw different prefixes (a relaunched agent session gets a new
//!   server process, and its references must not collide with the earlier
//!   process's);
//! * a JSON-RPC error, `prompts/get` and `resources/read` carry no reference.
//!
//! Like `mcp_tool_surface_test.rs`, it drives the real `trace mcp` subprocess
//! over stdio with the daemon socket pointed at a path that cannot exist, so
//! every tool answers from its own argument checks. Nothing is mocked: the
//! answers are the server's own. Two properties are covered in-process by
//! `call_refs::tests`, which can build the answers without a recording and a
//! daemon: a successful answer's stamping (`stamp_call_ref_*`), and that text
//! a recording printed, a forged reference at its very start included, lands
//! after the server's line (`a_recorded_reference_is_after_the_first_line`);
//! no tool quotes arbitrary text back before it reaches the daemon, so that
//! one cannot be driven from here.

use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};

use serde_json::{Value, json};

fn find_binary() -> PathBuf {
    let exe = std::env::current_exe().expect("current exe");
    let mut p = exe;
    for _ in 0..4 {
        p.pop();
        for name in ["session-manager", "backend-manager"] {
            let candidate = p.join(name);
            if candidate.is_file() {
                return candidate;
            }
        }
    }
    panic!("no session-manager binary beside the test binary: build it first (cargo build --bins)");
}

struct McpStdio {
    child: Child,
    stdin: std::process::ChildStdin,
    reader: BufReader<std::process::ChildStdout>,
    next_id: i64,
}

impl McpStdio {
    fn spawn(binary: &Path) -> McpStdio {
        let mut child = Command::new(binary)
            .args(["trace", "mcp"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .env("CODETRACER_DAEMON_SOCK", "/nonexistent/mcp-call-refs.sock")
            .spawn()
            .expect("failed to spawn `trace mcp`");
        let stdin = child.stdin.take().expect("no stdin");
        let stdout = child.stdout.take().expect("no stdout");
        let mut c = McpStdio {
            child,
            stdin,
            reader: BufReader::new(stdout),
            next_id: 1,
        };
        let init = c.request("initialize", json!({}));
        assert!(
            init.get("result").is_some(),
            "initialize must succeed: {init}"
        );
        c
    }

    fn request(&mut self, method: &str, params: Value) -> Value {
        let id = self.next_id;
        self.next_id += 1;
        let msg = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        writeln!(self.stdin, "{msg}").expect("write request");
        self.stdin.flush().expect("flush");
        loop {
            let mut line = String::new();
            let n = self.reader.read_line(&mut line).expect("read response");
            assert!(n > 0, "server closed stdout before answering {method}");
            let value: Value = serde_json::from_str(line.trim()).expect("response is JSON");
            if value.get("id") == Some(&json!(id)) {
                return value;
            }
        }
    }

    fn call(&mut self, name: &str, arguments: Value) -> Value {
        self.request("tools/call", json!({"name": name, "arguments": arguments}))
    }

    fn tool_names(&mut self) -> Vec<String> {
        let listed = self.request("tools/list", json!({}));
        listed["result"]["tools"]
            .as_array()
            .expect("tools/list returns tools")
            .iter()
            .map(|t| t["name"].as_str().expect("tool name").to_string())
            .collect()
    }
}

impl Drop for McpStdio {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// The reference on an answer's first line, split into prefix and number,
/// and the rest of the answer; panics with the answer when there is none.
fn first_line_ref(response: &Value) -> (String, u64, String) {
    let text = response["result"]["content"][0]["text"]
        .as_str()
        .unwrap_or_else(|| panic!("no text content in {response}"));
    let (first, rest) = text.split_once('\n').unwrap_or((text, ""));
    let inner = first
        .strip_prefix("[codetracer call ")
        .and_then(|r| r.strip_suffix(']'))
        .unwrap_or_else(|| panic!("the answer's first line is not a call reference: {first:?}"));
    let (prefix, number) = inner
        .strip_prefix("ct-")
        .and_then(|r| r.split_once('-'))
        .unwrap_or_else(|| panic!("not a ct-<prefix>-<n> reference: {inner:?}"));
    assert!(
        prefix.len() == 6
            && prefix
                .bytes()
                .all(|b| b.is_ascii_lowercase() || (b'2'..=b'7').contains(&b)),
        "the prefix is six base32 characters: {prefix:?}"
    );
    assert!(
        !number.is_empty()
            && !number.starts_with('0')
            && number.bytes().all(|b| b.is_ascii_digit()),
        "the number is decimal from 1 without leading zeros: {number:?}"
    );
    (
        prefix.to_string(),
        number.parse().expect("number"),
        rest.to_string(),
    )
}

#[test]
fn every_tool_answer_begins_with_its_call_reference() {
    let mut mcp = McpStdio::spawn(&find_binary());
    let names = mcp.tool_names();
    assert!(names.len() >= 6, "the server offers its tools: {names:?}");
    let mut prefix = None;
    for (index, name) in names.iter().enumerate() {
        // `{}` is refused by every tool's own argument check: an error answer.
        let response = mcp.call(name, json!({}));
        assert_eq!(
            response["result"]["isError"],
            json!(true),
            "{name}: {response}"
        );
        let (p, n, rest) = first_line_ref(&response);
        assert_eq!(
            n,
            index as u64 + 1,
            "{name}: the count of this process's calls"
        );
        assert!(!rest.is_empty(), "{name}: the answer follows the reference");
        assert_eq!(
            *prefix.get_or_insert(p.clone()),
            p,
            "{name}: one prefix per process"
        );
    }
}

#[test]
fn call_references_count_from_one_per_process_and_differ_across_processes() {
    let binary = find_binary();
    let mut first = McpStdio::spawn(&binary);
    let mut second = McpStdio::spawn(&binary);
    let (p1, n1, _) = first_line_ref(&first.call("trace_info", json!({})));
    let (p1b, n1b, _) = first_line_ref(&first.call("trace_info", json!({})));
    let (p2, n2, _) = first_line_ref(&second.call("trace_info", json!({})));
    assert_eq!(
        (n1, n1b, n2),
        (1, 2, 1),
        "each process counts its own calls from 1"
    );
    assert_eq!(p1, p1b);
    assert_ne!(p1, p2, "a new server process draws a new prefix");
}

#[test]
fn json_rpc_errors_prompts_and_resources_carry_no_reference() {
    let mut mcp = McpStdio::spawn(&find_binary());
    let unknown = mcp.call("no_such_tool", json!({}));
    assert!(
        unknown.get("error").is_some() && unknown.get("result").is_none(),
        "{unknown}"
    );
    assert!(
        !unknown.to_string().contains("[codetracer call"),
        "{unknown}"
    );
    let prompt = mcp.request("prompts/get", json!({"name": "trace_query_api"}));
    assert!(
        !prompt.to_string().contains("[codetracer call"),
        "a prompt is not stamped"
    );
    let resource = mcp.request(
        "resources/read",
        json!({"uri": "trace:///nonexistent/info"}),
    );
    assert!(
        !resource.to_string().contains("[codetracer call"),
        "a resource is not stamped: {resource}"
    );
    // The refused call took a number like any other `tools/call` request.
    let (_, number, _) = first_line_ref(&mcp.call("trace_info", json!({})));
    assert_eq!(number, 2, "the unknown tool's request took number 1");
}
