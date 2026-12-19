---
title: Value Origin Tracking
description: Walk backward through assignments, parameter passes, return captures, and field accesses to find the exact expression or input that produced a variable's value.
kind: how-to
persona: P2
order: 7
---
# Value Origin Tracking

Trace any variable backward through recorded execution to find the exact assignment, function return, computation, or external input that produced its current value.

## Value origin vs. value history

- **Value history** lists the prior values a variable held over time inside a call.
- **Value Origin Tracking** walks backward across variables, assignments, parameter passes, and return values until it reaches a **terminator** (a literal, a computation such as `a + b`, a recording-boundary parameter, or an external read).

The result is an **origin chain**: an ordered sequence of hops ending in the terminator that explains where the value came from.

## Using Value Origin Tracking in the Desktop GUI and Terminal UI

1. Stop at a line where the variable of interest is in scope.
2. Place the cursor on the variable in the Source Editor (or highlight it in the Variable State pane).
3. Press `Ctrl+Shift+O` (or `o` in read-only Debug mode).
4. Inspect the hop chain from newest assignment back to the terminator. Click any hop to jump directly to that tick and source line, or press `Shift+O` to step backward along the origin chain.

## Querying Value Origin from the command line

Run headless origin queries directly against any trace folder using `session-manager trace origin`:

```sh
session-manager trace origin /traces/my-bug.ct --variable total --step 137 --format text
```

Supported output formats:

- `text` — Compact ASCII chain (newest hop first, terminator at the bottom) suited for terminal inspection.
- `markdown` — Fenced chain with classification badges and a hop table for pasting into issues.
- `json` — Canonical `OriginChain` JSON for downstream scripts.

For multi-step scripted queries that keep the trace loaded across calls, run a Python script via `session-manager trace exec --script inspect.py <trace-path>` and call `trace.value_origin("total", step=..., frame=..., max_hops=16)`, which returns an [[sym:OriginChain]] containing ordered [[sym:OriginHop]] records classified by [[sym:OriginKind]] and ending at a [[sym:Terminator]].

## Querying Value Origin from AI agents (MCP)

Start the MCP server with `session-manager trace mcp` and invoke either:

- `get_value_origin` — Runs to `path:line` and returns both the formatted text chain and canonical `OriginChain` JSON.
- `resolve_variable_step` — Returns only the first backward assignment hop.

See [MCP Server Integration](/live_diff/ai_agents_and_mcp) and the [JSON-RPC & MCP API Reference](/reference/mcp_tools) for full input and output schemas.

## Cross-process origin chains

When multiple recorded processes emit matching correlation markers (`send` and `recv`), CodeTracer links the outbound write in one process to the inbound read in another so origin queries cross service boundaries. See [Multi-Process Sessions](/live_replay/multi_process).

## Backend coverage

| Backend | Origin tracking capability |
| --- | --- |
| **Materialised traces** (Python, Ruby, JavaScript/TypeScript, PHP, Elixir, WASM, Smart Contracts & ZK) | Full assignment, call-argument, return-capture, and field/index origin chains. |
| **Native (`rr`)** (C, C++, Rust, Nim, Go) | Watchpoint and reverse-continue origin traversal on native recordings. |
| **MCR** (native `.ct` containers) | Hybrid undo-map and omniscient origin traversal. |

## See also

- [Origin Kinds Reference](/reference/origin_kinds) — Complete table of hop classifications and terminators.
- [JSON-RPC & MCP API Reference](/reference/mcp_tools) — `get_value_origin` and `resolve_variable_step` wire contracts.
