## host_tab_restore_test.nim — a reloaded `ct host` page lists, sends and
## rebuilds its replay tabs (`ui/host_tabs`).
##
## `ct host` keeps one replay and one server session per replay tab of a
## client's page, and a reload resumes the tabs the page lists in its tab
## manifest (`ct_tabs`); `src/frontend/tests/host_clients_reload_test.nim`
## holds the server to that. This suite holds the page to its half:
##
## * the page stores, whenever a tab's replay changes or a tab closes, every
##   top-level tab that holds a replay (with the recording it replays), and
##   no tab without one, no closed tab and no sub-tab;
## * a reloaded page sends the stored manifest, and its new tabs never take a
##   listed tab's id; a page whose client id was minted now (a first visit, a
##   duplicated browser tab) sends none and forgets the one it copied;
## * the server's first message for a listed tab — an answer or a DAP event
##   — rebuilds that tab, hidden, under the id it had, and is queued on it;
##   a tab the page did not list is not rebuilt, and its messages are
##   dropped as before;
## * a rebuilt tab holds the replay it is told at once, and its DAP events
##   wait behind its answers until it is first shown, then flow as they come;
## * until a listed tab holds its replay, rebuilt or not, the manifest keeps
##   listing it; a rebuilt tab closed before then leaves it.
##
## What is real, and the stand-ins: `ui/host_tabs`, `types`' window `Data`
## and its first tab, `event_helpers.newTabSession` and `deliverDapEvent`,
## `tab_answer_routing.deliverTabAnswer` and `deliverPendingTabAnswers` (what
## `switchSession` runs when a tab is shown), and jsdom's `sessionStorage`.
## Stand-ins: `ui_js`'s restore hook, with `session_switch.restoreSession`'s
## naming of the tab (`newTabSession` under the listed id, its events held)
## in place of the whole of it — `session_switch` reaches the editor, which
## needs Monaco as its module loads (`tab_session_ids_test.nim` says the
## same); closing a tab is `closeSession`'s removal of it and its
## notification; and the `ipc` object's `send`, which records nothing here.
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).
## Without `-d:nodejs` `std/unittest` cannot set the exit status, so this
## suite sets it.

import std/[unittest, jsffi]

import ../types
import ../dap
import ../event_helpers
import ../ui/[host_tabs, tab_answer_routing]
import ../index/host_tab_manifest
import ../../common/ct_event

const ExpectedChecks = 52
var checks = 0
var failedChecks = 0
template ck(cond: untyped) =
  inc checks
  if not (cond):
    inc failedChecks
  check cond

template scenario(name: string; body: untyped) =
  block:
    let failedBefore = failedChecks
    body
    echo(if failedChecks == failedBefore: "  [OK] " else: "  [FAILED] ", name)

proc storedText(key: cstring): cstring {.importjs:
  "(window.sessionStorage.getItem(#) || '')".}
proc isStored(key: cstring): bool {.importjs:
  "(window.sessionStorage.getItem(#) !== null)".}
proc store(key, value: cstring) {.importjs:
  "window.sessionStorage.setItem(#, #)".}

const
  Key = TabManifestStorageKey.cstring
  R0 = "0193b5a2-7c1d-7f00-8a00-000000000000"
  R3 = "0193b5a2-7c1d-7f00-8a00-000000000003"
  R5 = "0193b5a2-7c1d-7f00-8a00-000000000005"
  StoredBeforeReload =
    "[{\"tab\":0,\"recording\":\"" & R0 & "\"}," &
    "{\"tab\":3,\"recording\":\"" & R3 & "\"}," &
    "{\"tab\":5,\"recording\":\"" & R5 & "\"}]"
    ## What the page's previous load stored: its first tab and two "+" tabs
    ## (ids 3 and 5: tabs 1, 2 and 4 were closed before the reload).

data.ipc = JsObject{}
data.ipc.send = proc(channel: cstring, packet: JsObject) = discard
data.dapApi.ipc = data.ipc

var rebuilt: seq[int] = @[]
  ## The tabs the restore hook rebuilt, in order.

# `ui_js`'s hooks, installed as the hosted page installs them.
restoreListedTab = proc(data: Data; tab: int): bool =
  if not takeListedTab(tab):
    return false
  let session = newTabSession(data, data.ipc, tab)
  session.holdEventsUntilShown = true
  data.sessions.add session
  rebuilt.add tab
  true
