## CTF-M3 slice 3b, the terminal: Agent Harbor sessions in CodeTracer's one
## tab strip (manager decision D88), opened from the session list the top
## bar's item opens (operator decision, 2026-11-26: only sessions the
## operator opens get a tab).
##
## Through the product's own entry points: `TuiRuntime.handleToken` with the
## bytes a terminal sends (an SGR mouse press and release on the item, the
## menu's keys), `shellScreenOf` for the frame. The Agent Harbor side is a
## private, real `ah server` (nim-agent-harbor's `testing/real_server`); the
## host source is the one the terminal builds (`agent_harbor_source`), and
## the test calls `tickAgentHarbor` as the terminal's loop does. No mocks.
##
## When no `ah` binary is available the cases are skipped with the reason
## printed. Slice 3d's case (the last suite) needs no server; its header says
## why it reads a snapshot listing instead.

import std/[monotimes, os, sequtils, strutils, times, unittest]

import nim_agent_harbor
import nim_agent_harbor/testing/real_server
import nim_agents_isonim_viewmodels

import ../app/runtime
import ../app/edit_binding
import codetracer_embed
import ../app/tui_app
import ../app/agent_harbor_hooks
import ../app/views/shell
import ../app/views/top_bar
import ../app/theme/capabilities
import ../../viewmodel/keymap/[editing_keymap, keymap_router]
import ../host/agent_harbor_source
import headless_app/welcome_tabs
import headless_app/pane_clicks
import test_support/agent_harbor_thin_fleet
import isonim/core/owner

const
  apiKey = "codetracer-tui-strip-key"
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

proc barRow(rt: TuiRuntime): int =
  ## The top bar's row: 0, or below the rows its tabs spilled onto when the
  ## line is too narrow for them (CTF-M3 slice 4e).
  rt.shellScreenOf().topBarLayout.barRow

proc row0(rt: TuiRuntime): string =
  ## The top bar's text, with the rows of tabs above it: every row down to
  ## the bar's own.
  let screen = rt.shellScreenOf()
  screen.rows[0 .. screen.topBarLayout.barRow].join("\n")

proc tickUntil(rt: TuiRuntime; source: AgentHarborSource;
               done: proc(): bool; seconds = 30): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard rt.tickAgentHarbor(source)
    if done(): return true
    sleep(20)
  false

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

let binary = serverBinary()

template needsServer(body: untyped) =
  if binary.len == 0:
    echo "SKIPPED: no Agent Harbor server binary: AH_SERVER_BIN is unset"
    skip()
  else:
    body

