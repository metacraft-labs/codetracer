---
title: Choosing Your Interface
description: Start using CodeTracer by choosing between the Desktop GUI, Terminal UI, Web UI, or headless CLI and MCP workflows.
order: 1
kind: explanation
persona: P1
---
# Get Started with CodeTracer

Choose the CodeTracer workflow that matches your environment, install the CLI and application, and record your first trace in under two minutes.

## Recommended path

1. **[Install CodeTracer](/get_started/installation)** on Linux, macOS, or Windows.
2. **[Run the 2-Minute Quickstart](/get_started/quickstart)** in Python, JavaScript/TypeScript, Rust, C/C++, Ruby, or Nim.
3. **[Check Supported Languages](/get_started/supported_languages)** to verify OS prerequisites and recording backend capabilities for your stack.

## Choosing an interface

Every CodeTracer recording uses the same trace container format. You can record in one environment (such as a Linux server or CI container) and replay in whichever interface fits the task:

| Interface | How to launch | Best suited for |
| --- | --- | --- |
| **Desktop GUI** | `ct`, `ct run <app>`, or `ct replay` (default `--ui=gui`) | Visual debugging with Omniscience inline values, dockable panes, Terminal Output scrubbers, Visual Replay frame/shader inspection, Edit Mode, and LiveDiff review. |
| **Terminal UI (TUI)** | `ct replay --ui=tui` or `codetracer-tui` | Debugging over SSH, inside `tmux`, or on headless Linux workstations with full keyboard navigation, Kitty/Sixel/Unicode graphics tiers, and screen-reader mode. |
| **Served Web UI** | `ct host` or `ct replay --ui=webui` | Opening a remote recording in a local browser tab without forwarding X11 or copying large trace directories. |
| **Headless CLI & MCP** | `session-manager trace origin`, `session-manager trace exec`, `session-manager trace mcp` | Automated CI triage, scripted trace queries, and giving AI coding agents structured access to execution history without opening a window. |

You can set a default interface per shell via `CODETRACER_UI` (`electron`, `gui`, `gpui`, `tui`, `webui`) or pass `--ui=<value>` on any `ct replay` or `ct run` invocation.

## Next steps

- New to time-travel debugging? Read [What is CodeTracer?](/get_started/what_is_codetracer).
- Ready to install? Continue to [Installation](/get_started/installation).
- Looking for your programming language? Jump to [Languages](/languages).
