## test_plat50_gpui_plan.nim — PLAT-50 on GPUI: the desktop's click
## behaviours, colours, omnibox and dividers in the WINDOW, read from
## the shipped `codetracer-gpui`'s window plan (`--report-window-plan`) after
## `--window-ops` presses.
##
## A press on a pane row is `click:<part>:<key>[:<button>[:ctrl|alt|ctrl+alt]]`
## (a code key is `<line>@<column>`; `label-menu:<pane>` right-clicks a dock
## label): the
## binary finds the row the window wired (`window_clicks.findClickTarget`)
## and dispatches the press to it as the shim delivers a real press to the
## element under the pointer (`isonim-gpui`'s `wire_pointer_listeners`, whose
## right and middle buttons are new for this); `ctx:<label>` presses an entry
## of the open right-click menu. Each case asserts the click's effect as the
## window draws it:
##
##   * K24 / K25 — an event row: the editor's execution line and the
##     timeline's tick move to the event (line 111, tick 68); a right click
##     opens the event's content;
##   * K10 / K11 — the gutter: a breakpoint mark on the row; a right click
##     disables it (the dimmed mark);
##   * K12 / K13 — the code: Ctrl+click and a middle click go to the line; a
##     right click opens the desktop's editor menu, and its Run to Cursor
##     runs there;
##   * K22 — a call's menu, and Collapse Call Children collapses it;
##   * K7 — a tab's menu, and Close removes the tab;
##   * K27 / K28 — a value expands; a variable's menu;
##   * (K30, the timeline's track, went with the Timeline panel — PLAT-51;)
##   * K17 / K18 / K19 — Files (on `multi_root`): a file opens in the editor
##     (its tab names it), a folder collapses, a node opens the Files pane's
##     menu — Create, Rename, Delete read-only in a replay with their reason,
##     Edit opening the file; M102 (#877): with the editor's tab Closed, or
##     behind another tab of its stack, the open brings the editor back in
##     front, drawing the file;
##   * K23 / K33 — an argument pinned to the scratchpad, its close button;
##   * K26 — an event-log header orders the log, again reverses it;
##   * K14 / K15 — Alt+click adds a cursor, Ctrl+Alt+click and
##     the menu's "Jump to call" go into the call;
##   * K36 — an inline value's menu, Ctrl+click pins it;
##   * K29 / K31 / K37 / K42 — the Variables tabs, a point selected in the
##     Points pane the View menu opens, the footer's location copied (read
##     back from the shim's clipboard), a dock label's menu;
##   * K34 / K53 — the VCS pane on a real git repository: a file's diff, a
##     commit's files.
##
## And the chrome (deliverables 4-6): the band and the window on the
## desktop's ground (ui/surface/primary/default), panes on the panel, the
## omnibox the desktop's `clamp(24em, 24vw, 40em)` after the controls
## (centred where they leave room), inside a ui/border/secondary border; a right-click menu on the dropdown surface in
## ui/border/primary; `--dividers=subtle` draws a line in each gap between
## side-by-side panes, the default none.
##
## No mocks: the shipped binary, real recordings, a real `replay-server`.

import replay_prerequisite
import ../../../common/assertion_tally
import ../../tui/tests/fixtures/fixture_provider
import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import ./gpui_child_env
from std/unicode import runeLen

import gpui/chrome
import gpui/window_geometry
import gpui/window_top_bar
import styles/generated/design_tokens
from viewmodels/state_vm import stateEmptyText
from ../../../common/view_vocabulary/layout_questions import trGutterLineNumber

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  ExpectedAssertions = 149
    ## 144 -> 149: a press on each of the left sidebar's four tabs (Files,
    ## VCS, Tests, CI) selects it and never runs the tab's pin (dea1d89be942).
    ## 131 -> 144: M102 (#877) — a file opened from Files with the editor's
    ## tab Closed, or behind another tab, brings the editor to the front.
    ## 129 -> 131: the note keeps its words; the location is cut in its
    ## middle down to its floor, then the certificate label is left out.
    ## 124 -> 129: the status bar's note and location sharing their row.
    ## The native Top action adds two checks of the actual window plan.
    ## Four checks keep a file opened from Files through docking and resize.
    ## K19: 108 -> 115 — a Files node opens the Files pane's menu (its
    ## entries, kind, the reason drawn on each, a disabled entry, Edit) where
    ## the case asserted no menu (2).
    ## PLAT-51: 112 -> 108 — the Timeline's K30 case (3) removed with the
    ## pane, and the history / origin read in the pane, not over it (-1).
  StateDirEnvVar = "CODETRACER_TUI_LAYOUT_DIR"
  W = 1440
  H = 1400

let repo = getEnv("CODETRACER_REPO_ROOT", getCurrentDir())
let bin = repo / "build/bin/codetracer-gpui"
let shimDir = getEnv("ISONIM_GPUI_SHIM_DIR",
                   repo.parentDir / "isonim-gpui/rust/target/debug")
