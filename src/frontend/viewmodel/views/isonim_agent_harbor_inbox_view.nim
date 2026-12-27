## IsoNim views of the operator's Agent Harbor inbox: the Inbox panel over
## `InboxVM` and an item's page over `InboxItemVM` (nim-agents-isonim-viewmodels
## `inbox_vm`, `inbox_item_vm`).
##
## **The Inbox panel**, an INBOX LIST pattern, top to bottom:
##
## - the header strip (`.ah-fleet-head`): `INBOX`, whose inbox it is (the
##   host's context), and the counts (`3 waiting · 1 blocked`), its title
##   the inbox control's (`3 tasks need input`);
## - the Previous / Next group: `←  3 of 5  →  Auto-switch: off`, and at a
##   narrow width the arrows and `Auto: off` without the position, the
##   disabled arrows in the disabled colour (the wording of the initiative
##   bar's group). Previous and Next ask the viewmodel, which asks the source's
##   cursor; this view keeps no order and no stack;
## - `Incomplete: <server> could not be read (<reason>)` for each server the
##   inbox could not read;
## - one row per item, in the server's order, never re-sorted: the kind's
##   mark, the session's label, the priority and warmth chips, the age; the
##   kind's words and, for an item whose agent died, who holds it; the
##   server's one-line explanation, as served. Rows from another server are
##   headed by the server's name where the run of its rows starts, so the
##   order stays the server's. The row of the item on screen is a selection
##   (the raised fill with the action-colour inset bar);
## - with the viewmodel's pages on (`showPages`), the item on screen's page
##   under the rows, headed by the explanation strip while it was reached
##   through Previous or Next.
##
## **An item's page**, an ITEM PAGE pattern: what the agent asks or reports
## and the form that answers it -- a question (free form, single or multiple
## choice, a confirmation), an ended turn's last reply and the next
## instruction, a permission request's options, queued sudo and network
## approvals, a login request, a feedback request of each type, a manager's
## draft, the executive summary first for a session the operator no longer
## remembers. Its answer state (submitting, `Answer sent; waiting for the
## agent to continue.`, `Failed to submit answer`) and the reason a press
## sent nothing are the viewmodel's.
##
## **Cardless.** Rows and the page are on the panel's ground: no border, box
## or background around an item (`agent_harbor_inbox.styl`).
## A form's first action is the filled primary button and the others are
## outlined, as the Agent Activity pane's permission buttons.
##
## **Writes.** Every press (an answer, a decision, a draft, a priority, a
## cancelled login) calls the viewmodel, which validates it and sends it
## through the data source's `submitAction` and nothing else. A sudo
## password is handed to the viewmodel as it is typed and is never drawn
## back.
##
## Every element a host test reads carries its fact (`data-ah-*`).

import std/strutils

import isonim/core/[signals, computation, batch]
import isonim/dsl/[ui, components]
import ./ah_cut_text

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import nim_agents/agent_harbor/fleet_records
import nim_agents_isonim_viewmodels/agent_harbor/[inbox_vm, inbox_item_vm]
import ./agent_harbor_changes_inbox_words
import ./agent_harbor_dropdown_view
import ../input/element_operations
from ../keymap/scope_path import InboxPanelScope

export signals, computation, components, inbox_vm, inbox_item_vm,
  agent_harbor_changes_inbox_words

const
  AgentHarborInboxClass* = "component-container agent-harbor-inbox"
  AgentHarborInboxItemClass* = "component-container agent-harbor-inbox-item"

proc appendRendered[R, N](r: R; host, child: N) =
  mixin appendChild
  r.appendChild(host, child)

proc setFlag[R, N](r: R; node: N; name: string; on: bool) =
  ## A boolean attribute, present only when `on`.
  mixin setAttribute
  if on: r.setAttribute(node, name, name)

proc renderRoleWord[R](r: R; text, role, cls: string): auto =
  ## A word in a role's colour with a dot before it.
  ui(r):
    span(class = cls & " ah-state-word " & roleClass(role), `data-ah-state-word` = text):
      span(class = "ah-state-dot"):
        discard
      span(class = "ah-state-text"):
        text text

proc renderChip[R](r: R; text, role, kind: string): auto =
  ui(r):
    span(class = "ah-chip " & roleClass(role), `data-ah-chip` = kind):
      text text

proc renderOverlay[R](r: R; message, kind: string): auto =
  ui(r):
    tdiv(class = "empty-overlay ah-inbox-notice", `data-ah-notice` = kind):
      text message

proc presses[R, N](r: R; node: N; operation: string; run: proc()) =
  ## `node` carries `operation` and `run` performs it there: the page's one
  ## pointer listener resolves a press through the pointer keymap and runs
  ## it (`element_operations.bindOperation`, Input-Routing-And-Keymaps.md
  ## §5.1). The view holds no press handler.
  if run != nil:
    r.bindOperation(node, operation, proc(press: PressInfo) = run())

proc renderError[R, N](r: R; title, message: string; retry: proc()): N =
  var retryButton: N
  result = ui(r):
    tdiv(class = "ah-fleet-error", `data-ah-notice` = "error"):
      tdiv(class = "ah-fleet-error-title"):
        text title
      tdiv(class = "ah-fleet-error-message"):
        text message
      button(ref = retryButton, class = "ah-fleet-retry"):
        text RetryLabel
  r.presses(retryButton, InboxRetryOperation, retry)

