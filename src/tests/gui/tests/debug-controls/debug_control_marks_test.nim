## debug_control_marks_test.nim
##
## Headless checks on both debugger control mark sets in
## `views/debug_control_marks`:
##   1. `ProductionControlMarks` (`ControlMarks` default across desktop, web,
##      GPUI, and terminal graphics, matching `noirstudio.dev` / `1b898556`).
##   2. `ExperimentalTransportControlMarks` (directional dot-and-arrow grammar
##      with `1.1` stroke weight in the `1.0..1.2` range, scoped exclusively to
##      StoryBook and the CodeTracer IsoNim Editor review group).

import std/[unittest, strutils, sets, tables, math]
import views/debug_control_marks

const ExpectedActions = [
  "history-back", "history-forward",
  "reverse-next", "next",
  "reverse-step-in", "step-in",
  "reverse-step-out", "step-out",
  "reverse-continue", "continue",
  "run-to-entry", "reset-operation",
]

type Pt = tuple[x, y: float]

proc points(d: string): seq[Pt] =
  ## Every point a path visits, control points included.
  var
    pts: seq[Pt]
    cmd = ' '
    cur: Pt = (0.0, 0.0)
    nums: seq[float]
    i = 0

  template flush() =
    case cmd
    of 'M', 'L', 'C', 'S', 'Q', 'T':
      var k = 0
      while k + 1 < nums.len:
        cur = (nums[k], nums[k + 1])
        pts.add cur
        k += 2
    of 'H':
      for v in nums:
        cur = (v, cur.y)
        pts.add cur
    of 'V':
      for v in nums:
        cur = (cur.x, v)
        pts.add cur
    of 'A':
      var k = 0
      while k + 6 < nums.len:
        cur = (nums[k + 5], nums[k + 6])
        pts.add cur
        k += 7
    else: discard
    nums.setLen 0

  while i < d.len:
    let c = d[i]
    if c.isAlphaAscii:
      flush()
      cmd = c
      inc i
    elif c in {' ', ','}:
      inc i
    else:
      var j = i
      if d[j] in {'-', '+'}: inc j
      while j < d.len and (d[j].isDigit or d[j] == '.'):
        inc j
      if j < d.len and d[j] in {'e', 'E'}:
        inc j
        if j < d.len and d[j] in {'-', '+'}: inc j
        while j < d.len and d[j].isDigit: inc j
      nums.add parseFloat(d[i ..< j])
      i = j
  flush()
  pts

proc withoutCollinear(ps: seq[Pt]): seq[Pt] =
  ## Drop points that lie on the straight line between their neighbours.
  for i, p in ps:
    if i == 0 or i == ps.high:
      result.add p
      continue
    let
      a = ps[i - 1]
      b = ps[i + 1]
      base = hypot(b.x - a.x, b.y - a.y)
      cross = (p.x - a.x) * (b.y - a.y) - (p.y - a.y) * (b.x - a.x)
    if base < 1e-9 or abs(cross) / base > 0.01:
      result.add p

proc mirrored(ps: seq[Pt]; centre: float): seq[Pt] =
  ## Reflected about the vertical line x = `centre`.
  for p in ps:
    result.add (2.0 * centre - p.x, p.y)

proc rotated180(ps: seq[Pt]; cx, cy: float): seq[Pt] =
  ## Rotated 180 degrees about `(cx, cy)`.
  for p in ps:
    result.add (2.0 * cx - p.x, 2.0 * cy - p.y)

proc sameShape(a, b: seq[Pt]): bool =
  ## The two point lists describe the same outline as multisets.
  if a.len != b.len: return false
  var remaining = b
  for p in a:
    var hit = -1
    for i, q in remaining:
      if abs(p.x - q.x) < 1e-3 and abs(p.y - q.y) < 1e-3:
        hit = i
        break
    if hit < 0: return false
    remaining.delete hit
  true

proc checkTableStructure(marks: openArray[ControlMark]) =
  check marks.len == ControlMarkCount
  var seen = initHashSet[string]()
  var ids = initHashSet[string]()
  var byShape = initTable[string, string]()
  for m in marks:
    seen.incl m.action
    check m.buttonId.len > 0
    check m.buttonId notin ids
    ids.incl m.buttonId
    check m.buttonId == m.action & "-image"
    check m.shapes.len > 0
    check m.viewBox.len > 0
    var key = ""
    for s in m.shapes:
      check s.d.len > 0
      check s.d[0] == 'M'
      if s.stroked:
        check s.strokeWidth.len > 0
      key.add s.d & "|" & $s.stroked & "|"
    check not byShape.hasKey(key)
    byShape[key] = m.action
    let markup = m.svgMarkup()
    check "currentColor" in markup
    check '#' notin markup
    check "rgb" notin markup
  for a in ExpectedActions:
    check a in seen
  check seen.len == ExpectedActions.len