let calc = requireFixture(fixtureSpec("calc"))

proc multiRoot(): string =
  ## The `multi_root` recording, recorded on first use by the fixture
  ## provider (the spec the tui lane's file-tree suites resolve).
  requireFixture(pythonScriptSpec("multi_root",
                                  "test-programs/multi_root/app/main.py"))

proc windowPlan(ops: string; subject = ""; pre: seq[string] = @[];
                trace: var string; workDir = ""): JsonNode =
  ## The window's root after `ops`, as the shipped binary reports it, and the
  ## window's gesture trace (stderr).
  if not fileExists(bin):
    raise newException(IOError, "prerequisite missing: " & bin &
                       " (just build-gpui)")
  let state = createTempDir("plat50-gpui-plan-", "")
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["LD_LIBRARY_PATH"] = gpuiLibraryPath(shimDir)
  env[StateDirEnvVar] = state
  env["XDG_STATE_HOME"] = state
  # Every other per-user location (trace index, config, caches) of the
  # spawned binary: its own, under this case's directory (common/ct_home).
  env["CODETRACER_HOME"] = state / "ct-home"
  env["CODETRACER_GPUI_GESTURE_TRACE"] = "1"
  var args = pre & @["--report-window-plan", "--width=" & $W,
                     "--height=" & $H]
  if ops.len > 0:
    args.add "--window-ops=" & ops
  args.add (if subject.len > 0: subject else: calc)
  let errFile = genTempPath("plat50-gpui-plan-", ".err")
  let p = startProcess("/bin/sh",
    # A run that never finishes (a move the engine never answers) is a
    # failure, not a wait: the shared hang ceiling (`WindowRunCeilingS`).
    args = @["-c", gpuiRunScript("2>" & quoteShell(errFile)),
             bin] & args,
    workingDir = workDir, env = env, options = {})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  trace = if fileExists(errFile): readFile(errFile) else: ""
  removeFile(errFile)
  removeDir(state)
  if rc != 0:
    checkpoint("codetracer-gpui " & gpuiExitText(rc) & ": " & trace)
    raise newException(IOError, "the window plan run failed (" & ops & ")")
  result = parseJson(output)
  proc sweep(n: JsonNode) =
    if n{"tag"}.getStr == "img":
      let src = n{"attributes"}{"src"}.getStr
      if src.len > 0 and fileExists(src):
        try: removeDir(src.parentDir)
        except OSError: discard
    for c in n{"children"}.getElems: sweep(c)
  sweep(result)

proc windowPlan(ops: string; subject = ""; pre: seq[string] = @[];
                workDir = ""): JsonNode =
  var t: string
  windowPlan(ops, subject, pre, t, workDir)

proc attr(n: JsonNode; name: string): string =
  if n{"attributes"}.kind == JObject: n["attributes"]{name}.getStr else: ""

proc has(n: JsonNode; name: string): bool =
  n{"attributes"}.kind == JObject and n["attributes"].hasKey(name)

proc style(n: JsonNode; name: string): string = n{"styles"}{name}.getStr

proc nodesWith(plan: JsonNode; attribute: string): seq[JsonNode] =
  proc walk(n: JsonNode; acc: var seq[JsonNode]) =
    if n.kind != JObject: return
    if n.has(attribute): acc.add n
    for c in n{"children"}.getElems: walk(c, acc)
  walk(plan, result)

proc textOf(n: JsonNode): string =
  if n{"kind"}.getStr == "TextNode": return n{"text"}.getStr
  for c in n{"children"}.getElems: result.add textOf(c)

proc px(n: JsonNode; style: string): int =
  let v = n{"styles"}{style}.getStr
  if v.endsWith("px"): parseInt(v[0 ..< v.len - 2]) else: -1

proc executionLine(plan: JsonNode): int =
  for n in plan.nodesWith("data-ct-execution-line"):
    return parseInt(n.attr("data-ct-execution-line"))
  -1

proc markOf(plan: JsonNode; line: int): string =
  for n in plan.nodesWith("data-ct-row"):
    if n.attr("data-ct-row") == $line:
      return n.attr("data-ct-mark")

proc menuEntries(plan: JsonNode): seq[(string, string)] =
  for n in plan.nodesWith("data-ct-context-entry"):
    result.add (n.attr("data-ct-context-entry"),
                n.attr("data-ct-context-enabled"))

proc typed(text: string): string =
  ## `--window-ops` keys typing `text`.
  for ch in text:
    result.add(if ch == ' ': ",key:space" else: ",key:" & $ch)

proc viewText(plan: JsonNode; id: string): string =
  ## The text of the vocabulary view `id`.
  for n in plan.nodesWith("data-view-id"):
    if n.attr("data-view-id") == id: return n.textOf

