# CodeTracer MCP & JSON-RPC Reference

Stdio JSON-RPC 2.0 Model Context Protocol (MCP) server built into `session-manager trace mcp`. Exposes 15 trace-analysis and browser boundary-session tools, 3 resource templates, and the `trace_query_api` prompt.

## `get_recording_digest` (Digest & Failure Analysis)

Token-budgeted recording overview

### Parameters
- `trace_path` (string): Path to a `.ct` trace folder, or an observability dive-in URL (as for `exec_script`).
- `question` (string): Your question in your own words (at most 2000 characters), e.g. "why does the total come out negative?". It decides which sections lead, and a function name or file:line in it becomes the focus.
- `focus` (string): Optional explicit focus: `function:<name>` (its calls, arguments and returns), `line:<file>:<line>` (the values seen each time the line ran) or `variable:<name>` (its values as a call argument and at the failure).
- `budget_tokens` (integer): Most tokens the answer may use (estimated as characters / 4), 200 to 8000, default 1500. The answer never exceeds it; a value outside the range is refused.
- `format` (string): `text` to read, `json` to parse (sections, omitted, next).

## `get_failure_path` (Digest & Failure Analysis)

Backward causal failure chain

### Parameters
- `trace_path` (string): Path to a `.ct` trace folder, or an observability dive-in URL (as for `exec_script`).
- `symptom` (object): Where to start. {"kind": "error", "index": 0} — the recording's first (or index-th) failure signal; {"kind": "value", "path": "stats.py", "line": 14, "variable": "n", "hit": 1} — the variable's value the hit-th time the line runs; {"kind": "output", "text": "total: -3"} — the first output write containing the text. Default {"kind": "error"}.
- `max_hops` (integer): Most hops in the answer, 1 to 40, default 12.
- `budget_tokens` (integer): Most tokens the answer may use (estimated as characters / 4), 200 to 8000, default 1500. The answer never exceeds it; a value outside the range is refused.
- `format` (string): `text` to read, `json` to parse.

## `get_value_origin` (Value Origin)

Full backward OriginChain for a variable

### Parameters
- `trace_path` (string): Either a local path to a `.ct` trace folder OR an observability dive-in URL.
- `path` (string): Source file path of the query line. May be a suffix of the recorded path (e.g. `main.py`); it is resolved against the trace's source file list.
- `line` (number): 1-based line number to run to before querying. The variable must be live at this line.
- `variable` (string): Variable name to trace the origin of. Identifier only; dotted paths are not supported yet.
- `max_hops` (number): Maximum hops to walk in this request (default 16). Backends clamp this to their own tier limit.

## `resolve_variable_step` (Value Origin)

First backward assignment hop for a variable

### Parameters
- `trace_path` (string): Either a local path to a `.ct` trace folder OR an observability dive-in URL.
- `path` (string): Source file path of the query line. May be a suffix of the recorded path; it is resolved against the trace's source file list.
- `line` (number): 1-based line number to run to before querying. The variable must be live at this line.
- `variable` (string): Variable name to resolve to its assigning step.

## `exec_script` (Scripted & Direct Queries)

Run a confined Python replay script

### Parameters
- `trace_path` (string): Either a local path to a `.ct` trace folder OR an observability dive-in URL produced by `ct-observe` / `find_recordings_by_window` / `find_recording_by_id` (e.g. `http://host/observability/v0/debug-session?recording_id=...&trace_id=...&span_id=...`). URLs are fetched once and cached under `$XDG_CACHE_HOME/codetracer/traces/<recording_id>/`. A URL is fetched only from the codetracer-ci origin `CODETRACER_CI_BASE_URL` configures (its host and any `gatewayBaseUrl` must name that origin); any other URL is refused. The gateway token (`authToken` or `CODETRACER_GATEWAY_TOKEN`) authenticates, and a codetracer-ci share token for the recording (`shareToken` or `CODETRACER_GATEWAY_SHARE_TOKEN`) authorizes the read.
- `script` (string): Python script to execute. Use `trace` to access the trace API. Print results to stdout.
- `timeout_seconds` (number): Maximum execution time in seconds (default: 120, at most 600; a larger value is refused)
- `session_id` (string): Optional session identifier.  When provided, execution state (breakpoints, current position) is preserved between calls with the same session_id.  Sessions expire after 5 minutes of inactivity; if you get a 'no session loaded' error, the session has expired and you should start a new one.  Omit for one-shot scripts.  Use a descriptive name like 'debug-1'.

## `trace_info` (Scripted & Direct Queries)