tabReplaysChanged = proc() =
  writeHostTabManifest(data)

proc tabWithId(tab: int): ReplaySession =
  for session in data.sessions:
    if not session.isNil and int(session.id) == tab:
      return session
  nil

proc storedTabs(): seq[int] =
  ## The tabs the stored manifest lists, in its order.
  for entry in parseTabManifest($storedText(Key)).entries:
    result.add entry.tab

proc storedRecording(tab: int): string =
  for entry in parseTabManifest($storedText(Key)).entries:
    if entry.tab == tab:
      return entry.recording
  "(not listed)"

proc eventFrame(sessionId: int; text: cstring): JsObject =
  js{"type": cstring"event", "event": cstring"ct/notification",
     "sessionId": sessionId,
     "body": js{"kind": 2, "time": 0, "text": text, "active": true,
                "seen": false, "timeoutId": 0, "hasTimeout": false,
                "isOperationStatus": false, "actions": newSeq[JsObject]()}}

proc receivesEvents(tab: ReplaySession): ref int =
  ## Count the `ct/notification` events delivered to `tab`'s `DapApi`.
  let count = new int
  tab.dapApi.on(CtNotification, proc(kind: CtEventKind, value: JsObject) =
    inc count[])
  count

proc selection(tab, replayId: int; recording: string): JsObject =
  ## A replay selection for the page's tab `tab`, as `ct host` sends it.
  js{"tab": tab, "replayId": replayId,
     "trace": js{"recordingId": recording.cstring}}

var delivered = 0
  ## How many queued answers have run.
proc countDelivery() = inc delivered

scenario "a page that is not a ct host page stores no manifest":
  data.sessions[0].assignReplay(39, R0.cstring)
  ck not isStored(Key)

scenario "a reload sends what its previous load stored; new tabs keep off its ids":
  store(Key, StoredBeforeReload.cstring)
  let sent = beginHostTabs(data, resumed = true)
  let sentManifest = parseTabManifest(sent)
  ck sentManifest.present
  ck sentManifest.entries.len == 3
  if sentManifest.entries.len == 3:
    ck sentManifest.entries[1].tab == 3
    ck sentManifest.entries[2].recording == R5
  # A "+" tab opened before the server's messages arrive takes no listed id.
  let plus = newTabSession(data, data.ipc)
  data.sessions.add plus
  ck int(plus.id) == 6
  ck plus.dapApi.sessionId == 6

scenario "the first message for a listed tab rebuilds it, hidden, under its id":
  deliverTabAnswer(data, cstring"CODETRACER::init", js{"tab": 3}, countDelivery)
  ck rebuilt == @[3]
  let tab3 = tabWithId(3)
  ck not tab3.isNil
  if not tab3.isNil:
    ck tab3.dapApi.sessionId == 3
    ck tab3.holdEventsUntilShown
    ck tab3.pendingTabAnswers.len == 1
    ck tab3 != data.activeSession
  ck delivered == 0
  # A later message for it is queued on it; the tab is not rebuilt twice.
  deliverTabAnswer(data, cstring"CODETRACER::filenames-loaded", js{"tab": 3},
                   countDelivery)
  ck rebuilt == @[3]
  # A tab the page did not list is not rebuilt: its message is dropped.
  deliverTabAnswer(data, cstring"CODETRACER::init", js{"tab": 9}, countDelivery)
  ck tabWithId(9).isNil
  ck rebuilt == @[3]
  ck delivered == 0

scenario "a rebuilt tab holds the replay it is told at once, and is listed":
  # The stored manifest is rewritten as soon as a replay changes: tab 3,
  # rebuilt and waiting for its replay, and tab 5, not rebuilt yet, stay
  # listed.
  data.sessions[0].assignReplay(40, R0.cstring)
  ck storedTabs() == @[0, 3, 5]
  let tab3 = tabWithId(3)
  deliverTabAnswer(data, cstring"CODETRACER::dap-replay-selected",
                   selection(3, 42, R3), countDelivery)
  ck tab3.replayId == 42
  ck tab3.dapApi.replayOf == 42
  ck $tab3.recordingId == R3
  ck delivered == 0
  ck storedTabs() == @[0, 3, 5]
  ck storedRecording(3) == R3
  # The "+" tab holds no replay: it is not listed.
  ck 6 notin storedTabs()