proc contentOf(plan: JsonNode): (string, string) =
  ## The text over the window: its title and its text.
  for n in plan.nodesWith("data-ct-event-content"):
    return (n.attr("data-ct-event-content"), n.textOf)

proc codeTextOf(plan: JsonNode; line: int): string =
  ## The code an editor row draws (its annotation not included).
  for n in plan.nodesWith("data-ct-row"):
    if n.attr("data-ct-row") == $line:
      for c in n.nodesWith("data-ct-text-role"):
        if c.attr("data-ct-text-role") == "editor-code":
          return c.textOf

proc stripPanesOf(plan: JsonNode; pane: string): seq[string] =
  ## The panes whose tabs share a strip with `pane`'s tab, in strip order.
  proc walk(n: JsonNode): seq[string] =
    if n.kind != JObject: return
    var mine = false
    var panes: seq[string] = @[]
    for c in n{"children"}.getElems:
      if c.kind == JObject and c.has("data-ct-tab-pane"):
        panes.add c.attr("data-ct-tab-pane")
        if c.attr("data-ct-tab-pane") == pane: mine = true
    if mine: return panes
    for c in n{"children"}.getElems:
      let r = walk(c)
      if r.len > 0: return r
  walk(plan)

proc tabActive(plan: JsonNode; pane: string): bool =
  ## Whether `pane`'s tab is its strip's selected one.
  for t in plan.nodesWith("data-ct-tab-pane"):
    if t.attr("data-ct-tab-pane") == pane:
      return t.attr("data-ct-tab-active") == "true"

proc dark(t: DesignToken): string = DesignTokenHex[t][dmDark]

var callIndexCache: seq[(string, string)]

proc callIndexOf(name, args: string): string =
  ## The `data-call-index` of the call-trace row for `name` called with
  ## `args` — found by WHAT the call is, not by its number, which depends on
  ## the frames the recorder wraps the program in.
  for (k, v) in callIndexCache:
    if k == name & args: return v
  for n in windowPlan("").nodesWith("data-call-index"):
    let t = n.textOf
    if t.contains(name & " #") and t.contains(args):
      result = n.attr("data-call-index")
      break
  callIndexCache.add (name & args, result)

suite "PLAT-50 GPUI: the event log, the editor and the timeline":

  test "an event row goes to the event; a right click shows its content":
    let plan = windowPlan("click:event:1:left")
    ck plan.executionLine == 111
    # The footer's location, the desktop's `path:line#ticks`.
    var position = ""
    for n in plan.nodesWith("data-ct-footer-position"): position = n.textOf
    ck position.endsWith("/calc/main.py:111#68")
    let shown = windowPlan("click:event:2:right")
    let content = shown.nodesWith("data-ct-event-content")
    ck content.len == 1
    ck content[0].attr("data-ct-event-content").contains("event #2 at tick 88")
    ck content[0].textOf.contains("6 * 7 = 42")
    ck content[0].style("bg") == dark(dtColorsUiSurfacePrimaryDefault)
    # The debugger did not move.
    ck shown.executionLine != 111
    # A real right-click is a press AND a `contextmenu` event: the second
    # does not close what the first opened (it once did, before a frame).
    let kept = windowPlan("click:event:2:right,contextmenu:20:20")
    ck kept.nodesWith("data-ct-event-content").len == 1
    # ... and a later press does
    let closed = windowPlan("click:event:2:right,contextmenu:20:20,press:20:20")
    ck closed.nodesWith("data-ct-event-content").len == 0

  test "the gutter sets a breakpoint; a right click disables it":
    let plan = windowPlan("click:gutter:31:left")
    ck plan.markOf(31) == "emBreakpoint"
    let off = windowPlan("click:gutter:31:left,click:gutter:31:right")
    ck off.markOf(31) == "emBreakpointDisabled"
    let back = windowPlan(
      "click:gutter:31:left,click:gutter:31:right,click:gutter:31:right")
    ck back.markOf(31) == "emBreakpoint"
    # The rows a press reaches are the ones the user sees: every element
    # wired as the gutter is a line number, every one wired as code is the
    # code column — a press on the number never runs the code's behaviour.
    var gutters, codes = 0
    var wiredRight = true
    for n in plan.nodesWith("data-ct-clicks"):
      case n.attr("data-ct-clicks")
      of "gutter":
        inc gutters
        if n.attr("data-ct-text-role") != $trGutterLineNumber:
          wiredRight = false
      of "code":
        inc codes
        if not n.has("data-ct-code-column"): wiredRight = false
      else: discard
    ck gutters > 10 and codes > 10
    ck wiredRight

  test "Ctrl+click and a middle click go to the line":
    ck windowPlan("click:code:31:left:ctrl").executionLine == 31
    ck windowPlan("click:code:36:middle").executionLine == 36
    # A plain click goes nowhere.
    ck windowPlan("click:code:31:left").executionLine != 31

  test "the editor's menu is the desktop's, and Run to Cursor runs there":
    var trace = ""
    let plan = windowPlan("click:code:31:right", trace = trace)
    let entries = plan.menuEntries
    var labels: seq[string] = @[]
    for (l, _) in entries: labels.add l
    ck labels == @["Copy", "Find", "Jump to line", "Run to Cursor",
                   "Jump backward to line", "Jump to call",
                   "Jump forward to call", "Jump backward to call",
                   "Add breakpoint", "Add Inline Breakpoint", "Add tracepoint"]
    # Every entry enabled, as on the desktop.
    for (_, enabled) in entries: ck enabled == "true"
    let menu = plan.nodesWith("data-ct-context-menu")
    ck menu.len == 1
    ck menu[0].attr("data-ct-context-menu") == "editor-text"
    ck menu[0].style("bg") == dark(dtColorsUiSurfacePrimaryDefault)
    ck menu[0].style("border_color") == dark(dtColorsUiBorderPrimary)
    let ran = windowPlan("click:code:31:right,ctx:Run to Cursor")
    ck ran.executionLine == 31
    ck ran.nodesWith("data-ct-context-menu").len == 0
    # Copy: the line, to the system clipboard (the shim's).
    var copyTrace = ""
    let copied = windowPlan("click:code:31:right,ctx:Copy", trace = copyTrace)
    ck copied.nodesWith("data-ct-context-menu").len == 0
    ck copyTrace.contains("copied line 31: return left + right")
    # Nothing BEFORE the first stop: "Jump backward to line" finds no step,
    # the window answers (it does not hang on a move that never comes) and
    # the debugger stays where it was.
    var missTrace = ""
    let miss = windowPlan("click:code:31:right,ctx:Jump backward to line",
                          trace = missTrace)
    ck miss.executionLine == 1
    ck missTrace.contains("line jump failed: no backward step reaches")

