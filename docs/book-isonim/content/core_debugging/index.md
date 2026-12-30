---
title: Overview
description: Core time-travel debugging workflows in CodeTracer: recording programs, stepping backward, reading Omniscience and Flow overlays, inspecting variables, and tracing value origins.
order: 1
kind: explanation
persona: P1
---
# Core Debugging Workflows

Record an execution once and inspect any moment forward or backward using CodeTracer's synchronised workspace panes.

## Everyday workflow

Most debugging sessions follow four steps:

1. **Record** your application, failing test, or containerised workload with `ct record` or `ct run` ([Recording Programs & Containers](/core_debugging/recording_programs)).
2. **Navigate through time** by stepping forward/backward, reverse-continuing to breakpoints or watchpoints, or clicking lines and terminal output ([Time-Travel Execution](/core_debugging/time_travel_navigation)).
3. **Read Omniscience & Flow** directly in the editor to see inline runtime values, per-condition branch highlights, and value-change flashes across loop iterations ([Omniscience & Flow](/core_debugging/omniscience_and_flow)).
4. **Trace root causes** using Variable State, Scratchpad, Call Trace, Tracepoints, and Value Origin Tracking ([Variables & Memory](/core_debugging/variables_and_memory), [Call Trace & Loops](/core_debugging/call_trace), [Value Origin Tracking](/core_debugging/value_origin_tracking), [Tracepoints](/core_debugging/tracepoints)).

## Interfaces and next guides

- Use the same trace across Desktop GUI, Terminal UI (`ct replay --ui=tui`), Web UI (`ct host`), and CLI ([Desktop, Terminal & CLI Workflows](/core_debugging/desktop_and_terminal_ui)).
- Understand recording backends (`rr`, TTD, MCR, runtime recorders), portable `.ct` exports, and performance trade-offs ([Recording Backends & Overhead](/core_debugging/backends_and_overhead)).
- Ready to review code changes with recorded execution overlays? Continue to [LiveDiff](/live_diff).
