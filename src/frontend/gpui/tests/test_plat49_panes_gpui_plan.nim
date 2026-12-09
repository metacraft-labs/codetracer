## test_plat49_panes_gpui_plan.nim — PLAT-49 part B, the GPUI window's half:
## the user's 2026-10-01 findings 7, 8, 9, 11 and 14 as the SHIPPED
## `codetracer-gpui` draws them, read from its `--report-window-plan` — the
## window's own root builder over a detached root, `--window-ops` events
## dispatched through its own pointer and key handlers — and its geometry
## file, on the real `calc` recording with a real `replay-server`.
##
##   8. CALL TRACE — each row is its `CallRow` parts (`data-call-part`), the
##      arguments in CALLTRACE_ARGS_COLOR and the return in
##      CALLTRACE_RETURN_COLOR, the current call selected; a press on a row
##      goes there (the tick moves), on its toggle collapses it.
##   9. FOOTER — the bottom labels are in the window's footer (its status
##      bar, full width, the position on its right); hovering a label
##      previews its pane only after the delay (`wait:<ms>` lets the time
##      pass), leaving closes it after the grace; a click docks it OPEN — a
##      band the tree gives up, no overlay — and a second click closes it.
##  11. DROP ZONES — the window's pixel hit-test answers GoldenLayout's
##      quarters over a pane's body, swept against the rule restated here; a
##      tab's left half inserts before it, its right half after it.
##  14. EVENT LOG — the table's columns are the ViewModel's: tick, #, kind,
##      output.
##   7. SESSION TABS — the band's tabs: each its own box with a gap, the
##      close control at its end, the agent's indicator and progress.
##
## No mocks: the shipped binary, a real recording, a real engine; the session
## tabs' layout is the pure `gpuiTopBarLayout` over `SessionTabView` values.

import replay_prerequisite
import ../../../common/assertion_tally
import ../../tui/tests/fixtures/fixture_provider
import std/[json, options, os, osproc, sets, streams, strtabs, strutils,
            tables, tempfiles, unittest]
import ./gpui_child_env
import ../../../common/content_file_cache # the icons' stored names

import codetracer_embed
import headless_app/session_tabs
import gpui/chrome
import gpui/window_geometry
import gpui/window_top_bar
from styles/agent_harbor_palette import PieTabPx
import gpui/app/dock_projection
import gpui/app/leaves      # the call trace's row geometry and colours
import styles/generated/design_tokens

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  ExpectedAssertions = 113
    ## 140 -> 113 (2026-10-22): the collapse case asserts once over the rows
    ## drawn instead of once per row. Since the pane reports its viewport the
    ## window draws the rows it shows, not the whole trace, so a check per
    ## row tied this count to the pane's height. Measured.
    ## 139 -> 140 (2026-10-17, PLAT-49 arm TC5b): the + case also asserts
    ## the session tabs' grounds, active and not (+1). Measured.
    ## 128 -> 136 (2026-10-04): the call-trace cases find their rows by what
    ## the call is rather than by number (+5 in the first case: the row
    ## indices are asserted, and the selected row is checked to be the only
    ## one; +2 in the second: the two rows' places), and the collapse sweep
    ## visits one row more, because the recording now has one more call line
    ## (the Python recorder's `<toplevel>` root). 136 -> 137: the footer case
    ## reads the entry tick from the top bar before comparing the position.
  StateDirEnvVar = "CODETRACER_TUI_LAYOUT_DIR"
  W = 1920
  H = 1080
  ArgsColour = DesignTokenHex[dtColorsUiTextSuccessPrimary][dmDark]
  ReturnColour = DesignTokenHex[dtColorsUiTextInformationOnColor][dmDark]

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")
let calc = requireFixture(fixtureSpec("calc"))

