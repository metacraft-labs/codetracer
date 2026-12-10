## CTF-M3, the terminal: an opened Agent Harbor session's tab shows the
## session's activity, live, beneath the facts it shows about the session.
##
## Through the product's own entry points, as the slice 3b test
## (`test_ctf_m3_agent_harbor_tui.nim`) does: `TuiRuntime.handleToken` with
## the bytes a terminal sends (an SGR mouse press and release on the top
## bar's item, the menu's keys), `shellScreenOf` for the frame. The Agent
## Harbor side is a private, real `ah server` (nim-agent-harbor's
## `testing/real_server`); the host source is the one the terminal builds
## (`agent_harbor_source`), and the test calls `tickAgentHarbor` as the
## terminal's loop does. The activity is the session's own `SessionTimelineVM`
## over the source's live data, drawn by the terminal's activity renderer
## (`ah_tui_session_activity`). No mocks.
##
## When no `ah` binary is available the cases fail with the reason printed: a
## skipped suite would read as a pass.

import std/[json, monotimes, os, strutils, times, unittest]

import nim_agent_harbor
import nim_agent_harbor/testing/real_server
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/live_source
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm

import ../app/runtime
import ../app/tui_app
import ../app/views/shell
import ../app/views/top_bar
import ../app/theme/capabilities
import ../../viewmodel/keymap/[editing_keymap, keymap_router]
import ../host/agent_harbor_source
import headless_app/welcome_tabs

const
  apiKey = "codetracer-tui-activity-key"
  Enter = "\r"
  Down = "\x1b[B"

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc newRuntime(cols, rows: int): TuiRuntime =
  result = newTuiRuntime(newTuiApp(), caps(), cols, rows)
  discard result.enableLayoutBinding()
  result.selectBase(bkVim, ksFlag)
  result.refreshMenuForKeymap()

proc tickUntil(rt: TuiRuntime; source: AgentHarborSource;
               done: proc(): bool; seconds = 30): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard rt.tickAgentHarbor(source)
    if done(): return true
    sleep(20)
  false

proc tickFor(rt: TuiRuntime; source: AgentHarborSource; ms: int) =
  let deadline = getMonoTime() + initDuration(milliseconds = ms)
  while getMonoTime() < deadline:
    discard rt.tickAgentHarbor(source)
    sleep(20)

proc itemCol(rt: TuiRuntime): int =
  result = -1
  for seg in rt.shellScreenOf().topBarLayout.segments:
    if seg.part == tpAgentHarbor: result = seg.col

proc click(rt: TuiRuntime; row, col: int) =
  ## A left press and release at the 0-based cell (SGR mouse, 1-based).
  discard rt.handleToken("\x1b[<0;" & $(col + 1) & ";" & $(row + 1) & "M", 0)
  discard rt.handleToken("\x1b[<0;" & $(col + 1) & ";" & $(row + 1) & "m", 0)

proc gitRepo(dir: string) =
  createDir(dir)
  doAssert execShellCmd("git init -q -b main " & quoteShell(dir) &
    " && git -C " & quoteShell(dir) &
    " -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m i") == 0

proc creator(server: RealServer): HarborClient =
  newHarborClient(server.baseUrl, nativeTransport(), apiKeyAuth(apiKey))

proc createSession(server: RealServer; prompt: string): string =
  let repoDir = server.root / "repo"
  if not dirExists(repoDir): gitRepo(repoDir)
  let created = server.creator.createTask(probeTask(repoDir, prompt))
  doAssert created.sessionIds.len == 1
  created.sessionIds[0]

proc waitForEnd(server: RealServer; id: string) =
  ## Until the session's history stops growing (a probe session ends within
  ## seconds, and may add a last `status` after its lifecycle completes).
  var last = -1
  var still = 0
  let deadline = getMonoTime() + initDuration(seconds = 60)
  while getMonoTime() < deadline and still < 4:
    sleep(500)
    let now = server.creator.readEventHistoryJson(id, limit = 1)["total_count"].getInt()
    if now == last and now > 0: inc still else: still = 0
    last = now

