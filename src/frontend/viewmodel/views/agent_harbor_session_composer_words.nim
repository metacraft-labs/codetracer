## The words and operations of an Agent Harbor session tab's composer and
## the card it holds (CTF-M13 (b)), shared by the desktop, terminal and GPUI
## views so the three say and do the same.
##
## The composer sits at the foot of an opened session's tab: a field for
## the operator's next instruction to that session, `Send` and `Stop`, and
## under them what became of the last of each (`SessionComposerVM`'s
## lines). Between the session's activity and the composer, the tab shows
## the inbox item that holds the session on the operator, a question or a
## permission gate, as that item's page (`heldItemOf`).
##
## Presses are routed (Input-Routing-And-Keymaps.md §5.1): the composer is
## the `sessionComposer` scope, and `Send` and `Stop` carry their
## operations, which a host runs through `runSessionComposerOperation`. A
## view holds no press handler, only the field's text input.

import nim_agents_isonim_viewmodels/agent_harbor/session_composer_vm

export session_composer_vm

const
  SessionComposerSendOperation* = "session-composer.send"
  SessionComposerStopOperation* = "session-composer.stop"
  SessionComposerOperations* = [SessionComposerSendOperation,
                                SessionComposerStopOperation]
  SessionComposerFocusOperation* = "session-composer.focus"
    ## `a` in the session's activity: the composer's field takes the focus
    ## (not `i`, INSPECT's entry under the Vim and Kakoune bases).
  SessionComposerFieldInput* = "composer-instruction"
    ## The composer's field as an input on the focus path, while it has the
    ## focus: printable keys type into it, Enter (`input.commit`) sends,
    ## Escape (`input.cancel`) gives the focus back to the activity.
  InboxAnswerFieldInput* = "inbox-answer"
    ## The held card's answer field, likewise; Enter submits the answer.
  SessionSendLabel* = "Send"
  SessionStopLabel* = "Stop"
  HeldCardHead* = "Waiting for you"
    ## The line over the held item's page, in the tab.

proc runSessionComposerOperation*(vm: SessionComposerVM; operation: string): bool =
  ## Performs `operation` on `vm`; false when it is not the composer's or
  ## the viewmodel sent nothing (nothing typed, or one already out).
  if vm.isNil: return false
  case operation
  of SessionComposerSendOperation: vm.send()
  of SessionComposerStopOperation: vm.stop()
  else: false

proc sendLineRole*(vm: SessionComposerVM): string =
  ## Tracked: the role the instruction's line is drawn in.
  if vm.sendFailed: "error"
  elif vm.sending: "quiet"
  else: "success"

proc stopLineRole*(vm: SessionComposerVM): string =
  ## Tracked: the role the stop's line is drawn in.
  if vm.stopFailed: "error"
  elif vm.stopping: "quiet"
  else: "success"