proc windowPlan(ops: string; geometry: var JsonNode;
                pre: seq[string] = @[]; subject = ""): JsonNode =
  ## The window's root after `ops`, as the shipped binary reports it, and the
  ## geometry file the window wrote (where it drew every pane, tab and part).
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let state = createTempDir("plat49b-gpui-plan-", "")
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["LD_LIBRARY_PATH"] = gpuiLibraryPath(shimDir)
  env[StateDirEnvVar] = state
  env["XDG_STATE_HOME"] = state
  # Every other per-user location (trace index, config, caches) of the
  # spawned binary: its own, under this case's directory (common/ct_home).
  env["CODETRACER_HOME"] = state / "ct-home"
  let geomFile = state / "geometry.json"
  env["CODETRACER_GPUI_GEOMETRY_OUT"] = geomFile
  var args = pre & @["--report-window-plan", "--width=" & $W,
                     "--height=" & $H]
  if ops.len > 0:
    args.add "--window-ops=" & ops
  args.add (if subject.len > 0: subject else: calc)
  let errFile = genTempPath("plat49b-gpui-plan-", ".err")
  let p = startProcess("/bin/sh",
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)), bin] & args,
    env = env, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  let err = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)
  geometry = if fileExists(geomFile): parseFile(geomFile) else: newJNull()
  removeDir(state)
  if rc != 0:
    checkpoint("codetracer-gpui " & gpuiExitText(rc) & ": " & err)
    raise newException(IOError, "the window plan run failed (" & ops & ")")
  result = parseJson(output)
  # The marks' SVG files the plan names are left for its reader; drop them.
  proc sweep(n: JsonNode) =
    if n{"tag"}.getStr == "img":
      let src = n{"attributes"}{"src"}.getStr
      if src.len > 0 and fileExists(src):
        try: removeDir(src.parentDir)
        except OSError: discard
    for c in n{"children"}.getElems: sweep(c)
  sweep(result)

proc windowPlan(ops: string): JsonNode =
  var g: JsonNode
  windowPlan(ops, g)

proc attr(n: JsonNode; name: string): string =
  ## A missing node (a row the plan does not have) has no attributes: the
  ## check over it fails rather than the suite crashing on a nil node.
  if not n.isNil and n{"attributes"}.kind == JObject:
    n["attributes"]{name}.getStr
  else: ""

proc has(n: JsonNode; name: string): bool =
  not n.isNil and n{"attributes"}.kind == JObject and
    n["attributes"].hasKey(name)

proc style(n: JsonNode; name: string): string = n{"styles"}{name}.getStr

proc nodesWith(plan: JsonNode; attribute: string): seq[JsonNode] =
  proc walk(n: JsonNode; acc: var seq[JsonNode]) =
    if n.kind != JObject: return
    if n.has(attribute): acc.add n
    for c in n{"children"}.getElems: walk(c, acc)
  walk(plan, result)

proc textOf(n: JsonNode): string =
  if n.isNil: return ""
  if n{"kind"}.getStr == "TextNode": return n{"text"}.getStr
  for c in n{"children"}.getElems: result.add textOf(c)

proc px(n: JsonNode; style: string): int =
  let v = n{"styles"}{style}.getStr
  if v.endsWith("px"): parseInt(v[0 ..< v.len - 2]) else: -1

proc rectOf(n: JsonNode): PxRect =
  PxRect(x: n.px("left"), y: n.px("top"), w: n.px("w"), h: n.px("h"))

proc popover(plan: JsonNode; path: string): JsonNode =
  for p in plan.nodesWith("data-ct-menu-popover"):
    if p.attr("data-ct-menu-popover") == path:
      return p
  nil

proc item(plan: JsonNode; label: string): JsonNode =
  for it in plan.nodesWith("data-ct-menu-item"):
    if it.attr("data-ct-menu-item") == label:
      return it
  nil

proc centre(r: JsonNode): (int, int) =
  (r[0].getInt + r[2].getInt div 2, r[1].getInt + r[3].getInt div 2)


proc callRows(plan: JsonNode): seq[JsonNode] = plan.nodesWith("data-call-index")

proc callRow(plan: JsonNode; index: int): JsonNode =
  for r in plan.callRows:
    if r.attr("data-call-index") == $index: return r
  nil

proc callRowOf(plan: JsonNode; name, args: string): JsonNode =
  ## The call-trace row of the call named `name` called with `args` — found
  ## by WHAT the call is, not by its number, which depends on the frames the
  ## recorder wraps the program in (the Python recorder roots the trace in a
  ## `<toplevel>` call above the `<__main__>` module frame).
  for r in plan.callRows:
    var callee = ""
    for c in r{"children"}.getElems:
      if c.attr("data-call-part") == "callee": callee = c.textOf
    if callee == name and r.textOf.contains(args):
      return r
  nil

proc sessionCalls(plan: JsonNode): tuple[pages, calc: int] =
  ## How many of the drawn call rows are call_pages's calls (`step`, `leaf`)
  ## and how many calc's (`evaluate`): which recording a session tab
  ## draws, read off its rows. The pane draws the rows it shows
  ## (Viewport-Driven-Loading V2), so two sessions fill it alike and are
  ## told apart by what their rows are, not by how many.
  for r in plan.callRows:
    let t = r.textOf
    if t.startsWith("step #") or t.startsWith("leaf #"): inc result.pages
    if t.startsWith("evaluate #"): inc result.calc