proc openFirstListed(rt: TuiRuntime; source: AgentHarborSource): string =
  ## Opens the session list from the top bar's item and chooses its first
  ## entry from the keyboard; returns the chosen session's id.
  rt.click(0, rt.itemCol())
  let id = rt.app.contextMenu.menu.entries[0].value
  if rt.app.contextMenu.selected < 0: discard rt.handleToken(Down, 0)
  discard rt.handleToken(Enter, 0)
  discard rt.tickAgentHarbor(source)
  id

proc rowOf(rows: openArray[string]; text: string): int =
  result = -1
  for i, row in rows:
    if text in row: return i

proc probeOf(line: TimelineLine): string =
  ## A piece of a timeline line that survives the renderer's cutting: its
  ## first twelve characters, stripped.
  line.text.strip()[0 ..< min(12, line.text.strip().len)]

let binary = serverBinary()

template needsServer(body: untyped) =
  if binary.len == 0:
    echo "no Agent Harbor server binary: `ah` is not on PATH and " &
      "AH_SERVER_BIN is unset"
    fail()
  else:
    body

suite "CTF-M3: an Agent Harbor tab shows the session's activity":
  test "an opened session's tab draws its activity beneath its facts":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("activity probe")
      server.waitForEnd(id)
      let rt = newRuntime(200, 50)
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
      defer: source.close()
      rt.wireAgentHarbor(source)
      let listed = rt.tickUntil(source, proc(): bool = source.listedCount == 1)
      let opened = rt.openFirstListed(source)
      let ready = rt.tickUntil(source, proc(): bool =
        let t = source.timelineOf(opened)
        not t.isNil and t.state.val == asReady and t.lines.len > 0)
      let timeline = source.timelineOf(opened)
      let rows = rt.shellScreenOf().visibleRows()
      let facts = rows.rowOf("State")
      let first = if timeline.isNil or timeline.lines.len == 0: ""
                  else: timeline.lines[0].probeOf
      let activity = if first.len == 0: -1 else: rows.rowOf(first)
      check listed
      check opened == id
      check ready
      check rt.app.welcomeTabs.shownTab.kind == wtkAgentSession
      check facts >= 0
      check first.len > 0
      check activity > facts
      check source.live.following(id)

  test "activity that arrives after the tab opened is drawn":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let rt = newRuntime(200, 50)
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
      defer: source.close()
      rt.wireAgentHarbor(source)
      # Opened as soon as it is listed: most of its events come after.
      let id = server.createSession("arriving probe")
      discard rt.tickUntil(source, proc(): bool = source.listedCount == 1)
      let opened = rt.openFirstListed(source)
      discard rt.tickUntil(source, proc(): bool =
        not source.timelineOf(opened).isNil)
      let revisionAtOpen = source.timelineOf(opened).revision.val
      server.waitForEnd(id)
      rt.tickFor(source, 1500)
      let timeline = source.timelineOf(opened)
      let rows = rt.shellScreenOf().visibleRows()
      let last = if timeline.lines.len == 0: "" else: timeline.lines[^1].probeOf
      check opened == id
      check timeline.revision.val > revisionAtOpen
      check last.len > 0
      # The view follows the end, so the newest line is drawn.
      check rows.rowOf(last) >= 0

  test "closing the tab stops following the session and drops its activity":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("closing probe")
      let rt = newRuntime(200, 50)
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
      defer: source.close()
      rt.wireAgentHarbor(source)
      discard rt.tickUntil(source, proc(): bool = source.listedCount == 1)
      let opened = rt.openFirstListed(source)
      discard rt.tickUntil(source, proc(): bool =
        not source.timelineOf(opened).isNil)
      let followingOpen = source.live.following(id)
      var outcome = RuntimeOutcome()
      rt.closeWelcomeTabAt(rt.app.welcomeTabs.agentTabIndex(opened), outcome)
      discard rt.tickAgentHarbor(source)
      check opened == id
      check followingOpen
      check source.timelineOf(id).isNil
      check not source.live.following(id)