suite "Production debugger control marks — ControlMarks (noirstudio.dev)":

  test "ControlMarks defaults to ProductionControlMarks and carries every command":
    check ControlMarks == ProductionControlMarks
    checkTableStructure(ControlMarks)

  test "the count is stated independently, so a dropped mark is visible":
    let short = ControlMarks[0 ..< ControlMarks.len - 1]
    check short.len != ControlMarkCount
    check short.len == ControlMarkCount - 1
    let long = ControlMarks & @[ControlMarks[0]]
    check long.len != ControlMarkCount

  test "production marks preserve their canonical viewBoxes and 1px stroke weight":
    for a in ["step-in", "reverse-step-in", "step-out", "reverse-step-out"]:
      check markFor(a).viewBox == "0 0 15 17"
    check markFor("reset-operation").viewBox == "0 0 16 17"
    for a in ["history-back", "history-forward", "next", "reverse-next",
              "continue", "reverse-continue", "run-to-entry"]:
      check markFor(a).viewBox == "0 0 16 16"
    for m in ProductionControlMarks:
      for s in m.shapes:
        if s.stroked:
          check s.strokeWidth == "1"

  test "continue and next pairs are exact 180-degree rotations about (8, 8)":
    for (fwd, rev) in [("continue", "reverse-continue"),
                       ("next", "reverse-next")]:
      let
        f = markFor(fwd, ProductionControlMarks)
        r = markFor(rev, ProductionControlMarks)
      check f.shapes.len == r.shapes.len
      var symmetric = true
      for i in 0 ..< min(f.shapes.len, r.shapes.len):
        check f.shapes[i].stroked == r.shapes[i].stroked
        check f.shapes[i].highlight == r.shapes[i].highlight
        let
          ps = f.shapes[i].d.points.withoutCollinear
          rot = rotated180(ps, 8.0, 8.0)
          want = r.shapes[i].d.points.withoutCollinear
        check sameShape(rot, want)
        if not sameShape(rot, ps):
          symmetric = false
      check not symmetric

  test "production step marks are code lines, a bent arrow and ONE highlighted target line (D-69)":
    for a in ["step-in", "reverse-step-in", "step-out", "reverse-step-out"]:
      let m = markFor(a, ProductionControlMarks)
      check m.shapes.len == 4
      var highlights = 0
      for sh in m.shapes:
        check sh.stroked
        if sh.highlight: inc highlights
      check highlights == 1
      check m.shapes[2].highlight
      let markup = m.svgMarkup()
      check markup.count("class=\"" & HighlightClass & "\"") == 1
      check "stroke-miterlimit=\"10\"" in markup
    for m in ProductionControlMarks:
      if m.action notin ["step-in", "reverse-step-in", "step-out",
                         "reverse-step-out", "next", "reverse-next",
                         "continue", "reverse-continue"]:
        for sh in m.shapes:
          check not sh.highlight
    let entry = markFor("run-to-entry", ProductionControlMarks)
    check entry.shapes.len == 6
    for i in 0 .. 4:
      check entry.shapes[i].stroked
    check not entry.shapes[5].stroked

  test "next highlights its line and continue its dot, where each stops (D-69)":
    # Next lands on the line; continue runs to the dot (a breakpoint). Each
    # has exactly ONE highlight, the first shape, and its reverse matches.
    for (action, wantStroked) in [("next", true), ("reverse-next", true),
                                  ("continue", false),
                                  ("reverse-continue", false)]:
      let m = markFor(action, ProductionControlMarks)
      var highlights = 0
      for sh in m.shapes:
        if sh.highlight: inc highlights
      check highlights == 1
      check m.shapes[0].highlight
      check m.shapes[0].stroked == wantStroked
      let
        markup = m.svgMarkup()
        head = "class=\"" & HighlightClass & "\" d=\"" & m.shapes[0].d & "\" "
      check markup.count("class=\"" & HighlightClass & "\"") == 1
      if wantStroked:
        check (head & "fill=\"none\"") in markup
      else:
        check (head & "fill=\"currentColor\"") in markup

  test "the target line says forward/back by its height and in/out by its side":
    # Forward steps land LOWER on the page (code runs down), reverse steps
    # higher; in-steps land on the indented line (right), out-steps on the
    # outer line (left). The 15 x 17 grid's middles are x 7.5, y 8.5.
    for (action, forward, inward) in [("step-in", true, true),
                                      ("reverse-step-in", false, true),
                                      ("step-out", true, false),
                                      ("reverse-step-out", false, false)]:
      let m = markFor(action, ProductionControlMarks)
      var target: seq[Pt]
      for sh in m.shapes:
        if sh.highlight: target = sh.d.points
      check target.len >= 2
      var minX = 99.0
      var maxX = -99.0
      for p in target:
        check (p.y > 8.5) == forward
        minX = min(minX, p.x)
        maxX = max(maxX, p.x)
      if inward: check minX >= 7.0
      else: check maxX <= 8.0

  test "markFor answers nothing for a command the strip does not have":
    check markFor("no-such-command").buttonId.len == 0
    check markFor("run-tests").buttonId.len == 0