proc indexOf(row: JsonNode): int =
  if row.isNil: -1 else: parseInt(row.attr("data-call-index"))

proc part(row: JsonNode; kind: string): seq[JsonNode] =
  if row.isNil: return
  for c in row{"children"}.getElems:
    if c.attr("data-call-part") == kind: result.add c

proc toggleIcon(row: JsonNode): string =
  ## The SVG the row's toggle draws (`leaves.CallIcons`: `collapse`,
  ## `expand`, `dot`, each with an `-active` twin on the selected row), by
  ## the name the window asked the content cache for (its digest removed:
  ## `content_file_cache.nameOfContentFile`) — `""` when the row has none.
  for t in row.part("toggle"):
    for img in t{"children"}.getElems:
      if img{"tag"}.getStr == "img":
        return img.attr("src").extractFilename.nameOfContentFile.
          changeFileExt("")

proc calltraceBody(geom: JsonNode): seq[int] =
  for n in geom["nodes"]:
    if n{"kind"}.getStr == "tabs" and "calltrace" in n["panes"].to(seq[string]):
      return n["body"].to(seq[int])
  @[]

proc tickOf(geom: JsonNode): int = geom{"topBar"}{"tick"}.getInt(-1)

suite "PLAT-49 part B: the GPUI window's call trace":

  test "each row is its parts, in the desktop's colours; the current call selected":
    let plan = windowPlan("")
    let rows = plan.callRows
    ck rows.len >= 10
    let r2 = plan.callRowOf("evaluate", "(expression: \"2 + 3\")")
    let ev = r2.indexOf
    ck ev > 0
    # The desktop's row: no glyph (the toggle is an SVG), `callee #i`, the
    # arguments, and `=>` with the value — spaced by padding, not by text.
    ck r2.textOf == "evaluate #" & $ev & "(expression: \"2 + 3\")→5"
    ck r2.part("argName")[0].textOf == "expression"
    ck r2.part("argValue")[0].textOf == "\"2 + 3\""
    ck r2.part("argValue")[0].style("text_color").toLowerAscii ==
       ArgsColour.toLowerAscii
    ck r2.part("returnValue")[0].textOf == "5"
    ck r2.part("returnValue")[0].style("text_color").toLowerAscii ==
       ReturnColour.toLowerAscii
    ck r2.attr("data-call-toggle") == "expanded" and
       r2.toggleIcon == "call-collapse"
    let add = plan.callRowOf("add", "(left: 2, right: 3)")
    ck add.indexOf > ev
    ck add.attr("data-call-toggle") == "leaf" and add.toggleIcon == "call-dot"
    ck add.textOf.startsWith("add #" & $add.indexOf & "(left: 2, right: 3)")
    let main = plan.callRowOf("main", "()")
    ck main.indexOf >= 0 and main.indexOf < ev
    ck main.textOf == "main #" & $main.indexOf & "()→@[5, 7, 42, 17, 2]"
    # The trace's root is the first row, and it is a frame the recorder wraps
    # the program in — not a call the program made.
    ck plan.callRow(0).textOf.startsWith("<")
    # The current call — the entry, at the module's top level, in a frame the
    # recorder wraps the program in — selected, on its ground; and only it.
    var selected: seq[JsonNode] = @[]
    for r in rows:
      if r.attr("data-call-selected") == "true": selected.add r
    ck selected.len == 1
    let sel = (if selected.len == 1: selected[0] else: plan.callRow(0))
    ck sel.indexOf < main.indexOf
    ck sel.textOf.startsWith("<")
    ck r2.attr("data-call-selected") == "false"
    ck sel.style("bg").len > 0
    ck r2.style("bg").len == 0
    # The selected row's ground is the desktop's (`.event-selected`, the
    # editor theme's selection surface, #3E3E3B), and its toggle is the
    # ACTIVE icon — the desktop's yellow one; every other row's is the plain.
    ck sel.style("bg").toLowerAscii.startsWith(
      DesignTokenHex[dtColorsEditorSurfaceSelect][dmDark].toLowerAscii)
    ck sel.toggleIcon == "call-collapse-active"
    ck r2.toggleIcon == "call-collapse"

  test "a press on a row goes there; a press on its toggle collapses it":
    var geom: JsonNode
    discard windowPlan("", geom)
    let b = geom.calltraceBody
    ck b.len == 4
    # The entry stop's tick: the program's first step, after the `<toplevel>`
    # root's entry step (the trace format's step 0).
    let entryTick = geom.tickOf
    ck entryTick >= 0
    # The rows start below the pane's inset and the search field, at the
    # desktop's row pitch (`leaves.callRowTopPx`).
    proc rowY(i: int): int =
      b[1] + paneInsetOf("calltrace").top + CallRowsTopPx + callRowTopPx(i) +
        (callRowTopPx(i + 1) - callRowTopPx(i)) div 2
    # The first `add` and its `apply_op`, found by what they are. They are the
    # trace's first descent — every row above them is an ancestor, opened —
    # so a row's place on screen and its depth are both its index.
    let opened = windowPlan("")
    let addAt = opened.callRowOf("add", "(left: 2, right: 3)").indexOf
    let opAt = opened.callRowOf("apply_op", "(symbol: \"+\", left: 2, right: 3)").indexOf
    ck opAt > 0
    ck addAt == opAt + 1
    # `add`: its name, right of its toggle (14 px) and the 8 px gap.
    let xa = b[0] + CallToggleLeftPx + addAt * CallIndentPx + 14 + 8 + 6
    var g2: JsonNode
    let jumped = windowPlan("press:" & $xa & ":" & $rowY(addAt) & ",release:" &
                            $xa & ":" & $rowY(addAt), g2)
    checkpoint("tick after the jump " & $g2.tickOf)
    ck g2.tickOf > entryTick
    ck jumped.callRow(addAt).attr("data-call-selected") == "true"
    # `apply_op`: its toggle.
    let xt = b[0] + CallToggleLeftPx + opAt * CallIndentPx + 4
    let collapsed = windowPlan("press:" & $xt & ":" & $rowY(opAt) & ",release:" &
                               $xt & ":" & $rowY(opAt))
    ck collapsed.callRow(opAt).attr("data-call-toggle") == "collapsed"
    ck collapsed.callRow(opAt).textOf.startsWith("apply_op #" & $opAt & "(")
    # Its child `add` is gone; the rows below move up — and are renumbered,
    # as the desktop's are (`#N` is the row's place in the section).
    # One check over every drawn row (the pane draws the rows it shows,
    # Viewport-Driven-Loading V2, so a check per row would tie this file's
    # count to the pane's height).
    var stillDrawn: seq[string] = @[]
    for r in collapsed.callRows:
      if r.textOf.contains("add #" & $addAt & "(left: 2, right: 3)"):
        stillDrawn.add r.textOf
    checkpoint("the collapsed child still drawn: " & $stillDrawn)
    ck stillDrawn.len == 0
    ck collapsed.callRow(addAt).textOf.startsWith("evaluate #" & $addAt &
                                                  "(expression: \"10 - 4 + 1\")")