proc renderButton[R](r: R; label: string; primary, disabled: bool;
                     action: proc()): auto =
  ## A form's button: the filled primary or outlined. It carries
  ## `inbox.item-action`, performed by `action` (`presses`).
  let node = ui(r):
    button(class = (if primary: "ct-button-sm-primary" else: "ct-button-sm-secondary") &
                   " ah-item-action", `data-ah-action` = label):
      text label
  r.setFlag(node, "disabled", disabled)
  r.presses(node, InboxItemActionOperation, action)
  node

# ---------------------------------------------------------------------------
# An item's page
# ---------------------------------------------------------------------------

proc renderTextField[R, N](r: R; page: InboxItemVM; ctx: AgentHarborInboxItemContext;
                           placeholder: string; disabled: bool): N =
  ## The page's text input. Its text is the viewmodel's, read once (untracked)
  ## so typing never rebuilds the field it types into.
  mixin inputValue
  var field: N
  let typed = untrack(proc(): string = page.text.val)
  result = ui(r):
    textarea(ref = field, class = "ah-text-field", rows = "3", placeholder = placeholder,
             `data-ah-input` = "answer",
             oninput = proc() =
               let v = r.inputValue(field)
               page.setText(v)
               if ctx.onTyping != nil: ctx.onTyping(v.strip.len > 0)):
      text typed
  r.setFlag(result, "disabled", disabled)

proc renderCheckbox[R, N](r: R; page: InboxItemVM; o: AnswerOption;
                          checked, disabled: bool): N =
  ## One option of several: the design system's checkbox (`.ct-checkmark`,
  ## `checkmark.styl`, the event log's filter does the same) over a real,
  ## visually hidden input that takes the press and the keyboard, its label
  ## and its description.
  let id = o.id
  var box: N
  result = ui(r):
    label(class = "ct-checkmark-field ah-choice", `data-ah-choice` = id):
      input(ref = box, class = "ct-checkmark-input ah-choice-input", `type` = "checkbox",
            name = "ah-item-choice", value = id, onchange = proc() = page.toggleChoice(id))
      span(class = "ct-checkmark", `data-state` = (if checked: "checked" else: "unchecked"),
           `aria-hidden` = "true"):
        discard
      span(class = "ct-checkmark-label ah-choice-label"):
        text o.label
      if o.description.len > 0:
        span(class = "ah-choice-description"):
          text o.description
  r.setFlag(box, "checked", checked)
  r.setFlag(box, "disabled", disabled)

proc renderToggle[R, N](r: R; page: InboxItemVM; o: AnswerOption;
                        checked, disabled: bool): N =
  ## One option of a single choice: a toggle of the omnibox composer's
  ## choice row (`.ah-composer-toggle`, the VCS panel's mode toggles; the
  ## design system has no radio button), the chosen one pressed, its
  ## description after its label. Its press is routed: the toggle carries
  ## `inbox.choose-option` and the procedure that performs it is bound to it
  ## (`element_operations.bindOperation`), so the view holds no press
  ## handler (Input-Routing-And-Keymaps.md §5.1).
  let id = o.id
  result = ui(r):
    button(class = "ah-composer-toggle ah-choice" & (if checked: " active" else: ""),
           role = "radio", `aria-checked` = (if checked: "true" else: "false"),
           `data-ah-choice` = id):
      span(class = "ah-choice-label"):
        text o.label
      if o.description.len > 0:
        span(class = "ah-choice-description"):
          text o.description
  r.setFlag(result, "disabled", disabled)
  r.bindOperation(result, InboxChooseOptionOperation,
                  proc(press: PressInfo) = page.toggleChoice(id))

proc renderChoices[R, N](r: R; page: InboxItemVM; options: seq[AnswerOption];
                         single, disabled: bool): N =
  ## One choice: a row of toggles, as the composer chooses one of a few;
  ## several: a column of the design system's checkboxes.
  var host: N
  result = ui(r):
    tdiv(ref = host, class = (if single: "ah-composer-toggles ah-choices ah-choices-single"
                              else: "ah-choices"),
         role = (if single: "radiogroup" else: "group"))
  let chosen = page.choices.val
  for o in options:
    if single:
      r.appendRendered(host, renderToggle[R, N](r, page, o, o.id in chosen, disabled))
    else:
      r.appendRendered(host, renderCheckbox[R, N](r, page, o, o.id in chosen, disabled))

