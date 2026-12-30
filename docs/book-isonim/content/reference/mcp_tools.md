---
title: JSON-RPC & MCP API Reference
description: Complete schema for the 15 stdio JSON-RPC 2.0 MCP tools served by session-manager trace mcp and CodeTracer DAP ct/* protocol extensions.
kind: reference
persona: P3
order: 4
---
# JSON-RPC & MCP API Reference

CodeTracer ships a **Model Context Protocol (MCP)** server inside the installed `session-manager` binary communicating over stdio using newline-delimited JSON-RPC 2.0.

```sh
session-manager trace mcp
# Optionally restrict advertised tools:
session-manager trace mcp --tools get_recording_digest,get_failure_path,get_value_origin,exec_script
```

## MCP tool inventory

All 15 tools advertised by `tools/list` and dispatched by `tools/call`:

| Category | Tool name | Purpose |
| --- | --- | --- |
| **Digest & failure analysis** | `get_recording_digest` | Token-budgeted summary (`200`–`8000` tokens) of outcome, failure frame, collapsed call tree, hot calls, and output. |
| | `get_failure_path` | Backward hop chain (`symptom`, `data`, `control`, `root`, `call`) with ranked `root candidates`. |
| **Value origin** | `get_value_origin` | Full backward `OriginChain` for a variable at `path:line` (text + canonical JSON). |
| | `resolve_variable_step` | Single first hop identifying where a variable's current value was assigned. |
| **Scripted & direct queries** | `exec_script` | Run a confined Python replay script using the `trace` API (`locals`, `value_trace`, `goto_ticks`, `value_origin`, `digest`, `failure_path`). |
| | `trace_info` | Return metadata for a recording (language, source files, event/call counts). |
| | `list_source_files` | List recorded source paths in a trace. |
| | `read_source_file` | Read source lines for a recorded file path. |
| | `find_recordings_by_window` | Discover recordings captured within a time window. |
| | `find_recording_by_id` | Look up a recording by its `recording_id`. |
| **Browser boundary sessions** | `list_boundary_sessions` | List recorded browser sessions for a site (`has_error`, `replayable`, `experiment_arm`, `url_prefix`, cursor pagination). |
| | `get_session_narrative` | Step-by-step narrative of navigations, inputs, network calls, errors, and marks (`summary`, `steps`, or `full`). |
| | `get_boundary_events` | Decoded boundary records for a `seq_from`..`seq_to` range (`limit` up to 2000). |
| | `materialize_session` | Replay a browser session (or `seq` slice) into a JavaScript trace and return `{state, dive_in_url}`. |
| | `get_divergence_report` | Report replay fidelity or first divergence `{kind, seq, recorded, actual, detail}`. |

## `get_recording_digest`

First-call overview of any recording within a strict token budget.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `trace_path` | `string` | Yes | Local path to a `.ct` trace folder or observability dive-in URL. |
| `question` | `string` | No | Agent question (max 2000 characters); prioritises relevant sections and extracts function/`file:line` focus. |
| `focus` | `string` | No | `function:<name>`, `line:<file>:<line>`, or `variable:<name>`. |
| `budget_tokens` | `integer` | No | `200`–`8000` (default `1500`, estimated as characters / 4). Values outside this range are rejected. |
| `format` | `string` | No | `text` (default) or `json` (`sections`, `omitted`, `next`). |

Python API equivalent inside `exec_script`: `trace.digest(question=None, focus=None, budget_tokens=1500)`.

## `get_failure_path`

Builds a backward causal chain from an error, wrong variable value, or wrong output line.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `trace_path` | `string` | Yes | Local trace folder or dive-in URL. |
| `symptom` | `object` | No | `{"kind": "error", "index": 0}` (default), `{"kind": "value", "path": "...", "line": 14, "variable": "n", "hit": 1}`, or `{"kind": "output", "text": "..."}`. |
| `max_hops` | `integer` | No | `1`–`40` (default `12`). |
| `budget_tokens` | `integer` | No | `200`–`8000` (default `1500`). |
| `format` | `string` | No | `text` (default) or `json` (`symptom`, `hops`, `rootCandidates`, `truncated`, `notes`). |

Python API equivalent: `trace.failure_path(symptom=None, max_hops=12)`.

## `get_value_origin`

Returns the text layout and canonical `OriginChain` JSON for a variable at a source line.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `trace_path` | `string` | Yes | Local `.ct` trace folder or dive-in URL. |
| `path` | `string` | Yes | Recorded source file (unambiguous suffix allowed, e.g. `main.py`). |
| `line` | `number` | Yes | 1-based line number where the variable is live. |
| `variable` | `string` | Yes | Variable identifier (identifier-only in V1). |
| `max_hops` | `number` | No | Maximum hops in this batch (default `16`). |

```json
{
  "jsonrpc": "2.0",
  "id": 7,
  "method": "tools/call",
  "params": {
    "name": "get_value_origin",
    "arguments": {
      "trace_path": "/traces/my-bug.ct",
      "path": "main.py",
      "line": 12,
      "variable": "total",
      "max_hops": 8
    }
  }
}
```

## `resolve_variable_step`

Returns only the first backward hop for `(trace_path, path, line, variable)`:

```json
{
  "variable": "a",
  "stepId": 5,
  "location": { "path": "main.py", "line": 10, "functionName": "main" },
  "assignment": "    a = 10",
  "originKind": "literal",
  "sourceVariable": null
}
```

If no assignment can be resolved, the call returns an explicit error naming the variable.

## Browser boundary-session configuration

Boundary-session tools query a CodeTracer CI deployment configured via:

- `CODETRACER_CI_BASE_URL` — deployment origin (`http://host:port` or `https://...`).
- `CODETRACER_GATEWAY_TOKEN` — desktop token carrying the `traces:read` scope (issued by `ct login`).

Every boundary-session response wraps browser-captured data in `{"content_is_untrusted": true, "notice": "...", "content": ...}` so agents treat visitor inputs strictly as data. The resource URI `boundary://<recording_id>/narrative` exposes the `steps` granularity narrative directly.

## CodeTracer DAP `ct/*` extensions

CodeTracer's replay engine extends the Debug Adapter Protocol (DAP) with custom `ct/*` requests and events used by the Desktop GUI, Terminal UI, and embedded editor hosts:

| Request / Event | Purpose |
| --- | --- |
| `ct/originChain` | Compute a variable's backward `OriginChain` from `(variable, step, frame)`. |
| `ct/load-flow` & `ct/updated-flow` / `ct/flow-progress` | Load and stream Omniscience Flow values and branch outcomes for the active call. |
| `ct/load-locals` & `ct/load-value-elements` | Load frame locals and lazily expand structured values. |
| `ct/load-calltrace-section`, `ct/collapse-calls`, `ct/expand-calls`, `ct/calltrace-jump` | Windowed Call Trace tree loading, Smart Collapse, and direct call jumps. |
| `ct/event-load`, `ct/event-jump` | Load Event Log entries and seek to recorded event ticks. |
| `ct/load-terminal`, `ct/load-terminal-lines` | Load Terminal Output writes (Screen view) or windowed lines (Line view). |
| `ct/load-request-spans`, `ct/load-request-spans-since` | Stream Live HTTP Request spans for `--server` recordings. |
| `ct/tracepoint-delete`, `ct/tracepoint-results` | Manage post-hoc tracepoints and receive evaluated output rows. |
| `ct/pairIndexLookup` | Resolve cross-process correlation marker pairs (`send` / `recv`). |
| `ct/load-asm-function` | Load native disassembly for the active function call. |

See [MCP Server Integration](/live_diff/ai_agents_and_mcp) for client setup and [Origin Kinds Reference](/reference/origin_kinds) for hop classifications.
