---
title: C & C++
description: Record and time-travel debug C and C++ executables built with gcc, clang, CMake, or MSVC on Linux and Windows.
order: 5
kind: tutorial
persona: P1
---
# C & C++

Record native C and C++ applications built with `gcc`, `clang`, CMake, or MSVC, inspect pointers, structs, and STL containers, and reverse-debug crashes or graphics frames.

## Platform scope

- **Linux (`x86_64`):** Native recording (`rr` and MCR), Omniscience/Flow, typed variable extraction, memory views, and Visual Replay (`--use-interpose`).
- **Windows (`x86_64`):** Native recording defaults to MCR (`--backend mcr`); opt-in Windows TTD (`--backend ttd`) supports MSVC + `.pdb` symbols and NatVis container visualisers (requires an elevated Administrator shell to record; MinGW/GNU non-PDB binaries are not supported for TTD symbol extraction).
- **macOS:** Replay portable `.ct` traces locally on macOS (or over SSH with `ct replay --ui=tui`). Native Apple Silicon recording is gated on nightly/dev.
- **Programs with several threads:** support is in progress. A replay may stop early, and CodeTracer can't yet tell you when a value is uncertain.

## 1. Compile with debug symbols

Compile with `-g` and minimal optimisation (`-O0` or `-Og`) so locals are not optimised away:

```sh
# C
gcc -g -O0 main.c -o ./app

# C++
g++ -g -Og -std=c++20 main.cpp -o ./app

# CMake
cmake -B build -DCMAKE_BUILD_TYPE=Debug
cmake --build build
```

## 2. Record the program

```sh
ct record -o ./cpp-trace -- ./app --input data.json
```

For portable traces you can share across machines or replay after rebuilding:

```sh
ct record --portable -o ./cpp-repro -- ./app
```

For OpenGL or Vulkan applications, add `--use-interpose` to capture rendered frames, pixel history, and shader invocations:

```sh
ct record --use-interpose -o ./gfx-repro -- ./app
```

## 3. Replay and debug

```sh
ct replay --trace-folder=./cpp-trace
```

- Jump to a segfault or assertion failure, inspect the failing frame's locals and inline Flow values, and step backward (`Shift+F10` / `Shift+F11`) or follow **Value Origin** (`Ctrl+Shift+O`) to locate the assignment or call that corrupted state. For watchpoint limitations on native and compound expressions, see the [Watchpoints Reference](/reference/watchpoints).
- Inspect raw memory (`m` in the Variables pane) or toggle disassembly (`Ctrl+K G D`).
- Configure build tasks in `.codetracer/build.yaml` (`problemMatcher: gcc` or `clang`) or connect Reprobuild HCR in [Edit Mode & Hot Code Reloading](/live_replay/hot_code_reloading).