proc renderDraft[R, N](r: R; page: InboxItemVM; draft: Draft; disabled: bool): N =
  ## A manager's prepared draft: its provenance, rationale and text, and
  ## `Send draft` in an actions row of its own (`.ah-item-actions`), a
  ## compact button at the row's start as `Submit` is at its form's. Put in
  ## the draft's column directly, the column would stretch it across its
  ## whole width.
  var host, actions: N
  let provenance = confidenceText(draft)
  result = ui(r):
    tdiv(ref = host, class = "ah-item-section ah-item-draft", `data-ah-draft` = "true"):
      tdiv(class = "ah-item-section-head"):
        span(class = "ah-item-section-name"):
          text DraftHead
        if provenance.len > 0:
          span(class = "ah-item-section-meta"):
            text provenance
      if draft.rationale.len > 0:
        tdiv(class = "ah-item-quiet"):
          text draft.rationale
      if draft.text.len > 0:
        tdiv(class = "ah-item-prose ah-item-draft-text"):
          text draft.text
      if draft.choices.len > 0:
        tdiv(class = "ah-item-prose ah-item-draft-text"):
          text draft.choices.join(", ")
      tdiv(ref = actions, class = "ah-item-actions")
  r.appendRendered(actions, renderButton(r, SendDraftLabel, true, disabled,
                                         proc() = discard page.sendDraft()))

proc renderStatusLines[R, N](r: R; page: InboxItemVM; host: N) =
  ## Why a press sent nothing, and the page's last action's state: in their
  ## own effect, so a validation message never rebuilds the form.
  mixin clearChildren
  var lines: N
  let node = ui(r):
    tdiv(ref = lines, class = "ah-item-status-lines")
  r.appendRendered(host, node)
  createRenderEffect proc() =
    r.clearChildren(lines)
    let problem = page.validation.val
    if problem.len > 0:
      let v = ui(r):
        tdiv(class = "ah-item-validation " & roleClass("error"), `data-ah-validation` = problem):
          text problem
      r.appendRendered(lines, v)
    let phaseText = page.phaseText
    if phaseText.len > 0:
      let role = case page.phase
        of ppFailed: "error"
        of ppAnswered: "success"
        else: "quiet"
      let p = ui(r):
        tdiv(class = "ah-item-phase " & roleClass(role), `data-ah-phase` = $page.phase):
          text phaseText
      r.appendRendered(lines, p)

proc renderPriorityMenu[R, N](r: R; page: InboxItemVM): N =
  ## The session's priority (keys `1`-`4`, or this menu): the design
  ## system's dropdown, its trigger reading `Priority` whole; a choice is a
  ## write, through the viewmodel.
  var choices: seq[DropdownChoice]
  for p in priorityChoices():
    choices.add DropdownChoice(id: $p, label: priorityKeyText(p))
  let pick = proc(id: string) = discard page.setPriority(parsePriority(id))
  renderAgentHarborDropdown[R, N](r, PriorityLabel, choices, "", pick,
    cls = "ah-changes-select ah-priority-select", title = PriorityLabel)

proc renderQuestion[R, N](r: R; page: InboxItemVM; d: InboxItemDetail;
                          ctx: AgentHarborInboxItemContext; host: N) =
  let banner = page.banner
  if banner.len > 0:
    let b = ui(r):
      tdiv(class = "ah-item-banner " & roleClass(if d.blocked: "warning" else: "info"),
           `data-ah-banner` = banner):
        span(class = "ah-state-dot"):
          discard
        span(class = "ah-item-banner-text"):
          text banner
    r.appendRendered(host, b)
  if d.prompt.len > 0:
    let q = ui(r):
      tdiv(class = "ah-item-prose ah-item-question"):
        text d.prompt
    r.appendRendered(host, q)
  if d.draft.present:
    r.appendRendered(host, renderDraft[R, N](r, page, d.draft, false))
  let noOptions = page.optionsNotice
  if noOptions.len > 0:
    let n = ui(r):
      tdiv(class = "ah-item-quiet", `data-ah-notice` = "no-options"):
        text noOptions
    r.appendRendered(host, n)
    return
  var actions: N
  let form = ui(r):
    tdiv(class = "ah-item-form")
  case d.form
  of qfFreeForm:
    r.appendRendered(form, renderTextField[R, N](r, page, ctx, AnswerPlaceholder, false))
  of qfSingle, qfMulti:
    r.appendRendered(form, renderChoices[R, N](r, page, d.options, d.form == qfSingle, false))
  of qfConfirmation: discard
  # The actions follow the field.
  let a = ui(r):
    tdiv(ref = actions, class = "ah-item-actions")
  case d.form
  of qfFreeForm, qfSingle, qfMulti:
    r.appendRendered(actions, renderButton(r, SubmitLabel, true, false,
                                           proc() = discard page.submit(ctx.nowMs)))
  of qfConfirmation:
    r.appendRendered(actions, renderButton(r, ApproveLabel, true, false, proc() =
      page.setDecision("approve")
      discard page.submit(ctx.nowMs)))
    r.appendRendered(actions, renderButton(r, RejectLabel, false, false, proc() =
      page.setDecision("reject")
      discard page.submit(ctx.nowMs)))
  r.appendRendered(form, a)
  r.appendRendered(host, form)

proc renderEndedTurn[R, N](r: R; page: InboxItemVM; d: InboxItemDetail;
                           ctx: AgentHarborInboxItemContext; host: N) =
  if d.lastReply.len > 0:
    let reply = ui(r):
      tdiv(class = "ah-item-section"):
        tdiv(class = "ah-item-section-head"):
          span(class = "ah-item-section-name"):
            text LastReplyHead
        tdiv(class = "ah-item-prose"):
          text d.lastReply
    r.appendRendered(host, reply)
  var actions: N
  let form = ui(r):
    tdiv(class = "ah-item-form")
  r.appendRendered(form, renderTextField[R, N](r, page, ctx, InstructionPlaceholder, false))
  let a = ui(r):
    tdiv(ref = actions, class = "ah-item-actions")
  r.appendRendered(actions, renderButton(r, SendLabel, true, false,
                                         proc() = discard page.submit(ctx.nowMs)))
  r.appendRendered(form, a)
  r.appendRendered(host, form)

