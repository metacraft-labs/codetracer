---
title: Variables & Memory Inspection
description: Inspect local variables, per-variable value histories, Scratchpad snapshots, container types, and native memory views in CodeTracer.
order: 5
kind: how-to
persona: P2
---
# Variables & Memory Inspection

Examine every variable in scope at the current tick, compare values across time in the Scratchpad, and inspect native pointers, structs, and memory views.

## Variable State pane

The **Variable State** pane lists every local variable and parameter visible in the current stack frame at the active tick. As you step forward or backward, jump across the Call Trace, or scrub a loop iteration, the pane updates immediately.

Common actions directly from the Variable State pane:

- **Expand structured values:** Drill into structs, classes, arrays, slices, maps, and standard containers (`std::vector`, `Vec<T>`, `HashMap`, Python dicts/lists).
- **Toggle hexadecimal vs. decimal (`x`):** Switch integer formatting between base 10 and base 16 while focused in the Variables pane.
- **Inspect Value Origin (`Ctrl+Shift+O`):** Expand the backward provenance chain right under the selected variable row (or jump to its origin in the editor).
- **View variable history:** Open the chronological list of writes to a variable within the current call and click any historical write to jump straight to that tick.

## Scratchpad pane

Use the **Scratchpad** to pin a variable or object snapshot at one tick, then navigate to another point in the recording (such as before and after a mutation or across two calls) to compare large structures side by side without losing your earlier reference.

## Native memory, disassembly, and custom type views

For native recordings (C, C++, Rust, Go, Nim):

- **Memory dump (`m` in Variables pane):** Inspect raw memory bytes referenced by a pointer or variable.
- **Low-level code and disassembly:** Toggle the low-level view (`Alt+1`), generated C source for compiled-to-C targets such as Nim (`Ctrl+K G C`), or machine-code disassembly (`Ctrl+K G D`).
- **NatVis custom visualisers:** Where supported by the platform backend (Windows MSVC+PDB for C, C++, and Rust; Linux for Pascal), NatVis rules render custom container types ergonomically inside the Variable State pane.

## Next steps

- Learn how variable data watchpoints work across materialised recordings in the [Watchpoints Reference](/reference/watchpoints).
- Follow assignments across function boundaries in [Value Origin Tracking](/core_debugging/value_origin_tracking).
