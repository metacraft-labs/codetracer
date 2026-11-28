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