proc renderApproval[R, N](r: R; page: InboxItemVM; a: ApprovalRequest;
                          ctx: AgentHarborInboxItemContext): N =
  ## One queued approval: the command (or the domain, or the request's
  ## summary) on a line of its own in code style, why the agent asks under
  ## it in prose, then a password field for sudo and Approve / Approve for
  ## session / Deny; or, for one decided only in Agent Harbor
  ## (`approvalHandoff`), its link and, when the host can open it, `Open in
  ## Agent Harbor`.
  mixin inputValue
  let requestId = a.requestId
  let purpose = approvalPurposeText(a)
  let handoff = page.approvalHandoff(requestId)
  var actions, password: N
  result = ui(r):
    tdiv(class = "ah-item-approval", `data-ah-approval` = $a.scope):
      code(class = "ah-item-approval-subject", `data-ah-approval-subject` = approvalSubject(a)):
        text approvalSubject(a)
      if purpose.len > 0:
        tdiv(class = "ah-item-prose ah-item-approval-purpose", `data-ah-approval-purpose` = purpose):
          text purpose
      if handoff.len > 0:
        tdiv(class = "ah-item-prose ah-item-approval-handoff", `data-ah-approval-handoff` = handoff):
          text HandoffLinkPrefix & handoff
      tdiv(ref = actions, class = "ah-item-actions")
  if handoff.len > 0:
    # Not decided here: no decisions, only the way to Agent Harbor.
    if ctx.onOpenInAgentHarbor != nil:
      let open = ctx.onOpenInAgentHarbor
      let sessionId = page.sessionId
      r.appendRendered(actions, renderButton(r, OpenInAgentHarborLabel, true, false,
        proc() = open(sessionId)))
    return
  if a.scope == asSudo:
    let field = ui(r):
      input(ref = password, class = "ah-text-field ah-password-field", `type` = "password",
            placeholder = PasswordPlaceholder, autocomplete = "off",
            oninput = proc() = page.setPassword(r.inputValue(password)))
    r.appendRendered(actions, field)
  r.appendRendered(actions, renderButton(r, ApproveLabel, true, false,
    proc() = discard page.decideApproval(requestId, adApprove)))
  r.appendRendered(actions, renderButton(r, ApproveForSessionLabel, false, false,
    proc() = discard page.decideApproval(requestId, adApproveForSession)))
  r.appendRendered(actions, renderButton(r, DenyLabel, false, false,
    proc() = discard page.decideApproval(requestId, adDeny)))

proc permissionPress(page: InboxItemVM; id: string): proc() =
  ## A permission option's button: a proc of its own so each closure owns
  ## its id (a closure made in a Nim loop body shares the body's variables
  ## with every other iteration's: every option chose the last one).
  result = proc() = discard page.choosePermission(id)

proc renderPermission[R, N](r: R; page: InboxItemVM; d: InboxItemDetail;
                            ctx: AgentHarborInboxItemContext; host: N) =
  if d.prompt.len > 0:
    let q = ui(r):
      tdiv(class = "ah-item-prose ah-item-question"):
        text d.prompt
    r.appendRendered(host, q)
  if d.permissionOptions.len > 0:
    var actions: N
    let a = ui(r):
      tdiv(ref = actions, class = "ah-item-actions ah-permission-options")
    for i, o in d.permissionOptions:
      r.appendRendered(actions, renderButton(r, o.label, i == 0, false,
                                             permissionPress(page, o.id)))
    r.appendRendered(host, a)
  for approval in d.approvals:
    r.appendRendered(host, renderApproval[R, N](r, page, approval, ctx))

proc renderLogin[R, N](r: R; page: InboxItemVM; d: InboxItemDetail;
                       ctx: AgentHarborInboxItemContext; host: N) =
  ## A login request in the state the viewmodel gives it: the provider and
  ## the prompt, the state line (the local-desktop handoff, `Cancelling
  ## sign-in…`, the completion in place, `Sign-in failed`), a carry error or
  ## a failure's reason inline, and `Open sign-in` and `Cancel` while Cancel
  ## is offered, `Continue` once it completed (when the host can move on). A
  ## login item with no request says so and nothing else.
  let login = d.login
  let hasRequest = page.hasLoginRequest
  let state = page.loginState
  let error = page.loginError
  let canCancel = page.canCancelLogin
  var actions: N
  let node = ui(r):
    tdiv(class = "ah-item-login",
         `data-ah-login` = (if hasRequest: $state else: "none")):
      if hasRequest and login.provider.len > 0:
        tdiv(class = "ah-item-login-provider"):
          text login.provider
      if hasRequest and login.prompt.len > 0 and login.mode == lmLocalDesktop:
        tdiv(class = "ah-item-prose"):
          text login.prompt
      tdiv(class = "ah-item-login-state " & roleClass(loginStateRole(state, hasRequest))):
        text page.loginText
      if error.len > 0:
        tdiv(class = "ah-item-login-error " & roleClass("error"), `data-ah-login-error` = error):
          text error
      tdiv(ref = actions, class = "ah-item-actions")
  if canCancel and ctx.onOpenSignIn != nil:
    let open = ctx.onOpenSignIn
    r.appendRendered(actions, renderButton(r, OpenSignInLabel, true, false, proc() = open()))
  if canCancel:
    r.appendRendered(actions, renderButton(r, CancelLabel, ctx.onOpenSignIn == nil, false,
                                           proc() = discard page.cancelLogin()))
  if page.canContinueLogin and ctx.onContinue != nil:
    let onContinue = ctx.onContinue
    r.appendRendered(actions, renderButton(r, ContinueLabel, true, false,
                                           proc() = onContinue()))
  r.appendRendered(host, node)