suite "CTF-M3: an Agent Harbor tab's activity takes the keys and the wheel":
  test "a key resolves in the activity while its tab is shown":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("keys probe")
      server.waitForEnd(id)
      let rt = newRuntime(200, 50)
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
      defer: source.close()
      rt.wireAgentHarbor(source)
      discard rt.tickUntil(source, proc(): bool = source.listedCount == 1)
      let opened = rt.openFirstListed(source)
      let ready = rt.tickUntil(source, proc(): bool =
        let t = source.timelineOf(opened)
        not t.isNil and t.state.val == asReady and t.lines.len > 1)
      discard rt.shellScreenOf()
      let timeline = source.timelineOf(opened)
      let path = $rt.scopePath
      let focusBefore = timeline.focus.val
      discard rt.handleToken(Down, 0)
      discard rt.tickAgentHarbor(source)
      let focusAfter = timeline.focus.val
      check ready
      check "sessionActivity" in path
      check focusAfter.len > 0
      check focusAfter != focusBefore

  test "the wheel over the tab scrolls the activity":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("wheel probe")
      server.waitForEnd(id)
      let rt = newRuntime(200, 50)
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
      defer: source.close()
      rt.wireAgentHarbor(source)
      discard rt.tickUntil(source, proc(): bool = source.listedCount == 1)
      let opened = rt.openFirstListed(source)
      discard rt.tickUntil(source, proc(): bool =
        let t = source.timelineOf(opened)
        not t.isNil and t.state.val == asReady and t.lines.len > 0)
      # Drawn once, so the host knows the activity's size.
      let rows = rt.shellScreenOf().visibleRows()
      let timeline = source.timelineOf(opened)
      let followingBefore = timeline.follow.val
      let row = rows.rowOf(timeline.lines[0].probeOf)
      # One notch of the wheel up (SGR 64) over the activity: the probe's
      # few lines fit, nothing is above the first, so the view stays and
      # follows on (a notch over a short list never stops the following).
      discard rt.handleToken("\x1b[<64;20;" & $(row + 1) & "M", 0)
      discard rt.tickAgentHarbor(source)
      let followingAfterUp = timeline.follow.val
      # Read from its first line, one notch down (SGR 65) over the activity
      # follows the end, which is in view: the wheel reached the activity.
      timeline.setFollow(false)
      timeline.readAt(timeline.lines[0].id)
      discard rt.shellScreenOf()
      discard rt.handleToken("\x1b[<65;20;" & $(row + 1) & "M", 0)
      discard rt.tickAgentHarbor(source)
      check row >= 0
      check followingBefore
      check followingAfterUp
      check timeline.follow.val

  test "the page keys in the tab scroll the activity":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("page probe")
      server.waitForEnd(id)
      let rt = newRuntime(200, 50)
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
      defer: source.close()
      rt.wireAgentHarbor(source)
      discard rt.tickUntil(source, proc(): bool = source.listedCount == 1)
      let opened = rt.openFirstListed(source)
      let ready = rt.tickUntil(source, proc(): bool =
        let t = source.timelineOf(opened)
        not t.isNil and t.state.val == asReady and t.lines.len > 0)
      # Drawn once, so the host knows the activity's size.
      discard rt.shellScreenOf()
      let timeline = source.timelineOf(opened)
      let followingBefore = timeline.follow.val
      # `PageUp` over the probe's few lines, which fit: nothing moves.
      discard rt.handleToken("\x1b[5~", 0)
      discard rt.tickAgentHarbor(source)
      let followingAfterUp = timeline.follow.val
      # Read from its first line, `PageDown` follows the end, which is in
      # view: the key resolved in the activity's scope and paged it.
      timeline.setFollow(false)
      timeline.readAt(timeline.lines[0].id)
      discard rt.shellScreenOf()
      discard rt.handleToken("\x1b[6~", 0)
      discard rt.tickAgentHarbor(source)
      check ready
      check followingBefore
      check followingAfterUp
      check timeline.follow.val
