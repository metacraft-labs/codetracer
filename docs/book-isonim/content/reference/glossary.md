---
title: Glossary
description: Canonical CodeTracer terminology covering time-travel debugging, Omniscience, Flow, LiveDiff, Hot Code Reloading, Visual Replay, Terminal Output Replay, and deployment modes.
order: 12
kind: reference
persona: P1
---
# Glossary

Canonical definitions for CodeTracer concepts, UI surfaces, recording backends, and deployment modes.

## Core debugging terms

### Recording

A single captured execution of a program, test suite, or server created by `ct record`, `ct run`, or a dedicated language recorder binary.

### Trace container (`.ct` or trace folder)

The on-disk artefact storing a recorded execution. Production recorders and portable exports use the CTFS `.ct` container format (`trace.ct`); legacy materialised trace folders use `trace.bin`, `trace_metadata.json`, and `trace_paths.json`.

### Portable trace (`--portable`)

A trace container produced with `ct record --portable` or `ct trace export --portable` that embeds mapped executables, shared libraries, and debug symbols so it replays identically on other machines or after local rebuilds.

### Tick

A monotonically increasing coordinate along a recording's execution timeline. Seeking to a tick synchronises the Source Editor, Variable State, Call Trace, Event Log, Terminal Output, and Visual Replay frames.

### Step back

Moving backward in execution time (`Shift+F10` / `p` reverse step over, `Shift+F11` / `b` reverse step into, `Shift+F12` / `r f` reverse step out, `Shift+F8` / `r c` reverse continue).

### Pane

A dockable workspace view inside CodeTracer, such as Source Editor, Call Trace, Variable State, Scratchpad, Event Log, Terminal Output, Frame Viewer, Pixel History, Shader Debug, Build Output, VCS, or Agent Activity.

### Omniscience & Flow

Inline editor overlays that display concrete runtime variable values alongside executed lines, dim unexecuted branches, highlight individual sub-conditions in compound boolean expressions, and flash changed value chips when stepping or scrubbing loop iterations.

### Value Origin Tracking

Backward dataflow analysis (`Ctrl+Shift+O`, `session-manager trace origin`, or MCP `get_value_origin`) that follows assignments, parameter passes, return captures, and field/index accesses until it reaches a terminator (literal, computation, boundary parameter, or external read).

### Tracepoint

A post-hoc logging expression evaluated on a line in an already-recorded trace without modifying source code or re-running the program. Output rows appear chronologically in the Event Log.

## Live Replay, HCR & Visual Debugging

### Hot Code Reloading (HCR)

Rebuilding and patching modified code into a running MCR-recorded process (integrated with Reprobuild HCR) without restarting, recording synchronised generation reload markers on the timeline scrubber.

### Terminal Output Replay

Replaying recorded `stdout`/`stderr` and PTY writes in Line view or full terminal-emulator Screen view, using the 2-row 3-scrubber precision deck (Coarse, Fine, Precision), Raw ANSI escape-sequence track, and Per-Cell Write History.

### Visual Replay

Recording graphics API calls (`ct record --use-interpose`) alongside native execution to inspect rendered frames (Live 1 FPS preview and History mode), aspect-ratio-letterboxed spatial zoom/pan, draw calls, Pixel History, and GLSL Shader Debug.

### Multi-Core Recorder (MCR)

CodeTracer's default user-space native recorder (`--backend mcr`) producing CTFS `.ct` containers with support for `--use-interpose` graphics capture, `--portable` self-contained exports, and live Hot Code Reloading.

## Code review & AI-assisted debugging

### LiveDiff

CodeTracer's execution-augmented code review surface (`ct review collect` / `ct review <PATH>`). Overlays per-line execution coverage, inline runtime values, invocation steppers, and loop-iteration steppers onto unified diffs and full files in the Desktop GUI (with pull-request overlays planned via the upcoming CodeTracer Browser Extension). *(Historical alias: `DeepReview` was an earlier pre-release working name, retired in favour of `LiveDiff`; all current documentation, CLI diagnostics, and UI surfaces use `LiveDiff`.)*

### CodeTracer Browser Extension

Upcoming browser extension (preview) designed to render LiveDiff inline runtime values, coverage, and symbol links inside GitHub, GitLab, and Bitbucket pull requests against the hosted LiveDiff Cloud Service. Today, LiveDiff runs locally in the CodeTracer Desktop GUI (`ct review`).

### Review dataset

A self-contained directory containing `review.json` (plus collector chunks for native `rr` datasets) produced by `ct review collect` from a git diff and one or more recordings.

### Test certificate

A content-bound attestation issued by `ct test run` into the local certificate store recording which test files passed against the exact content of tracked repository files. Checked with `ct test verify`.

### Agent Harbor & ACP (Agent Client Protocol)

Agent Harbor is Metacraft's agent orchestration runtime; ACP is the open protocol used by compatible coding agents to expose session history (`session/load`) to CodeTracer's Agent Activity panel by reference.

## Deployment modes

### Native Host

Running CodeTracer directly as a local desktop (`--ui=gui`, `--ui=electron`, `--ui=gpui`) or terminal (`--ui=tui`) application on your workstation.

### Served Client

Serving a CodeTracer replay workspace over HTTP (`ct host` or `ct replay --ui=webui`) so a local or remote browser tab connects to a recording hosted on another machine.

### Browser Host

Replaying self-contained recordings directly inside a browser tab without a local desktop install.

### Embedded Host

Hosting CodeTracer debugging panes or LiveDiff surfaces inside an external editor or forge, such as VS Code, Neovim, Emacs, or the CodeTracer Browser Extension.