proc renderAttachment[R](r: R; att: Attachment): auto =
  ui(r):
    tdiv(`data-ah-cut` = "line", class = "ah-item-attachment", title = att.name):
      text attachmentText(att)

proc renderFeedback[R, N](r: R; page: InboxItemVM; d: InboxItemDetail;
                          ctx: AgentHarborInboxItemContext; host: N) =
  let fb = d.feedback
  let expired = page.isExpired(ctx.nowMs)
  let badge = page.expiredBadge(ctx.nowMs)
  if badge.len > 0:
    let b = ui(r):
      tdiv(class = "ah-item-expired"):
        span(class = "ah-chip " & roleClass("error"), `data-ah-chip` = "expired"):
          text badge
    r.appendRendered(host, b)
  if fb.prompt.len > 0:
    let q = ui(r):
      tdiv(class = "ah-item-prose ah-item-question"):
        text fb.prompt
    r.appendRendered(host, q)
  if fb.context.len > 0:
    let c = ui(r):
      tdiv(class = "ah-item-quiet ah-item-prose"):
        text fb.context
    r.appendRendered(host, c)
  if fb.attachments.len > 0:
    var list: N
    let a = ui(r):
      tdiv(ref = list, class = "ah-item-section ah-item-attachments"):
        tdiv(class = "ah-item-section-head"):
          span(class = "ah-item-section-name"):
            text AttachmentsHead
    for att in fb.attachments:
      r.appendRendered(list, renderAttachment(r, att))
    r.appendRendered(host, a)
  if d.draft.present:
    r.appendRendered(host, renderDraft[R, N](r, page, d.draft, expired))
  var actions: N
  let form = ui(r):
    tdiv(class = "ah-item-form")
  let a = ui(r):
    tdiv(ref = actions, class = "ah-item-actions")
  case fb.feedbackType
  of ftQuestion:
    r.appendRendered(form, renderTextField[R, N](r, page, ctx, ResponsePlaceholder, expired))
    r.appendRendered(actions, renderButton(r, SubmitLabel, true, expired,
                                           proc() = discard page.submit(ctx.nowMs)))
  of ftOptions:
    r.appendRendered(form, renderChoices[R, N](r, page, fb.options, false, expired))
    r.appendRendered(actions, renderButton(r, SubmitLabel, true, expired,
                                           proc() = discard page.submit(ctx.nowMs)))
  of ftConfirmation:
    r.appendRendered(actions, renderButton(r, ApproveLabel, true, expired, proc() =
      page.setDecision("approve")
      discard page.submit(ctx.nowMs)))
    r.appendRendered(actions, renderButton(r, RejectLabel, false, expired, proc() =
      page.setDecision("reject")
      discard page.submit(ctx.nowMs)))
  of ftInformation:
    r.appendRendered(actions, renderButton(r, AcknowledgeLabel, true, expired,
                                           proc() = discard page.submit(ctx.nowMs)))
  r.appendRendered(form, a)
  r.appendRendered(host, form)

proc renderItemPageBody[R, N](r: R; page: InboxItemVM; ctx: AgentHarborInboxItemContext;
                              body: N) =
  ## One page's content for its load state; the caller clears `body`.
  let target = page
  case page.state.val
  of asIdle, asLoading:
    r.appendRendered(body, renderOverlay(r, ItemLoadingNotice, "loading"))
  of asError:
    let unresolvable = page.notice
    if unresolvable.len > 0:
      r.appendRendered(body, renderOverlay(r, unresolvable, "unresolvable"))
    else:
      r.appendRendered(body, renderError[R, N](r, ItemErrorTitle, page.error.val,
                                         proc() = target.load()))
  of asReady:
    let d = page.detail
    var head: N
    let headNode = ui(r):
      tdiv(ref = head, class = "ah-item-head", `data-ah-kind` = $d.kind):
        span(class = "ah-item-mark " & roleClass(kindRole(d.kind))):
          discard
        span(class = "ah-item-kind"):
          text kindWordOf(d.kind)
        if ctx.sessionLabel.len > 0:
          span(`data-ah-cut` = "line", class = "ah-item-session", title = ctx.sessionLabel):
            text ctx.sessionLabel
    r.appendRendered(head, renderPriorityMenu[R, N](r, page))
    r.appendRendered(body, headNode)
    if page.leadsWithSummary:
      let s = ui(r):
        tdiv(class = "ah-item-section ah-item-summary", `data-ah-summary-first` = "true"):
          tdiv(class = "ah-item-section-head"):
            span(class = "ah-item-section-name"):
              text SummaryHead
          tdiv(class = "ah-item-prose"):
            text d.executiveSummary
      r.appendRendered(body, s)
    case d.kind
    of ikBlockedQuestion, ikUnknown: renderQuestion[R, N](r, page, d, ctx, body)
    of ikEndedTurn: renderEndedTurn[R, N](r, page, d, ctx, body)
    of ikPermissionGate: renderPermission[R, N](r, page, d, ctx, body)
    of ikLoginRequest: renderLogin[R, N](r, page, d, ctx, body)
    of ikAsyncFeedback: renderFeedback[R, N](r, page, d, ctx, body)
    renderStatusLines[R, N](r, page, body)

