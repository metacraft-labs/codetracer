---
title: MCP Server Integration
description: Connect Claude Code, Codex, and other MCP clients to session-manager trace mcp for headless recording digests, failure paths, value origins, and Python replay scripts.
kind: how-to
persona: P3
order: 4
---
# MCP Server Integration

Expose CodeTracer recordings to AI coding agents over the Model Context Protocol (MCP) so agents can inspect failures, follow value origins, and verify fixes against real execution evidence.

## Starting the MCP server

CodeTracer ships a stdio JSON-RPC 2.0 MCP server inside the installed `session-manager` binary:

```sh
session-manager trace mcp
```

To expose only a subset of tools (for example in an evaluation or restricted environment), pass `--tools`:

```sh
session-manager trace mcp --tools get_recording_digest,get_failure_path,get_value_origin,exec_script
```

## Connecting an MCP client

Register `session-manager trace mcp` as a stdio MCP server in your client configuration (such as Claude Code, Claude Desktop, or Codex):

```json
{
  "mcpServers": {
    "codetracer": {
      "command": "session-manager",
      "args": ["trace", "mcp"]
    }
  }
}
```

## Recommended agent debugging loop

Agents get the fastest, most token-efficient answers by following a three-step progression:

1. **Start with `get_recording_digest`:** Produces a token-budgeted overview (`200` to `8000` tokens, default `1500`) covering exit status, uncaught exceptions, stack frame locals, collapsed call tree, and exact `file:line` + `ticks` coordinates.
2. **Walk backward with `get_failure_path` or `get_value_origin`:** `get_failure_path` constructs a backward hop chain (`symptom`, `data`, `control`, `root`, `call`) with ranked `root candidates`. `get_value_origin` resolves the complete backward provenance chain for a specific variable at `path:line`.
3. **Run targeted queries with `exec_script`:** Executes a confined Python replay script against the loaded trace using `trace.locals()`, `trace.value_trace()`, `trace.goto_ticks()`, `trace.value_origin()`, `trace.digest()`, and `trace.failure_path()`. The trace stays loaded across calls inside a script.

## Headless CLI parity (`session-manager trace exec` and `trace origin`)

The same replay scripts and origin queries run directly from your shell or CI jobs without an MCP host:

```sh
session-manager trace origin ./my-bug.ct --variable total --step 137 --format text
session-manager trace exec --script inspect.py ./my-bug.ct
```

## Read-only and untrusted-data boundaries

- **Read-only trace access:** Trace query tools inspect recorded artefacts and do not mutate your repository or re-execute arbitrary binaries.
- **Untrusted browser content isolation:** Boundary-session tools (`list_boundary_sessions`, `get_session_narrative`, `get_boundary_events`, `materialize_session`, `get_divergence_report`) wrap browser-recorded values in `{"content_is_untrusted": true, ...}` envelopes. What is typed into a password field, or into a text field that the page doesn't declare public, is masked in the browser, before upload, and shown as `‹sensitive›`. The recording can still hold parts of it, or the same text in another form, where the page sent or showed it. Other recorded content, such as addresses, labels and messages, can hold personal data too.
- **Credential scoping:** Remote boundary-session requests use `CODETRACER_CI_BASE_URL` and `CODETRACER_GATEWAY_TOKEN` without following redirects or quoting credentials in error output.

See the [JSON-RPC & MCP API Reference](/reference/mcp_tools) for the complete 15-tool schema and examples.
