## test_ctf_m6_tui_session_changes.nim -- CTF-M6: an opened Agent Harbor
## session's changes in the terminal (Agent-Harbor-Front-End.md "A session's
## changes in its tab"): the tab shows its activity first and asks for no
## changes; `c` or a press on `Changes` shows the session's Changes panel,
## read from the server; the panel takes the keys and the wheel; `c` or a
## press on `Activity` returns; closing the tab, or the server removing the
## session, ends the panel; a failed read is said on the status line, and is
## tried again when the changes are shown again.
##
## Through the product's own entry points: `TuiRuntime.handleToken` with the
## bytes a terminal sends for the keys and the mouse, `shellScreenOf` for the
## frame, and `tickAgentHarbor` as the terminal's loop calls it.
##
## Test doubles, and why each is justified:
##
## - `test_support/fake_inbox_harbor` is a fake Agent Harbor server: a real
##   one cannot be told to hold a session with a known change without
##   running an agent, and the released `ah` serves no `/changes` route. Its
##   header says what it serves. What a real server answers is not shown by
##   these cases.
##
## Checks sit outside closures: a `check` inside one records its failure in
## a global and the case still reports OK.

import std/[monotimes, os, sequtils, strutils, times, unittest]
import isonim_tui

import test_support/fake_inbox_harbor
import nim_agents_isonim_viewmodels

import ../app/runtime
import ../app/edit_binding
import codetracer_embed
import ../app/tui_app
import ../app/views/[shell, top_bar]
import ../app/theme/capabilities
import ../../viewmodel/keymap/[editing_keymap, keymap_router]
import ../host/agent_harbor_source
from ../../viewmodel/views/agent_harbor_changes_inbox_words import OpenInEditorLabel
from std/unicode import runeLen
import headless_app/agent_harbor_changes
import headless_app/welcome_tabs

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc newRuntime(height: int): TuiRuntime =
  result = newTuiRuntime(newTuiApp(), caps(), 160, height)
  discard result.enableLayoutBinding()
  result.selectBase(bkVim, ksFlag)
  result.refreshMenuForKeymap()

proc tickUntil(rt: TuiRuntime; source: AgentHarborSource;
               done: proc(): bool; seconds = 15): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard rt.tickAgentHarbor(source)
    if done(): return true
    sleep(10)
  false

proc screen(rt: TuiRuntime): string = rt.shellScreenOf().rows.join("\n")

proc switchRow(rt: TuiRuntime): string =
  ## The first row of the tab's body: the switch line.
  let s = rt.shellScreenOf()
  s.rows[s.agentActivityArea.row]

proc pressAt(rt: TuiRuntime; row, col: int) =
  ## A left press and release (SGR mouse, 1-based).
  for final in ["M", "m"]:
    discard rt.handleToken("\e[<0;" & $(col + 1) & ";" & $(row + 1) & final, 0)

proc pressPart(rt: TuiRuntime; part: SessionPart) =
  let a = rt.shellScreenOf().agentActivityArea
  let at = rt.switchRow.find($part)   # ASCII up to there: a byte is a cell
  if at >= 0: rt.pressAt(a.row, at)

proc wheel(rt: TuiRuntime; down: bool) =
  let a = rt.shellScreenOf().agentActivityArea
  discard rt.handleToken("\e[<" & (if down: "65" else: "64") & ";" & $(a.col + 5) & ";" &
                         $(a.row + 4) & "M", 0)

template withOpenTab(height: int; body: untyped) =
  ## item-a's session opened and shown over a fresh fake: `rt`, `source`,
  ## `id`.
  let fake = startFake()
  defer: fake.stop()
  let rt {.inject.} = newRuntime(height)
  let source {.inject.} = newAgentHarborSource(AgentHarborServerChoice(found: true,
    baseUrl: fake.baseUrl, origin: soConfiguration))
  defer: source.close()
  rt.wireAgentHarbor(source)
  let id {.inject.} = sessionOf("item-a")
  # An open is refused while the listing is read again, which the inbox
  # stream's first answers ask for at a time of their own: tried until taken.
  var why = ""
  let opened = rt.tickUntil(source, proc(): bool =
    why = rt.app.agentHarbor.open(id)
    why == "")
  let loaded = rt.tickUntil(source, proc(): bool =
    let t = source.timelineOf(id)
    not t.isNil and t.state.val == asReady)
  check why == ""
  check opened
  check loaded
  if loaded: body

template withChanges(vm, shown, body: untyped) =
  ## `body` over the Changes panel `shown`, as `vm`; without one the test
  ## fails here, not at the first read of it.
  let vm = shown
  check not vm.isNil
  if not vm.isNil: body

