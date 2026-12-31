---
title: Frequently Asked Questions
description: Answers to common questions about installing CodeTracer, supported languages and platforms, time-travel recording overhead, privacy, and LiveDiff.
hidden: true
kind: explanation
persona: P1
---
# Frequently Asked Questions

Common questions about installing CodeTracer, choosing a recording backend, and replaying traces across platforms.

:::faq
:::q title="What is CodeTracer?"
CodeTracer is a time-travel debugger. It records a program's execution with `ct record` or `ct run` into a trace container, then replays that recording forward and backward in the Desktop GUI, Terminal UI (`ct replay --ui=tui`), browser (`ct host`), or over MCP for AI coding agents.
:::q title="Which languages and operating systems are supported?"
Mainstream native languages (C, C++, Rust, Go, Nim), interpreted and web runtimes (Python, JavaScript/TypeScript, Ruby, PHP, Elixir, WebAssembly), and smart-contract/ZK languages are supported. Recording availability depends on the language backend and OS, while portable `.ct` trace containers replay locally on Linux, macOS, and Windows. See the Supported Languages & Platform Matrix under Get Started.
:::q title="Does CodeTracer require an account or upload my source code?"
No. Recording, local replay, Terminal UI, and local `ct review` LiveDiff datasets run entirely offline on your machine. Nothing is uploaded unless you explicitly run `ct upload` or configure a remote CI or LiveDiff service.
:::q title="How does CodeTracer compare to gdb, pdb, or rr?"
Traditional step debuggers stop a live process at breakpoints and lose past state once you step past a bug. CodeTracer records execution once so you can step backward, jump to any line or terminal write, view inline Omniscience values and branch highlights across the whole function, and trace a variable back towards its Value Origin without re-running.
:::q title="What is LiveDiff?"
LiveDiff attaches recorded execution data to a code diff so reviewers see which changed lines executed, what runtime values flowed through each loop iteration, and how many times changed functions were called. You can read LiveDiff datasets locally in the Desktop GUI today, with hosted GitHub, GitLab, and Bitbucket pull-request overlays planned via the upcoming CodeTracer Browser Extension.
:::

## Popular guides

:::cards variant="compact"
:::card title="Installation" href="/get_started/installation"
Get Started
:::card title="2-Minute Quickstart" href="/get_started/quickstart"
Get Started
:::card title="Supported Languages" href="/get_started/supported_languages"
Get Started
:::card title="Recording Backends & Overhead" href="/core_debugging/backends_and_overhead"
Core Debugging
:::card title="LiveDiff Code Review" href="/live_diff"
LiveDiff
:::card title="Glossary" href="/reference/glossary"
Reference
:::

## Still have questions?

If your question is not answered here, reach out through [Contact our support](/support) or open an issue on [GitHub](https://github.com/metacraft-labs/codetracer/issues).