suite "PLAT-50 GPUI: the call trace, a tab and the variables":

  test "a call's menu: Collapse Call Children collapses it":
    let applyOp = callIndexOf("apply_op", "left=2")
    ck applyOp.len > 0
    let plan = windowPlan("click:call:" & applyOp & ":right")
    var labels: seq[string] = @[]
    for (l, _) in plan.menuEntries: labels.add l
    ck labels == @["Collapse Call Children"]
    ck plan.menuEntries[0][1] == "true"
    var trace = ""
    let done = windowPlan("click:call:" & applyOp & ":right,ctx:Collapse Call Children",
                          trace = trace)
    ck trace.contains("context action toggle-call-children")
    # The call (apply_op) is collapsed: its toggle says so, its child is gone
    # from the rows (the rows renumber, so the toggle is what is read).
    var toggle = ""
    for n in done.nodesWith("data-call-index"):
      if n.attr("data-call-index") == applyOp: toggle = n.attr("data-call-toggle")
    ck toggle == "collapsed"

  test "a tab's menu: Close removes the tab":
    let plan = windowPlan("click:tab:vcs:right")
    var labels: seq[string] = @[]
    for (l, _) in plan.menuEntries: labels.add l
    ck labels == @["Pin to Left", "Pin to Bottom", "Pin to Right", "Pin to Top", "Close",
                   "Maximise container"]
    ck plan.menuEntries[5][1] == "true"
    # Maximise: the container alone in the window, then back.
    let full = windowPlan("click:tab:vcs:right,ctx:Maximise container")
    var boxes = 0
    for n in full.nodesWith("data-ct-tabs"): inc boxes
    ck boxes == 1
    let back = windowPlan("click:tab:vcs:right,ctx:Maximise container," &
                          "click:tab:vcs:right,ctx:Minimise container")
    var boxesBack = 0
    for n in back.nodesWith("data-ct-tabs"): inc boxesBack
    ck boxesBack > 3
    let closed = windowPlan("click:tab:vcs:right,ctx:Close")
    var vcs = false
    for n in closed.nodesWith("data-ct-tab-pane"):
      if n.attr("data-ct-tab-pane") == "vcs": vcs = true
    ck not vcs

  test "Pin to Top routes the tab menu to the fourth auto-hide edge":
    let plan = windowPlan("click:tab:vcs:right,ctx:Pin to Top")
    var topPanes: seq[string] = @[]
    for strip in plan.nodesWith("data-ct-dock-strip"):
      if strip.attr("data-ct-dock-strip") == "top":
        for slot in strip.nodesWith("data-ct-dock-slot"):
          topPanes.add slot.attr("data-ct-dock-slot")
    ck topPanes == @["vcs"]
    var placed = false
    for n in plan.nodesWith("data-ct-tab-pane"):
      if n.attr("data-ct-tab-pane") == "vcs": placed = true
    ck not placed

  test "a value expands; a variable's menu":
    let open = windowPlan("click:event:3:left,click:var:EXPRESSIONS:left")
    var child = false
    for n in open.nodesWith("data-view-id"):
      if n.attr("data-view-id") == "EXPRESSIONS.[0]": child = true
    ck child
    let menu = windowPlan("click:event:3:left,click:var:EXPRESSIONS:right")
    let entries = menu.menuEntries
    ck entries.len == 2
    ck entries[0][0] == "Toggle value history"
    ck entries[1][0] == "Show value origin"
    ck entries[0][1] == "true" and entries[1][1] == "true"
    # The value's history, then its origin — PLAT-51: IN THE PANE, under
    # the row (the desktop's in-row containers), not over the window.
    let histPlan = windowPlan("click:event:3:left,click:var:EXPRESSIONS:right," &
                              "ctx:Toggle value history")
    let hist = histPlan.nodesWith("data-ct-history-entry")
    ck hist.len > 0
    ck hist[0].textOf.contains("\"2 + 3\"")
    let originPlan = windowPlan("click:event:3:left,click:var:EXPRESSIONS:right," &
                                "ctx:Show value origin")
    ck originPlan.nodesWith("data-ct-origin-hop").len > 0