suite "CTF-M3: Agent Harbor sessions in the terminal's tab strip":
  test "the item opens the session list; a chosen session gets a tab; closing returns it":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      gitRepo(server.root / "repo")
      let creator = newHarborClient(server.baseUrl, nativeTransport(),
        apiKeyAuth(apiKey))
      var ids: seq[string]
      for i in 0 ..< 2:
        ids.add creator.createTask(probeTask(server.root / "repo",
          "strip probe " & $i)).sessionIds[0]
      let rt = newRuntime(200, 40)
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
      defer: source.close()
      rt.wireAgentHarbor(source)

      let listed = rt.tickUntil(source, proc(): bool = source.listedCount == 2)
      let rowBefore = rt.row0()
      let col = rt.itemCol()
      rt.click(rt.barRow, col)
      let menuOpen = rt.app.contextMenu.open
      let menuKind = rt.app.contextMenu.menu.kind
      let menuLabels = rt.app.contextMenu.menu.entries.mapIt(it.label)
      let firstId = rt.app.contextMenu.menu.entries[0].value
      # Choose the first entry from the keyboard.
      if rt.app.contextMenu.selected < 0: discard rt.handleToken(Down, 0)
      discard rt.handleToken(Enter, 0)
      discard rt.tickAgentHarbor(source)
      let menuClosed = not rt.app.contextMenu.open
      let shown = rt.app.welcomeTabs.shownTab
      let rowOpened = rt.row0()
      let body = rt.shellScreenOf().visibleRows().join("\n")
      let tabsAfterOpen = source.strip.tabs.mapIt(it.id)

      # Close it through the strip's close control (its index in the strip).
      let at = rt.app.welcomeTabs.agentTabIndex(firstId)
      let stripIndex = rt.app.shell.stripTabsOf(rt.app.welcomeTabs).len -
                       rt.app.welcomeTabs.tabs.len + at
      var outcome = RuntimeOutcome()
      rt.closeWelcomeTabAt(at, outcome)
      discard rt.tickAgentHarbor(source)
      let rowClosed = rt.row0()

      check listed
      check "[2 Agent Harbor sessions]" in rowBefore
      check col >= 0
      check menuOpen
      check menuKind == cmkAgentHarborSessions
      check menuLabels.len == 2
      check "strip probe 0" in menuLabels or "strip probe 1" in menuLabels
      check firstId in ids
      check menuClosed
      check shown.kind == wtkAgentSession
      check shown.agentSessionId == firstId
      check tabsAfterOpen == @[firstId]
      check "[1 Agent Harbor session]" in rowOpened
      check "Session" in body and firstId in body
      check "State" in body
      check stripIndex >= 0
      check rt.app.welcomeTabs.agentTabIndex(firstId) == -1
      check source.strip.tabs.len == 0
      check "[2 Agent Harbor sessions]" in rowClosed

  test "in Edit mode under the CUA base, as the shipped binary starts, the item opens the list":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      gitRepo(server.root / "repo")
      let creator = newHarborClient(server.baseUrl, nativeTransport(),
        apiKeyAuth(apiKey))
      discard creator.createTask(probeTask(server.root / "repo", "edit probe"))
      let app = newTuiApp()
      app.modes = initModeRegister(pmEdit)
      app.editSession = newEditSession(bkCua)
      let rt = newTuiRuntime(app, caps(), 200, 40)
      discard rt.enableLayoutBinding()
      rt.refreshMenuForKeymap()
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
      defer: source.close()
      rt.wireAgentHarbor(source)
      let listed = rt.tickUntil(source, proc(): bool = source.listedCount == 1)
      let col = rt.itemCol()
      rt.click(rt.barRow, col + 1)
      let menuOpen = rt.app.contextMenu.open
      let menuKind = rt.app.contextMenu.menu.kind
      if rt.app.contextMenu.selected < 0: discard rt.handleToken(Down, 0)
      discard rt.handleToken(Enter, 0)
      discard rt.tickAgentHarbor(source)
      let rowOpened = rt.row0()
      let screen = rt.shellScreenOf()
      let bodyRows = screen.visibleRows()
      # D91: the editor's tab first, then the Agent Harbor tab, with its
      # close control.
      var tabSegs: seq[TopBarSegment]
      for seg in screen.topBarLayout.segments:
        if seg.part == tpTab: tabSegs.add seg
      let editorFirst = tabSegs.len == 2 and "Editor" in rowOpened and
        rowOpened.find("Editor") < rowOpened.find("edit probe")
      # Back to the editor: the agent tab stays, its view goes.
      rt.click(rt.barRow, tabSegs[0].col + 1)
      let backToEditor = not rt.app.welcomeTabs.welcomeShown and
        rt.app.welcomeTabs.tabs.len == 1 and
        not rt.shellScreenOf().visibleRows().join("\n").contains("Started in") and
        not rt.app.agentSessionViewOf().shown
      # And to the agent tab again.
      rt.click(rt.barRow, tabSegs[1].col + 1)
      let agentAgain = rt.app.agentSessionViewOf().shown
      let closeCol = tabSegs[1].col + tabSegs[1].width - 2
      rt.click(rt.barRow, closeCol)
      discard rt.tickAgentHarbor(source)
      let rowClosed = rt.row0()
      check listed
      check col >= 0
      check menuOpen
      check menuKind == cmkAgentHarborSessions
      check "edit probe" in rowOpened
      check editorFirst
      check backToEditor
      check agentAgain
      check "[1 Agent Harbor session]" notin rowOpened
      check closeCol > 0
      # Nothing of the panes shows through the session's view.
      check bodyRows.allIt("No build has run" notin it)
      check rt.app.welcomeTabs.tabs.len == 0
      check "edit probe" notin rowClosed
      check "[1 Agent Harbor session]" in rowClosed

  test "a narrow top bar keeps the item":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      gitRepo(server.root / "repo")
      let creator = newHarborClient(server.baseUrl, nativeTransport(),
        apiKeyAuth(apiKey))
      for i in 0 ..< 3:
        discard creator.createTask(probeTask(server.root / "repo",
          "narrow probe " & $i))
      let app = newTuiApp()
      app.modes = initModeRegister(pmEdit)
      app.editSession = newEditSession(bkCua)
      # 92 cells: at 100 cells or less the opened session's tab is drawn on
      # a row above the bar, which moves down by it (CTF-M3 slice 4e), so the
      # row read and pressed is the bar's (`barRow`). Before that move the
      # item's full label did not fit here and it was drawn short. The
      # row has lost its session header (agents, "the TUI follows the
      # desktop") and Edit mode has its own, shorter toolbar, so the full
      # label fits down to 99 cells (measured 2026-12-01 at 124: a 25-cell
      # gap with `[2 Agent Harbor sessions]` drawn).
      let rt = newTuiRuntime(app, caps(), 92, 40)
      discard rt.enableLayoutBinding()
      rt.refreshMenuForKeymap()
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
      defer: source.close()
      rt.wireAgentHarbor(source)
      discard rt.tickUntil(source, proc(): bool = source.listedCount == 3)
      rt.click(rt.barRow, rt.itemCol() + 1)
      discard rt.handleToken(Down, 0)
      discard rt.handleToken(Enter, 0)
      discard rt.tickAgentHarbor(source)
      let row = rt.row0()
      let col = rt.itemCol()
      rt.click(rt.barRow, col + 1)
      let menuOpen = rt.app.contextMenu.open
      check "narrow probe" in row
      # The item stays on the bar. With the session's tab moved to its row,
      # the line has room again for the item's whole label at 92 cells; in
      # either form it is there.
      checkpoint "rows: " & row
      check "[2 AH]" in row or "[2 Agent Harbor sessions]" in row
      check col >= 0
      check menuOpen

  test "with no Agent Harbor server the terminal draws nothing of it":
    let rt = newRuntime(200, 40)
    let source = newAgentHarborSource(AgentHarborServerChoice(found: false))
    rt.wireAgentHarbor(source)
    discard rt.tickAgentHarbor(source)
    check source.isNil
    check not rt.app.agentHarbor.installed
    check rt.itemCol() == -1
    check "agent harbor" notin rt.row0().toLowerAscii

