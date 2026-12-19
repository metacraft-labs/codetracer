---
title: Watchpoints Reference
description: Reference for data watchpoints in CodeTracer, including supported expression forms, access types, Python SDK / DAP surfaces, backend coverage, and diagnostics.
kind: reference
persona: P2
order: 10
---
# Watchpoints Reference

Data watchpoints pause forward or reverse replay whenever a watched variable's recorded value changes.

## Supported syntax and access types

| Property | Behaviour |
| --- | --- |
| **Target form** | Plain variable identifiers (for example `total`, `balance`, `count`). Field paths (`obj.field`), array subscripts (`arr[i]`), raw memory addresses, and compound expressions are rejected. |
| **Access types** | `write` only — stops when the variable's recorded value changes (`read`, `readWrite`, and conditional watchpoints are explicitly refused). |
| **Direction** | Works with both forward continue (`trace.continue_forward()`) and reverse continue (`trace.continue_reverse()`). |
| **Backend coverage** | Supported on materialised recordings (Python, Ruby, JavaScript/TypeScript, PHP, Elixir, WebAssembly, Noir, and smart-contract/ZK recorders). |
| **Surfaces** | Currently exposed through the Python replay SDK (`session-manager trace exec` / MCP `exec_script`) and DAP `dataBreakpointInfo` / `setDataBreakpoints`. (The Desktop GUI and Terminal UI Watches tab evaluates expressions at the current tick and does not install DAP data watchpoints.) |

## Setting and removing watchpoints

### Python replay SDK (`session-manager trace exec` / MCP `exec_script`)

```python
wp_id = trace.add_watchpoint("total")
loc = trace.continue_reverse()
trace.remove_watchpoint(wp_id)
```

## Diagnostics

When a watchpoint request cannot be honoured — for example, a dotted field path or raw address (`ExpressionNotAWatchableVariable`), an unsupported access type (`read`/`readWrite`), a conditional expression, a variable name not recorded anywhere in the trace (`VariableNotInTrace`), or a recording backend without materialised value history — CodeTracer refuses the watchpoint with an explicit diagnostic rather than installing a silent no-op.

## See also

- [Time-Travel Execution](/core_debugging/time_travel_navigation)
- [Value Origin Tracking](/core_debugging/value_origin_tracking)
