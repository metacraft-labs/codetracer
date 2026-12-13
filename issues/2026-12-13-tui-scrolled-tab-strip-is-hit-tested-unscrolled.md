# A scrolled TUI tab strip is hit-tested as if it had not scrolled

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-13 |
| Kind        | DEFECT, Medium (a click on a tab of a scrolled strip activates another tab; drops and drag carets on that strip land by the same wrong columns) |
| Observed in | codetracer `agents` @ `5d83489f2` (since `310a88492`), and with the `tabStripFirst` fix on top. Reproduced through `TuiRuntime.handleToken` with SGR mouse reports at 80x24 |
| Area        | `src/frontend/tui/app/views/shell.nim` (`paintTabRow`'s overflow path) against `src/frontend/tui/app/layout/binding.nim` (`tabAtCell`, `stackTabAt`, `pointerAt`'s strip half, the drop caret through `tabSlotCaret`) |

## Expected

`app/layout/tab_strip.nim`'s header: the painter and the hit-test read ONE
span table, so "which tab is at column 34" has one answer by construction.
A click on a painted tab activates the tab painted there (codetracer#839:
"Users should have a clear way to browse all tabs without having to select
them blindly").

## Observed

`310a88492` (codetracer#839) scrolls an overflowing strip in the painter
only: `paintTabRow` lays out the labels with `tabStripFirst` and
`tabSpansFrom`. The binding still resolves a strip column with the
unscrolled table (`tabSpanAt(region.tabs, region.activeTab, col -
region.area.col)` in `tabAtCell` and `stackTabAt`, and `tabSpans` in
`pointerAt` and the caret). Once a strip starts past its first tab, each
painted column is read as the column of the unscrolled strip.

At 80x24 the shared default's Event Log | Terminal Output stack is a 19-cell
strip (columns 61-79):

1. A click on Terminal Output's label (column 75) activates it. The strip
   scrolls to `‹ Terminal Output  `.
2. A click on the painted `T` of Terminal Output (column 63) activates
   Event Log, which is hidden. In the unscrolled table, columns 61-71 are
   Event Log's.

The probe was a throwaway runtime case that sends the two SGR clicks
through `handleToken` and reads the stack's active tab after each.

The PLAT-6 binding suite's column walk (`test_layout_binding.nim`, "the
painted tab strip and the hit-test agree, column by column") would report
this, but none of its geometries paints a strip that scrolls past its first
tab. Its comment says so.

## Not done here

The branch that updated the five suites for `310a88492` fixed only
`tabStripFirst`, which could start the strip past its active tab. The
hit-test half is a design choice for the strip's owner: the binding needs
the strip's painted width (it has the region and the divider rule) to
derive the same window the painter draws, and the `‹`/`›` cells need a
meaning of their own (a step, or the hidden neighbour's tab).