suite "PLAT-49 part B: the GPUI window's event log columns":

  test "the table's columns are the ViewModel's: tick, #, kind, output":
    let plan = windowPlan("")
    var headers: seq[string] = @[]
    for t in plan.nodesWith("data-view-kind"):
      if t.attr("data-view-id") == "eventLog":
        for th in t{"children"}[0]{"children"}.getElems:
          headers.add th.textOf
    # The kind column's header reads "kind", as the desktop's does since
    # issue #885 (`leaves.renderEventLog`); its cells stay empty.
    ck headers == @["tick", "#", "kind", "output"]
    var rowTexts: seq[string] = @[]
    for t in plan.nodesWith("data-view-kind"):
      if t.attr("data-view-id") == "eventLog":
        rowTexts.add t.textOf
    ck rowTexts.len == 1
    ck rowTexts[0].contains("2 + 3 = 5")
    ck not rowTexts[0].contains("main.py:111")

  test "the omnibar's column command shows the location column":
    proc typed(text: string): string =
      for ch in text:
        result.add(if ch == ' ': ",key:space" else: ",key:" & $ch)
    let plan = windowPlan("key:p:control,key:colon" &
                          typed("hide column location") & ",key:enter")
    var headers: seq[string] = @[]
    for t in plan.nodesWith("data-view-kind"):
      if t.attr("data-view-id") == "eventLog":
        for th in t{"children"}[0]{"children"}.getElems:
          headers.add th.textOf
    checkpoint("headers " & $headers)
    # The kind column's header reads "kind" here too (`leaves.renderEventLog`,
    # issue #885).
    ck headers == @["tick", "#", "location", "kind", "output"]
    var rowTexts = ""
    for t in plan.nodesWith("data-view-kind"):
      if t.attr("data-view-id") == "eventLog":
        rowTexts.add t.textOf
    ck rowTexts.contains("main.py:111")

