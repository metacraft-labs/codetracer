## test_neighbour_differential.nim — the terminal's directional focus and the
## docking core's `neighbourOf` choose the same pane, on every case.
##
## The terminal's rule (`input/motions.areaInDirection`) was moved into the
## docking core (`layout_gestures.neighbourIndex`) so every front end answers
## `Ctrl+w h` alike. Until the terminal's copy is deleted, this differential
## holds the two to the same answers: for layouts reached from the shared
## default by every move and axis gesture, projected by the terminal's own
## projection onto a 200x70 body, every visible pane and every direction gives
## the same neighbour from both.
##
## No stand-ins: the shared default, the core's commands and the terminal's
## projection and focus rule are the shipped code.

import std/[json, options, sets, unittest]

import ct_docking_layout/[layout_model, layout_gestures]
import headless_app/codetracer_panes

import ../layout/cells
import ../layout/project
import ../input/motions

var cases = 0

proc layouts(): seq[Layout] =
  let start = initLayout(sharedDefaultLayout().tree)
  var seen = initHashSet[string]()
  result.add start
  seen.incl $saveLayout(start)
  for p in allPaneIds(start.tree):
    for d in [dirLeft, dirRight, dirUp, dirDown]:
      let m = moveCommandFor(start, p, d, DefaultDockOpenSharePercent)
      var cmds: seq[LayoutCommand] = @[]
      if m.kind == maCommand: cmds.add m.command.get
      cmds.add cmdSetAxis(p, saRow)
      cmds.add cmdSetAxis(p, saColumn)
      for c in cmds:
        let o = apply(start, c)
        if o.kind == loApplied and not seen.containsOrIncl($saveLayout(o.layout)):
          result.add o.layout

suite "the terminal's directional focus and the core's neighbour agree":

  test "every visible pane, every direction, every layout":
    let body = CellArea(col: 0, row: 0, width: 200, height: 70)
    let dirs = [(fdLeft, dirLeft), (fdRight, dirRight), (fdUp, dirUp),
                (fdDown, dirDown)]
    var disagreements = 0
    for l in layouts():
      let proj = projectLayout(l.tree, body)
      var areas: seq[CellArea] = @[]
      var rects: seq[PaneRect] = @[]
      for r in proj.regions:
        areas.add r.area
        rects.add PaneRect(id: paneId(r.pane), x: float(r.area.col),
                           y: float(r.area.row), w: float(r.area.width),
                           h: float(r.area.height))
      for i in 0 ..< areas.len:
        for (fd, d) in dirs:
          inc cases
          if areaInDirection(areas, i, fd) != neighbourIndex(rects, i, d):
            inc disagreements
            checkpoint $l & " " & $rects[i].id & " " & $d
    echo "CASES: ", cases
    check cases > 500
    check disagreements == 0
