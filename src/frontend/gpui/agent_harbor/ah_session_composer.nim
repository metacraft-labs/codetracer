## gpui/agent_harbor/ah_session_composer.nim -- CTF-M13 (b): the composer at
## the foot of an opened Agent Harbor session's tab, and the card it holds
## above it, in the GPUI window. The desktop draws the same
## (`viewmodel/views/isonim_agent_harbor_session_composer_view`), over the
## same viewmodels and words (`agent_harbor_session_composer_words`).
##
## **The composer** (`drawSessionComposer`), top to bottom:
##
## - the field for the operator's next instruction (the inbox page's text
##   field, two rows), drawing `SessionComposerVM.text` or its placeholder;
## - `Send` (the filled primary button; disabled while nothing is typed or
##   an instruction is out) and `Stop` (outlined; disabled while a stop is
##   out), each carrying its operation (`SessionComposerSendOperation`,
##   `SessionComposerStopOperation`), performed by
##   `runSessionComposerOperation`;
## - why the last Send sent nothing, and what became of the last Send and
##   Stop, each at the caption size in its role.
##
## **The held card** (`drawHeldCard`): `Waiting for you` over the page of the
## inbox item that holds the session on the operator, drawn by the inbox's
## own page (`drawItemPageBody`), so the tab answers a question or a
## permission gate with the same form the Inbox does.
##
## Presses are routed: the composer's in the `sessionComposer` scope, the
## card's in the Inbox's (`panelPresses`, `inboxPresses`). Every element a
## test reads carries its `data-ah-*` fact, as the desktop view's.
##
## Typing: the host gives a field the keys (`agent_harbor_session_composers`);
## the field then draws a caret where the next key types, its border in the
## action role, and a press on a field asks for its focus.

import isonim_gpui/renderer
import nim_agents_isonim_viewmodels/agent_harbor/inbox_item_vm
import ../../viewmodel/views/agent_harbor_session_composer_words
import ../../viewmodel/views/agent_harbor_changes_inbox_words
import ../../viewmodel/views/agent_harbor_changes_inbox_palette
from ../../viewmodel/keymap/scope_path import SessionComposerScope
import ./[ah_theme, ah_changes_inbox_parts, ah_inbox_panel]

export agent_harbor_session_composer_words

const
  FieldRows = 2
  FieldPx = FieldRows * ShortLinePx + 14   ## `textField`'s height for two rows
  PartGapPx = 6                            ## between the composer's parts
  LineGapPx = 4                            ## between two status lines
  HeldHeadPx = ShortLinePx                 ## `Waiting for you`
  HeldMinPagePx = 60
    ## A page that is not ready yet draws its notice in this much.
  SessionComposerFocusAnswerOperation* = "session-composer.focus-answer"
    ## A press on the held card's answer field: it takes the keys (a press's
    ## own operation, bound to no key).

proc composerLines(vm: SessionComposerVM): seq[tuple[text, role, fact: string]] =
  ## The status lines, in order: why the last Send sent nothing, the Send's
  ## state, the Stop's.
  let problem = vm.validation.val
  if problem.len > 0: result.add (problem, "error", "validation")
  let sent = vm.sendLine
  if sent.len > 0: result.add (sent, vm.sendLineRole, "send")
  let stopped = vm.stopLine
  if stopped.len > 0: result.add (stopped, vm.stopLineRole, "stop")

proc sessionComposerPx*(vm: SessionComposerVM; widthPx: int): int =
  ## How tall `drawSessionComposer` draws `vm` at `widthPx`.
  if vm.isNil: return 0
  result = FieldPx + PartGapPx + ControlPx
  let lines = vm.composerLines
  if lines.len > 0:
    result += PartGapPx
    for i, l in lines:
      if i > 0: result += LineGapPx
      result += ShortLinePx * textRows(l.text, CaptionPx, widthPx)

proc heldCardPx*(p: AhPalette; page: InboxItemVM; widthPx: int;
                 ctx = AgentHarborInboxItemContext()): int =
  ## How tall `drawHeldCard` draws `page` at `widthPx` (0 with no page).
  if page.isNil: return 0
  HeldHeadPx + LineGapPx + max(itemPagePx(p, page, ctx, widthPx), HeldMinPagePx)

proc sessionFootPx*(p: AhPalette; composer: SessionComposerVM; held: InboxItemVM;
                    widthPx, gapPx: int; heldCtx = AgentHarborInboxItemContext()): int =
  ## How tall a session tab's foot draws, `widthPx` wide: the held card over
  ## the composer, `gapPx` apart (0 with neither).
  if widthPx <= 0: return 0
  result = sessionComposerPx(composer, widthPx)
  let heldPx = heldCardPx(p, held, widthPx, heldCtx)
  if heldPx > 0: result += heldPx + (if result > 0: gapPx else: 0)

proc findFact(node: GpuiElement; name: string): GpuiElement =
  ## The first element under `node` carrying the fact `name`, depth first.
  if node.isNil: return nil
  if getAttribute(node, "data-ah-" & name).len > 0: return node
  for i in 0 ..< childCount(node):
    let found = findFact(nthChild(node, i), name)
    if not found.isNil: return found

