## test_ctf_m13_tui_session_composer.nim -- CTF-M13 (b), the terminal: the
## composer at the foot of an opened Agent Harbor session's tab, and the card
## it holds above it (`ah_tui_session_composer`), and the tab body that puts
## the composer under the activity (`host/agent_harbor_session_composers`).
##
## What is pinned: `Send` and `Stop` are drawn as the inbox page's buttons,
## and a press on each (the canvas's own press, as the story host routes a
## click) hands the session its instruction or asks the server to stop its
## turn, through the viewmodel; `Send` is disabled while nothing is typed and
## `Stop` while a stop is out; what became of each is drawn in its role (a
## refusal in the error role, with the server's reason); the field shows the
## viewmodel's text and is emptied once an instruction was sent. The held
## card draws the inbox's own page of the item that holds the session. The
## tab body leaves the activity the rows above the composer.
##
## No mocks beyond the viewmodels' scripted source: `ScriptedActionSource`
## is the prototypes' source for writes, and its record is what reached it.
## The same actions' dispatch to a real server is tested in
## nim-agents-isonim-viewmodels (`test_live_actions`).

import std/[sequtils, strutils, unittest]
import isonim/core/owner
import nim_agents_isonim_viewmodels
import ../agent_harbor/[ah_tui_canvas, ah_tui_changes_inbox_parts, ah_tui_session_composer]
import ../host/agent_harbor_session_composers
import ../../styles/agent_harbor_palette

const
  Session = "5ca1ab1e-0b09-4b00-8000-00000000b009"
  Width = 60
  Height = 20

proc canvas(): AhCanvas = newAhCanvas(Width, Height, ahPalette(dmDark))

proc draw(vm: SessionComposerVM; c: var AhCanvas): AhNode =
  result = c.node(nil, 0, 0, Width, Height, [("surface", "test")])
  discard c.drawSessionComposer(vm, result, 0, 0, Width)

proc button(root: AhNode; label: string): AhNode =
  root.all("button").filterIt(it.attr("button") == label)[0]

proc pressed(c: AhCanvas; n: AhNode): bool = c.press(n.row, n.col)

proc lines(root: AhNode): seq[(string, string)] =
  for l in root.all("composer-line"):
    result.add (l.attr("role"), l.attr("text"))

suite "the terminal's session composer":
  test "Send hands the session its instruction; the field starts afresh":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let vm = newSessionComposerVM(source, Session)
      var c = canvas()
      var root = vm.draw(c)
      check root.first("session-composer").attr("session-composer") == Session
      check root.button(SessionSendLabel).attr("disabled") == "true"
      check root.button(SessionStopLabel).attr("disabled") == "false"
      check not c.pressed(root.button(SessionSendLabel))   # disabled: no target
      vm.setText("Now add a test for the logger.")
      c = canvas()
      root = vm.draw(c)
      check root.button(SessionSendLabel).attr("disabled") == "false"
      check c.pressed(root.button(SessionSendLabel))
      check source.record == @["send-instruction session=" & Session &
        " text=\"Now add a test for the logger.\""]
      check vm.text.val == ""
      c = canvas()
      root = vm.draw(c)
      check root.lines == @[("success", InstructionSentText)]
      check vm.sessionComposerRows(Width) == FieldRows + 1 + 1 + 1
      disposeRoot()

  test "a refused instruction is drawn in the error role with the reason":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      source.script.setRule(oaSendInstruction, failedWith("delivery_uncertain"))
      let vm = newSessionComposerVM(source, Session)
      vm.setText("go on")
      var c = canvas()
      let root = vm.draw(c)
      check c.pressed(root.button(SessionSendLabel))
      var c2 = canvas()
      let after = vm.draw(c2)
      check after.lines == @[("error", InstructionNotSentPrefix & "delivery_uncertain")]
      check vm.text.val == "go on"                         # kept to send again
      disposeRoot()

  test "Stop asks the server to stop the turn, and is disabled while out":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      source.script.setRule(oaStopSession, neverAnswered())
      let vm = newSessionComposerVM(source, Session)
      var c = canvas()
      let root = vm.draw(c)
      check c.pressed(root.button(SessionStopLabel))
      check source.record == @["stop-session session=" & Session]
      var c2 = canvas()
      let after = vm.draw(c2)
      check after.button(SessionStopLabel).attr("disabled") == "true"
      check after.lines == @[("quiet", StoppingText)]
      disposeRoot()

  test "an empty Send says why and sends nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let vm = newSessionComposerVM(source, Session)
      check not vm.runSessionComposerOperation(SessionComposerSendOperation)
      var c = canvas()
      let root = vm.draw(c)
      check root.lines == @[("error", EmptyInstructionText)]
      check source.record.len == 0
      disposeRoot()

