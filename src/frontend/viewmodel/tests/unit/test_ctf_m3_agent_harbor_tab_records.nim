## test_ctf_m3_agent_harbor_tab_records.nim — CTF-M3, the desktop app's
## caption bar: the recordings' tabs and the opened Agent Harbor sessions'
## tabs as one strip (manager decision D88), from the Electron renderer's
## replay sessions and the session strip
## (`headless_app/agent_harbor_tab_records`).
##
## The rules: the Agent Harbor tabs come after the recordings' tabs, in the
## order the sessions were opened, each marked as a session's tab with its
## state as the tooltip; a press on a tab names a recording by its index or
## a session by its id; while a session's tab is shown it is the active one;
## the item's words are the full ones unless the bar has no room.
##
## No mocks: the strip loads through the viewmodels' snapshot source, as
## their own strip tests load it. Checks sit outside the reactive roots.

import std/[sequtils, unittest]
import isonim/core/owner
import nim_agents_isonim_viewmodels
import ../../views/isonim_session_tabs_view
import ../../../headless_app/agent_harbor_tab_records

const Now = 1_800_000_000_000'i64

proc fleet(ids: varargs[string]): FleetSnapshot =
  result = FleetSnapshot(capturedAtMs: Now)
  for i, id in ids:
    result.sessions.add FleetSession(id: id, status: fsRunning,
      prompt: "Task " & id, createdAtMs: Now - 1000 + i)

proc withStrip(steps: proc(strip: SessionTabStripVM)) =
  createRoot proc(disposeRoot: proc()) =
    let strip = newSessionTabStripVM(newSnapshotDataSource(fleet("a", "b", "c")),
                                     tabs = tsOpenedOnly)
    strip.load()
    steps(strip)
    strip.dispose()
    disposeRoot()

let replays = @[SessionTabRecord(label: "calc"), SessionTabRecord(label: "ruby")]

suite "CTF-M3 Electron: one strip of recordings and Agent Harbor sessions":
  test "the sessions' tabs follow the recordings', in the order opened":
    var records: seq[SessionTabRecord]
    withStrip(proc(s: SessionTabStripVM) =
      discard s.openSession("c")
      discard s.openSession("a")
      records = stripRecords(replays, s))
    check records.mapIt(it.label) == @["calc", "ruby", "Task c", "Task a"]
    check records.mapIt(it.agentSession) == @[false, false, true, true]
    check records[2].tooltip.len > 0

  test "with no strip the bar is the recordings' alone":
    check stripRecords(replays, nil) == replays

  test "a press names a recording by its index, a session by its id":
    var atReplay, atSession, beyond: StripTarget
    withStrip(proc(s: SessionTabStripVM) =
      discard s.openSession("b")
      atReplay = targetOf(1, replays.len, s)
      atSession = targetOf(2, replays.len, s)
      beyond = targetOf(3, replays.len, s))
    check atReplay == StripTarget(kind: stReplay, replay: 1)
    check atSession == StripTarget(kind: stAgentSession, sessionId: "b")
    check beyond.kind == stNone

  test "while a session's tab is shown it is the active one":
    var shown, notShown: int
    withStrip(proc(s: SessionTabStripVM) =
      discard s.openSession("a")
      discard s.openSession("b")
      shown = activeStripIndex(activeReplay = 0, replayCount = replays.len, s,
                               shownSession = "b")
      notShown = activeStripIndex(activeReplay = 1, replayCount = replays.len, s,
                                  shownSession = ""))
    check shown == 3
    check notShown == 1

  test "the item's words: full, or short when the bar has no room; none without a strip":
    var full, short: AgentHarborItemRecord
    withStrip(proc(s: SessionTabStripVM) =
      full = itemRecord(s, roomy = true)
      short = itemRecord(s, roomy = false))
    check full.text == "3 Agent Harbor sessions"
    check short.text == "3 AH"
    check full.tooltip.len > 0
    check itemRecord(nil, roomy = true).text == ""
