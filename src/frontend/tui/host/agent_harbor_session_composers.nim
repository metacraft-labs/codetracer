## tui/host/agent_harbor_session_composers.nim -- CTF-M13 (b), the terminal's
## host half of an opened Agent Harbor session's composer.
##
## One `SessionComposerVM` per opened session, made the first time its tab
## is drawn and kept while the source lives, over the source's live data and
## one `ActionTracker` they share (so a session's instruction in flight stays
## in flight across redraws). `drawSessionTabBody` draws a tab's body: the
## session's activity in the rows the composer leaves, then the composer at
## its foot (`ah_tui_session_composer`).
##
## The terminal's host holds no inbox, so the card of a held question or
## permission (`drawHeldCard`) is not drawn in the tab yet; the desktop's is.

import std/tables

import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm
import ../agent_harbor/[ah_tui_canvas, ah_tui_session_activity, ah_tui_session_composer]

type
  TuiSessionComposers* = ref object
    source: AgentHarborDataSource
    tracker: ActionTracker
    composers: Table[string, SessionComposerVM]

const MinActivityRows = 3
  ## Below this the activity is not drawn, and the composer takes the body.

proc newTuiSessionComposers*(source: AgentHarborDataSource): TuiSessionComposers =
  ## The composers of the sessions opened over `source` (nil: none is drawn).
  TuiSessionComposers(source: source, tracker: newActionTracker())

proc composerOf*(s: TuiSessionComposers; sessionId: string): SessionComposerVM =
  ## Session `sessionId`'s composer, made on first use; nil without a source.
  if s.isNil or s.source.isNil or sessionId.len == 0: return nil
  result = s.composers.getOrDefault(sessionId)
  if result.isNil:
    result = newSessionComposerVM(s.source, sessionId, tracker = s.tracker)
    s.composers[sessionId] = result

proc drawSessionTabBody*(c: var AhCanvas; s: TuiSessionComposers; sessionId: string;
                         timeline: SessionTimelineVM; width, height: int) =
  ## Session `sessionId`'s tab body on `c`, `width` x `height` cells: its
  ## activity, then a row apart its composer at the foot. With no composer,
  ## the activity alone, as before.
  let composer = s.composerOf(sessionId)
  let composerRows = if composer.isNil: 0 else: composer.sessionComposerRows(width)
  let activityRows =
    if composer.isNil: height
    else: height - composerRows - 1
  if not timeline.isNil and activityRows >= MinActivityRows:
    c.drawSessionActivity(timeline, 0, 0, width, activityRows)
  if composer.isNil or composerRows > height: return
  discard c.drawSessionComposer(composer, nil, height - composerRows, 0, width)
