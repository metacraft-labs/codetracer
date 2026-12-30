---
title: CodeTracer Documentation
description: Time-travel debugging, live replay, Hot Code Reloading, LiveDiff code review, and MCP trace querying for Python, JavaScript, TypeScript, Rust, C/C++, Go, Ruby, Nim, and more.
order: 1
kind: explanation
persona: P1
---
# CodeTracer Documentation

:::hero title="CodeTracer Documentation"
:::button href="/get_started/quickstart" variant="primary"
2-Minute Quickstart
:::button href="/get_started/installation" variant="secondary"
Install CodeTracer
:::

## Overview

CodeTracer is a time-travel debugger that records a program's execution into a self-contained trace container you can step through forward and backward, inspect at any line, share with teammates, or query from an AI coding agent.

Record a run once with `ct record` or `ct run`, open it in the Desktop GUI, Terminal UI (`ct replay --ui=tui`), or browser (`ct host`), and trace every bug back to the exact line and value that caused it.

![CodeTracer Desktop GUI workspace showing source code, inline runtime values, terminal output, and timeline controls](/assets/img/core/workspace-overview.png)

## Start here

:::cards
:::card title="Get Started" icon="/assets/img/icon__start.svg" href="/get_started"
Install CodeTracer on Linux, macOS, or Windows, run your first recording in two minutes, and choose Desktop GUI, Terminal UI, or headless MCP.
:::card title="Core Debugging" icon="/assets/img/icon__components.svg" href="/core_debugging"
Step backward through execution, read Omniscience inline values and per-condition highlights, inspect variables and memory, and follow Value Origin chains.
:::card title="Live Replay & HCR" icon="/assets/img/icon__components.svg" href="/live_replay"
Configure Hot Code Reloading, scrub recorded terminal screens and raw ANSI output, debug OpenGL/Vulkan frames and shaders, and trace multi-process services.
:::card title="LiveDiff & AI Agents" icon="/assets/img/icon__style.svg" href="/live_diff"
Review code diffs with recorded execution overlays in the Desktop GUI (with forge PR overlays planned for the CodeTracer Browser Extension), and query traces headlessly over MCP.
:::card title="Languages" icon="/assets/img/icon__start.svg" href="/languages"
Mainstream guides for Python, JavaScript/TypeScript, Rust, C/C++, Go, Ruby, Nim, PHP, Elixir, and WebAssembly, plus Smart Contracts & ZK.
:::card title="Reference" icon="/assets/img/icon__style.svg" href="/reference"
Complete command reference for `ct`, language recorders, JSON-RPC / MCP tools, LiveDiff REST API, trace format, configuration files, shortcuts, and Glossary.
:::

## Popular guides

:::cards variant="compact"
:::card title="Installation" href="/get_started/installation"
Get Started
:::card title="2-Minute Quickstart" href="/get_started/quickstart"
Get Started
:::card title="Omniscience & Flow" href="/core_debugging/omniscience_and_flow"
Core Debugging
:::card title="Hot Code Reloading" href="/live_replay/hot_code_reloading"
Live Replay
:::card title="LiveDiff Code Review" href="/live_diff"
LiveDiff
:::card title="ct CLI Reference" href="/reference/ct_cli"
Reference
:::