suite "PLAT-50 GPUI: Files":

  test "a file opens in the editor; a folder collapses; a node's menu":
    let mr = multiRoot()
    ck mr.len > 0
    if mr.len > 0:
      var trace = ""
      # Find helpers.py's node: the tree's ids are child-index paths.
      let plan0 = windowPlan("", mr)
      var helpers = ""
      for n in plan0.nodesWith("data-ct-clicks"):
        if n.attr("data-ct-clicks") == "file" and
           n.textOf.startsWith("helpers.py"):
          helpers = n.attr("data-view-id")
      ck helpers.startsWith("fileTree.")
      let opened = windowPlan("click:file:" & helpers & ":left", mr,
                              trace = trace)
      ck trace.contains("opened ")
      ck opened.textOf.contains("def add(left, right):")
      var tabNamesIt = false
      for n in opened.nodesWith("data-ct-tabs"):
        if n.attr("data-ct-tabs").contains("helpers.py"): tabNamesIt = true
      ck tabNamesIt
      # Realising a different editor viewport must preserve the file the
      # reader opened. Neither a dock command nor a resize moves execution.
      for change in [",click:tab:state:right,ctx:Pin to Top", ",resize:1200:900"]:
        checkpoint(change)
        let refitted = windowPlan("click:file:" & helpers & ":left" & change, mr)
        ck refitted.textOf.contains("def add(left, right):")
        var tabStillNamesIt = false
        for n in refitted.nodesWith("data-ct-tabs"):
          if n.attr("data-ct-tabs").contains("helpers.py"): tabStillNamesIt = true
        ck tabStillNamesIt
      # One press, one row: the folder the file is in heard the press too (a
      # press bubbles) and did NOT collapse — its file is still drawn.
      var stillListed = false
      for n in opened.nodesWith("data-ct-clicks"):
        if n.attr("data-view-id") == helpers: stillListed = true
      ck stillListed
      # The folder above it collapses: its files are no longer drawn.
      let folder = helpers[0 ..< helpers.rfind('.')]
      let collapsed = windowPlan("click:file:" & folder & ":left", mr)
      var still = false
      for n in collapsed.nodesWith("data-ct-clicks"):
        if n.attr("data-view-id") == helpers: still = true
      ck not still
      # K19: the Files pane's menu (Filesystem-Pane.md § "Context menu"):
      # the four entries in the desktop's order, from the shared Files model;
      # a recording's sources are read-only, the reason drawn beside each
      # disabled entry; Edit opens the file.
      let menu = windowPlan("click:file:" & helpers & ":right", mr)
      ck menu.menuEntries == @[("Create", "false"), ("Rename", "false"),
                               ("Delete", "false"), ("Edit", "true")]
      let boxes = menu.nodesWith("data-ct-context-menu")
      ck boxes.len == 1 and
        boxes[0].attr("data-ct-context-menu") == "file-tree-node"
      for n in menu.nodesWith("data-ct-context-entry"):
        ck n.textOf.contains("A recording's sources are read-only") ==
          (n.attr("data-ct-context-entry") != "Edit")
      # A disabled entry runs nothing: the menu stays open.
      let inert = windowPlan("click:file:" & helpers & ":right,ctx:Delete",
                             mr)
      ck inert.menuEntries.len == 4
      # Edit opens the file in the editor, as a click on its row does.
      let edited = windowPlan("click:file:" & helpers & ":right,ctx:Edit",
                              mr, trace = trace)
      ck edited.menuEntries.len == 0
      ck edited.textOf.contains("def add(left, right):")

