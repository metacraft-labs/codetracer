## viewmodel/benchmarks/layout_core_bench.nim — **the docking core's own cost,
## measured apart from any renderer**, for the layout-renderer performance
## comparison (codetracer-pm PLAT-104, "library cost").
##
## Build and run (the desktop runs the core as JavaScript, so the JS build is
## the one that matters; the C build is for comparison):
##
##   nim js -d:nodejs -d:release --path:src/frontend/viewmodel \
##     -o:/tmp/layout_core_bench.js src/frontend/viewmodel/benchmarks/layout_core_bench.nim
##   node /tmp/layout_core_bench.js [repetitions] > core-bench.json
##
## Each scenario runs on the shared default layout (`sharedDefaultLayout`,
## folded to the desktop's depth), the same tree the desktop's default is
## generated from:
##
##   * `commands`: 100 layout commands dispatched through `LayoutHistory`
##     (tab activations and weight changes over the placed panes), then 100
##     undos — C1's command load without a renderer.
##   * `hover`: a tab drag begun and moved over 300 pointer positions
##     (`layout_interaction.hoverAt`, every node path crossed with every zone)
##     — D1's per-move decision without a renderer.
##   * `frame`: the native renderer's projection (`dock_dom_frame.dockFrame`)
##     at 40 window sizes — W1's per-step projection without the DOM.
##
## Output: one JSON object, `{"scenario": [ms per repetition, ...], ...}`, so
## the comparison script can treat these samples like the browser's.

import std/[json, monotimes, options, os, strutils, times]

import ct_docking_layout/[layout_model, layout_interaction]
import ../../headless_app/codetracer_panes
import ../../view_vocabulary/dock_dom_frame

proc ms(d: Duration): float = d.inNanoseconds.float / 1_000_000.0

proc nodePaths(n: LayoutNode; path: string; into: var seq[string]) =
  into.add path
  for i, c in n.children:
    nodePaths(c, (if path.len == 0: $i else: path & "/" & $i), into)

proc benchCommands(base: Layout): float =
  var h = newLayoutHistory(base)
  let panes = allPanes(base.tree)
  let t0 = getMonoTime()
  var applied = 0
  var i = 0
  while applied < 100:
    let p = panes[i mod panes.len]
    let cmd =
      if i mod 2 == 0: cmdActivateTab(p)
      else: cmdSetWeight(p, float(10 + (i mod 7) * 5))
    discard h.dispatch(cmd)
    inc applied
    inc i
  var undone = 0
  while undone < 100 and h.undo():
    inc undone
  ms(getMonoTime() - t0)

proc benchHover(base: Layout): float =
  let panes = allPanes(base.tree)
  var paths: seq[string] = @[]
  nodePaths(base.tree, "", paths)
  let t0 = getMonoTime()
  let started = beginDragTab(base, panes[^1])
  if started.isSome:
    var it = started.get
    var k = 0
    while k < 300:
      let zone = DropZone(k mod (ord(dzBottomEdge) + 1))
      it = it.hoverAt(base, LayoutPointer(path: paths[k mod paths.len], zone: zone))
      inc k
  ms(getMonoTime() - t0)

proc boxes(e: DockElem): int =
  result = 1
  for c in e.children: result += boxes(c)

proc benchFrame(base: Layout): float =
  let t0 = getMonoTime()
  var drawn = 0
  for step in 0 ..< 40:
    drawn += boxes(dockFrame(base.tree, 2560 - step * 32, 1440 - step * 18))
  doAssert drawn > 0
  ms(getMonoTime() - t0)

when isMainModule:
  let reps = if paramCount() >= 1: parseInt(paramStr(1)) else: 30
  let base = initLayout(foldLayout(sharedDefaultLayout(), 1000))
  var commands, hover, frame: seq[float]
  # One warm-up pass of each, discarded: the first run pays for allocation
  # and (on JS) the JIT, which is not what a running window pays.
  discard benchCommands(base)
  discard benchHover(base)
  discard benchFrame(base)
  for r in 0 ..< reps:
    commands.add benchCommands(base)
    hover.add benchHover(base)
    frame.add benchFrame(base)
  echo $(%*{"commands": commands, "hover": hover, "frame": frame,
            "panes": allPanes(base.tree).len,
            "backend": (when defined(js): "js" else: "c")})