suite "PLAT-49 part B: the GPUI window's footer auto-hide panels":

  test "the labels are in the footer, the window's status bar":
    var geom: JsonNode
    let plan = windowPlan("", geom)
    let f = geom["footer"].to(seq[int])
    ck f == @[0, H - FooterPx, W, FooterPx]
    var bottom: JsonNode
    for st in geom["strips"]:
      if st["edge"].getStr == "bottom": bottom = st
    ck not bottom.isNil
    for sl in bottom["slots"]:
      let r = sl["rect"].to(seq[int])
      # Inside the bar, centred in it (the desktop's chips).
      ck r[1] >= f[1] and r[1] + r[3] <= f[1] + f[3] and
         r[1] - f[1] == f[1] + f[3] - (r[1] + r[3])
    let a = geom["area"].to(seq[int])
    ck a[1] + a[3] <= f[1]
    ck plan.nodesWith("data-ct-footer").len == 1
    # THE DESKTOP'S ORDER (review): the file info first — the language and
    # the encoding — and the labels after it.
    let info = plan.nodesWith("data-ct-footer-file-info")
    # Its parts with the desktop's `.separate-bar` (a rule, not text)
    # between them.
    ck info.len == 1 and
       info[0].attr("data-ct-footer-file-info") == "Python | UTF-8" and
       info[0].textOf == "PythonUTF-8"
    let firstLabel = bottom["slots"][0]["rect"].to(seq[int])
    ck info[0].rectOf.x < firstLabel[0]
    ck firstLabel[0] >= info[0].rectOf.x + info[0].rectOf.w
    let pos = plan.nodesWith("data-ct-footer-position")
    # The entry stop: line 1, at the tick the window's top bar reports — as
    # the desktop's location reads, `path:line#ticks`.
    ck geom.tickOf >= 0
    ck pos.len == 1 and
       pos[0].textOf.endsWith("/calc/main.py:1#" & $geom.tickOf)

  test "a hover previews after the delay; leaving closes it after the grace":
    var g: JsonNode
    discard windowPlan("hover-label:buildOutput", g)
    ck g["revealed"].kind == JNull
    discard windowPlan("hover-label:buildOutput,wait:250", g)
    ck g["revealed"].kind == JNull
    let shown = windowPlan("hover-label:buildOutput,wait:350", g)
    ck g["revealed"]{"pane"}.getStr == "buildOutput"
    ck shown.nodesWith("data-ct-revealed").len == 1
    discard windowPlan("hover-label:buildOutput,wait:350,move:900:300,wait:100",
                       g)
    ck g["revealed"]{"pane"}.getStr == "buildOutput"
    discard windowPlan("hover-label:buildOutput,wait:350,move:900:300,wait:350",
                       g)
    ck g["revealed"].kind == JNull

  test "a click docks the pane open — a band the tree gives up — and a second closes it":
    var g0, g1, g2: JsonNode
    discard windowPlan("", g0)
    let opened = windowPlan("label:buildOutput", g1)
    ck g1["openDock"]{"pane"}.getStr == "buildOutput"
    ck g1["revealed"].kind == JNull
    ck opened.nodesWith("data-ct-docked-open").len == 1
    ck opened.nodesWith("data-ct-revealed").len == 0
    let band = g1["openDock"]["rect"].to(seq[int])
    let inner0 = g0["inner"].to(seq[int])
    let inner1 = g1["inner"].to(seq[int])
    ck inner1[3] < inner0[3]
    ck inner1[1] + inner1[3] < band[1]
    ck band[1] + band[3] == inner0[1] + inner0[3]
    ck band[3] == inner0[3] * DockedOpenSharePercent div 100
    # The tree's panes all end above the band.
    for n in g1["nodes"]:
      let r = n["rect"].to(seq[int])
      ck r[1] + r[3] <= band[1]
    var lit = false
    for s in opened.nodesWith("data-ct-dock-slot"):
      if s.attr("data-ct-dock-slot") == "buildOutput":
        lit = s.attr("data-ct-tab-active") == "true"
    ck lit
    discard windowPlan("label:buildOutput,label:buildOutput", g2)
    ck g2["openDock"].kind == JNull
    ck g2["inner"].to(seq[int]) == inner0

