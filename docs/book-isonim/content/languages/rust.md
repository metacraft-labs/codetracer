---
title: Rust
description: Record and time-travel debug Rust binaries and cargo test targets on Linux and Windows with CodeTracer.
order: 4
kind: tutorial
persona: P1
---
# Rust

Record Rust executables and `cargo test` targets with native debug symbols, then step forward and backward through execution in CodeTracer.

## Platform scope

- **Linux (`x86_64`):** Native recording (`rr` and MCR), Omniscience/Flow, typed Rust local variable extraction, and portable `.ct` replay.
- **Windows (`x86_64`):** Native recording defaults to MCR (`--backend mcr`); opt-in Windows TTD (`--backend ttd`) requires an elevated Administrator shell and MSVC+PDB builds (Flow Control and NatVis supported; typed Value Extraction is Linux-only today; GNU/MinGW non-PDB toolchains are not supported).
- **macOS:** Replay portable `.ct` traces recorded on Linux locally on macOS (or open traces over SSH with `ct replay --ui=tui`). Native Apple Silicon recording is gated on nightly/dev.
- **Programs with several threads:** support is in progress. A replay may stop early, and CodeTracer can't yet tell you when a value is uncertain.

## 1. Build with debug symbols

Default `cargo build` emits DWARF (Linux) or PDB (Windows MSVC) symbols automatically:

```sh
cargo build
```

If you need to debug a release-profile reproduction, enable debug info in `Cargo.toml`:

```toml
[profile.release]
debug = true
```

## 2. Record the executable or a failing test

Pass program arguments after `--`:

```sh
# Record a binary
ct record -o ./rust-trace -- ./target/debug/my_app --config dev.toml

# Record a single failing cargo test binary
cargo test --no-run
ct record -o ./rust-test-trace -- ./target/debug/deps/my_crate-<hash> --exact test_checkout
```

Pass `--portable` to embed the binary and shared libraries so the trace replays cleanly after subsequent rebuilds or on another machine:

```sh
ct record --portable -o ./rust-repro -- ./target/debug/my_app
```

## 3. Replay and inspect

```sh
ct replay --trace-folder=./rust-trace
# Or in the terminal:
ct replay --ui=tui --trace-folder=./rust-trace
```

Inside CodeTracer:

- Step backward (`Shift+F10` / `p`) from a `panic!` or `assert_eq!` failure to the line that constructed the faulty value.
- Read inline Flow values and [per-condition branch highlights](/core_debugging/omniscience_and_flow) across compound `&&` / `||` guards.
- Inspect `Vec<T>`, `HashMap`, slices, and enums in the [Variable State pane](/core_debugging/variables_and_memory).
- Press `Ctrl+Shift+O` (`o`) on any variable to walk its [Value Origin chain](/core_debugging/value_origin_tracking).