proc renderAgentHarborInboxItemPage*[R, N](r: R; page: InboxItemVM;
    ctx = AgentHarborInboxItemContext()): N =
  ## An item's page over `page`, standing alone (the session tab's page).
  mixin clearChildren
  var body: N
  result = ui(r):
    tdiv(class = AgentHarborInboxItemClass, `data-ct-pane` = InboxPanelScope, tabindex = "0"):
      tdiv(ref = body, class = "ah-fleet-body ah-item-page")
  createRenderEffect proc() =
    r.clearChildren(body)
    discard page.revision.val
    renderItemPageBody[R, N](r, page, ctx, body)

# ---------------------------------------------------------------------------
# The Inbox panel
# ---------------------------------------------------------------------------

proc renderStepper[R, N](r: R; vm: InboxVM): N =
  ## `←  3 of 5  →  Auto-switch: off`; at a narrow width the arrows and
  ## `Auto: off` (both forms are drawn, the stylesheet shows one).
  let canPrev = vm.canPrev
  let canNext = vm.canNext
  let position = vm.positionText
  let on = vm.autoSwitch.val
  var prev, next, autoButton: N
  result = ui(r):
    tdiv(class = "ah-inbox-stepper", role = "group", `data-ah-position` = position):
      button(ref = prev, class = "ah-step ah-step-prev", title = stepperTitle(false)):
        text PreviousArrow
      span(class = "ah-step-position"):
        text position
      button(ref = next, class = "ah-step ah-step-next", title = stepperTitle(true)):
        text NextArrow
      # D-127: a switch with its words, not a button whose words said
      # "Auto-switch: on" / "Auto-switch: off".
      button(ref = autoButton,
             class = "ct-switch-button ah-auto-switch" & (if on: " ah-auto-switch-on" else: ""),
             `type` = "button", role = "switch",
             `aria-checked` = (if on: "true" else: "false"),
             title = AutoSwitchTitle, `data-ah-auto-switch` = (if on: "on" else: "off")):
        span(class = "ct-switch-button-label ah-auto-full"):
          text AutoSwitchName
        span(class = "ct-switch-button-label ah-auto-compact"):
          text AutoName
        span(class = "ct-toggle", `data-size` = "sm", `aria-hidden` = "true",
             `data-checked` = (if on: "true" else: "false")):
          span(class = "ct-toggle-thumb"):
            discard
  r.setFlag(prev, "disabled", not canPrev)
  r.setFlag(next, "disabled", not canNext)
  # Previous and Next carry the operations their keys run (`[` and `]`).
  r.presses(prev, InboxPreviousOperation, proc() = discard vm.prev())
  r.presses(next, InboxNextOperation, proc() = discard vm.next())
  r.presses(autoButton, InboxToggleAutoSwitchOperation, proc() = vm.setAutoSwitch(not on))

proc renderRow[R, N](r: R; vm: InboxVM; ctx: AgentHarborInboxContext;
                     item: InboxItem; onScreen: bool): N =
  let itemRef = item.refOf
  let label = if item.session.label.len > 0: item.session.label else: item.session.title
  let priority = priorityChip(item)
  let warmth = warmthChip(item.warmth, ctx.nowMs)
  let age = ageLabel(ctx.nowMs, item.enteredAtMs)
  let holder = holderText(item)
  var line1, line2: N
  result = ui(r):
    tdiv(class = "ah-inbox-row" & (if onScreen: " ah-inbox-row-current" else: ""),
         role = "button", tabindex = "0", title = label,
         `data-ah-item` = item.id, `data-ah-kind` = item.kindText,
         `data-ah-position` = $item.position):
      span(class = "ah-item-mark " & roleClass(kindRole(item.kind))):
        discard
      tdiv(class = "ah-inbox-row-main"):
        tdiv(ref = line1, class = "ah-inbox-row-line"):
          span(`data-ah-cut` = "line", class = "ah-inbox-row-label", title = label):
            text label
        tdiv(ref = line2, class = "ah-inbox-row-line ah-inbox-row-meta"):
          span(class = "ah-inbox-kind"):
            text kindWord(item)
        if item.explanation.len > 0:
          tdiv(class = "ah-inbox-explanation", `data-ah-explanation` = item.explanation):
            text item.explanation
  if priority.len > 0:
    r.appendRendered(line1, renderChip(r, priority, priorityRole(item), "priority"))
  if warmth.len > 0:
    r.appendRendered(line1, renderChip(r, warmth, warmthRole(warmth), "warmth"))
  if age.len > 0:
    let a = ui(r):
      span(class = "ah-inbox-age"):
        text age
    r.appendRendered(line1, a)
  if holder.len > 0:
    r.appendRendered(line2, renderRoleWord(r, holder,
                                           (if item.heldBy == ihOperator: "warning" else: "quiet"),
                                           "ah-inbox-holder"))
  let pendingText = vm.pendingFeedbackText(itemRef)
  if pendingText.len > 0:
    r.appendRendered(line2, renderChip(r, pendingText, "info", "pending"))
  if item.kind == ikUnknown:
    let open = ui(r):
      button(class = "ct-button-sm-secondary ah-inbox-open"):
        text OpenLabel
    r.presses(open, InboxOpenItemOperation, proc() = vm.open(itemRef))
    r.appendRendered(line2, open)
  r.presses(result, InboxOpenItemOperation, proc() = vm.open(itemRef))