suite "PLAT-49 part B: the GPUI window's drop zones are GoldenLayout's":

  proc oracle(b: PxRect; x, y: int): Option[DropZone] =
    ## GoldenLayout's body segments (`Stack.getArea` / `highlightDropZone`),
    ## RESTATED here (PLAT-51, Layout-ViewModel §4.2.2): left = the first
    ## quarter of the content's width, right = the last, both full height;
    ## between them top = the upper half, bottom = the lower — except the
    ## user's smaller middle (the centred third on both axes), which joins.
    ## GoldenLayout's tests are STRICT, so a pixel on a boundary is in no
    ## segment: `none`, and the sweep skips it.
    let (fx, fy) = (float(x - b.x) / float(b.w), float(y - b.y) / float(b.h))
    if fx <= 0.0 or fx >= 1.0 or fy <= 0.0 or fy >= 1.0:
      return none(DropZone)
    if fx < 0.25: return some(dzLeftEdge)
    if fx > 1.0 / 3.0 + 1e-9 and fx < 2.0 / 3.0 - 1e-9 and
       fy > 1.0 / 3.0 + 1e-9 and fy < 2.0 / 3.0 - 1e-9:
      return some(dzCentre)
    if fx > 0.25 and fx < 0.75 and fy < 0.5: return some(dzTopEdge)
    if fx > 0.75: return some(dzRightEdge)
    if fx > 0.25 and fx < 0.75 and fy > 0.5: return some(dzBottomEdge)
    none(DropZone)

  proc rootOracle(inner, stack: PxRect; x, y: int): Option[DropZone] =
    ## GoldenLayout's GROUND side areas, restated (`GroundItem
    ## .createSideAreas`: 50 px inside the layout along each edge) with
    ## `getArea`'s rule (the smallest area wins, the ground's on a tie).
    let d = 50
    var best = high(int)
    for (zone, r) in [(dzRootLeft, PxRect(x: inner.x, y: inner.y, w: d, h: inner.h)),
                      (dzRootRight, PxRect(x: inner.x + inner.w - d, y: inner.y,
                                           w: d, h: inner.h)),
                      (dzRootTop, PxRect(x: inner.x, y: inner.y, w: inner.w, h: d)),
                      (dzRootBottom, PxRect(x: inner.x, y: inner.y + inner.h - d,
                                            w: inner.w, h: d))]:
      if x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h and
         r.w * r.h < best:
        best = r.w * r.h
        result = some(zone)
    if result.isSome and best > stack.w * stack.h:
      result = none(DropZone)

  test "a quarter on each side, the SMALLER centre joins; a tab's halves":
    let shared = sharedDefaultLayout()
    let layout = initLayout(shared.tree, shared.docked)
    let proj = projectDock(layout, DockViewport(width: W, height: H))
    ck proj.status == dpsProjected
    let g = windowGeometryOf(layout, proj.state, W, H, GpuiTopBandPx)
    var swept = 0
    var wrong = 0
    var seen: HashSet[DropZone]
    for n in g.nodes:
      if n.kind != gnTabs: continue
      let b = n.body
      var y = b.y
      while y < b.y + b.h:
        var x = b.x
        while x < b.x + b.w:
          let p = g.pointerAt(x, y)
          if p.isSome:
            inc swept
            seen.incl p.get.zone
            let root = rootOracle(g.inner, n.rect, x, y)
            let want = if root.isSome: root
                       else: oracle(b, x, y)
            if want.isSome and p.get.zone != want.get:
              inc wrong
              if wrong <= 5:
                checkpoint("(" & $x & ", " & $y & ") in " & n.path & ": " &
                           $p.get.zone & ", GoldenLayout " & $want.get)
          x += 7
        y += 7
    ck wrong == 0
    ck swept > 1000
    # The quarters and the centre, and along the layout's outer edges the
    # root split (PLAT-49 part B review: GoldenLayout's ground bands).
    ck seen == toHashSet([dzLeftEdge, dzRightEdge, dzTopEdge, dzBottomEdge,
                          dzCentre, dzRootLeft, dzRootRight, dzRootTop,
                          dzRootBottom])
    ck g.rootBandOf(leRight).w == 50 and g.rootBandOf(leRight).h == g.inner.h
    # A stacked node's tab: its left half inserts before it, its right half
    # after it; the last tab's right half appends.
    for n in g.nodes:
      if n.kind == gnTabs and n.stacked and n.tabs.len >= 2:
        let t0 = n.tabs[0]
        let l = g.pointerAt(t0.x + 2, t0.y + t0.h div 2)
        let r = g.pointerAt(t0.x + t0.w - 3, t0.y + t0.h div 2)
        ck l.get.zone == dzTabStrip and r.get.zone == dzTabStrip
        ck l.get.path != r.get.path
        let tl = n.tabs[^1]
        ck g.pointerAt(tl.x + tl.w - 3, tl.y + tl.h div 2).get.zone == dzCentre
        break

