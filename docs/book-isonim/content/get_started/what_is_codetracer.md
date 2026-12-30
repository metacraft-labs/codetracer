---
title: What is CodeTracer?
description: Understand how CodeTracer's record-once, time-travel replay model differs from conventional step debuggers.
order: 2
kind: explanation
persona: P1
---
# What is CodeTracer?

CodeTracer is a time-travel debugger built around a record-once, replay-anywhere model: you record an execution into a self-contained trace container, then inspect any moment in that execution forward or backward without re-running the program.

## How time-travel debugging differs from step debuggers

Conventional debuggers (`gdb`, `lldb`, `pdb`, Node inspector) attach to a live process and halt it at breakpoints. If you step past the faulty assignment, or if a bug reproduces only once in twenty runs, you have to restart the process and hope it happens again.

CodeTracer separates **recording** from **analysis**:

1. **Record once.** Run your program, test suite, or server under `ct record`. CodeTracer captures execution flow, variable values, terminal output, and (when enabled) graphics API calls into a trace container.
2. **Step backward and forward.** Jump directly to an exception, assertion failure, wrong output character, or rendered pixel, then step backward in time to see how the state evolved.
3. **Read the whole execution at a glance.** With **Omniscience**, executed lines show inline variable values, compound conditions highlight which sub-expressions evaluated true or false, and unexecuted branches fade into the background.
4. **Follow values to their origin.** Use **Value Origin Tracking** (`Ctrl+Shift+O` in the GUI, `session-manager trace origin` in the CLI, or `get_value_origin` over MCP) to walk backward through assignments, function calls, and return values until you reach the literal, computation, or external input that produced a bad value.
5. **Share and review with evidence.** Export a portable `.ct` trace container to replay on another machine, or attach recordings to a code diff with [LiveDiff](/live_diff) so reviewers see concrete runtime values alongside the changed lines.

## Core concepts

- **Recording:** A single captured run of a program, test, or server produced by `ct record` or a language recorder.
- **Trace container (`.ct` or trace folder):** The on-disk artefact storing the recorded execution, source metadata, and optional embedded binaries/symbols (`--portable`).
- **Tick:** A monotonically increasing position along a recording's timeline used to synchronise the source editor, Variables pane, Call Trace, Event Log, Terminal Output, and Visual Replay frames.
- **Omniscience & Flow:** Inline source overlays that display runtime values, executed vs. unexecuted shading, per-condition branch highlights, and loop iteration controls for the active function call.
- **Pane:** A dockable workspace view (Source Editor, Call Trace, Variable State, Scratchpad, Event Log, Terminal Output, Frame Viewer, Build Output, VCS, Agent Activity).

See the [Glossary](/reference/glossary) for the complete terminology reference.

## Next steps

- [Install CodeTracer](/get_started/installation) on your workstation.
- Follow the [2-Minute Quickstart](/get_started/quickstart) to record and replay your first trace.
