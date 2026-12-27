## tui/agent_harbor/ah_tui_session_composer.nim -- CTF-M13 (b), the terminal:
## the composer at the foot of an opened Agent Harbor session's tab, and the
## card it holds above it.
##
## The same composer the desktop draws (`viewmodel/views/
## isonim_agent_harbor_session_composer_view`), over the same
## `SessionComposerVM` and words (`agent_harbor_session_composer_words`), top
## to bottom:
##
## - the field for the operator's next instruction to the session, the
##   inbox page's field (`drawTextField`), its placeholder `Send the agent an
##   instruction`; it shows what the viewmodel holds;
## - `Send` (the filled primary button; disabled while nothing is typed or
##   an instruction is out) and `Stop` (disabled while a stop is out), a
##   press on each running its operation (`runSessionComposerOperation`);
## - what became of the last Send and the last Stop, each in its role's ink,
##   and why a Send sent nothing.
##
## **The held card** (`drawHeldCard`): `Waiting for you` over the page of the
## inbox item that holds the session on the operator, drawn by the inbox's
## own page (`drawItemPageBody`), between the activity and the composer.
##
## Every part a test reads carries a fact: `session-composer` (the session
## id) on the composer, `input` on the field, `button` on each button,
## `composer-line` with its `role` on each line, `held` (the item's kind) on
## the card.

import std/unicode except strip
import nim_agents_isonim_viewmodels
import ../../viewmodel/views/[agent_harbor_session_composer_words,
                              agent_harbor_changes_inbox_words,
                              agent_harbor_changes_inbox_palette]
import ./[ah_tui_canvas, ah_tui_changes_inbox_parts, ah_tui_inbox_panel]

export agent_harbor_session_composer_words

type
  ComposerLine = tuple[text, role, fact: string]

proc composerLines(vm: SessionComposerVM): seq[ComposerLine] =
  ## Why the last Send sent nothing, then what became of the last Send and
  ## the last Stop, in that order (as the desktop draws them).
  let problem = vm.validation.val
  if problem.len > 0: result.add (problem, "error", "validation")
  let sent = vm.sendLine
  if sent.len > 0: result.add (sent, vm.sendLineRole, "send")
  let stopped = vm.stopLine
  if stopped.len > 0: result.add (stopped, vm.stopLineRole, "stop")

proc buttonRows(width: int): int =
  ## `Send` and `Stop` share a row a cell apart where it holds both.
  if buttonCells(SessionSendLabel) + 1 + buttonCells(SessionStopLabel) <= width: 1
  else: 2

proc sessionComposerRows*(vm: SessionComposerVM; width: int): int =
  ## The rows `drawSessionComposer` takes `width` cells wide: the field, a
  ## row apart, the buttons, then one row per line.
  FieldRows + 1 + buttonRows(width) + vm.composerLines.len

proc composerPress(vm: SessionComposerVM; operation: string): proc() =
  ## A button's press: a proc of its own so each closure owns its operation.
  result = proc() = discard vm.runSessionComposerOperation(operation)

proc drawCaret*(c: var AhCanvas; field: AhNode; text: string; caret: int) =
  ## The caret of a focused field (`field`, as `drawTextField` drew it) at
  ## byte `caret` of `text`: the cell it is on drawn in reverse (the body ink
  ## as its ground), and the field's first column in the action ink, its
  ## focused look. Tags the field `focused` and `caret`.
  if field.isNil or field.width < 3: return
  let inner = field.width - 2
  let at = max(0, min(caret, text.len))
  let before = wrapCells(text[0 ..< at], inner)
  var line = if before.len == 0: 0 else: before.len - 1
  var cell = if before.len == 0: 0 else: widthOf(before[^1])
  if cell >= inner:
    inc line
    cell = 0
  line = min(line, field.height - 1)
  var under = " "
  if at < text.len:
    let next = text.runeLenAt(at)
    under = text[at ..< min(text.len, at + next)]
  let g = c.p3Grounds
  discard c.put(field.row + line, field.col + 1 + cell, under, g.field, bg = c.p.textBody)
  for r in 0 ..< field.height:
    discard c.put(field.row + r, field.col, " ", c.p.action, bg = c.p.action)
  field.tag("focused", "true")
  field.tag("caret", $at)

