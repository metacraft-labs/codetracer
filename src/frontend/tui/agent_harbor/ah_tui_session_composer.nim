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

proc drawSessionComposer*(c: var AhCanvas; vm: SessionComposerVM; parent: AhNode;
                          row, col, width: int): int =
  ## The composer of `vm`'s session from (`row`, `col`), `width` cells wide.
  ## Returns the rows it takes (`sessionComposerRows`).
  let n = c.node(parent, row, col, width, vm.sessionComposerRows(width),
                 [("session-composer", vm.sessionId)])
  var r = row
  r += c.drawTextField(n, r, col, width, vm.text.val, SessionComposerPlaceholder, false)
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
  ## page, measured by drawing the page once aside.
  const Aside = 400
  var scratch = newAhCanvas(width, Aside, p)
  1 + scratch.drawItemPageBody(page, ctx, nil, 0, 0, width, Aside, scratch.p3Grounds.panel)

proc drawHeldCard*(c: var AhCanvas; page: InboxItemVM; parent: AhNode;
                   row, col, width, height: int;
                   ctx = AgentHarborInboxItemContext()): int =
  ## The card of the item that holds the session: `Waiting for you`, then the
  ## inbox's page of it, in at most `height` rows. Returns the rows it takes.
  if height <= 0: return 0
  let n = c.node(parent, row, col, width, height, [("held", $page.kind)])
  discard c.put(row, col, elide(HeldCardHead, width), c.p.textLabel, bold = true)
  discard c.node(n, row, col, width, 1, [("held-head", HeldCardHead)])
  if height == 1: return 1
  1 + c.drawItemPageBody(page, ctx, n, row + 1, col, width, height - 1, c.p3Grounds.panel)