# CTF-M3 slice 3d: what the terminal's session list calls each session, and
# its order. The listing is the invented one every host's 3d test reads
# (`test_support/agent_harbor_thin_fleet`): prompts withheld, one session
# waiting for input. A real `ah server` cannot be made to withhold a prompt
# or to wait for input on demand, so the host source's strip loads from that
# listing through the viewmodels' snapshot source instead of its live one.
# The source is not ticked (it has no live source to pump); everything else,
# from `wireAgentHarbor` and the item's words to the click on the item and
# the drawn frame, is the terminal's product code.
suite "CTF-M3 slice 3d: the terminal's session list":
  test "each session is called by the next thing known of it, needing input first, then running":
    createRoot proc(disposeRoot: proc()) =
      let strip = newSessionTabStripVM(newSnapshotDataSource(thinFleetSnapshot()),
                                       tabs = tsOpenedOnly)
      strip.load()
      let source = AgentHarborSource(strip: strip)
      let rt = newRuntime(200, 40)
      rt.wireAgentHarbor(source)
      rt.app.agentHarborItem = source.itemLabel
      rt.app.agentHarborItemShort = source.itemShortLabel
      rt.click(rt.barRow, rt.itemCol())
      let open = rt.app.contextMenu.open
      let labels = rt.app.contextMenu.menu.entries.mapIt(it.label)
      let frame = rt.shellScreenOf().visibleRows()
      var drawnAt: seq[int]
      for label in ThinFleetLabelsInListOrder:
        var row = -1
        for i, line in frame:
          if label in line: row = i
        drawnAt.add row
      strip.dispose()
      disposeRoot()

      check open
      check labels == @ThinFleetLabelsInListOrder
      check drawnAt.allIt(it >= 0)
      for i in 1 ..< drawnAt.len:
        check drawnAt[i - 1] < drawnAt[i]