proc renderRows[R, N](r: R; vm: InboxVM; ctx: AgentHarborInboxContext; list: N) =
  ## The rows in the server's order. A run of rows from another server is
  ## headed by its name; the order is never changed to group them.
  let items = vm.items
  var fleet = false
  for item in items:
    if item.server.len > 0: fleet = true
  let current = vm.current.val
  var i = 0
  while i < items.len:
    if fleet:
      let server = items[i].server
      var j = i
      while j < items.len and items[j].server == server: inc j
      let head = ui(r):
        tdiv(class = "ah-inbox-server-head", `data-ah-server` = server):
          span(`data-ah-cut` = "line", class = "ah-inbox-server-name"):
            text (if server.len > 0: server else: ThisServerLabel)
          span(class = "ah-inbox-server-count"):
            text $(j - i)
      r.appendRendered(list, head)
      for k in i ..< j:
        r.appendRendered(list, renderRow[R, N](r, vm, ctx, items[k], items[k].refOf == current))
      i = j
    else:
      r.appendRendered(list, renderRow[R, N](r, vm, ctx, items[i], items[i].refOf == current))
      inc i

proc renderDegraded[R](r: R; line: string): auto =
  ## `Incomplete: <server> could not be read (<reason>)`.
  ui(r):
    tdiv(class = "ah-inbox-degraded " & roleClass("warning"), `data-ah-degraded` = line):
      text line

proc renderAgentHarborInboxPanel*[R, N](r: R; vm: InboxVM;
    ctx = AgentHarborInboxContext(); stepper = true): N =
  ## The Inbox panel over `vm`; with the viewmodel's pages on, the item on
  ## screen's page under the rows. `stepper` off leaves out the Previous /
  ## Next group, for a host whose own controls step the same cursor (the
  ## sessions bar's inbox popover, CTF-P1d step 8 D34); the rows then follow
  ## the header. On, the default, the panel is drawn exactly as it always was.
  mixin clearChildren, setAttribute
  var body: N
  let panel = ui(r):
    tdiv(class = AgentHarborInboxClass, `data-ct-pane` = InboxPanelScope, tabindex = "0"):
      tdiv(ref = body, class = "ah-fleet-body ah-inbox-body")
  let itemCtx = AgentHarborInboxItemContext(nowMs: ctx.nowMs, onOpenSignIn: ctx.onOpenSignIn,
    onOpenInAgentHarbor: ctx.onOpenInAgentHarbor,
    onTyping: proc(typing: bool) = vm.setTyping(typing),
    onContinue: proc() = discard vm.next())
  createRenderEffect proc() =
    r.clearChildren(body)
    discard vm.revision.val
    let ready = vm.state.val == asReady
    let counts = if ready: inboxCountsText(vm) else: ""
    let head = ui(r):
      tdiv(class = "ah-fleet-head", title = (if ready: vm.controlTitle else: "")):
        tdiv(class = "ah-fleet-section-header"):
          span(class = "ah-fleet-title"):
            text InboxSectionLabel
          span(`data-ah-cut` = "line", class = "ah-fleet-source", title = ctx.scope):
            text ctx.scope
          span(class = "ah-fleet-summary", `data-ah-counts` = counts):
            text counts
    r.appendRendered(body, head)
    let target = vm
    case vm.state.val
    of asIdle, asLoading:
      r.appendRendered(body, renderOverlay(r, vm.notice(), "loading"))
      return
    of asError:
      r.appendRendered(body, renderError[R, N](r, InboxErrorTitle, vm.error.val,
                                         proc() = target.restart()))
      return
    of asReady: discard
    if stepper:
      r.appendRendered(body, renderStepper[R, N](r, vm))
    if vm.cursorError.val.len > 0:
      let e = ui(r):
        tdiv(class = "ah-inbox-degraded " & roleClass("error")):
          text vm.cursorError.val
      r.appendRendered(body, e)
    for line in vm.degradedText:
      r.appendRendered(body, renderDegraded(r, line))
    var list, pageHost: N
    let main = ui(r):
      tdiv(class = "ah-inbox-main"):
        tdiv(ref = list, class = "ah-fleet-list ah-inbox-list", role = "list")
        tdiv(ref = pageHost, class = "ah-inbox-page")
    r.appendRendered(body, main)
    let notice = vm.notice()
    if notice.len > 0:
      r.appendRendered(list, renderOverlay(r, notice, "empty"))
    else:
      renderRows[R, N](r, vm, ctx, list)
    let page = vm.page
    if page.isNil and vm.wantsItemHint:
      # Items wait and none is on screen: the page's place says how to put
      # one there, quietly; nothing is opened for the reader.
      let hint = itemHintText()
      let h = ui(r):
        tdiv(class = "ah-inbox-hint", `data-ah-hint` = hint):
          text hint
      r.appendRendered(pageHost, h)
    elif page.isNil:
      r.setAttribute(pageHost, "hidden", "hidden")
    else:
      let strip = vm.explanationStrip
      if strip.len > 0:
        let s = ui(r):
          tdiv(class = "ah-inbox-strip", `data-ah-strip` = strip):
            text strip
        r.appendRendered(pageHost, s)
      var pageBody: N
      let label = block:
        let found = vm.currentItem
        if found.found: found.item.session.label else: ""
      let pageNode = ui(r):
        tdiv(ref = pageBody, class = "ah-item-page")
      r.appendRendered(pageHost, pageNode)
      var pageCtx = itemCtx
      pageCtx.sessionLabel = label
      createRenderEffect proc() =
        r.clearChildren(pageBody)
        discard page.revision.val
        renderItemPageBody[R, N](r, page, pageCtx, pageBody)
  panel

