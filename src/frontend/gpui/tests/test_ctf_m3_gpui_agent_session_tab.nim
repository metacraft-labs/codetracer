## CTF-M3 slice 3b, the window: what an opened Agent Harbor session's tab
## shows (`gpui/agent_harbor/ah_agent_session_tab.nim`), drawn into a real
## isonim-gpui shadow tree (the shim loaded in process; no window) and read
## back through its `data-ah-*` facts.
##
## * **What it draws is the host's** (`AgentSessionView`, filled by
##   `headless_app/agent_harbor_host.viewOf`): the title, then every fact
##   that has a value, in order, label and value, then the note; the tree
##   builds a valid render plan. The terminal draws the same view
##   (`tui/app/views/agent_session_view`), so both say the same things.
## * **No session shown, nothing drawn**: a host with no shown session's
##   tab is left empty.
## * **A redraw replaces the drawing** (the loop redraws on every tick that
##   changed something), never adds to it.
## * **Cuts follow the views' one rule** (CTF-P1c D6): the title and every
##   value are one line that isonim-gpui may cut, handed `CutSeparators`.
## * **The session's activity is drawn below the facts**: given the session's
##   timeline and the body's size, the tab draws the timeline (GPUI's activity
##   renderer) after the note, every line of it.
## * **A press on the activity is routed, as in the terminal and the desktop
##   app**: drawn with the window's press route, a press on a line that opens
##   is resolved in the activity's scope through the window's pointer rows
##   (`input/agent_harbor_activity_input.pressActivityElement`: the
##   CUA base, GPUI's delivery) and opens the line and selects it; a second
##   press closes it; a user's row for the press runs the user's operation
##   instead. The events are invented (the real server's probe sessions
##   draw no line that opens), as in every other case here.
##
## No test doubles: the view is a plain value, the renderer isonim-gpui's own.
##
## Trap 13 / §29 (`Verification-Harness-Traps.md`): the helpers only
## collect; every `check` is in a test body.

import std/[json, sequtils, strutils, unittest]

import isonim/core/owner
import isonim_gpui/renderer
import nim_agents_isonim_viewmodels/agent_harbor/[data_source, session_events,
                                                  session_timeline_vm]
from isonim_gpui/bindings import gpui_reset_tree

import ../../headless_app/agent_session_model
import ../agent_harbor/ah_agent_session_tab
import ../app/edit_arm   # `GpuiDelivery`
import ../../viewmodel/input/agent_harbor_activity_input
import ../../viewmodel/input/element_press
import ../../viewmodel/keymap/[base_keymaps, context_keys, editing_keymap, keymap_router,
                               user_keymap]
import ../../viewmodel/viewmodels/agent_harbor_activity_words
from ../../viewmodel/views/agent_harbor_words import CutSeparators

let r = GpuiRenderer()

proc collect(node: GpuiElement; name: string; into: var seq[GpuiElement]) =
  if node.isNil: return
  if getAttribute(node, name).len > 0: into.add node
  for i in 0 ..< childCount(node): collect(nthChild(node, i), name, into)

proc all(root: GpuiElement; fact: string): seq[GpuiElement] =
  collect(root, "data-ah-" & fact, result)

proc attr(e: GpuiElement; name: string): string = getAttribute(e, "data-ah-" & name)

proc session(): AgentSessionView =
  AgentSessionView(shown: true, title: "Add jitter to the upload client",
    facts: @[
      AgentSessionFact(label: "State", value: "needs input"),
      AgentSessionFact(label: "Waiting", value: ""),
      AgentSessionFact(label: "Started in", value: "Agent Harbor WebUI"),
      AgentSessionFact(label: "Initiative", value: ""),
      AgentSessionFact(label: "Session", value: "5ca1ab1e-0e21-4e00-8000-00000000e021")],
    note: "Server: http://127.0.0.1:4111 (local daemon).")

proc drawnInto(v: AgentSessionView; mode = dmDark): GpuiElement =
  gpui_reset_tree()
  result = r.createElement("div")
  r.drawAgentSessionTab(result, v, ahPalette(mode))

