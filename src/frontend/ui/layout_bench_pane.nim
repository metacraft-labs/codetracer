## ui/layout_bench_pane.nim — **a fixed-content pane for the layout-renderer
## performance comparison** (`src/tests/gui/tests/benchmarks/layout-renderer/`).
##
## The comparison measures what the two layout renderers (GoldenLayout and
## `ui/native_dock`) cost, so the panes they arrange must cost the same on
## both and must not hide layout cost in pane cost. A bench pane is a
## `genericUiComponent` whose label starts with `benchPane-`, in a layout the
## harness plants; it draws the same small, static DOM whichever renderer
## placed it.
##
## It exists only under the harness: it is drawn only when the renderer's
## process has `CODETRACER_LAYOUT_BENCH_PANES=1` in its environment (the
## Electron renderer; a browser has none), and only for a pane so labelled. A
## user's layout never names one, and without the variable such a pane would
## mount as the pane its `content` names.

import std/strutils
import kdom except Location
import ../types

const BenchPaneLabelPrefix* = "benchPane-"
const BenchRows = 24
const BenchColumns = 4

proc benchPanesEnabled(): bool =
  var on = false
  {.emit: [on, " = (typeof process !== 'undefined' && process.env && ",
    "process.env.CODETRACER_LAYOUT_BENCH_PANES === '1');"].}
  on

proc isLayoutBenchPane*(state: GoldenItemState): bool =
  ## Whether `state` names a bench pane the harness asked for.
  not state.isNil and ($state.label).startsWith(BenchPaneLabelPrefix) and
    benchPanesEnabled()

proc mountLayoutBenchPane*(host: kdom.Element; state: GoldenItemState) =
  ## Draw the bench pane's fixed content into `host`: a table of
  ## `BenchRows` x `BenchColumns` cells of text.
  let table = kdom.document.createElement(cstring"div")
  table.setAttribute(cstring"class", cstring"layout-bench-pane")
  for r in 0 ..< BenchRows:
    let row = kdom.document.createElement(cstring"div")
    for c in 0 ..< BenchColumns:
      let cell = kdom.document.createElement(cstring"span")
      cell.textContent = cstring($state.label & " r" & $r & " c" & $c & " ")
      row.appendChild(cell)
    table.appendChild(row)
  host.appendChild(table)