Get recording metadata and counts

### Parameters
- `trace_path` (string): Either a local path to a `.ct` trace folder OR an observability dive-in URL (see `exec_script` for URL format).

## `list_source_files` (Scripted & Direct Queries)

List recorded source file paths

### Parameters
- `trace_path` (string): Either a local path to a `.ct` trace folder OR an observability dive-in URL.

## `read_source_file` (Scripted & Direct Queries)

Read a recorded source file

### Parameters
- `trace_path` (string): Either a local path to a `.ct` trace folder OR an observability dive-in URL.
- `file_path` (string): Path of the source file as the trace lists it (absolute, or relative to the recorded working directory)

## `find_recordings_by_window` (Scripted & Direct Queries)

Discover recordings in a time window via Jaeger/Tempo

### Parameters
- `backend` (string): Tracing backend to query
- `backend_url` (string): Base URL of the backend (e.g. http://localhost:16686 for Jaeger). For grafana-tempo, this should be the Grafana base URL.
- `from_time` (string): Window start. RFC3339 / ISO 8601 (e.g. 2025-05-12T10:00:00Z) or relative (e.g. now-10m).
- `to_time` (string): Window end. Same format as `from_time`.
- `service` (string): Service name (Jaeger only). Mutually exclusive with `traceql`.
- `traceql` (string): TraceQL query (Tempo / Grafana-Tempo). Mutually exclusive with `service`.
- `datasource_uid` (string): Grafana data source UID (required for grafana-tempo backend).

## `find_recording_by_id` (Scripted & Direct Queries)

Look up a recording by UUIDv7 recording_id

### Parameters
- `backend` (string): Tracing backend to query
- `backend_url` (string): Base URL of the backend.
- `recording_id` (string): Recording ID to look up (UUIDv7 canonical 36-char form, per Recording-Identifier-Migration §3).
- `datasource_uid` (string): Grafana data source UID (required for grafana-tempo backend).

## `list_boundary_sessions` (Browser Boundary Sessions)

List recorded browser sessions for a site

### Parameters
- `site` (string): The site: its site key, or the name its owner gave the key
- `from_time` (string): Sessions that started at or after this ISO 8601 time with an offset (2026-10-27T10:00:00Z)
- `to_time` (string): Sessions that started at or before this ISO 8601 time with an offset
- `experiment_arm` (string): Sessions in this arm of this experiment, as `<experiment>=<arm>` (checkout=B)
- `url_prefix` (string): Sessions whose page URL (without query) starts with this
- `has_error` (boolean): Sessions whose page raised (true) or did not raise (false) an uncaught error
- `replayable` (boolean): Sessions that can (true) or cannot (false) be replayed to their end
- `limit` (integer): The most sessions to list (1 to 200, default 50)
- `cursor` (string): The `next_cursor` of a previous answer, for the next page

## `get_session_narrative` (Browser Boundary Sessions)

Step-by-step visitor session narrative

### Parameters
- `recording_id` (string): The session's recording id (a UUID, from list_boundary_sessions)
- `granularity` (string): How much of the session to tell (default steps)

## `get_boundary_events` (Browser Boundary Sessions)

Decoded browser boundary records by seq range

### Parameters
- `recording_id` (string): The session's recording id (a UUID)
- `seq_from` (integer): The first seq (0, the default, includes the session's Header and Env)
- `seq_to` (integer): The last seq (default: the end)
- `kinds` (string[]): Only these record kinds (Input, NetRequest, NetResponse, Clock, Mark, ...)
- `limit` (integer): The most records to answer (1 to 2000, default 500)

## `materialize_session` (Browser Boundary Sessions)

Replay a browser session into a JavaScript trace

### Parameters
- `recording_id` (string): The session's recording id (a UUID)
- `seq_from` (integer): The range's first seq (from 1; default the start)
- `seq_to` (integer): The range's last seq (default the end)
- `wait_seconds` (integer): How long to wait for a pending replay before answering `running` (0 to 600, default 30)

## `get_divergence_report` (Browser Boundary Sessions)

Report replay fidelity or first divergence

### Parameters
- `recording_id` (string): The session's recording id (a UUID)
- `seq_from` (integer): The range's first seq, as given to materialize_session
- `seq_to` (integer): The range's last seq, as given to materialize_session

## `Trace Info` (resources)

Loaded trace metadata JSON

## `Source File` (resources)

Recorded source file contents

## `Boundary Session Narrative` (resources)

Steps-granularity browser session narrative

## `trace_query_api` (prompts)

CodeTracer Trace Query API Reference