suite "CTF-M3: an Agent Harbor session's tab in the window":
  test "the title, every fact with a value in order, and the note":
    let v = session()
    let host = v.drawnInto
    let roots = host.all("surface")
    check roots.len == 1
    check roots.len == 1 and roots[0].attr("surface") == "agent-harbor-session-tab"
    let titles = host.all("session-title")
    check titles.mapIt(it.textContent) == @[v.title]
    let facts = host.all("session-fact")
    let shown = v.facts.filterIt(it.value.len > 0)
    check facts.mapIt(it.attr("session-fact")) == shown.mapIt(it.label)
    check facts.mapIt(it.attr("session-value")) == shown.mapIt(it.value)
    for e in facts:
      check e.attr("session-value") in e.textContent
      check e.attr("session-fact") in e.textContent
    check host.all("session-note").mapIt(it.textContent) == @[v.note]
    check r.verifyRenderPlan(host)

  test "a view with no note draws no note line":
    var v = session()
    v.note = ""
    check v.drawnInto.all("session-note").len == 0

  test "no session shown: nothing is drawn":
    let host = AgentSessionView(shown: false, title: "anything").drawnInto
    check childCount(host) == 0

  test "a redraw replaces the drawing, in light and dark":
    let v = session()
    gpui_reset_tree()
    let host = r.createElement("div")
    r.drawAgentSessionTab(host, v, ahPalette(dmDark))
    var changed = v
    changed.title = "Retry with backoff"
    r.drawAgentSessionTab(host, changed, ahPalette(dmLight))
    check host.all("surface").len == 1
    check host.all("surface").len == 1 and
      host.all("surface")[0].attr("mode") == "light"
    check host.all("session-title").mapIt(it.textContent) == @[changed.title]
    check host.all("session-fact").len ==
      v.facts.countIt(it.value.len > 0)
    r.drawAgentSessionTab(host, AgentSessionView(), ahPalette(dmDark))
    check childCount(host) == 0

  test "the title and every value are one line isonim-gpui may cut (D6)":
    let host = session().drawnInto
    let cut = CutSeparators.join("")
    var cuttable: seq[GpuiElement]
    collect(host, EllipsisTrimAttribute, cuttable)
    let texts = cuttable.mapIt(it.textContent)
    check session().title in texts
    for f in session().facts:
      if f.value.len > 0: check f.value in texts
    for e in cuttable:
      check getAttribute(e, EllipsisTrimAttribute) == cut

suite "CTF-M3: an opened session's activity in its tab":
  test "the timeline is drawn below the note, every line of it":
    var activities, lines: seq[GpuiElement]
    var surfaces: seq[string]
    var expected: seq[string]
    var notesBefore = false
    createRoot proc(disposeRoot: proc()) =
      let v = session()
      let events = @[statusEvent("running"),
                     userInput("Add jitter to the upload client."),
                     fileRead("src/upload/retry/client.py")]
      var stamped: seq[JsonNode]
      for i, e in events:
        var copy = e.copy
        copy["timestamp"] = %(int64(i + 1) * 1_000_000)
        stamped.add copy
      let source = newTimelineDataSource(@[(v.facts[4].value, stamped)])
      let vm = newSessionTimelineVM(source, v.facts[4].value)
      vm.load()
      expected = vm.lines.mapIt(it.id)
      gpui_reset_tree()
      let host = r.createElement("div")
      r.drawAgentSessionTab(host, v, ahPalette(dmDark), timeline = vm,
                            bodyWidthPx = 1200, bodyHeightPx = 800)
      activities = host.all("session-activity")
      if activities.len > 0:
        lines = activities[0].all("line")
        surfaces = activities[0].all("surface").mapIt(it.attr("surface"))
      # The note comes before the activity among the tab's children.
      let root = host.all("surface")[0]
      var sawNote = false
      for i in 0 ..< childCount(root):
        let child = nthChild(root, i)
        if child.attr("session-note").len > 0: sawNote = true
        if child.attr("session-activity").len > 0: notesBefore = sawNote
      vm.dispose()
      disposeRoot()
    check activities.len == 1
    check "agent-harbor-session-activity" in surfaces
    check expected.len > 0
    check lines.mapIt(it.attr("line")) == expected
    check notesBefore


