---
title: Nim
description: Record and time-travel debug native Nim binaries, inspect generated C source, and trace Nim compile-time macros, static blocks, and constants.
order: 8
kind: tutorial
persona: P1
---
# Nim

Record native Nim executables with `--debugger:native`, toggle generated C source views, and trace Nim compile-time evaluation (macros, `static:` blocks, and `const` initialisers) directly inside CodeTracer.

## Platform scope

- **Linux (`x86_64`):** Native recording (`rr` and MCR), Omniscience/Flow, typed variable extraction, generated C view, and Reprobuild HCR.
- **Windows (`x86_64`):** Native recording defaults to MCR (`--backend mcr`); opt-in Windows TTD (`--backend ttd`) uses MSVC+PDB builds (Flow Control supported; typed Value Extraction is Linux-only today).
- **macOS:** Replay portable `.ct` traces locally on macOS (native Apple Silicon recording is gated on nightly/dev).
- **Programs with several threads:** support is in progress. A replay may stop early, and CodeTracer can't yet tell you when a value is uncertain.

## 1. Compile and record a native Nim binary

Compile with `--debugger:native` so DWARF/PDB line mappings and variable symbols are preserved:

```sh
nim c --debugger:native main.nim
ct record -o ./nim-trace -- ./main
```

Open the trace in the Desktop GUI or Terminal UI:

```sh
ct replay --trace-folder=./nim-trace
```

While stopped inside a native Nim recording, press `Ctrl+K G C` to inspect the generated C source beside your Nim code, or `Ctrl+K G D` to inspect machine-code disassembly.

## 2. Tracing Nim compile-time code (macros, `static`, `const`)

CodeTracer can also trace Nim code evaluated at compile time by the Nim VM. Place your cursor on a compile-time construct in the CodeTracer editor and invoke the corresponding shortcut (or Command Palette entry):

| Construct | CUA shortcut | What it traces |
| --- | --- | --- |
| **Macro call** | `Ctrl+K T M` | Traces the Nim macro expansion at the cursor. |
| **`static:` block** | `Ctrl+K T S` | Traces compile-time execution of the `static:` block at the cursor. |
| **`const` declaration** | `Ctrl+K T C` | Traces the compile-time expression computing the `const` value. |
| **Arbitrary compile-time eval** | `Ctrl+K T E` | Evaluates and traces a compile-time Nim expression. |

Each compile-time trace opens as a standard recording with full step-back navigation, Omniscience inline values, and Variable State inspection.

## 3. Build tasks and Hot Code Reloading

Configure Nim builds in `.codetracer/build.yaml` with `problemMatcher: nim`, or pair Nim with Reprobuild HCR for live hot-patching under MCR recording ([Edit Mode & Hot Code Reloading](/live_replay/hot_code_reloading)).