proc tabStrip(plan: JsonNode; pane: string): seq[(string, bool)] =
  ## The tab strip that holds `pane`'s tab, as (pane, active) pairs in its
  ## order; empty when no strip draws `pane`.
  proc walk(n: JsonNode; acc: var seq[(string, bool)]) =
    if n.kind != JObject or acc.len > 0: return
    var tabs: seq[(string, bool)] = @[]
    for c in n{"children"}.getElems:
      if c.has("data-ct-tab-pane"):
        tabs.add (c.attr("data-ct-tab-pane"),
                  c.attr("data-ct-tab-active") == "true")
    for (p, _) in tabs:
      if p == pane:
        acc = tabs
        return
    for c in n{"children"}.getElems: walk(c, acc)
  walk(plan, result)

proc editorShown(plan: JsonNode): bool =
  ## The editor's tab is in the arrangement and in front of its strip.
  for (p, active) in plan.tabStrip("editor"):
    if p == "editor": return active
  false

suite "PLAT-50 GPUI: Files brings a closed editor back (M102, #877)":
  # Filesystem-Pane.md § "Opening a file": the opened file is the ACTIVE
  # EDITOR, "its tab is the one on screen". A tab's Close removes the editor
  # from the arrangement; before M102 a press on a Files row then drew the
  # recording's file into an editor no pane showed. Each case proves the
  # condition first (no editor drawn, or its tab behind another), then that
  # the open shows the file in the editor, in front. (Edit mode's arm is in
  # `test_files_edit_gpui_plan.nim`.)

  test "a press on a row, and the menu's Edit, re-add a closed editor":
    let mr = multiRoot()
    ck mr.len > 0
    if mr.len > 0:
      var helpers = ""
      for n in windowPlan("", mr).nodesWith("data-ct-clicks"):
        if n.attr("data-ct-clicks") == "file" and
           n.textOf.startsWith("helpers.py"):
          helpers = n.attr("data-view-id")
      ck helpers.startsWith("fileTree.")
      const Close = "click:tab:editor:right,ctx:Close"
      let closed = windowPlan(Close, mr)
      ck closed.tabStrip("editor").len == 0
      ck not closed.textOf.contains("def add(left, right):")
      var trace = ""
      let pressed = windowPlan(Close & ",click:file:" & helpers & ":left", mr,
                               trace = trace)
      checkpoint("trace: " & trace)
      ck trace.contains("opened ")
      ck pressed.editorShown
      ck pressed.textOf.contains("def add(left, right):")
      let edited = windowPlan(Close & ",click:file:" & helpers &
                              ":right,ctx:Edit", mr)
      ck edited.editorShown
      ck edited.textOf.contains("def add(left, right):")
      # Behind another tab of its stack: the re-added editor sits beside
      # another pane; that pane's tab pressed hides it, and a press on the
      # row brings it to the front again.
      var other = ""
      for (p, _) in pressed.tabStrip("editor"):
        if p != "editor" and other.len == 0: other = p
      checkpoint("strip: " & $pressed.tabStrip("editor"))
      ck other.len > 0
      if other.len > 0:
        let behind = Close & ",click:file:" & helpers & ":left,click:tab:" &
                     other & ":left"
        let hidden = windowPlan(behind, mr)
        ck hidden.tabStrip("editor").len > 0 and not hidden.editorShown
        let front = windowPlan(behind & ",click:file:" & helpers & ":left", mr)
        ck front.editorShown
        ck front.textOf.contains("def add(left, right):")

