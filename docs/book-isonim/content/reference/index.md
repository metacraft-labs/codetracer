---
title: Reference Index
description: Complete technical reference for the ct CLI, language recorders, JSON-RPC and MCP API, LiveDiff REST API, trace format and SDKs, configuration files, keyboard shortcuts, and Glossary.
order: 1
kind: reference
persona: P2
---
# Reference

Exhaustive lookup tables for CodeTracer's command-line tools, wire protocols, file formats, configuration schemas, keyboard shortcuts, and terminology.

## Command-line tools

- **[ct CLI Reference](/reference/ct_cli)** — Every `ct` subcommand, flag, exit code, and `ct test` certificate rule.
- **[Recorder CLI Reference](/reference/recorders)** — Command flags for standalone language recorders (`python`, `ruby`, `javascript`, EVM, Cairo, Move, Solana, Circom, Sway, Aiken, Cadence, Leo, Miden, PolkaVM, Tolk).

## Protocols and APIs

- **[JSON-RPC & MCP API Reference](/reference/mcp_tools)** — All 15 tools served by `session-manager trace mcp` over JSON-RPC 2.0 stdio, plus CodeTracer DAP `ct/*` extensions.
- **[LiveDiff REST API Reference](/reference/livediff_api)** — Preview HTTP + MessagePack API (`https://api.codetracer.com/v1`) designed for the upcoming CodeTracer Browser Extension and hosted CI pipelines.
- **[Trace Format & SDKs](/reference/trace_format)** — CTFS `.ct` containers, materialised traces, portable bundles, Python `exec_script` `trace` SDK, and bundler plugins.

## Configuration, debugging primitives, and terminology

- **[Configuration & Environment Variables](/reference/configuration)** — `.codetracer/build.yaml`, `.codetracer/test.toml`, `renames.toml`, `tui-preferences`, and supported end-user environment variables.
- **[Keyboard Shortcuts](/reference/keyboard_shortcuts)** — Default CUA keymap (editor, stepping, single-letter Debug bindings, panes, build tasks) and keymap families.
- **[Origin Kinds Reference](/reference/origin_kinds)** — Classification hops and terminators returned by Value Origin Tracking.
- **[Watchpoints Reference](/reference/watchpoints)** — Variable data-watchpoint rules, error codes, and backend coverage.
- **[Writing Plugins](/reference/writing_plugins)** — External plugin host contract and lifecycle.
- **[Glossary](/reference/glossary)** — Canonical CodeTracer terms and retired aliases.
