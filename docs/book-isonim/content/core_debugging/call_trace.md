---
title: Call Trace & Event Log
description: Navigate execution hierarchies in the Call Trace pane, scrub loop iterations, filter stdout/stderr and error events in Event Log, and jump with the Command Palette.
order: 6
kind: how-to
persona: P2
---
# Call Trace, Loop Scrubbing & Event Log

Navigate large recordings without stepping line by line by using the Call Trace tree, loop iteration controls, Event Log filters, and Command Palette.

## Call Trace pane

Press `Alt+C` to focus the **Call Trace** pane. It displays the entire recorded execution as an expandable call hierarchy:

- **Jump to any call:** Click a row (or press `Enter`) to seek straight to that function invocation's entry tick, synchronising the Source Editor, Variable State, and Event Log panes.
- **Smart Collapse:** Repeated sibling calls are grouped into compact collapsed rows (`[N calls]`) so hot loops do not bury the surrounding call structure. Expand a group to inspect individual invocations.
- **Call navigation shortcuts:** In read-only Debug mode, press `[` and `]` to jump to the previous or next call, and `{` / `}` to jump to the previous or next mutation.

## Loop iteration scrubbing

When a function executes a loop multiple times:

1. Focus the function in the Source Editor (or select it in the Call Trace).
2. Use the inline loop iteration control anchored at the loop header to jump directly to iteration 1, 2, or N.
3. For nested loops, press `Ctrl+Shift+Q` (outer loop level) and `Ctrl+Shift+A` (inner loop level) to shift focus between enclosing loops.
4. Watch the [Value-Change Flash](/core_debugging/omniscience_and_flow#value-change-flash-on-step-and-iteration-changes) highlight only the variables whose values changed on the selected iteration.

## Event Log and filtering

Press `Alt+E` to focus the **Event Log** pane. It interleaves every recorded external event along the timeline:

- `stdout` and `stderr` writes
- File reads and writes
- Network and HTTP request events
- Custom [Tracepoint](/core_debugging/tracepoints) outputs
- Uncaught exceptions, panics, and error events

Filter the Event Log by category or search substring, then click any event row to jump to the exact tick that emitted it.

## Command Palette and search

Press `:` in read-only Debug mode (or open the omnibox) to jump to commands, files, symbols, or `:build` tasks. Use `/` to search forward and `?` to search backward in the active editor.