suite "PLAT-50 GPUI: the sweep's other rows":

  test "an argument pinned to the scratchpad; its close button removes it":
    let add = callIndexOf("add", "left=2, right=3")
    let plan = windowPlan("click:arg:" & add & "/0:right,ctx:Add value to scratchpad," &
                          "click:tab:scratchpad:left")
    ck plan.viewText("scratchpad").contains("left2")
    let gone = windowPlan("click:arg:" & add & "/0:right," &
                          "ctx:Add value to scratchpad," &
                          "click:tab:scratchpad:left,click:scratch:0:left")
    ck gone.viewText("scratchpad").len == 0
    ck gone.textOf.contains("no values have been pinned to the scratchpad")

  test "an event-log header orders the log; again reverses it":
    let up = windowPlan("click:header:output")
    let t = up.viewText("eventLog")
    ck t.contains("output ▲")
    ck t.find("1 + 2 * 3 - 4 / 2 = 2") < t.find("2 + 3 = 5")
    ck t.find("2 + 3 = 5") < t.find("checksum = 73")
    let down = windowPlan("click:header:output,click:header:output")
    let d = down.viewText("eventLog")
    ck d.contains("output ▼")
    ck d.find("checksum = 73") < d.find("2 + 3 = 5")

  test "Shift+F9 anchors a column breakpoint at the caret; Ctrl+Alt+click goes into a call":
    var trace = ""
    let plan = windowPlan("click:code:31@12l:left,key:f9:shift", trace = trace)
    ck plan.markOf(31) == "emBreakpoint"
    ck trace.contains("inline breakpoint 31:12")
    # The point list holds the breakpoint AT ITS COLUMN (the store's row is
    # the engine's verified anchor), as the Points pane lists it.
    let listed = windowPlan("click:code:31@12l:left,key:f9:shift," &
      "key:p:control,key:colon" & typed("Breakp") & ",key:enter")
    var rows: seq[string] = @[]
    for n in listed.nodesWith("data-ct-clicks"):
      if n.attr("data-ct-clicks") == "point": rows.add n.textOf
    ck rows.len == 1 and rows[0].contains("main.py:31:12")
    # Event 1 stops on line 111; line 109 calls `evaluate`.
    let into = windowPlan("click:event:1:left,click:code:109@20:left:ctrl+alt")
    ck into.executionLine == 72
    let menu = windowPlan("click:event:1:left,click:code:109@20:right," &
                          "ctx:Jump to call")
    ck menu.executionLine == 72

  test "an inline value's menu; Ctrl+click pins it":
    let stop = windowPlan("click:event:1:left")
    let code = stop.codeTextOf(111)
    ck code.len > 0
    let col = code.runeLen + 5          # inside the first `name: value`
    var trace = ""
    let menu = windowPlan("click:event:1:left,click:value:111@" & $col &
                          ":right", trace = trace)
    var labels: seq[string] = @[]
    for (l, _) in menu.menuEntries: labels.add l
    ck labels == @["Jump to value", "Add value to scratchpad",
                   "Add all values to scratchpad"]
    let pinned = windowPlan("click:event:1:left,click:value:111@" & $col &
                            ":left:ctrl,click:tab:scratchpad:left")
    ck pinned.viewText("scratchpad").len > 0

  test "the Variables list, a point, the footer's location, a dock label":
    let entry = windowPlan("")
    # One list of variables and watches: `calc` has none at the entry, so
    # the pane says so in its own words (`stateEmptyText`).
    ck entry.viewText("state.root") == stateEmptyText()
    var trace = ""
    let points = windowPlan("click:gutter:31:left,click:gutter:36:left," &
      "key:p:control,key:colon" & typed("Breakp") & ",key:enter," &
      "click:point:1:left", trace = trace)
    ck trace.contains("leaf adopted pointList")
    var highlighted = ""
    for n in points.nodesWith("data-ct-clicks"):
      if n.attr("data-ct-clicks") == "point" and
         n.attr("data-highlighted") == "true":
        highlighted = n.textOf
    ck highlighted.contains("main.py:36")
    var copyTrace = ""
    discard windowPlan("click:position:x", trace = copyTrace)
    # The path, as the desktop's copy control copies it (no line), read back
    # from the shim's clipboard.
    var copied = ""
    for l in copyTrace.splitLines:
      let at = l.find("copied the path: ")
      if at >= 0: copied = l[at + "copied the path: ".len .. ^1].strip()
    ck copied.endsWith("test-programs/calc/main.py")
    let labelMenu = windowPlan("label-menu:buildOutput")
    var labels: seq[string] = @[]
    for (l, _) in labelMenu.menuEntries: labels.add l
    ck labels == @["Pin to Left", "Pin to Right", "Pin to Top", "Unpin", "Close"]

  test "the VCS pane: a file's diff, a commit's files":
    let repo = createTempDir("plat50-vcs-gpui-", "") / "repo"
    let (output, code) = execCmdEx("bash " &
      quoteShell(getEnv("CODETRACER_REPO_ROOT", getCurrentDir()) /
                 "scripts" / "plat47-vcs-fixture.sh") & " " &
      quoteShell(repo))
    if code != 0: checkpoint(output)
    ck code == 0
    let diff = windowPlan("click:tab:vcs:left,click:vcsfile:file-1:left",
                          workDir = repo).contentOf
    ck diff[0] == "diff notes.txt  (working tree)"
    ck diff[1].contains("+++ b/notes.txt")
    let opened = windowPlan("click:tab:vcs:left,click:commit:commit-0:left",
                            workDir = repo)
    let list = opened.viewText("vcs.commits.list")
    ck list.contains("A notes.txt") and list.contains("A unchanged.txt")

  test "a press on each left-sidebar tab selects it and never pins its pane":
    # Issue 2026-12-17 (dea1d89be942): with CI the left stack holds four
    # tabs of ~70 px, whose centre is the pin icon's; a press aimed at the
    # tab's centre docked the pane to the bottom. A tab's press area
    # (`GeomNode.titles`) now stops at its icons.
    let before = windowPlan("")
    let strip = before.stripPanesOf($paneVcs)
    ck strip.len == 4 and $paneCi in strip and $paneFileTree in strip
    for pane in strip:
      checkpoint("tab " & pane)
      var trace: string
      let plan = windowPlan("click:tab:" & pane & ":left", trace = trace)
      # Still in the left stack, selected, and no pin or close ran.
      ck plan.stripPanesOf(pane) == strip and plan.tabActive(pane) and
         not trace.contains("layout.pin-pane") and
         not trace.contains("layout.close-pane")