suite "PLAT-49 part B: the GPUI band's session tabs":

  test "each tab its own box with a gap, the close control, the agent's progress":
    let agent = SessionTabAgent(present: true, running: true,
                                lifecycle: aslRunning, task: "Fix",
                                completed: 2, total: 5)
    let tabs = @[
      SessionTabView(title: "calc", active: true, label: "calc",
                     closable: true),
      SessionTabView(title: "agent", label: tabLabelOf("agent"),
                     closable: true, agent: agent)]
    let lay = gpuiTopBarLayout(newMenuVM(nativeFrontEndMenu("calc")),
                               newOmnibarVM(), tabs, W)
    let t0 = lay.segOf(gtTab, 0).rect
    let t1 = lay.segOf(gtTab, 1).rect
    ck t0.w > 0 and t1.w > 0
    ck t1.x == t0.x + t0.w + SessionTabGapPx
    let c1 = lay.segOf(gtTabClose, 1).rect
    ck c1.x + c1.w == t1.x + t1.w and c1.w == SessionTabClosePx
    ck lay.topBarHitAt(c1.x + 2, c1.y + 2).part == gtTabClose
    ck lay.topBarHitAt(t1.x + 4, t1.y + 4).part == gtTab
    # The agent's tab draws its pie before its words and its title alone; a
    # tab with no agent no pie. CTF-M3 4e: every caption tab is the caption
    # strip's width, the shared fit's (`CaptionStripPx`, 6em to 10em on the
    # line, alike for every tab), so the pie sits inside that width rather
    # than widening the tab.
    ck sessionTabText(tabs[1]) == "agent" and
       sessionTabPiePx(tabs[1]) == PieTabPx + SessionTabPieGapPx and
       t1.w == t0.w and
       t1.w in CaptionStripPx.tabMin .. CaptionStripPx.tabMax
    ck sessionTabText(tabs[0]) == "calc" and sessionTabPiePx(tabs[0]) == 0 and
       sessionTabPieInks(tabs[1]).get.ground == sessionTabGround(false)

