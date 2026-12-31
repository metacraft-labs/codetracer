---
title: Supported Languages & Platform Matrix
description: Operating system, recording backend, replay portability, and LiveDiff support across mainstream and smart-contract/ZK languages.
order: 5
kind: reference
persona: P1
---
# Supported Languages & Platform Matrix

Check recording OS support, native vs. runtime backends, and LiveDiff dataset support for every language CodeTracer handles.

:::note
**Portable replay:** Once a recording is captured (locally, in Docker, or in CI) and, for native MCR/`rr` recordings, exported with `--portable`, the resulting `.ct` trace container can be opened on Linux, macOS, and Windows, not only where it was recorded. For native languages (C, C++, Rust, Go, Nim), programs with several threads: support is in progress. A replay may stop early, and CodeTracer can't yet tell you when a value is uncertain.
:::

## Mainstream languages

| Language | Linux (`x86_64`) | Windows (`x86_64`) | macOS (`arm64`) | Recording backend | Guide |
| --- | --- | --- | --- | --- | --- |
| **C / C++** | Supported | Supported (MCR default; opt-in TTD with MSVC+PDB) | Replay (native recording on nightly/dev) | Native (`mcr`, `rr`, `ttd`) | [C & C++](/languages/c_cpp) |
| **Rust** | Supported | Partial (MCR default; opt-in TTD, Flow + NatVis) | Replay (native recording on nightly/dev) | Native (`mcr`, `rr`, `ttd`) | [Rust](/languages/rust) |
| **Python** | Supported | Replay | Replay | Python recorder (`pip`) | [Python](/languages/python) |
| **JavaScript / TypeScript** | Supported (Browser & Node.js) | Supported (Browser) | Supported (Browser) | Browser instrumentation & JS recorder | [JavaScript & TypeScript](/languages/javascript) |
| **Go** | Supported | Partial | Replay | Native (`mcr`, `rr`) | [Go](/languages/go) |
| **Ruby** | Supported | Replay | Replay | Ruby recorder (`gem`) | [Ruby](/languages/ruby) |
| **Nim** | Supported | Partial (MCR default; opt-in TTD, Flow) | Replay (native recording on nightly/dev) | Native (`mcr`, `rr`, `ttd`) & compile-time | [Nim](/languages/nim) |
| **PHP** | Supported | Replay | Replay | PHP recorder | [PHP](/languages/php) |
| **Elixir** | Supported | Replay | Replay | Elixir / BEAM recorder | [Elixir](/languages/elixir) |
| **WebAssembly (WASM)** | Supported | Supported | Supported | WASM recorder | [WebAssembly](/languages/wasm) |

### macOS and remote Linux workflows

If you develop on macOS (Apple Silicon or Intel) and target Linux runtimes such as Python, Ruby, PHP, Elixir, Go, or `rr`-recorded native binaries, record inside a Linux container or over SSH and replay locally on macOS (or open the trace directly in the Terminal UI over SSH with `ct replay --ui=tui`). See [Recording Projects, Test Suites & Containers](/core_debugging/recording_programs).

## Smart Contracts & Zero-Knowledge

Dedicated recorder binaries produce standard CodeTracer traces for protocol, virtual-machine, and ZK circuit ecosystems:

| Ecosystem / Language | Recorder binary | Guide |
| --- | --- | --- |
| **Noir (Aztec)** | Built-in via `ct record` (`Nargo.toml` / `.nr`) | [Noir](/languages/smart_contracts_and_zk/noir) |
| **Solidity (EVM)** | `codetracer-evm-recorder` | [Solidity](/languages/smart_contracts_and_zk/solidity) |
| **Cairo (StarkNet)** | `codetracer-cairo-recorder` | [Cairo](/languages/smart_contracts_and_zk/cairo) |
| **Move (Sui & Aptos)** | `codetracer-move-recorder` | [Move](/languages/smart_contracts_and_zk/move) |
| **Solana (SBF)** | `codetracer-solana-recorder` | [Solana](/languages/smart_contracts_and_zk/solana) |
| **Arbitrum Stylus** | `ct arb record` / `ct arb replay` | [Stylus](/languages/smart_contracts_and_zk/stylus) |
| **Circom** | `codetracer-circom-recorder` | [Circom](/languages/smart_contracts_and_zk/circom) |
| **Sway (FuelVM)** | `codetracer-fuel-recorder` | [Sway](/languages/smart_contracts_and_zk/sway) |
| **Aiken (Cardano)** | `codetracer-cardano-recorder` | [Aiken](/languages/smart_contracts_and_zk/aiken) |
| **Cadence (Flow)** | `codetracer-flow-recorder` | [Cadence](/languages/smart_contracts_and_zk/cadence) |
| **Leo (Aleo)** | `codetracer-leo-recorder` | [Leo](/languages/smart_contracts_and_zk/leo) |
| **Miden VM** | `codetracer-miden-recorder` | [Miden](/languages/smart_contracts_and_zk/miden) |
| **PolkaVM (ink!)** | `codetracer-polkavm-recorder` | [PolkaVM](/languages/smart_contracts_and_zk/polkavm) |
| **Tolk (TON)** | `codetracer-ton-recorder` | [Tolk](/languages/smart_contracts_and_zk/tolk) |

## LiveDiff collector support

`ct review collect` inspects each recording directory automatically and chooses the matching collector:

- **Native (`rr`) collector:** Collects coverage, inline Flow overlays, and symbol metadata from native `rr` recordings (C, C++, Rust, Go, Nim). Supports `ct review inspect` summary output (`manifest.dr`).
- **Materialised (`db-backend`) collector:** Collects coverage and Flow overlays from materialised traces (Python, Ruby, JavaScript/TypeScript, PHP, Elixir, WASM, Noir, and smart-contract/ZK recorders) into a self-contained `review.json`. Open with `ct review <PATH>` (`ct review inspect` reads native `manifest.dr` datasets only — see [Current Scope & Limitations](/live_diff/not_yet_available)).

A single `ct review collect --recordings <DIR>` directory must contain either all native recordings or all materialised recordings; mixing both kinds in one directory is rejected with an explicit diagnostic.
