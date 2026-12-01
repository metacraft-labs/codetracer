## tui/host/agent_harbor_session_composers.nim -- CTF-M13 (b), the terminal's
## host half of an opened Agent Harbor session's composer and held card.
##
## One `SessionComposerVM` per opened session, made the first time its tab
## is drawn and kept while the source lives, over the source's live data and
## one `ActionTracker` they share (so a session's instruction in flight stays
## in flight across redraws).
##
## The inbox of the source (`InboxVM`, loaded once, over the same tracker)
## says which item holds a session on the operator, a question or a
## permission gate (`heldItemOf`); that item's page (`InboxItemVM`) is made
## when the session's held item first shows, kept while it is the same item,
## and disposed when another item or none holds the session. The source is
## pumped by the host's tick, which delivers the inbox's reads as it does the
## activity's.
##
## `drawSessionTabBody` draws a tab's body, top to bottom: the session's
## activity in the rows the rest leave, the held card (`drawHeldCard`), then
## the composer at its foot (`ah_tui_session_composer`).

import std/tables

import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm
import ../agent_harbor/[ah_tui_canvas, ah_tui_session_activity, ah_tui_session_composer]

type
  HeldPage = tuple[itemId: string, page: InboxItemVM]

  TuiSessionComposers* = ref object
    source: AgentHarborDataSource
    tracker: ActionTracker
    inbox: InboxVM
    composers: Table[string, SessionComposerVM]
    held: Table[string, HeldPage]

const MinActivityRows = 3
  ## Below this the activity is not drawn: the composer and the held card
  ## come first.

proc newTuiSessionComposers*(source: AgentHarborDataSource): TuiSessionComposers =
  ## The composers, and the inbox that says which item holds each session,
  ## of the sessions opened over `source` (nil: none is drawn).
  result = TuiSessionComposers(source: source, tracker: newActionTracker())
  if not source.isNil:
    result.inbox = newInboxVM(source, tracker = result.tracker)
    result.inbox.load()

proc inbox*(s: TuiSessionComposers): InboxVM =
  ## The source's inbox; nil without a source.
  if s.isNil: nil else: s.inbox

proc composerOf*(s: TuiSessionComposers; sessionId: string): SessionComposerVM =
  ## Session `sessionId`'s composer, made on first use; nil without a source.
  if s.isNil or s.source.isNil or sessionId.len == 0: return nil
  result = s.composers.getOrDefault(sessionId)
  if result.isNil:
    result = newSessionComposerVM(s.source, sessionId, tracker = s.tracker)
    s.composers[sessionId] = result

proc dropHeld(s: TuiSessionComposers; sessionId: string) =
  if sessionId in s.held:
    s.held[sessionId].page.dispose()
    s.held.del sessionId

proc heldPageOf*(s: TuiSessionComposers; sessionId: string): InboxItemVM =
  ## The page of the item that holds session `sessionId` on the operator
  ## (of the connected server), loaded; nil when none does. Made afresh only
  ## when the held item changes; the previous page is disposed.
  if s.isNil or s.inbox.isNil or sessionId.len == 0: return nil
  let (found, item) = s.inbox.heldItemOf("", sessionId)
  if not found:
    s.dropHeld(sessionId)
    return nil
  if sessionId in s.held and s.held[sessionId].itemId == item.id:
    return s.held[sessionId].page
  s.dropHeld(sessionId)
  result = newInboxItemVM(s.source, InboxItemRef(server: "", id: item.id), sessionId,
                          tracker = s.tracker)
  result.load()
  s.held[sessionId] = (item.id, result)

proc drawSessionTabBody*(c: var AhCanvas; s: TuiSessionComposers; sessionId: string;
                         timeline: SessionTimelineVM; width, height: int): int
                        {.discardable.} =
  ## Session `sessionId`'s tab body on `c`, `width` x `height` cells: its
  ## activity, then a row apart the card of the item that holds it (if one
  ## does), then a row apart its composer at the foot. The composer comes
  ## first, then the card, and the activity takes the rows left. Returns the
  ## rows the activity was given (0 when it was not drawn). With no
  ## composer, the activity alone, as before.
  let composer = s.composerOf(sessionId)
  if composer.isNil:
    if not timeline.isNil and height >= MinActivityRows:
      c.drawSessionActivity(timeline, 0, 0, width, height)
      return height
    return 0
  let composerRows = composer.sessionComposerRows(width)
  if composerRows > height: return 0
  var above = height - composerRows - 1        # what the composer leaves
  let page = s.heldPageOf(sessionId)
  var heldRows = 0
  if not page.isNil and above > 0:
    heldRows = min(heldCardRows(page, width, c.p), above)
    discard c.drawHeldCard(page, nil, above - heldRows, 0, width, heldRows)
    above -= heldRows + 1
  if not timeline.isNil and above >= MinActivityRows:
    c.drawSessionActivity(timeline, 0, 0, width, above)
    result = above
  discard c.drawSessionComposer(composer, nil, height - composerRows, 0, width)
