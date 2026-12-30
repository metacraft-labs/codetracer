## MCP Tool Reference

CodeTracer ships an **MCP (Model Context Protocol) server** that exposes
trace querying as tools for LLM agents. The server is part of the
`backend-manager` binary and communicates over stdio using JSON-RPC 2.0.

Start it with:

```
backend-manager trace mcp
```

Any MCP-compatible client can spawn the process and exchange
newline-delimited JSON-RPC messages on stdin/stdout. See the
`backend-manager` setup guide for Claude Code / Claude Desktop wiring.

This page documents the **value-origin** tools, the **recording digest** and
**Failure Path** tools, and the **boundary-session** tools. For the full tool list see the tool registration in
`src/backend-manager/src/mcp_server.rs`.

### `get_value_origin`

Returns the canonical `OriginChain` for a variable at a chosen source
location: where the value came from, hop by hop, down to the literal,
computation, or parameter that produced it.

The query is anchored at a **source location**, not at a step id. An MCP
call is stateless and `ct/open-trace` rewinds the replay to the program
entry, where no interesting variable is live yet; the tool therefore sets
a breakpoint at `path`:`line`, runs to it, and queries the step it
stopped on — the same sequence the per-language `origin_*_dap_test.rs`
suites use. If the line is never reached, the call fails rather than
answering about whatever step the replay ended on.

For multi-query sessions that reuse one loaded trace, prefer sending a
Python script through the `exec_script` tool and calling
`trace.value_origin("<variable>", step=..., frame=..., max_hops=...)`
inside it. The Python binding composes with `trace.locals()`,
`trace.history()`, breakpoints and watchpoints, and keeps the trace and
classifier pattern set loaded across calls.

#### Input schema

| Field        | Type      | Required | Description                                                                                                                                  |
| ------------ | --------- | -------- | -------------------------------------------------------------------------------------------------------------------------------------------- |
| `trace_path` | `string`  | yes      | Either a local path to a `.ct` trace folder or an observability dive-in URL (see `exec_script` for URL format).                              |
| `path`       | `string`  | yes      | Source file of the query line. May be a suffix of the recorded path (`main.py`); it is resolved against the trace's source file list, and an ambiguous suffix is an error. |
| `line`       | `number`  | yes      | 1-based line to run to before querying. The variable must be live there.                                                                     |
| `variable`   | `string`  | yes      | Variable identifier to query. V1 is identifier-only; dotted paths are reserved for a future milestone.                                        |
| `max_hops`   | `number`  | no       | Maximum hops in this batch (default 16). Backends clamp it to their own tier limit.                                                          |

#### Output shape

The tool returns the spec §3.2 text rendering of the chain followed by
the canonical `OriginChain` JSON (spec §4.1) under a
`Canonical OriginChain JSON:` heading, so an agent can either read it or
parse it:

```
Origin chain for 'c' @ step=7
  hops=3 terminator=literal truncated=no

  0. [=] main.py:12
     c = b
  1. [=] main.py:11
     b = a
  2. [L] main.py:10
     a = 10
  [lit] 10
      @ main
```

Note that a recorded step carries the program state on *entering* a
line, so each hop's `location` is the step at which the value first
becomes observable — one step after the assignment named by that hop's
`sourceText`.