scenario "a rebuilt tab's events wait until it is shown, behind its answers":
  let tab3 = tabWithId(3)
  let events = receivesEvents(tab3)
  deliverDapEvent(data, eventFrame(3, cstring"its last position"))
  ck events[] == 0
  ck tab3.pendingTabAnswers.len == 4
  if tab3.pendingTabAnswers.len == 4:
    ck tab3.pendingTabAnswers[3].message ==
      cstring"CODETRACER::dap-receive-event"
  # Shown (`switchSession`): its answers run in order, then its event.
  deliverPendingTabAnswers(tab3)
  ck delivered == 3
  ck events[] == 1
  ck not tab3.holdEventsUntilShown
  # From now on its events are delivered as they come.
  deliverDapEvent(data, eventFrame(3, cstring"a later stop"))
  ck events[] == 2
  ck tab3.pendingTabAnswers.len == 0

scenario "a DAP event can be the first message that rebuilds a listed tab":
  deliverDapEvent(data, eventFrame(5, cstring"its last position"))
  ck rebuilt == @[3, 5]
  let tab5 = tabWithId(5)
  ck not tab5.isNil
  if not tab5.isNil:
    ck tab5.holdEventsUntilShown
    ck tab5.pendingTabAnswers.len == 1
  # An event for a tab the page did not list still reaches no tab.
  deliverDapEvent(data, eventFrame(8, cstring"for no tab"))
  ck tabWithId(8).isNil

scenario "the manifest drops a stopped tab and a closed one, and lists no sub-tab":
  let tab5 = tabWithId(5)
  deliverTabAnswer(data, cstring"CODETRACER::dap-replay-selected",
                   selection(5, 44, R5), countDelivery)
  ck storedTabs() == @[0, 3, 5]
  # A same-workspace sub-tab, with a replay of its own: not listed.
  let sub = newTabSession(data, data.ipc)
  sub.parentSessionId = 0
  data.sessions.add sub
  sub.assignReplay(45, R0.cstring)
  ck int(sub.id) notin storedTabs()
  # Stop: the tab stays open, with no replay.
  tabWithId(3).assignReplay(-1)
  ck storedTabs() == @[0, 5]
  ck tabWithId(3).recordingId.len == 0
  # Close (`closeSession`): gone from the window, then the notification.
  data.sessions.delete(data.sessions.find(tab5))
  notifyTabReplaysChanged()
  ck storedTabs() == @[0]

scenario "a recording the manifest cannot carry leaves out the recording, not the tab":
  data.sessions[0].assignReplay(46, cstring"not an id: it has spaces")
  ck storedTabs() == @[0]
  ck storedRecording(0) == ""

scenario "a rebuilt tab closed before its replay arrives leaves the manifest":
  # Another reload, which lists the first tab and tab 10.
  store(Key, cstring("[{\"tab\":0,\"recording\":\"" & R0 & "\"}," &
                     "{\"tab\":10,\"recording\":\"" & R3 & "\"}]"))
  discard beginHostTabs(data, resumed = true)
  deliverTabAnswer(data, cstring"CODETRACER::init", js{"tab": 10},
                   countDelivery)
  ck rebuilt.len > 0 and rebuilt[^1] == 10
  data.sessions[0].assignReplay(47, R0.cstring)
  ck storedTabs() == @[0, 10]
  # Closed (`closeSession`) before its replay selection arrived.
  data.sessions.delete(data.sessions.find(tabWithId(10)))
  notifyTabReplaysChanged()
  ck storedTabs() == @[0]

scenario "a new client sends no manifest, and forgets the one it copied":
  # A duplicated browser tab copies its original's storage, manifest
  # included, and mints a client id of its own.
  store(Key, StoredBeforeReload.cstring)
  let before = rebuilt
  ck beginHostTabs(data, resumed = false) == ""
  ck not isStored(Key)
  # None of the copied tabs is rebuilt for it.
  deliverTabAnswer(data, cstring"CODETRACER::init", js{"tab": 7}, countDelivery)
  ck rebuilt == before

if checks != ExpectedChecks:
  echo "  [FAILED] every check ran: expected ", ExpectedChecks, ", ran ", checks
  inc failedChecks
echo "CHECKS: ", checks
if failedChecks > 0:
  {.emit: "process.exitCode = 1;".}
