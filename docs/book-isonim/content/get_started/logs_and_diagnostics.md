---
title: Logs & Diagnostics
description: Locate CodeTracer log files, run recorder and terminal diagnostic probes, and package details for bug reports.
order: 7
kind: how-to
persona: P2
---
# Logs & Diagnostics

Locate CodeTracer log files and run built-in diagnostic probes when troubleshooting recording, replay, or terminal issues.

## Diagnostic probes

Run these built-in checks before collecting logs:

```sh
# Print CodeTracer version
ct version

# Check Python interpreter and recorder package resolution
ct doctor python

# Inspect terminal capabilities, glyph widths, mouse, and tmux remedies
ct doctor terminal

# Emit machine-readable JSON terminal capabilities for bug reports
codetracer-tui --capabilities=json

# Check installed plugins and any plugin load faults
ct plugins status
```

## Log file locations

CodeTracer writes per-session replay logs (`run-<PID>/replay-server.log`) in its runtime directory (overridden on all platforms by `$CODETRACER_RUNTIME_DIR`), and writes `session-manager` daemon logs to `~/.codetracer/daemon.log` (or `$CODETRACER_HOME/state/daemon.log` when `CODETRACER_HOME` is set; overridable via `CODETRACER_DAEMON_LOG`). In non-daemon modes, `session-manager` logs directly to `stderr`:

| Platform | Default per-session `replay-server.log` location (overridden by `$CODETRACER_RUNTIME_DIR`) |
| --- | --- |
| **Linux** | `$XDG_RUNTIME_DIR/codetracer/run-<PID>/` (typically `/run/user/<uid>/codetracer/run-<PID>/`) when `XDG_RUNTIME_DIR` is set and writable; otherwise `/tmp/codetracer/run-<PID>/` (or `$CODETRACER_HOME/tmp/run-<PID>/`) |
| **macOS** | `/tmp/ct-<euid>/run-<PID>/` |
| **Windows** | `%TEMP%\codetracer\run-<PID>\` |

Each session logs CLI dispatch, backend manager startup, and replay-engine diagnostics.

## Filing a reproducible bug report

When opening an issue at [github.com/metacraft-labs/codetracer/issues](https://github.com/metacraft-labs/codetracer/issues), include:

1. Output of `ct version` and your OS / CPU architecture (`uname -a` on Linux/macOS).
2. The exact `ct` command you ran and its stderr output.
3. The relevant diagnostic probe output (`ct doctor python` or `codetracer-tui --capabilities=json`).
4. A minimal reproducer or portable trace (`ct trace export --portable -o repro.ct <trace>`) if the failure occurs during replay.
