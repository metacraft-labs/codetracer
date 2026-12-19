---
title: Trace Format & SDKs
description: Technical overview of CodeTracer trace containers (CTFS .ct files and materialised trace folders), portable exports, the Python replay SDK, and browser bundler plugins.
kind: reference
persona: P3
order: 6
---
# Trace Format & SDKs

CodeTracer stores recorded executions in open, inspectable trace containers and exposes scripting and instrumentation SDKs for automation and custom integrations.

## Trace container layouts

CodeTracer supports two on-disk trace shapes depending on the recording backend:

### 1. CTFS `.ct` containers (MCR and native traces)

Multi-Core Recorder (MCR) recordings and portable exports produce a `.ct` container (CodeTracer Trace File System):

- Stores execution streams, source metadata, thread/process records, and optional graphics API streams (`ct record --use-interpose`).
- When created with `ct record --portable` or `ct trace export --portable -o out.ct <trace>`, embeds the mapped executables, shared libraries, debug symbols, and recording machine description so the container replays identically on another workstation or after local rebuilds.
- Graphics streams can be extracted cleanly with `ct trace extract-gfx -o <dir> <trace>`.

### 2. Legacy materialised trace folders

Production runtime recorders now emit CTFS `.ct` containers. Legacy materialised trace folders contain:

| File | Purpose |
| --- | --- |
| `trace.bin` | Recorded binary execution events (steps, calls, returns, assignments, values, I/O, errors). |
| `trace_metadata.json` | Language identifier, program path, arguments, and recorder metadata. |
| `trace_paths.json` | Table of recorded source file paths indexed by the trace events. |
| `renames.toml` *(optional)* | User-supplied [Variable Rename List](/live_replay/browser_js_apps#variable-rename-list) for minified bundles. |

Open any `.ct` container or legacy `trace.bin` trace folder with `ct replay --trace-folder=<DIR>`. (Note: JSON test-oracle dumps such as `trace.json` are diagnostic outputs and are intentionally rejected by `ct replay`.)

## Python replay SDK (`exec_script` and `session-manager trace exec`)

Both the MCP `exec_script` tool and `session-manager trace exec --script <file.py> <trace-path>` provide a pre-bound [[sym:Trace]] handle (opened programmatically via [[sym:open_trace]]). See the full [Python SDK Reference](/reference/sdk) for all exported symbols including [[sym:Location]], [[sym:Variable]], [[sym:ValueTrace]], and [[sym:OriginChain]]:

| Method | Returns | Description |
| --- | --- | --- |
| `trace.digest(question=None, focus=None, budget_tokens=1500)` | `Digest` | Token-budgeted summary of outcome, failure, call tree, and output (`.text` or `.to_json()`). |
| `trace.failure_path(symptom=None, max_hops=12)` | `FailurePath` | Backward causal hop chain with ranked root candidates (`.text` or `.to_json()`). |
| `trace.value_origin(expression, *, step=None, frame=None, max_hops=16, lazy=False, continuation_token=None)` | `OriginChain` | Backward provenance hops and terminator for a variable or expression. |
| `trace.locals(depth=3, count_budget=3000)` | `list[Variable]` | Local variables at the current position (`name`, `type_name`, value). |
| `trace.value_trace(path, line, mode="call")` | `ValueTrace` | Recorded values at `path:line` across the call or loop. |
| `trace.calls(function_name=None)` | `list[Call]` | Recorded function invocations (`function_name`, arguments, return values). |
| `trace.goto_ticks(ticks)` | `Location` | Seek directly to a recorded tick coordinate and return the new `Location`. |

Example script run via `session-manager trace exec --script find_bug.py ./my-trace`:

```python
digest = trace.digest(budget_tokens=600)
print(digest.text)
path = trace.failure_path(max_hops=12)
print(path.text)
```

## JavaScript / TypeScript bundler plugins

Browser recording uses a shared SWC instrumentation core exposed through per-bundler packages:

- `@codetracer/vite-plugin` — Vite dev server and HMR plugin.
- `@codetracer/webpack-plugin` — Webpack integration.
- `@codetracer/rollup-plugin` — Rollup integration.
- `@codetracer/esbuild-plugin` — esbuild integration.

See [Browser JS/TS Apps & Rename Lists](/live_replay/browser_js_apps) for configuration examples.

## Native plugin and recorder SDKs

- **External plugins:** Build out-of-process plugins conforming to the host protocol described in [Writing Plugins](/reference/writing_plugins).
- **Custom language recorders:** Emit CTFS `trace.ct` containers using the Rust (`codetracer_trace_writer`) or Nim (`codetracer_trace_writer_nim`) trace-writer libraries so any language immediately gains Desktop GUI, Terminal UI, LiveDiff, and MCP replay support.
