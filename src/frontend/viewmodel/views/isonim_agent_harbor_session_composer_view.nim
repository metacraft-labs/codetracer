## The composer at the foot of an opened Agent Harbor session's tab, and the
## card it holds above it (CTF-M13 (b)), over `SessionComposerVM` and
## `InboxItemVM` (nim-agents-isonim-viewmodels).
##
## **The composer** (`renderSessionComposer`), top to bottom:
##
## - the field for the operator's next instruction to the session, the
##   inbox page's text field (`.ah-text-field`), its placeholder `Send the
##   agent an instruction`;
## - `Send` (the filled primary button; disabled while nothing is typed or
##   an instruction is out) and `Stop` (outlined; disabled while a stop is
##   out);
## - what became of the last Send and the last Stop, each in its role
##   (`Sending…` quiet, `Sent` success, `Not sent: <reason>` error), and why
##   a Send sent nothing.
##
## **The held card** (`renderHeldCard`): `Waiting for you` over the page of
## the inbox item that holds the session on the operator, drawn by the
## inbox's own page (`renderAgentHarborInboxItemPage`), so the tab answers a
## question or a permission gate with the same form the inbox does.
##
## Presses are routed (Input-Routing-And-Keymaps.md §5.1): the composer is
## the `sessionComposer` scope (`data-ct-pane`), and `Send` and `Stop` carry
## their operations, bound to the procedure that performs them
## (`element_operations.bindOperation`). The view's one listener is the
## field's text input. Every element a check reads carries its `data-ah-*`
## fact.
##
## One generic proc for every renderer, as the other Agent Harbor views.

import std/strutils

import isonim/core/[signals, computation, batch]
import isonim/dsl/[ui, components]
import ./agent_harbor_session_composer_words
import ./isonim_agent_harbor_inbox_view
import ../input/element_operations
from ../keymap/scope_path import SessionComposerScope

export agent_harbor_session_composer_words

const
  AgentHarborSessionComposerClass* = "agent-harbor-session-composer"
  AgentHarborHeldCardClass* = "agent-harbor-held-card"

proc appendRendered[R, N](r: R; host, child: N) =
  mixin appendChild
  r.appendChild(host, child)

proc renderComposerButton[R, N](r: R; vm: SessionComposerVM; label, operation: string;
                                primary, disabled: bool): N =
  ## `Send` or `Stop`: the inbox page's button, carrying its operation.
  mixin setAttribute
  result = ui(r):
    button(class = (if primary: "ct-button-sm-primary" else: "ct-button-sm-secondary") &
                   " ah-item-action", `data-ah-action` = label):
      text label
  if disabled: r.setAttribute(result, "disabled", "disabled")
  let target = vm
  let op = operation
  r.bindOperation(result, op, proc(press: PressInfo) =
    discard target.runSessionComposerOperation(op))

proc renderLine[R, N](r: R; text, role, fact: string): N =
  ui(r):
    tdiv(class = "ah-item-phase " & roleClass(role), `data-ah-composer-line` = fact):
      text text

proc renderSessionComposer*[R, N](r: R; vm: SessionComposerVM): N =
  ## The composer of `vm`'s session.
  mixin inputValue, setInputValue, clearChildren
  var field, actions, lines: N
  # Read once (untracked): typing never rebuilds the field it types into.
  let typed = untrack(proc(): string = vm.text.val)
  result = ui(r):
    tdiv(class = AgentHarborSessionComposerClass, `data-ct-pane` = SessionComposerScope,
         `data-ah-session` = vm.sessionId):
      textarea(ref = field, class = "ah-text-field", rows = "2",
               placeholder = SessionComposerPlaceholder, `data-ah-input` = "instruction",
               oninput = proc() = vm.setText(r.inputValue(field))):
        text typed
      tdiv(ref = actions, class = "ah-item-actions")
      tdiv(ref = lines, class = "ah-item-status-lines")
  createRenderEffect proc() =
    # The field is emptied once an instruction was sent.
    if vm.text.val.len == 0 and r.inputValue(field).len > 0:
      r.setInputValue(field, "")
  createRenderEffect proc() =
    r.clearChildren(actions)
    r.appendRendered(actions, renderComposerButton[R, N](r, vm, SessionSendLabel,
      SessionComposerSendOperation, true, not vm.canSend))
    r.appendRendered(actions, renderComposerButton[R, N](r, vm, SessionStopLabel,
      SessionComposerStopOperation, false, vm.stopping))
  createRenderEffect proc() =
    r.clearChildren(lines)
    let problem = vm.validation.val
    if problem.len > 0:
      r.appendRendered(lines, renderLine[R, N](r, problem, "error", "validation"))
    let sent = vm.sendLine
    if sent.len > 0:
      r.appendRendered(lines, renderLine[R, N](r, sent, vm.sendLineRole, "send"))
    let stopped = vm.stopLine
    if stopped.len > 0:
      r.appendRendered(lines, renderLine[R, N](r, stopped, vm.stopLineRole, "stop"))

proc renderHeldCard*[R, N](r: R; page: InboxItemVM;
                           ctx = AgentHarborInboxItemContext()): N =
  ## The card of the item that holds the session: its head line and the
  ## inbox's page of it.
  var host: N
  result = ui(r):
    tdiv(ref = host, class = AgentHarborHeldCardClass, `data-ah-held` = $page.kind):
      tdiv(class = "ah-item-section-head"):
        span(class = "ah-item-section-name"):
          text HeldCardHead
  r.appendRendered(host, renderAgentHarborInboxItemPage[R, N](r, page, ctx))