suite "PLAT-49 part B review: the GPUI band's + opens a recording in a new tab":

  proc typed(text: string): string =
    for ch in text:
      result.add ",key:" & $ch

  proc moves(fromRow, toRow: int): string =
    ## The arrow keys that walk the welcome screen's focus between two rows.
    for _ in 0 ..< abs(toRow - fromRow):
      result.add (if toRow > fromRow: ",key:down" else: ",key:up")

  test "the + with one session; a recording chosen opens beside it; a tab switches; a close stops it":
    # Recorded on first use, like `calc`; the tab titles and welcome rows
    # below name each recording by its cache directory, whose key is the
    # provider's, not this suite's.
    let pages = requireFixture(pythonScriptSpec("call_pages"))
    let pagesName = pages.extractFilename
    let calcName = calc.extractFilename
    # One session: no tabs drawn (the desktop's `single-session`), the "+".
    let one = windowPlan("")
    ck one.nodesWith("data-ct-session-tab").len == 0
    let add = one.nodesWith("data-ct-session-tab-add")
    # The desktop's "+" is an icon (`bar-session-tab-add.svg`), not a glyph.
    ck add.len == 1 and add[0].textOf == "" and
       add[0]{"children"}[0].attr("src").extractFilename.nameOfContentFile ==
         "bar-session-tab-add.svg"
    ck add[0].attr("data-ct-session-tab-add") == NewSessionTabTitle
    # PLAT-51 (Multi-Window-Tab-Management.md rule 3): the "+" opens a tab
    # showing the WELCOME SCREEN — the recordings beside calc are its recent
    # traces, and "Open local trace" is one of its start options.
    var g: JsonNode
    let opened = windowPlan("tab-add", g)
    ck opened.nodesWith("data-ct-welcome").len == 1
    # Each drawn row's place in the model's reading order — the order the
    # keys walk — not its place among the drawn nodes: a recent panel draws
    # at most a panel's worth of the recordings beside calc, and with more
    # fixtures on the host than that the two orders differ (codetracer-pm
    # issue 2026-10-26: the walk landed on `deep_calls`).
    var rows: seq[string] = @[]
    var labels: seq[string] = @[]
    var indices: seq[int] = @[]
    var focusAt = -1
    for n in opened.nodesWith("data-ct-welcome-row"):
      if n.attr("data-ct-welcome-focus") == "true": focusAt = rows.len
      rows.add n.attr("data-ct-welcome-row")
      labels.add n.textOf.strip
      indices.add parseInt(n.attr("data-ct-welcome-index"))
    checkpoint("rows: " & $rows & " at " & $indices)
    var pagesAt, calcAt, localAt = -1
    for i, k in rows:
      if k.startsWith("recent-trace:") and k.contains(pagesName):
        pagesAt = i
      if k.startsWith("recent-trace:") and k.contains(calcName):
        calcAt = i
      if k.startsWith("option:") and labels[i] == "Open local trace":
        localAt = i
    ck pagesAt >= 0 and calcAt >= 0 and localAt >= 0
    # The focus starts on the first live start option ("Open folder").
    ck rows[focusAt] == "option:open-folder"
    let toPages = moves(indices[focusAt], indices[pagesAt])
    let toLocal = moves(indices[focusAt], indices[localAt])
    # The recent recording, chosen: a second session, its own tab, its panes.
    let two = windowPlan("tab-add" & toPages & ",key:enter")
    var titles: seq[string] = @[]
    var active = ""
    for t in two.nodesWith("data-ct-session-tab"):
      titles.add t.attr("data-ct-session-tab")
      if t.attr("data-ct-tab-active") == "true": active = t.attr("data-ct-session-tab")
    ck titles == @[calcName, pagesName]
    ck active == pagesName
    # The ACTIVE session tab on a ground of its own (`chrome.tabStyle`, the
    # strips' selected-tab rule the band's tabs apply), the other on the
    # strip's (PLAT-49 arm TC5's surviving half, graded since 2026-10-17).
    var grounds: seq[(string, string)] = @[]
    for t in two.nodesWith("data-ct-session-tab"):
      grounds.add (t.attr("data-ct-tab-active"), t.style("bg"))
    checkpoint("session tab grounds: " & $grounds)
    ck grounds == @[("false", chromeOf(crTabStripBackground)),
                    ("true", chromeOf(crTabActiveBackground))]
    ck two.nodesWith("data-ct-session-tab-close").len == 2
    ck two.nodesWith("data-ct-session-tab-add").len == 1
    # The new tab draws call_pages's calls, not calc's (`sessionCalls`).
    let pagesRows = two.callRows.len
    let pagesTab = two.sessionCalls
    let calcTab = one.sessionCalls
    checkpoint("call_pages tab rows: " & $pagesRows & ", step/leaf, evaluate " &
               $pagesTab & "; calc's " & $calcTab)
    ck pagesTab.pages > 0 and pagesTab.calc == 0
    # The same through "Open local trace" and a typed path.
    let typedOpen = windowPlan("tab-add" & toLocal & ",key:enter" &
                               typed(pages) & ",key:enter")
    ck typedOpen.callRows.len == pagesRows and typedOpen.sessionCalls == pagesTab
    # The first tab: calc's panes again.
    let back = windowPlan("tab-add" & toPages & ",key:enter,tab:0")
    ck back.callRows.len == one.callRows.len
    let backEv = back.callRowOf("evaluate", "(expression: \"2 + 3\")")
    ck backEv.textOf == "evaluate #" & $backEv.indexOf & "(expression: \"2 + 3\")→5"
    # Closing the second tab: one session, no tabs, the "+" stays.
    let closed = windowPlan("tab-add" & toPages & ",key:enter,tab-close:1")
    ck closed.nodesWith("data-ct-session-tab").len == 0
    ck closed.nodesWith("data-ct-session-tab-add").len == 1
    ck closed.callRows.len == one.callRows.len and calcTab.calc > 0 and
       closed.sessionCalls == calcTab
    # A folder that is not a recording opens nothing: the welcome tab stays,
    # and says why.
    let refused = windowPlan("tab-add" & toLocal & ",key:enter" &
                             typed("/no/such/recording") & ",key:enter")
    ck refused.nodesWith("data-ct-welcome").len == 1
    ck refused.nodesWith("data-ct-welcome-message").len == 1

whenEveryTestRan "every assertion ran":
  echo "CHECKS: ", CHECKS
  check CHECKS == ExpectedAssertions