proc carrying(node: GpuiElement; operation: string; into: var seq[GpuiElement]) =
  if node.isNil: return
  if getAttribute(node, OperationAttribute) == operation: into.add node
  for i in 0 ..< childCount(node): carrying(nthChild(node, i), operation, into)

proc readsTimeline(id: string): SessionTimelineVM =
  ## A session whose three reads fold into a group: a line that opens.
  let events = @[statusEvent("running"),
                 userInput("Add jitter to the upload client."),
                 fileRead("src/upload/client.py"),
                 fileRead("src/upload/retry.py"),
                 fileRead("src/upload/backoff.py"),
                 userInput("Then run the retry tests.")]
  var stamped: seq[JsonNode]
  for i, e in events:
    var copy = e.copy
    copy["timestamp"] = %(int64(i + 1) * 1_000_000)
    stamped.add copy
  result = newSessionTimelineVM(newTimelineDataSource(@[(id, stamped)]), id)
  result.load()

proc pressedTab(vm: SessionTimelineVM; resolve: PressResolver;
                ran: ref seq[string]): GpuiElement =
  ## The tab drawn with the window's press route over `resolve`; each
  ## operation run is added to `ran`.
  gpui_reset_tree()
  result = r.createElement("div")
  r.drawAgentSessionTab(result, session(), ahPalette(dmDark), timeline = vm,
    bodyWidthPx = 1200, bodyHeightPx = 800,
    press = proc(operation, target: string) =
      ran[].add vm.pressActivityElement(resolve, operation, target))

proc windowResolver(user = UserKeymap()): PressResolver =
  routerResolver(initKeymapRouter(bkCua, GpuiDelivery, user = user),
                 SessionFacts())

suite "CTF-M3: a press on an opened session's activity":
  test "a press on a line that opens opens it and selects it; another closes it":
    var target = ""
    var opened, closed = false
    var selected = ""
    var ran: seq[string]
    var found = 0
    createRoot proc(disposeRoot: proc()) =
      let vm = readsTimeline(session().facts[4].value)
      let log = new seq[string]
      var toggles: seq[GpuiElement]
      carrying(vm.pressedTab(windowResolver(), log), ActivityToggleOperation, toggles)
      found = toggles.len
      if toggles.len > 0:
        target = getAttribute(toggles[0], PressTargetAttribute)
        fireEvent(toggles[0], "mousedown")
        opened = vm.lines.anyIt(it.id == target and it.expanded)
        selected = vm.focus.val
        var again: seq[GpuiElement]
        carrying(vm.pressedTab(windowResolver(), log), ActivityToggleOperation, again)
        for e in again:
          if getAttribute(e, PressTargetAttribute) == target:
            fireEvent(e, "mousedown")
            break
        closed = vm.lines.anyIt(it.id == target and not it.expanded)
      ran = log[]
      vm.dispose()
      disposeRoot()
    check found > 0
    check target.len > 0
    check opened
    check selected == target
    check closed
    check ran == @[ActivityToggleOperation, ActivityToggleOperation]

  test "a user's row for the press runs the user's operation instead":
    var ran: seq[string]
    var stayedClosed = false
    createRoot proc(disposeRoot: proc()) =
      let vm = readsTimeline(session().facts[4].value)
      let log = new seq[string]
      let user = parseUserKeymap("""[{"key": "click",
        "command": "session-activity.collapse-all", "when": "paneKind == sessionActivity && elementKind == button"}]""")
      var toggles: seq[GpuiElement]
      carrying(vm.pressedTab(windowResolver(user), log), ActivityToggleOperation, toggles)
      if toggles.len > 0: fireEvent(toggles[0], "mousedown")
      # The carried toggle would open the group; the user's collapse-all
      # leaves it closed.
      let groups = vm.lines.filterIt(it.kind == tlkGroup)
      stayedClosed = groups.len > 0 and groups.allIt(not it.expanded)
      ran = log[]
      vm.dispose()
      disposeRoot()
    check ran == @["session-activity.collapse-all"]
    check stayedClosed
