---
title: Omniscience & Flow
description: Read inline runtime values, per-condition branch highlights on compound expressions, and value-change flash animations directly in the source editor.
order: 4
kind: how-to
persona: P2
---
# Omniscience & Flow

Read an entire function's recorded behaviour directly on top of your source code without hovering over variables one line at a time.

## Inline values and Flow layout modes

When you stop inside a recorded function call, **Omniscience** overlays concrete runtime values alongside every executed line and dims lines that did not execute in the selected call.

Switch how inline values are arranged using the toolbar or keyboard shortcuts:

- **Inline mode (`Alt+Shift+I`):** Renders compact name/value chips at the end of each executed line.
- **Multiline mode (`Alt+Shift+M`):** Expands multi-value lines vertically for long structures.
- **Parallel mode (`Alt+Shift+P`):** Aligns values across iterations in columns for quick side-by-side comparison.

## Per-condition branch highlights

For `if`, `else if`, `while`, and compound boolean conditions (`&&`, `||`, `and`, `or`, as well as bitwise/circuit guards), CodeTracer highlights each evaluated sub-condition individually instead of tinting the whole line:

- **True sub-conditions** receive a subtle green highlight directly over the condition expression.
- **False sub-conditions** receive a subtle red highlight directly over the condition expression.
- **Short-circuited (skipped) sub-conditions** on the right-hand side of a short-circuiting `&&` or `||` are styled distinctly as skipped so you can tell at a glance why the right operand did not run.
- Control-flow keywords (`if`, `else`), braces, and plain `else` headers stay uncoloured so the evaluated predicate stands out cleanly.

![Per-condition branch highlighting on compound expressions with inline Flow values](/assets/img/core/flow-condition-highlights.png)

## Value-change flash on step and iteration changes

When you step through execution or scrub between loop iterations, Flow tracks each inline value slot across consecutive states:

- Chips whose value **changed** between the previous position and the new position emit a brief, subtle highlight flash (650 ms) so your eyes immediately lock onto what actually mutated.
- Chips whose value **remained unchanged** stay calm and static, eliminating visual noise in functions with many live locals.

![Inline Flow value-change highlight flash drawing attention only to values that changed on the current iteration](/assets/img/core/flow-value-change-flash.png)

## Scrubbing loops in place

When the active function contains a loop, use the inline loop iteration control above the loop (or `Ctrl+Shift+Q` / `Ctrl+Shift+A` to move up or down nested loop levels) to inspect any iteration's inline values and condition outcomes without manually stepping through earlier passes.

## Clean reloads on external edits

When a file on disk changes externally (for example after an edit or an AI agent turn), CodeTracer clears stale Flow overlays before reloading the buffer so outdated highlights never linger on shifted lines.
