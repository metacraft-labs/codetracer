---
title: Time-Travel Execution
description: Step forward and backward through a recorded trace, reverse-continue to breakpoints and watchpoints, and jump directly to crashes or lines.
order: 3
kind: how-to
persona: P2
---
# Time-Travel Execution

Move freely forward and backward across a recorded execution to isolate the exact step where state diverged from expectation.

## Stepping forward and backward

Every stepping operation has a reverse counterpart. You can trigger them from the toolbar, the Command Palette (`:`), or keyboard shortcuts:

| Action | Function key (CUA) | Single-letter (Debug read-only) | Effect |
| --- | --- | --- | --- |
| **Step over** | `F10` | `n` | Advance to the next line in the current frame. |
| **Reverse step over** | `Shift+F10` | `p` | Step backward to the previous line in the current frame. |
| **Step into** | `F11` | `s` | Enter the next function call. |
| **Reverse step into** | `Shift+F11` | `b` | Step backward into the previous call. |
| **Step out** | `F12` | `f` | Run until the current function returns. |
| **Reverse step out** | `Shift+F12` | `r f` | Jump backward to the call site that entered the current function. |
| **Continue** | `F5` / `F8` | `c` | Run forward until the next breakpoint or end of trace. |
| **Reverse continue** | `Shift+F8` | `r c` | Run backward until the previous breakpoint or start of trace. |
| **Jump to start / end** | `Ctrl+Alt+E` (entry) | `g g` / `Shift+G` | Move immediately to the beginning or end of the trace. |
| **Navigation history** | `Ctrl+Alt+B` / `Ctrl+Alt+F` | — | Move backward or forward through your own jump history. |

## Breakpoints, watchpoints, and reverse-debugging crashes

Because the entire run is already recorded, you do not need to guess where to place a breakpoint before starting:

1. **Start at the failure.** Open the Event Log (`Alt+E`) or jump to the end of the trace (`Shift+G`) to land directly on the uncaught exception, assertion failure, panic, or crash.
2. **Set breakpoints after the fact.** Press `F9` on any line in the editor (or `Shift+F9` for an inline breakpoint) and press `Shift+F8` (**Reverse continue**) to jump backward to the last time execution crossed that line.
3. **Trace a value or watch mutations programmatically.** In the Desktop GUI or Terminal UI, press `Ctrl+Shift+O` (`o` in read-only Debug mode) to follow **Value Origin** back to the write that produced an unexpected value. In Python replay scripts (`session-manager trace exec` / MCP `exec_script`) on materialised recordings, you can also install a variable data watchpoint with `trace.add_watchpoint("name")` and call `trace.continue_reverse()` (see the [Watchpoints Reference](/reference/watchpoints)).
4. **Click to jump.** Click any executed line in the Source Editor, any row in the Call Trace, or any written character in Terminal Output to seek directly to that tick (`Ctrl+F8` for smart jump, `Ctrl+F10` for run-to-cursor).

## Seeking to an exact tick

Press `t` in read-only Debug mode (or use the Command Palette) to seek directly to a specific recorded tick — useful when collaborating with a teammate or following a tick reported by an MCP `get_recording_digest` call.

## Next steps

- Learn how CodeTracer displays runtime values and branch outcomes inline in [Omniscience & Flow](/core_debugging/omniscience_and_flow).
- Trace any variable backward automatically with [Value Origin Tracking](/core_debugging/value_origin_tracking).