proc renderAgentHarborInboxPopover*[R, N](r: R; vm: InboxVM;
    ctx = AgentHarborInboxContext()): N =
  ## The content of the popover the inbox group's bell opens (CTF-M7 4b;
  ## CTF-P1d step 8 D34): a header holding where the reader is (`2 of 5`)
  ## and the auto-switch toggle, which the panel's own Previous / Next group
  ## carried, then the Inbox panel without that group (the bar's group is
  ## the only Previous / Next). The caller places it: the desktop under the
  ## bell, a story frame wherever its layout puts the popover.
  mixin clearChildren
  var head, body: N
  result = ui(r):
    tdiv(class = "agent-harbor-inbox-popover-content",
         `data-ah-surface` = "agent-harbor-inbox-popover"):
      tdiv(ref = head, class = "agent-harbor-inbox-popover-head",
           `data-ah-inbox-popover-header` = "inbox")
      tdiv(ref = body, class = "agent-harbor-inbox-popover-body")
  createRenderEffect proc() =
    r.clearChildren(head)
    discard vm.revision.val
    let on = vm.autoSwitch.val
    let position = vm.positionText
    if position.len > 0:
      let p = ui(r):
        span(class = "ah-step-position", `data-ah-position` = position):
          text position
      r.appendRendered(head, p)
    var toggle: N
    let t = ui(r):
      # D-127: a switch with its words.
      button(ref = toggle,
             class = "ct-switch-button ah-auto-switch" & (if on: " ah-auto-switch-on" else: ""),
             `type` = "button", role = "switch",
             `aria-checked` = (if on: "true" else: "false"),
             title = AutoSwitchTitle, `data-ah-auto-switch` = (if on: "on" else: "off")):
        span(class = "ct-switch-button-label"):
          text AutoSwitchName
        span(class = "ct-toggle", `data-size` = "sm", `aria-hidden` = "true",
             `data-checked` = (if on: "true" else: "false")):
          span(class = "ct-toggle-thumb"):
            discard
    r.appendRendered(head, t)
    r.presses(toggle, InboxToggleAutoSwitchOperation, proc() = vm.setAutoSwitch(not on))
  r.appendRendered(body, renderAgentHarborInboxPanel[R, N](r, vm, ctx, stepper = false))

when defined(js):
  proc mountAgentHarborInboxPopover*(container: isonim_dom.Element; vm: InboxVM;
                                     ctx = AgentHarborInboxContext()) =
    ## Mounts the popover's content (`renderAgentHarborInboxPopover`); its
    ## item pages are visible while it is mounted.
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderAgentHarborInboxPopover[WebRenderer, isonim_dom.Element](WebRenderer(), vm, ctx)))
    if vm.showPages: vm.setPagesVisible(true)

  proc mountAgentHarborInboxPanel*(container: isonim_dom.Element; vm: InboxVM;
                                   ctx = AgentHarborInboxContext();
                                   stepper = true) =
    ## Mounts the Inbox panel; its item pages are visible while it is
    ## mounted (their viewing heartbeat runs). `stepper` as for
    ## `renderAgentHarborInboxPanel`.
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderAgentHarborInboxPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm, ctx,
                                                                   stepper)))
    if vm.showPages: vm.setPagesVisible(true)

  proc mountAgentHarborInboxItemPage*(container: isonim_dom.Element; page: InboxItemVM;
                                      ctx = AgentHarborInboxItemContext()) =
    ## Mounts an item's page; it is visible while mounted (its viewing
    ## heartbeat runs).
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderAgentHarborInboxItemPage[WebRenderer, isonim_dom.Element](WebRenderer(), page, ctx)))
    page.setVisible(true)