suite "CTF-M6 terminal: an opened session's changes in its tab":
  test "the activity first, with no change read; c shows the changes, read then; c returns":
    withOpenTab(40):
      let before = rt.switchRow
      let readBefore = changesRead().len
      let partBefore = source.partOf(id)
      discard rt.handleToken("c", 0)
      let vm = source.changesOf(id)
      let made = not vm.isNil
      let ready = made and rt.tickUntil(source, proc(): bool = vm.state.val == asReady)
      let shown = rt.screen
      discard rt.handleToken("c", 0)
      let back = source.partOf(id)
      let after = rt.screen
      discard rt.handleToken("c", 0)
      let kept = source.changesOf(id)
      let readTwice = rt.tickUntil(source, proc(): bool =
        changesRead().count("/api/v1/sessions/" & id & "/changes") == 2)
      check partBefore == spActivity
      check "Activity  Changes" in before
      check readBefore == 0
      check made
      check ready
      check ChangedPath in shown
      check "Spec Changes" in shown
      check back == spActivity
      check ChangedPath notin after
      check kept == vm
      # Read at the first showing and again at the second.
      check readTwice

  test "a press on a part's name shows it":
    withOpenTab(40):
      rt.pressPart(spChanges)
      let toChanges = source.partOf(id)
      rt.pressPart(spActivity)
      check toChanges == spChanges
      check source.partOf(id) == spActivity

  test "the changes take the keys and the wheel":
    withOpenTab(40):
      discard rt.handleToken("c", 0)
      withChanges(vm, source.changesOf(id)):
        let ready = rt.tickUntil(source, proc(): bool = vm.state.val == asReady)
        for _ in 1 .. 3: discard rt.handleToken("\e[C", 0)
        let tab = vm.activeTab.val
        discard rt.handleToken("\e[B", 0)
        discard rt.handleToken("\r", 0)
        let read = rt.tickUntil(source, proc(): bool =
          vm.fileDiff(ChangedPath).state == fdLoaded)
        let top = rt.screen
        discard rt.handleToken("\e[6~", 0)
        let paged = rt.screen
        for _ in 1 .. 20: rt.wheel(down = false)
        let wheeledUp = rt.screen
        rt.wheel(down = true)
        let wheeledDown = rt.screen
        check ready
        check tab == rtCode
        check read
        check paged != top
        check wheeledUp != paged
        check wheeledDown != wheeledUp
        check source.partOf(id) == spChanges

  test "closing the tab ends its panel; opened again it shows its activity":
    withOpenTab(40):
      discard rt.handleToken("c", 0)
      let made = not source.changesOf(id).isNil
      discard rt.app.agentHarbor.close(id)
      discard rt.tickAgentHarbor(source)
      let ended = source.changesOf(id)
      discard rt.app.agentHarbor.open(id)
      discard rt.tickAgentHarbor(source)
      check made
      check ended.isNil
      check source.partOf(id) == spActivity

  test "the server removing the session ends its panel":
    withOpenTab(40):
      discard rt.handleToken("c", 0)
      let made = not source.changesOf(id).isNil
      removeSession(id)
      let ended = rt.tickUntil(source, proc(): bool = source.changesOf(id).isNil)
      check made
      check ended
      check source.partOf(id) == spActivity

  test "a failed read is said on the status line; shown again, it is read again":
    withOpenTab(40):
      failChanges.store(true)
      discard rt.handleToken("c", 0)
      let said = rt.tickUntil(source, proc(): bool = ChangesFailure in rt.app.notification)
      withChanges(vm, source.changesOf(id)):
        let settled = rt.tickUntil(source, proc(): bool = vm.state.val == asReady)
        let failed = rt.screen
        failChanges.store(false)
        discard rt.handleToken("c", 0)
        discard rt.handleToken("c", 0)
        let read = rt.tickUntil(source, proc(): bool =
          vm.state.val == asReady and vm.files.len == 1)
        # The panel keeps the tab it was on; the file is in the Code tab.
        for _ in 1 .. 3: discard rt.handleToken("\e[C", 0)
        let shown = rt.screen
        check said
        check settled
        check ChangedPath notin failed
        check read
        check ChangedPath in shown

  test "a file left open is open with its diff when the tab returns to the changes":
    withOpenTab(40):
      discard rt.handleToken("c", 0)
      withChanges(vm, source.changesOf(id)):
        discard rt.tickUntil(source, proc(): bool = vm.state.val == asReady)
        discard rt.handleToken("\e[B", 0)
        discard rt.handleToken("\r", 0)
        let loaded = rt.tickUntil(source, proc(): bool = "LIMIT_1 " in rt.screen)
        discard rt.handleToken("c", 0)
        discard rt.handleToken("c", 0)
        let dropped = "LIMIT_1 " notin rt.screen
        let again = rt.tickUntil(source, proc(): bool = "LIMIT_1 " in rt.screen)
        check loaded
        check dropped
        check again

  test "a press on Open in editor says it is not available yet":
    withOpenTab(40):
      discard rt.handleToken("c", 0)
      withChanges(vm, source.changesOf(id)):
        let ready = rt.tickUntil(source, proc(): bool = vm.state.val == asReady)
        discard rt.handleToken("\e[B", 0)
        discard rt.handleToken("\r", 0)
        discard rt.tickUntil(source, proc(): bool = vm.fileDiff(ChangedPath).state == fdLoaded)
        let rows = rt.shellScreenOf().rows
        var at = (row: -1, col: -1)
        for i, line in rows:
          let col = line.find(OpenInEditorLabel)
          # The label's column in cells: the bytes before it may be marks.
          if col >= 0 and at.row < 0: at = (i, line[0 ..< col].runeLen)
        if at.row >= 0: rt.pressAt(at.row, at.col)
        check ready
        check at.row >= 0
        check rt.app.notification == NotFromChangesYetText
