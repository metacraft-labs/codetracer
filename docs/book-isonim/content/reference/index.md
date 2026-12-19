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

- **[Interactive `ct` CLI Reference](/reference/cli)** — Filterable command tree, interactive synopsis builder, flags, environment variables, and exit codes extracted from `ct`.
- **[ct CLI Guide & Recipes](/reference/ct_cli)** — Detailed usage workflows, `ct test` certificate rules, and `session-manager` subcommands.
- **[Recorder CLI Reference](/reference/recorders)** — Command flags for standalone language recorders (`python`, `ruby`, `javascript`, EVM, Cairo, Move, Solana, Circom, Sway, Aiken, Cadence, Leo, Miden, PolkaVM, Tolk).

## Protocols and APIs

- **[Interactive MCP & JSON-RPC Reference](/reference/mcp)** — Machine-extracted JSON schemas, wire payloads, resource templates, and error catalog for all 15 tools in `session-manager trace mcp`.
- **[Interactive LiveDiff REST API Reference](/reference/api)** — OpenAPI 3.1 endpoint explorer, request/response schemas, authentication, and multi-language examples for `https://api.codetracer.com/v1`.
- **[Python SDK Symbol Reference](/reference/sdk)** — Exported classes, methods, type annotations, and docstrings for the `codetracer` Trace Query SDK.
- **[JSON-RPC & MCP Guide](/reference/mcp_tools)** — Overview of `session-manager trace mcp` and CodeTracer DAP `ct/*` extensions.
- **[LiveDiff REST API Overview](/reference/livediff_api)** — Wire conventions, MessagePack caching, and local vs. cloud deployment notes.
- **[Trace Format & SDKs](/reference/trace_format)** — CTFS `.ct` containers, materialised traces, portable bundles, Python `exec_script` `trace` SDK, and bundler plugins.

## Configuration, debugging primitives, and terminology

- **[Configuration & Environment Variables](/reference/configuration)** — `.codetracer/build.yaml`, `.codetracer/test.toml`, `renames.toml`, `tui-preferences`, and supported end-user environment variables.
- **[Keyboard Shortcuts](/reference/keyboard_shortcuts)** — Default CUA keymap (editor, stepping, single-letter Debug bindings, panes, build tasks) and keymap families.
- **[Origin Kinds Reference](/reference/origin_kinds)** — Classification hops and terminators returned by Value Origin Tracking.
- **[Watchpoints Reference](/reference/watchpoints)** — Variable data-watchpoint rules, error codes, and backend coverage.
- **[Writing Plugins](/reference/writing_plugins)** — External plugin host contract and lifecycle.
- **[Glossary](/reference/glossary)** — Canonical CodeTracer terms and retired aliases.
