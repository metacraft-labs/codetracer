---
title: Tracepoints
description: Evaluate post-hoc logging expressions on any recorded line without editing source code or re-running the program.
order: 8
kind: how-to
persona: P2
---
# Tracepoints

Add post-hoc logging expressions to any line in a recorded trace without modifying your source code or re-running the program.

## How tracepoints work in CodeTracer

In a conventional debugger, adding log statements requires editing source code, rebuilding, and hoping the bug reproduces. In CodeTracer, a **tracepoint** runs against an already-recorded execution and emits one output entry for every hit of that line, interleaved chronologically into the Event Log.

## Adding a tracepoint

1. Open a recorded trace in the Desktop GUI.
2. Right-click a source line and select **Add tracepoint** (or place the cursor on the line in read-only Debug mode and press `Enter`, `Ctrl+Enter`, or `Alt+T`).
3. Enter the expression you want to log in the tracepoint editor popup.
4. Press `Ctrl+Enter` to evaluate the tracepoint across the recording.
5. Inspect the results in the tracepoint popup or chronologically in the **Event Log** (`Alt+E`). Clicking any tracepoint event jumps straight to that tick.

## Combining tracepoints with Flow and Origin Tracking

Tracepoints pair with [Omniscience & Flow](/core_debugging/omniscience_and_flow) for high-iteration loops or deep recursion: log a compact expression across hundreds of hits, click the anomalous Event Log row to jump to that exact tick, and press `Ctrl+Shift+O` to trace the offending variable's [Value Origin](/core_debugging/value_origin_tracking).