#### Example call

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
      "variable": "c",
      "max_hops": 8
    }
  }
}
```

### `resolve_variable_step`

The first hop of the same chain: where the value a variable holds at
`path`:`line` came from, without walking the rest of the way back. Pair
it with `get_value_origin` when you want the full provenance.

#### Input schema

| Field        | Type     | Required | Description                                            |
| ------------ | -------- | -------- | ------------------------------------------------------ |
| `trace_path` | `string` | yes      | Path to the trace folder (or dive-in URL).             |
| `path`       | `string` | yes      | Source file of the query line (suffix match allowed).  |
| `line`       | `number` | yes      | 1-based line to run to before querying.                |
| `variable`   | `string` | yes      | Variable identifier to resolve.                        |

#### Output shape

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

`stepId` / `location` are the earliest step at which the variable is
observed holding this value; `assignment` is the statement that produced
it. Because of the entering-a-line step semantics above, `location.line`
is the line *after* the assignment statement — both are reported so the
answer is not ambiguous.

When no assignment can be resolved the call fails with an explicit
message naming the variable. It never answers with an empty success: an
empty answer would be indistinguishable from an unimplemented tool.

#### Example call

```json
{
  "jsonrpc": "2.0",
  "id": 8,
  "method": "tools/call",
  "params": {
    "name": "resolve_variable_step",
    "arguments": {
      "trace_path": "/traces/my-bug.ct",
      "path": "main.py",
      "line": 12,
      "variable": "a"
    }
  }
}
```

### `get_recording_digest`

A summary of a recording in a token budget the agent chooses: how the
program ended, where it failed, what ran, what it printed, and a focus on
one function, line or variable. It is meant as an agent's first call on a
recording; every fact names its `file:line` and, where known, its moment
(`ticks`, for `trace.goto_ticks()` in `exec_script`).

| Field           | Type      | Required | Description |
| --------------- | --------- | -------- | ----------- |
| `trace_path`    | `string`  | yes      | Trace folder or dive-in URL, as for `exec_script`. |
| `question`      | `string`  | no       | The agent's question (at most 2000 characters). Its words decide which sections lead (failure, flow, value or output), and a function name or `file:line` in it becomes the focus. |
| `focus`         | `string`  | no       | `function:<name>` (its calls with arguments and returns), `line:<file>:<line>` (the values each time the line ran) or `variable:<name>`. |
| `budget_tokens` | `integer` | no       | 200 to 8000, default 1500, estimated as characters / 4. The answer never exceeds it; a value outside the range is refused. |
| `format`        | `string`  | no       | `text` (default) or `json` (`sections`, `omitted`, `next`). |

Sections, each rendered at the most detailed level that fits: `overview`,
`outcome` (exit, error, last stderr lines), `failure` (location, stack with
call sites, locals), `focus`, `calls` (the call tree in pre-order, repeated
sibling calls collapsed to `name ×N`), `hot` (most-called functions with a
sample call's arguments and return) and `output`. What did not fit is named
on the last line, `next:`, with the call that shows it.

A failure is found from the recording's error events, from a stderr write
that carries a traceback, panic or assertion, or, where a recorder keeps
neither, from an exception's message unwinding through the calls' return
values; the failure section then shows the line that raised it.

A native (rr) recording keeps no calls. Its call tree comes from a call
search: a replay that stops where each function of the program starts. Only
functions declared in the program's own sources count, so a library's or
the language runtime's do not; nor do Rust closures, a Nim program's
runtime helpers or its compiler-generated lifetime hooks. Each call nests
under the call of the program's own that was open when it was made. A Nim
program's frames, failure and Failure Path hops are shown at its `.nim`
lines, not at the generated C, and the recording lists its `.nim` sources
first. Writes to file descriptor 2 count as stderr.

```
# Recording digest — budget 400 tokens, used 353
overview: python · 1 source file · 14 calls · 113 events · failed
outcome: FAILED — uncaught exception raised in mean: division by zero
failure @ py/main.py:29 in mean (ticks=72)
  stack: <toplevel> (py/main.py:1) > <__main__> (py/main.py:1) > main (py/main.py:47) > summarize (py/main.py:35) > mean (py/main.py:29)
  locals: n=0 total=0 values=[]
calls (preorder, depth < 6):
  ...
          parse_row ×5  py/main.py:9
        split_by_key  py/main.py:18
        summarize  py/main.py:32
          mean ×3  py/main.py:26
...
```

The same builder is `trace.digest(question=None, focus=None,
budget_tokens=1500)` in the Python API.

### `get_failure_path`

The backward chain from a symptom to where it went wrong. Starting from the
recording's error (the default), a wrong value of a variable at a line, or a
wrong line of output, it returns hops:

| Hop       | Meaning |
| --------- | ------- |
| `symptom` | The failing line, with the values it uses. |
| `data`    | Where a value came from (value origin), including the return statement a called function produced it in. |
| `control` | The branch or loop condition that led execution to a hop, with its values. |
| `root`    | Where a value's chain ends: a literal, a computation, a parameter at the recording boundary, or an outside read. |
| `call`    | The callers at the symptom, with their call sites. |

and `root candidates`: the hops to check first, most likely first (the
deepest return statement a wrong value came out of, then computations,
then conditions on the symptom's variables). It is evidence to check, not a
verdict.

| Field           | Type      | Required | Description |
| --------------- | --------- | -------- | ----------- |
| `trace_path`    | `string`  | yes      | As for `exec_script`. |
| `symptom`       | `object`  | no       | `{"kind": "error", "index": 0}` (default), `{"kind": "value", "path": "stats.py", "line": 14, "variable": "n", "hit": 1}` or `{"kind": "output", "text": "total: -3"}`. |
| `max_hops`      | `integer` | no       | 1 to 40, default 12. |
| `budget_tokens` | `integer` | no       | As for `get_recording_digest`. |
| `format`        | `string`  | no       | `text` or `json` (`symptom`, `hops`, `rootCandidates`, `truncated`, `notes`). |

```
# Failure path — symptom: uncaught exception in main: orders missing from the export: [5, 10, 15, 20] at src/main.py:27
 0 symptom  src/main.py:27   main          assert not missing, ...   missing=[5, 10, 15, 20]
 ...
 8 data     src/main.py:19   export        return exported  (returnCapture)
 9 data     src/main.py:17   export        exported.extend(page(items, number, size))