proc drawSessionComposer*(c: var AhCanvas; vm: SessionComposerVM; parent: AhNode;
                          row, col, width: int; caret = -1): int =
  ## The composer of `vm`'s session from (`row`, `col`), `width` cells wide;
  ## with `caret` (a byte offset into the typed text), its field has the
  ## focus and shows the caret there. Returns the rows it takes
  ## (`sessionComposerRows`).
  let n = c.node(parent, row, col, width, vm.sessionComposerRows(width),
                 [("session-composer", vm.sessionId)])
  var r = row
  r += c.drawTextField(n, r, col, width, vm.text.val, SessionComposerPlaceholder, false)
  if caret >= 0: c.drawCaret(n.children[^1], vm.text.val, caret)
  inc r
  r += c.drawButtons(n, r, col, width, @[
    AhButton(label: SessionSendLabel, primary: true, disabled: not vm.canSend,
             press: composerPress(vm, SessionComposerSendOperation)),
    AhButton(label: SessionStopLabel, primary: false, disabled: vm.stopping,
             press: composerPress(vm, SessionComposerStopOperation))])
  for line in vm.composerLines:
    discard c.put(r, col, elide(line.text, width), c.p.roleInk(c.inks, line.role))
    discard c.node(n, r, col, width, 1, [("composer-line", line.fact), ("role", line.role),
                                         ("text", line.text)])
    inc r
  r - row

proc heldCardRows*(page: InboxItemVM; width: int; p: AhPalette;
                   ctx = AgentHarborInboxItemContext()): int =
  ## The rows `drawHeldCard` takes `width` cells wide: its head line and the
  ## page, measured by drawing the page once aside. A page that is loading or
  ## could not be read draws its notice centred in whatever it is given, so
  ## then the notice's own rows count, and the activity keeps the rest.
  const Aside = 400
  var scratch = newAhCanvas(width, Aside, p)
  let pageRows = scratch.drawItemPageBody(page, ctx, nil, 0, 0, width, Aside,
                                          scratch.p3Grounds.panel)
  if page.state.val == asReady: return 1 + pageRows
  let notice = scratch.root.first("notice")
  if notice.isNil: return 2
  # An error block's parts are nodes; a plain notice is its message, wrapped.
  if notice.children.len == 0:
    return 1 + noticeLines(notice.attr("message"), width).len
  var first = Aside
  var past = 0
  for part in notice.children:
    first = min(first, part.row)
    past = max(past, part.row + part.height)
  1 + past - first

proc drawHeldCard*(c: var AhCanvas; page: InboxItemVM; parent: AhNode;
                   row, col, width, height: int;
                   ctx = AgentHarborInboxItemContext(); caret = -1): int =
  ## The card of the item that holds the session: `Waiting for you`, then the
  ## inbox's page of it, in at most `height` rows; with `caret`, its answer
  ## field has the focus and shows the caret there. Returns the rows it
  ## takes.
  if height <= 0: return 0
  let n = c.node(parent, row, col, width, height, [("held", $page.kind)])
  discard c.put(row, col, elide(HeldCardHead, width), c.p.textLabel, bold = true)
  discard c.node(n, row, col, width, 1, [("held-head", HeldCardHead)])
  if height == 1: return 1
  result = 1 + c.drawItemPageBody(page, ctx, n, row + 1, col, width, height - 1,
                                  c.p3Grounds.panel)
  if caret >= 0:
    let answer = n.first("answer-field")
    if not answer.isNil and answer.children.len > 0:
      c.drawCaret(answer.children[^1], page.text.val, caret)

proc hasAnswerField*(page: InboxItemVM; width: int; p: AhPalette): bool =
  ## Whether the page, as the card draws it, has an answer field to type
  ## into (a question's, a feedback request's); drawn once aside.
  var scratch = newAhCanvas(width, 400, p)
  let root = scratch.node(nil, 0, 0, width, 400)
  discard scratch.drawItemPageBody(page, AgentHarborInboxItemContext(), root, 0, 0, width,
                                   400, scratch.p3Grounds.panel)
  not root.first("answer-field").isNil
