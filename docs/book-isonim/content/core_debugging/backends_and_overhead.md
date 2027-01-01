---
title: Recording Backends & Overhead
description: Compare CodeTracer's user-space recording backends (rr, Windows TTD, MCR, and runtime recorders), trace portability, and overhead trade-offs.
order: 11
kind: explanation
persona: P1
---
# Recording Backends, Portability & Overhead

Understand how CodeTracer records different languages, what affects recording overhead and trace size, and how to balance fidelity with portability.

## User-space recording backends

All CodeTracer recorders run in user space with no custom kernel module or kernel extension:

| Backend | Primary languages | How it works | Key trade-offs |
| --- | --- | --- | --- |
| **Multi-Core Recorder (MCR)** *(default native backend)* | Native apps, graphics (`--use-interpose`), live HCR | Default native backend on every host (`--backend mcr`). Produces `.ct` (CTFS) containers supporting live streaming, visual graphics interposition, and Hot Code Reloading. | Supports `--use-interpose` for Visual Replay and `--portable` self-contained exports. Programs with several threads: support is in progress. A replay may stop early, and CodeTracer can't yet tell you when a value is uncertain. |
| **Native offline (`rr` on Linux)** *(opt-in via `--backend rr`)* | C, C++, Rust, Go, Nim | Records non-deterministic inputs and hardware performance counters, then replays deterministically. | Low recording overhead for single-process native workloads; requires Linux `x86_64` with hardware PMU counters (`perf_event_paranoid <= 1`). |
| **Windows TTD** *(opt-in via `--backend ttd`)* | C, C++, Rust, Nim (MSVC+PDB) | Uses Windows Time Travel Debugging to capture native execution. | Requires an elevated Administrator shell to record and MSVC `.pdb` symbols for symbol/NatVis inspection. |
| **Runtime / VM recorders** | Python, Ruby, JavaScript/TypeScript, PHP, Elixir, WASM, Smart Contracts & ZK | Instruments the language runtime, bytecode VM, or AST to write a `.ct` recording (or legacy `trace.bin` folder). | Works inside standard containers and cloud VMs without hardware PMU counters; overhead scales with executed line/call volume. |

## What drives recording overhead and trace size

- **Execution volume:** Tight inner loops or long-running test suites generate proportionally more events in runtime recorders. Narrow recording scope to the failing test (`python -m codetracer_python_recorder --pytest tests/test_x.py -k failing_case`) or use trace filters (`--trace-filter` / `--activation-path` in the Python recorder).
- **Portability (`--portable`):** Passing `--portable` embeds mapped executables, shared libraries, and debug symbols into the `.ct` container so it replays on other machines or after rebuilds. This increases archive size in exchange for zero host-dependency drift.
- **Graphics capture (`--use-interpose`):** Capturing OpenGL/Vulkan API streams adds frame/resource data alongside native execution; use `LIBGL_ALWAYS_SOFTWARE=1` for deterministic CI captures.
- **Sanitisers and custom allocators:** AddressSanitizer (ASan), ThreadSanitizer (TSan), and MemorySanitizer (MSan) can conflict with low-level ptrace/PMU recorders; record standard debug builds (`-g -O0` / `-Og`) when capturing native traces.

## Local-only operation and privacy

Recordings stay on your local disk unless you run `ct upload` or configure a remote CI or LiveDiff service. You can inspect or delete local trace folders at any time.

A recording holds your program's data. It can also hold environment variables, tokens and passwords included. CodeTracer has no command that takes them out afterwards, so [start the recording without them](/core_debugging/recording_programs#what-a-recording-can-hold). Keep real credentials out of test data that you record, and give a recording only to people who may see what is in it.
