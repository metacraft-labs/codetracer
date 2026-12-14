## test_ctf_m3_agent_harbor_strip_views.nim — CTF-M3: what every front-end
## shows from the session strip (`headless_app/agent_harbor_strip_views`):
## the session list the item opens, the item's words, and an opened
## session's tab.
##
## These were the native host's (`headless_app/agent_harbor_host`), which
## the terminal and the GPUI window use; the desktop app's renderer has no
## native host (manager decision D92: its main process follows the server),
## so they read the strip itself, and every front-end reads them here.
##
## No mocks: the strip loads through the viewmodels' state sources
## (`newSnapshotDataSource` with a listing built here, and a failing source
## with the refusal text the live sources give; `newFailingDataSource`), as the viewmodels' own
## strip tests load it. Checks sit outside the reactive roots.

import std/[sequtils, strutils, unittest]
import isonim/core/owner
import nim_agents_isonim_viewmodels
import ../../../headless_app/[agent_harbor_strip_views, pane_clicks]
import ../../../test_support/agent_harbor_thin_fleet

const Now = 1_800_000_000_000'i64

proc fleet(ids: varargs[string]): FleetSnapshot =
  result = FleetSnapshot(capturedAtMs: Now)
  for i, id in ids:
    result.sessions.add FleetSession(id: id, status: fsRunning,
      prompt: "Task " & id, createdAtMs: Now - 1000 + i)

proc withStrip(source: AgentHarborDataSource;
               steps: proc(strip: SessionTabStripVM)) =
  createRoot proc(disposeRoot: proc()) =
    let strip = newSessionTabStripVM(source, tabs = tsOpenedOnly)
    strip.load()
    steps(strip)
    strip.dispose()
    disposeRoot()

suite "CTF-M3: the session list every front-end opens":
  test "one entry per session waiting, carrying its id, in launch order":
    var menu: ContextMenuModel
    withStrip(newSnapshotDataSource(fleet("a", "b")), proc(s: SessionTabStripVM) =
      menu = sessionsMenuOf(s))
    check menu.kind == cmkAgentHarborSessions
    check menu.entries.mapIt(it.value) == @["a", "b"]
    check menu.entries.allIt(it.enabled and it.carriesValue and
                             it.action == caOpenAgentHarborSession)

  test "an opened session leaves the list; with none waiting, one line says so":
    var menu: ContextMenuModel
    withStrip(newSnapshotDataSource(fleet("a")), proc(s: SessionTabStripVM) =
      discard s.openSession("a")
      menu = sessionsMenuOf(s))
    check menu.entries.len == 1
    check not menu.entries[0].enabled
    check menu.entries[0].label == "No Agent Harbor session waiting"

  test "a refusal is one line saying Agent Harbor must be configured, never an empty list":
    var menu: ContextMenuModel
    withStrip(newFailingDataSource("Harbor session list failed (HTTP 401): no"),
      proc(s: SessionTabStripVM) = menu = sessionsMenuOf(s))
    check menu.entries.len == 1
    check menu.entries[0].label == AgentHarborNotConfigured
    check not menu.entries[0].enabled
    check "401" in menu.entries[0].reason

suite "CTF-M3 slice 3d: what each session is called, and the list's order":
  test "sessions needing input first, then running ones, then the rest, each in launch order":
    var menu: ContextMenuModel
    withStrip(newSnapshotDataSource(thinFleetSnapshot()), proc(s: SessionTabStripVM) =
      menu = sessionsMenuOf(s))
    check menu.entries.mapIt(it.value) == @ThinFleetIdsInListOrder

  test "a session with its prompt withheld is called by the next thing known of it":
    var menu: ContextMenuModel
    withStrip(newSnapshotDataSource(thinFleetSnapshot()), proc(s: SessionTabStripVM) =
      menu = sessionsMenuOf(s))
    check menu.entries.mapIt(it.label) == @ThinFleetLabelsInListOrder

suite "CTF-M3: the item's words, from the strip":
  test "sessions waiting, then unavailable":
    var waiting, refused: tuple[full, short: string]
    withStrip(newSnapshotDataSource(fleet("a", "b")), proc(s: SessionTabStripVM) =
      waiting = itemWordsOf(s))
    withStrip(newFailingDataSource("connection refused"), proc(s: SessionTabStripVM) =
      refused = itemWordsOf(s))
    check waiting == (full: "2 Agent Harbor sessions", short: "2 AH")
    check refused == (full: "Agent Harbor unavailable", short: "AH off")

suite "CTF-M3: an opened session's tab":
  test "its title, its facts and the server it came from":
    var view: AgentSessionView
    withStrip(newSnapshotDataSource(fleet("a")), proc(s: SessionTabStripVM) =
      discard s.openSession("a")
      view = sessionViewOf(s, "a", serverNote = "Server: http://h:1 (configuration)."))
    check view.shown
    check view.title == "Task a"
    check view.facts.anyIt(it.label == "Session" and it.value == "a")
    check view.note.startsWith("Server: http://h:1 (configuration).")

  test "a host that draws the activity does not say it is not shown":
    var drawn, notDrawn: AgentSessionView
    withStrip(newSnapshotDataSource(fleet("a")), proc(s: SessionTabStripVM) =
      discard s.openSession("a")
      drawn = sessionViewOf(s, "a", serverNote = "Server: http://h:1 (configuration).",
                            activityShown = true)
      notDrawn = sessionViewOf(s, "a", serverNote = "Server: http://h:1 (configuration)."))
    check drawn.note == "Server: http://h:1 (configuration)."
    check "not shown" notin drawn.note
    check "not shown here yet" in notDrawn.note

  test "a session with no tab shows its id, and no facts":
    var view: AgentSessionView
    withStrip(newSnapshotDataSource(fleet("a")), proc(s: SessionTabStripVM) =
      view = sessionViewOf(s, "zz", serverNote = ""))
    check view.title == "zz"
    check view.facts.len == 0
