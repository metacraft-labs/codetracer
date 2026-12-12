---
title: WebAssembly (WASM)
description: Record and replay WebAssembly (.wasm) modules cross-platform on Linux, macOS, and Windows with CodeTracer.
kind: tutorial
persona: P1
order: 11
---
# WebAssembly (WASM)

Record and replay `.wasm` modules cross-platform on Linux, macOS, and Windows using CodeTracer's WebAssembly recorder backed by [wazero](https://wazero.io/).

## Platform scope

- **Linux, macOS, and Windows:** Full cross-platform recording and replay.

## 1. Compile a module to WebAssembly with debug symbols

Compile a Rust, C, or AssemblyScript program targeting WASI with debug info enabled. For example, with Rust:

```sh
rustup target add wasm32-wasip1
cargo build --target wasm32-wasip1
```

## 2. Record the `.wasm` module

Pass the compiled `.wasm` file to `ct record`:

```sh
ct record -o ./wasm-trace ./target/wasm32-wasip1/debug/my_app.wasm
```

## 3. Replay in Desktop GUI or Terminal UI

Open the trace to inspect source lines, Omniscience inline values, Call Trace, and local variables:

```sh
ct replay --trace-folder=./wasm-trace
# Or in the Terminal UI:
ct replay --ui=tui --trace-folder=./wasm-trace
```

To record and open the Desktop GUI in one command, run `ct run ./target/wasm32-wasip1/debug/my_app.wasm`.
