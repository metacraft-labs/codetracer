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
hit-test half is a separate change: the binding needs the strip's painted
width (it has the region and the divider rule) to derive the same window the
painter draws (`tabStripFirst` and `tabSpansFrom` over the same budget), and
the `‹`/`›` cells need a meaning of their own, which is a product decision
(below).

## Proposed (awaiting the owner): what a click on `‹` or `›` does

This is a recommendation from the branch that filed the issue. It is not
decided. The strip's owner decides it.

**A mark is a step button. It activates the nearest tab hidden on its side.**

- A click on `‹` activates the tab just before the first one painted
  (`first - 1`).
- A click on `›` activates the first tab whose label is not painted whole:
  the tab the mark cuts, or else the first one after the last tab painted.
- The strip then scrolls by the rule it already has (`tabStripFirst`), so each
  click shows one more hidden tab and the active tab stays visible.
- Press and release work as they do on a tab label: the release activates,
  with the same focus rule as a click on a label. A drag that starts on a mark
  picks nothing, because a mark is not a tab.
- A drop caret over a mark stays at the gap the mark stands next to: before
  the first tab painted, or after the last.

Why this one:

- **By default the strip gives the mouse no way to a hidden tab.** Since
  `db9296dc6` the wheel over a strip is off unless `tab-strip-wheel` is on
  (Layout-Gestures §5.5 D10). Without it, a hidden tab is reached only
  through the keyboard or a menu, not through the strip.
- **It needs no new state.** The strip's scroll is derived from the active
  tab. A mark that changes the active tab keeps #839's rule ("The active tab
  should never remain outside the visible portion of the tab bar"), and every
  click reveals a tab, matching #839's "navigation arrows".

Alternatives considered:

- **Scroll the strip without changing the active tab** (a per-strip offset).
  This adds state, and it can scroll the active tab out of view, which #839
  rules out.
- **Step the active tab by one (`active ± 1`), as the wheel does.** When the
  active tab sits at one end of the strip, its neighbour is often already
  visible, so the click reveals nothing hidden.
- **Open a list of the tabs hidden on that side.** This meets #839's "browse
  all tabs without having to select them blindly" best, but it is a new
  popup and needs keyboard handling. It is worth a follow-up whichever click
  rule is chosen.