suite "PLAT-50 GPUI: the chrome":
  test "the status bar's note keeps its words; the location and the certificate give way":
    # fitFooterRow(available, note, location, location floor, certificate)
    # Room for all three: each keeps its width.
    ck fitFooterRow(900, 300, 400, 100, 100) ==
      (note: 300, location: 400, certificate: 100)
    # A long path (a CI runner's work directory) beside a note: the location
    # is cut, the note and the certificate are whole.
    ck fitFooterRow(900, 300, 800, 100, 100) ==
      (note: 300, location: 500, certificate: 100)
    # The location at its floor and still no room: the certificate is left
    # out, and the location takes what the note leaves.
    ck fitFooterRow(500, 300, 800, 100, 150) ==
      (note: 300, location: 200, certificate: 0)
    # The note is cut only with the location at its floor and no
    # certificate.
    ck fitFooterRow(500, 450, 800, 100, 100) ==
      (note: 400, location: 100, certificate: 0)
    # A short location is never widened to the floor.
    ck fitFooterRow(300, 400, 60, 100, 0) ==
      (note: 240, location: 60, certificate: 0)
    # Without a note's need, everything fits as it is.
    ck fitFooterRow(900, 0, 400, 100, 100) ==
      (note: 0, location: 400, certificate: 100)
    # No room at all: nothing is negative.
    ck fitFooterRow(-20, 400, 800, 100, 100) ==
      (note: 0, location: 0, certificate: 0)


  test "the desktop's grounds, a bordered omnibox after the controls":
    let plan = windowPlan("")
    let band = plan.nodesWith("data-ct-top-bar")
    var bandBg = ""
    for n in band:
      if n.attr("data-ct-top-bar") == "band": bandBg = n.style("bg")
    ck bandBg == dark(dtColorsUiSurfacePrimaryDefault)
    ck chromeOf(crWindowBackground) == dark(dtColorsUiSurfacePrimaryDefault)
    ck chromeOf(crPaneBackground) == dark(dtColorsUiSurfaceBasePanel)
    ck chromeOf(crTabStripBackground) == dark(dtColorsUiSurfacePrimaryDefault)
    let omni = plan.nodesWith("data-ct-omnibar")
    ck omni.len == 1
    let o = omni[0]
    # The field: the desktop's `clamp(24em, 24vw, 40em)` slot, less the
    # input row's inset in it.
    ck o.px("w") == omnibarDesktopPx(W) - OmnibarFieldInsetPx
    ck o.px("w") == OmnibarDesktopFloorPx - OmnibarFieldInsetPx  # 24% of 1440 is below it
    # Centred between equal shares only where the controls leave room; at
    # 1440 px they do not, so the slot follows them (never over them): the
    # control row's trailing gap after its last button (the desktop's 0.5em
    # after Stop, `ControlRowTrailPx`), then the caption bar's part gap.
    var controlsEnd = 0
    for attribute in ["data-ct-control", "data-ct-tool"]:
      for n in plan.nodesWith(attribute):
        controlsEnd = max(controlsEnd, n.px("left") + n.px("w"))
    ck o.px("left") == controlsEnd + ControlRowTrailPx + MenuPartGapPx +
                       OmnibarFieldInsetPx
    # 2026-10-17: the bar's own ground, as the desktop's
    # `.command-input-row` is measured — the window's (it was the editor's).
    ck o.style("bg") == chromeOf(crWindowBackground)
    ck o.style("border_color") == dark(dtColorsUiBorderSecondary)
    # No transport control has a ground of its own.
    var groundless = true
    for n in plan.nodesWith("data-ct-control"):
      if n.style("bg").len > 0: groundless = false
    ck groundless
    ck omnibarDesktopPx(3000) == OmnibarDesktopCeilingPx

  test "--dividers=subtle draws a line in each gap between side-by-side panes":
    let plain = windowPlan("")
    ck plain.nodesWith("data-ct-divider-line").len == 0
    let subtle = windowPlan("", pre = @["--dividers=subtle"])
    let lines = subtle.nodesWith("data-ct-divider-line")
    ck lines.len >= 2
    for l in lines:
      ck l.px("w") == 1
      ck l.style("bg") == dark(dtColorsUiBorderSecondary)

whenEveryTestRan "every assertion ran":
  echo "CHECKS: " & $CHECKS
  check CHECKS == ExpectedAssertions