proc drawCaret(r: GpuiRenderer; field: GpuiElement; p: AhPalette; text: string;
               caret: int) =
  ## `field` as the field with the keys: its text on one line with a caret
  ## before the byte `caret`, its border in the action role. (A focused
  ## field shows what is typed, never its placeholder.)
  r.clearChildren(field)
  r.setStyle(field, "border-color", p.action)
  r.tag(field, "focused", "true")
  let at = clamp(caret, 0, text.len)
  let line = r.box(pairs = [("items", "center"), ("min-width", "0px"),
                            ("flex-shrink", "0"), ("height", $ShortLinePx & "px")])
  if at > 0: r.appendChild(line, r.text(text[0 ..< at], BodyPx, p.textBody, shrink = false))
  let mark = r.box(pairs = [("width", "1px"), ("height", $ShortLinePx & "px"),
                            ("background", p.textBody), ("flex-shrink", "0")])
  r.tag(mark, "caret", $at)
  r.appendChild(line, mark)
  if at < text.len: r.appendChild(line, r.text(text[at .. ^1], BodyPx, p.textBody,
                                               shrink = false))
  r.appendChild(field, line)

proc composerButton(r: GpuiRenderer; p: AhPalette; vm: SessionComposerVM;
                    label, operation: string; primary, disabled: bool): GpuiElement =
  let target = vm
  let op = operation
  result = r.actionButton(p, changesInboxInks(p.mode), label, primary, op,
                          proc() = discard target.runSessionComposerOperation(op),
                          disabled = disabled)
  r.tag(result, "action", label)

proc drawSessionComposer*(r: GpuiRenderer; host: GpuiElement; vm: SessionComposerVM;
                          p: AhPalette; widthPx: int; press: PanelPress = nil;
                          caret = -1; onFieldPress: proc() = nil) =
  ## Appends the composer of `vm`'s session to `host`, `widthPx` wide. Its
  ## presses go through `press` (the base keymap's route in the
  ## `sessionComposer` scope when nil). With the keys, its field draws a
  ## caret at `caret` (-1: the field does not have them); a press on the
  ## field runs `onFieldPress` (the host gives it the keys).
  if vm.isNil: return
  let route = if press.isNil: panelPresses(SessionComposerScope) else: press
  let ink = changesInboxInks(p.mode)
  let root = r.box(column = true, pairs = [("gap", $PartGapPx & "px"),
                                           ("flex-shrink", "0"), ("min-width", "0px")])
  r.tag(root, "pane", SessionComposerScope)
  r.tag(root, "session", vm.sessionId)
  r.tag(root, "surface", "agent-harbor-session-composer")
  let field = r.textField(p, ink, vm.text.val, SessionComposerPlaceholder, false,
                          rows = FieldRows)
  r.tag(field, "input-role", "instruction")
  if caret >= 0: r.drawCaret(field, p, vm.text.val, caret)
  r.appendChild(root, field)
  drawingWith(route):
    if not onFieldPress.isNil:
      r.pressable(field, SessionComposerFocusOperation, onFieldPress)
    let buttons = [
      FlowItem(el: r.composerButton(p, vm, SessionSendLabel, SessionComposerSendOperation,
                                    true, not vm.canSend),
               widthPx: actionButtonPx(SessionSendLabel)),
      FlowItem(el: r.composerButton(p, vm, SessionStopLabel, SessionComposerStopOperation,
                                    false, vm.stopping),
               widthPx: actionButtonPx(SessionStopLabel))]
    let row = r.flowLines(buttons, widthPx, 6, ControlPx, 6)
    r.tag(row, "actions", $buttons.len)
    r.appendChild(root, row)
  let lines = vm.composerLines
  if lines.len > 0:
    let box = r.box(column = true, pairs = [("gap", $LineGapPx & "px"), ("flex-shrink", "0")])
    for l in lines:
      let t = r.wrapping(l.text, CaptionPx, ShortLinePx, p.roleInk(ink, l.role))
      r.tag(t, "composer-line", l.fact)
      r.tag(t, "composer-line-text", l.text)
      r.tag(t, "role", l.role)
      r.appendChild(box, t)
    r.appendChild(root, box)
  r.appendChild(host, root)

proc drawHeldCard*(r: GpuiRenderer; host: GpuiElement; page: InboxItemVM; p: AhPalette;
                   widthPx: int; ctx = AgentHarborInboxItemContext();
                   press: PanelPress = nil; answerCaret = -1;
                   onAnswerPress: proc() = nil) =
  ## Appends the card of the item that holds the session to `host`: its head
  ## line and the Inbox's page of it, `widthPx` wide. Its presses go through
  ## `press` (the base keymap's Inbox route when nil). With the keys, the
  ## page's answer field draws a caret at `answerCaret` (-1: it does not have
  ## them); a press on it runs `onAnswerPress` (the host gives it the keys).
  if page.isNil: return
  let card = r.box(column = true, pairs = [("gap", $LineGapPx & "px"),
                                           ("flex-shrink", "0"), ("min-width", "0px")])
  r.tag(card, "held", $page.kind)
  let head = r.text(HeldCardHead, CaptionPx, p.textLabel, bold = true)
  r.tag(head, "held-head", HeldCardHead)
  r.appendChild(card, head)
  let body = r.box(column = true, pairs = [("flex-shrink", "0"), ("min-width", "0px")])
  drawingWith(if press.isNil: inboxPresses(nil, page) else: press):
    r.drawItemPageBody(p, page, ctx, body, widthPx)
    let answer = findFact(body, "answer-field")
    if not answer.isNil:
      if answerCaret >= 0: r.drawCaret(answer, p, page.text.val, answerCaret)
      if not onAnswerPress.isNil:
        r.pressable(answer, SessionComposerFocusAnswerOperation, onAnswerPress)
  r.appendChild(card, body)
  r.appendChild(host, card)