suite "Experimental transport control marks — StoryBook & IsoNim Editor":

  test "ExperimentalTransportControlMarks carries every command and distinct glyphs":
    check ExperimentalTransportControlMarks != ProductionControlMarks
    checkTableStructure(ExperimentalTransportControlMarks)

  test "experimental strokes match the production strip's 1.0..1.2 line-weight range":
    let w = parseFloat(ExperimentalStrokeWidth)
    check w >= 1.0 and w <= 1.2
    for m in ExperimentalTransportControlMarks:
      for s in m.shapes:
        if s.stroked:
          let sw = parseFloat(s.strokeWidth)
          check sw >= 1.0 and sw <= 1.2

  test "every experimental reverse mark is its forward mark mirrored about x = 8":
    for (fwd, rev) in [("next", "reverse-next"), ("step-in", "reverse-step-in"),
                       ("step-out", "reverse-step-out"),
                       ("continue", "reverse-continue")]:
      let
        f = markFor(fwd, ExperimentalTransportControlMarks)
        r = markFor(rev, ExperimentalTransportControlMarks)
      check f.buttonId.len > 0
      check r.buttonId.len > 0
      check f.viewBox == "0 0 16 16"
      check r.viewBox == f.viewBox
      check f.shapes.len == r.shapes.len
      for i in 0 ..< min(f.shapes.len, r.shapes.len):
        check f.shapes[i].stroked == r.shapes[i].stroked
        let
          got = mirrored(f.shapes[i].d.points.withoutCollinear, 8.0)
          want = r.shapes[i].d.points.withoutCollinear
        check sameShape(got, want)

  test "an experimental pair is not symmetric itself, so the mirror tells it apart":
    for fwd in ["next", "step-in", "step-out", "continue"]:
      let f = markFor(fwd, ExperimentalTransportControlMarks)
      var allSame = true
      for sh in f.shapes:
        let ps = sh.d.points.withoutCollinear
        if not sameShape(mirrored(ps, 8.0), ps): allSame = false
      check not allSame

  test "experimental step marks say in or out by where the arrow points":
    proc tipAndDot(action: string): (Pt, Pt, Pt) =
      let m = markFor(action, ExperimentalTransportControlMarks)
      let head = m.shapes[1].d.points
      let dot = m.shapes[2].d.points
      var lo, hi = dot[0]
      for p in dot:
        lo = (min(lo.x, p.x), min(lo.y, p.y))
        hi = (max(hi.x, p.x), max(hi.y, p.y))
      (head[1], head[0], ((lo.x + hi.x) / 2, (lo.y + hi.y) / 2))
    for a in ["step-in", "reverse-step-in"]:
      let (tip, wing, dot) = tipAndDot(a)
      check tip.y > wing.y
      check abs(tip.x - dot.x) < 1e-6
      check tip.y < dot.y
    for a in ["step-out", "reverse-step-out"]:
      let (tip, wing, dot) = tipAndDot(a)
      check tip.y < wing.y
      check tip.y < dot.y - 6.0
    for a in ["next", "reverse-next", "step-in", "reverse-step-in",
              "step-out", "reverse-step-out"]:
      let m = markFor(a, ExperimentalTransportControlMarks)
      check m.shapes.len == 3
      check m.shapes[0].stroked and m.shapes[1].stroked
      check not m.shapes[2].stroked

  test "experimental forward marks point right, reverse marks left":
    proc tipX(action: string): float =
      let m = markFor(action, ExperimentalTransportControlMarks)
      case action
      of "next", "reverse-next": m.shapes[1].d.points[1].x
      of "continue", "reverse-continue": m.shapes[1].d.points[1].x
      else: m.shapes[0].d.points[1].x
    proc baseX(action: string): float =
      let m = markFor(action, ExperimentalTransportControlMarks)
      m.shapes[0].d.points[0].x
    for a in ["next", "step-in", "step-out", "continue"]:
      check tipX(a) > baseX(a)
      check tipX("reverse-" & a) < baseX("reverse-" & a)

  test "experimental run-to-entry is skip-to-start: two triangles pointing at a bar":
    let m = markFor("run-to-entry", ExperimentalTransportControlMarks)
    check m.buttonId == "run-to-entry-image"
    check m.shapes.len == 3
    check m.shapes[0].stroked
    let bar = m.shapes[0].d.points
    check bar.len == 2
    check abs(bar[0].x - bar[1].x) < 1e-6
    for i in 1 .. 2:
      let tri = m.shapes[i]
      check not tri.stroked
      let tp = tri.d.points
      check tp.len == 3
      check tp[1].x < tp[0].x and tp[1].x < tp[2].x
      check tp[1].x > bar[0].x
    check markFor("reverse-continue", ExperimentalTransportControlMarks).shapes.len == 2
