## WHICH TAB AN ANSWER FROM THE MAIN PROCESS IS FOR.
##
## The renderer names the asking tab on every request (`ui_js.stampAskingTab`)
## and the main process names it on the answer (`index/tab_answers.nim`).
## `deliverTabAnswer` gives each answer to that tab; `session_switch` delivers
## what waited for a tab when it is shown (`deliverPendingTabAnswers`).
## A module of its own so the routing rule can be imported — and tested —
## without the session switcher's import graph.

import std/jsffi
import ../types
import ../lib/logging

const SelectionMessages = [cstring"CODETRACER::dap-replay-selected",
                           cstring"CODETRACER::dap-live-session-selected"]
  ## The answers that give a tab its replay.

var restoreListedTab*: proc(data: Data; tab: int): bool
  ## Rebuild the window's tab `tab`, hidden, when the page's previous load
  ## listed it and the server resumed it (a reloaded `ct host` page,
  ## `ui/host_tabs`); true when it did. Nil where no tab is ever rebuilt.

proc sessionIndexOf(data: Data; tab: int): int =
  for i, session in data.sessions:
    if not session.isNil and int(session.id) == tab:
      return i
  -1

proc openTabIndex*(data: Data; tab: int): int =
  ## The position in `data.sessions` of the open tab whose id is `tab`,
  ## rebuilding that tab first when the page's previous load listed it
  ## (`restoreListedTab`); -1 when no tab is, or becomes, `tab`.
  result = sessionIndexOf(data, tab)
  if result < 0 and not restoreListedTab.isNil and restoreListedTab(data, tab):
    result = sessionIndexOf(data, tab)

proc selectionRecording*(selection: JsObject): cstring =
  ## The recording a replay selection names (`trace.recordingId`), or "".
  if selection.isNil or selection.isUndefined or selection.isNull:
    return cstring""
  let trace = selection[cstring"trace"]
  if trace.isNil or trace.isUndefined or trace.isNull or
      jsTypeOf(trace) != cstring"object":
    return cstring""
  let recording = trace[cstring"recordingId"]
  if recording.isNil or recording.isUndefined or recording.isNull or
      jsTypeOf(recording) != cstring"string":
    return cstring""
  recording.to(cstring)

proc takeQueuedReplay(session: ReplaySession; selection: JsObject) =
  ## A hidden tab was told its replay (`selection`, queued until the tab is
  ## shown): it holds that replay from now on. Closing the tab before it is
  ## shown then stops the replay, and the page's tab manifest lists the tab
  ## (`types.assignReplay`); the queued handler assigns it again, to the same
  ## replay, when it runs.
  let replayId = selection[cstring"replayId"]
  if replayId.isNil or replayId.isUndefined or replayId.isNull or
      jsTypeOf(replayId) != cstring"number":
    return
  session.assignReplay(replayId.to(int), selectionRecording(selection))

proc answerTabId(answer: JsObject): int =
  ## The `ReplaySession.id` an answer from the main process names in its
  ## `tab` field (`index/tab_answers.nim`), or -1 when it names none.
  if answer.isNil or answer.isUndefined or answer.isNull:
    return -1
  if jsTypeOf(answer) != cstring"object":
    return -1
  let tab = answer[cstring"tab"]
  if tab.isNil or tab.isUndefined or tab.isNull or
      jsTypeOf(tab) != cstring"number":
    return -1
  tab.to(int)

proc deliverTabAnswer*(data: Data; message: cstring; answer: JsObject;
                       deliver: proc()) =
  ## Run `deliver` — the handler of `message`, applied to `answer` — for the
  ## tab the answer is for (`GUI/Multi-Window-Tab-Management.md` §Tab
  ## Behavior rules 1 and 2: each tab is its own session, and shows its own
  ## data):
  ##
  ## * an answer that names no tab is for the tab on screen: delivered now,
  ##   as every answer was while the window had one tab;
  ## * an answer for the tab on screen: delivered now;
  ## * an answer for a hidden tab: queued on that tab
  ##   (`ReplaySession.pendingTabAnswers`), in arrival order, and delivered
  ##   when the tab is next shown (`session_switch.switchSession`). Not delivered into it at
  ##   once, because a handler writes through `Data`'s active-session
  ##   forwarding and draws the window's one set of chrome (status bar,
  ##   topbar, menus): run for a hidden tab, it would write the shown tab's
  ##   state and draw the hidden tab's over the shown one. Queued, it runs
  ##   under exactly the conditions it was written for, and in order — a
  ##   load's `init`, `filesystem-loaded` and `trace-loaded` keep their
  ##   sequence;
  ## * an answer for a tab that has closed: dropped, and logged. Delivering
  ##   it to whatever tab is shown is the defect this routing removes;
  ## * an answer for a tab the page's previous load listed, which the server
  ##   resumed: the tab is rebuilt, hidden, under that id
  ##   (`openTabIndex`), and the answer queued on it.
  ##
  ## A queued replay selection gives the hidden tab its replay at once
  ## (`takeQueuedReplay`), though its handler waits.
  let tab = answerTabId(answer)
  if tab < 0 or data.sessions.len == 0:
    deliver()
    return
  let i = data.openTabIndex(tab)
  if i < 0:
    cwarn "tab answers: dropped " & $message & " for tab " & $tab &
      ", which is no longer open"
    return
  let session = data.sessions[i]
  if session == data.activeSession:
    deliver()
  elif session.calmSubTabLoad:
    # Same-workspace calm sub-tab loading: process backend setup messages
    # in the background while keeping the visible workspace untouched.
    # Full-screen loading notices are suppressed completely.
    if message == cstring"CODETRACER::loading-trace":
      return
    let prevIdx = data.activeSessionIndex
    let prevBg = data.backgroundPreparingSession
    data.activeSessionIndex = i
    data.backgroundPreparingSession = true
    try:
      deliver()
    finally:
      data.activeSessionIndex = prevIdx
      data.backgroundPreparingSession = prevBg
  else:
    session.pendingTabAnswers.add(
      PendingTabAnswer(message: message, deliver: deliver))
    if message in SelectionMessages:
      session.takeQueuedReplay(answer)

proc deliverPendingTabAnswers*(session: ReplaySession) =
  ## Run the answers that arrived for `session` while it was hidden, now that
  ## it is the tab on screen (`deliverTabAnswer`). One that raises does not
  ## stop the rest. Taken off the queue first, so an answer that queues
  ## another (for a tab no longer shown) is not run twice.
  ##
  ## A tab rebuilt hidden is shown for the first time here: its DAP events,
  ## held behind these answers until now, run among them in arrival order,
  ## and are delivered as they come from now on
  ## (`ReplaySession.holdEventsUntilShown`).
  if session.isNil:
    return
  session.holdEventsUntilShown = false
  if session.pendingTabAnswers.len == 0:
    return
  let pending = session.pendingTabAnswers
  session.pendingTabAnswers = @[]
  for answer in pending:
    try:
      answer.deliver()
    except:
      cerror "tab answers: the queued " & $answer.message & " for tab " &
        $int(session.id) & " failed: " & getCurrentExceptionMsg()