suite "the held card":
  test "the inbox's page of the item that holds the session":
    createRoot proc(disposeRoot: proc()) =
      let f = itemFixture("permission")
      let page = newInboxItemVM(f.source, f.item, f.sessionId)
      page.load()
      var c = newAhCanvas(Width, 40, ahPalette(dmDark))
      let root = c.node(nil, 0, 0, Width, 40, [("surface", "test")])
      let rows = c.drawHeldCard(page, root, 0, 0, Width, 40)
      check rows > 2
      check rows == heldCardRows(page, Width, ahPalette(dmDark))
      check root.first("held").attr("held") == $ikPermissionGate
      check root.first("held-head").attr("held-head") == HeldCardHead
      check root.all("button").anyIt(it.attr("button") == "Allow once")
      page.dispose()
      disposeRoot()

  test "a page that cannot be read takes its notice's rows, not the whole tab":
    createRoot proc(disposeRoot: proc()) =
      let page = newInboxItemVM(newFailingDataSource("the page was refused"),
                                InboxItemRef(id: "item-1"), Session)
      page.load()
      check page.state.val == asError
      # `Waiting for you`, then the title, the reason and Retry.
      let rows = heldCardRows(page, Width, ahPalette(dmDark))
      check rows == 4
      var c = newAhCanvas(Width, rows, ahPalette(dmDark))
      let root = c.node(nil, 0, 0, Width, rows, [("surface", "test")])
      discard c.drawHeldCard(page, root, 0, 0, Width, rows)
      check root.all("button").anyIt(it.attr("button") == "Retry")
      check root.all("error").len == 1
      page.dispose()
      disposeRoot()

  test "a page still loading takes its notice's lines, wrapped where it is narrow":
    createRoot proc(disposeRoot: proc()) =
      let page = newInboxItemVM(newPendingDataSource(), InboxItemRef(id: "item-1"), Session)
      page.load()
      check page.state.val == asLoading
      check heldCardRows(page, Width, ahPalette(dmDark)) == 2
      const Narrow = 20
      let rows = heldCardRows(page, Narrow, ahPalette(dmDark))
      check rows > 2
      var c = newAhCanvas(Narrow, rows, ahPalette(dmDark))
      let root = c.node(nil, 0, 0, Narrow, rows, [("surface", "test")])
      discard c.drawHeldCard(page, root, 0, 0, Narrow, rows)
      let drawn = cellsText(c.grid, rows - 1, 0, Narrow).strip()
      check drawn.len > 0
      check root.first("notice").attr("message").endsWith(drawn)   # the last line, in the card
      page.dispose()
      disposeRoot()

suite "the tab body":
  test "the composer at the foot, the activity in the rows above":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let composers = newTuiSessionComposers(source)
      let vm = composers.composerOf(Session)
      check composers.composerOf(Session) == vm             # kept, not remade
      check composers.composerOf("").isNil
      var c = canvas()
      c.drawSessionTabBody(composers, Session, nil, Width, Height)
      let field = c.grid.cellsText(Height - vm.sessionComposerRows(Width), 1, Width - 2)
      check SessionComposerPlaceholder in field
      check newTuiSessionComposers(nil).composerOf(Session).isNil
      disposeRoot()

  test "the held item, found through the source's inbox, between the activity and the composer":
    createRoot proc(disposeRoot: proc()) =
      # The invented inbox's source serves both the inbox and the item's
      # page, as the live source does.
      let f = itemFixture("permission")
      let composers = newTuiSessionComposers(f.source)
      check composers.inbox.items.len > 0
      let page = composers.heldPageOf(f.sessionId)
      check not page.isNil
      check page.kind == ikPermissionGate
      check composers.heldPageOf(f.sessionId) == page       # same item: kept
      check composers.heldPageOf("a-session-nothing-holds").isNil
      let vm = composers.composerOf(f.sessionId)
      var c = newAhCanvas(Width, 60, ahPalette(dmDark))
      let activityRows = c.drawSessionTabBody(composers, f.sessionId, nil, Width, 60)
      check activityRows == 0                                # no timeline
      let held = c.root.first("held")
      check held.attr("held") == $ikPermissionGate
      let composerTop = 60 - vm.sessionComposerRows(Width)
      check held.row + held.height < composerTop             # above the composer
      check c.root.first("session-composer").row == composerTop
      disposeRoot()

  test "the focused field shows its caret; an unfocused one none":
    createRoot proc(disposeRoot: proc()) =
      let source = newScriptedActionSource()
      let composers = newTuiSessionComposers(source)
      let vm = composers.composerOf(Session)
      var c = canvas()
      c.drawSessionTabBody(composers, Session, nil, Width, Height)
      check c.root.first("focused").isNil
      check composers.runFieldOperation(Session, SessionComposerFocusOperation)
      check composers.typeInto(Session, "hello")
      check composers.runFieldOperation(Session, InputMoveLeft)
      check vm.text.val == "hello"
      var c2 = canvas()
      c2.drawSessionTabBody(composers, Session, nil, Width, Height)
      let field = c2.root.first("focused")
      check not field.isNil
      check field.attr("caret") == "4"
      check composers.focusedInput(Session) == SessionComposerFieldInput
      check composers.runFieldOperation(Session, InputCancel)
      check composers.focusedInput(Session) == ""
      check vm.text.val == "hello"
      disposeRoot()