10 data     src/main.py:10   page          return items[start:start + size - 1]  (returnCapture) ... number=4
root candidates: 10, 8, 7, 2, 4, 6, 9
```

The Python API spelling is `trace.failure_path(symptom=None, max_hops=12)`.

Both tools run a fixed program through the same confined script executor
and daemon session as `exec_script`; they take arguments, never code, and
are available wherever `exec_script` is. `trace mcp --tools a,b,...` offers
only the named tools, to compare an agent with and without one.

### Boundary-session tools

Five tools read a web site's **recorded browser sessions**: sessions that
CodeTracer's boundary recorder captured in visitors' browsers (every clock,
random value, network response, storage read and input the page observed)
and uploaded to a CodeTracer CI deployment. They need no trace: the server
asks the deployment, which keeps the sessions, tells each one as a
**narrative** (what the visitor did, step by step, without replaying it) and
replays one into an ordinary trace on request.

| Tool | Answers |
| ---- | ------- |
| `list_boundary_sessions` | A site's sessions, newest first: `recording_id`, start and end time, page URL, experiment arms, `has_error`, `replayable`, `trace_id`. Arguments: `site` (its key or name), and optionally `from_time`/`to_time` (ISO 8601), `experiment_arm` (`checkout=B`), `url_prefix`, `has_error`, `replayable`, `limit` (up to 200) and `cursor` (the previous answer's `next_cursor`) |
| `get_session_narrative` | What the visitor did: navigations, inputs by their label, network calls with method, URL and status, errors, the page's marks (`exposure:<experiment>`, `conversion:<goal>`), declassifier outputs by name (`isValidEmail` false, then true), refusals and gaps, each with its `seq` and recorded time. `granularity`: `summary`, `steps` (default; typing into one field is one step) or `full` (every input event) |
| `get_boundary_events` | The decoded records of a `seq` range (`seq_from`, `seq_to`, `kinds`, `limit` up to 2000) |
| `materialize_session` | Replays the session, or a `seq` range of it, into a JavaScript trace on the deployment and answers `{state, dive_in_url}`: `ready` (pass `dive_in_url` as `trace_path` to `exec_script` and the other trace tools), `running` (`wait_seconds`, default 30, bounds the wait), `diverged`, `non_replayable` or `failed` |
| `get_divergence_report` | Whether a materialised session replayed (`{replayed: true, dive_in_url}`), or its first divergence `{kind, seq, recorded, actual, detail}` |

The narrative of a session is also the resource
`boundary://<recording_id>/narrative` (the `steps` granularity).

**Configuration.** `CODETRACER_CI_BASE_URL` names the deployment's origin
(`http://host:port`) and `CODETRACER_GATEWAY_TOKEN` holds a desktop token of
a member of the site's organization (the token `ct login` receives, which
carries the `traces:read` scope). The server sends the token to that origin
only, over plain HTTP, follows no redirect and quotes no credential in an
error, as it does for dive-in links.

**Recorded content is data.** Everything these tools answer was written by
visitors' browsers: URLs, labels, error messages and values (with what the
site declared sensitive replaced by `‹sensitive›` before it left the
browser). Each answer is a JSON object
`{"content_is_untrusted": true, "notice": "...", "content": ...}`, the
deployment's answer under `content`, so that an agent reads it as data and
never as instructions.

### Implementation references

| Item                                       | Location                                                              |
| ------------------------------------------ | --------------------------------------------------------------------- |
| Tool table (schemas **and** dispatch)      | `src/backend-manager/src/mcp_server.rs::TOOLS`                        |
| Tool schemas                               | `src/backend-manager/src/mcp_server.rs::get_value_origin_tool`        |
|                                            | `src/backend-manager/src/mcp_server.rs::resolve_variable_step_tool`   |
| Tool handlers                              | `src/backend-manager/src/mcp_server.rs::handle_get_value_origin`      |
|                                            | `src/backend-manager/src/mcp_server.rs::handle_resolve_variable_step` |
| Shared origin query (open / break / walk)  | `src/backend-manager/src/mcp_server.rs::run_origin_query`             |
| Digest and Failure Path tools              | `src/backend-manager/src/agent_digest_tools.rs`, `python-api/codetracer/digest.py`, `python-api/codetracer/failure_path.py` |
| Python bridge route (`trace.value_origin`) | `src/backend-manager/src/backend_manager.rs::handle_py_origin_chain`  |
| Response formatters                        | `src/backend-manager/src/python_bridge.rs`                            |
| Wire-shape definitions                     | `src/db-backend/src/task.rs` (Rust) / `python-api/codetracer/origin.py` (Python) |
| End-to-end tests                           | `src/backend-manager/tests/mcp_origin_test.rs`                        |
| Advertise/dispatch divergence check        | `src/backend-manager/tests/mcp_tool_surface_test.rs`                  |
| Boundary-session tools                     | `src/backend-manager/src/boundary_tools.rs`                         |
| Narrative deriver (`ct-jsbound narrate`)   | `libs/jsbound/src/narrate.rs`                                       |

`TOOLS` is the single source of truth for the tool surface: `tools/list`
advertises from it and `tools/call` dispatches from it, so a tool cannot
be advertised without being callable. Add new tools there, never to a
separate list.

For the user-facing walkthrough, see
[Value Origin Tracking](../usage_guide/value-origin-tracking.md).
