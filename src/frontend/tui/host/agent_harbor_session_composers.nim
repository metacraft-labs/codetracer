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
##
## Presses on the tab (`pressTabBody`) reach what its body last drew
## (`drawTabBody` keeps each session's drawing): the held card's and the
## composer's buttons run as the keys' operations do (`Submit` and `Send` as
## Enter), and a press on the answer field or the composer's field gives it
## the focus, as `a` and the keys do. The held card of an agent's approval
## request decided in Agent Harbor offers `Open in Agent Harbor` with the
## host's action (`openInAgentHarbor`), and its link alone without one.

import std/tables

import nim_agents_isonim_viewmodels
import ../../styles/agent_harbor_palette
from ../../viewmodel/views/agent_harbor_changes_inbox_words import AgentHarborInboxItemContext
from ../app/views/styled_row import StyledGrid
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm
import ../../viewmodel/input/text_entry
from ../../viewmodel/keymap/scope_path import SessionComposerScope, InboxPanelScope
import ../agent_harbor/[ah_tui_canvas, ah_tui_changes_inbox_parts, ah_tui_changes_panel,
                        ah_tui_session_activity, ah_tui_session_composer]
from ../../viewmodel/views/agent_harbor_changes_inbox_words import AgentHarborChangesContext
import ../../headless_app/agent_harbor_session_parts
from nim_agents_isonim_viewmodels/agent_harbor/changes_vm import ChangesVM

export text_entry

type
  HeldPage = tuple[itemId: string, page: InboxItemVM]

  FieldFocus* = enum
    ## Which of a session tab's fields has the focus; `ffNone`: its activity.
    ffNone, ffComposer, ffAnswer

  TuiSessionComposers* = ref object
    source: AgentHarborDataSource
    tracker: ActionTracker
    inbox: InboxVM
    composers: Table[string, SessionComposerVM]
    held: Table[string, HeldPage]
    focus: Table[string, FieldFocus]
    entries: Table[string, TextEntry]       ## each session's composer field
    answers: Table[string, TextEntry]       ## each held page's answer field
    drawn: Table[string, AhCanvas]          ## each session's last drawn tab body
    openInAgentHarbor: proc(sessionId: string)
      ## The held card's `Open in Agent Harbor` (nil: the link alone).

  TabParts* = object
    ## The two parts a session's tab switches between (`SessionPart`) and
    ## what the second is drawn from. With no `show` the tab has no switch
    ## line and draws its activity.
    shown*: SessionPart
    show*: proc(part: SessionPart)
      ## A press on a part's name.
    changes*: ChangesVM
    context*: AgentHarborChangesContext
    state*: AhP3State
      ## Where the Changes panel is scrolled to and its dropped select.

const MinActivityRows = 3
  ## Below this the activity is not drawn: the composer and the held card
  ## come first.

proc newTuiSessionComposers*(source: AgentHarborDataSource;
                             openInAgentHarbor: proc(sessionId: string) = nil):
                            TuiSessionComposers =
  ## The composers, and the inbox that says which item holds each session,
  ## of the sessions opened over `source` (nil: none is drawn).
  ## `openInAgentHarbor` is the held card's `Open in Agent Harbor`
  ## (`terminalOpenInAgentHarbor`); nil, the card shows the link alone.
  result = TuiSessionComposers(source: source, tracker: newActionTracker(),
                               openInAgentHarbor: openInAgentHarbor)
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
  s.answers.del sessionId
  if s.focus.getOrDefault(sessionId) == ffAnswer: s.focus[sessionId] = ffNone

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

# ---------------------------------------------------------------------------
# Typing (Agent-Harbor-Front-End.md "Driving a session from its tab")
# ---------------------------------------------------------------------------

proc focusOf*(s: TuiSessionComposers; sessionId: string): FieldFocus =
  ## Which of session `sessionId`'s fields has the focus.
  if s.isNil: ffNone else: s.focus.getOrDefault(sessionId)

proc focusedInput*(s: TuiSessionComposers; sessionId: string): string =
  ## The focused field's input name on the focus path
  ## (`SessionComposerFieldInput`, `InboxAnswerFieldInput`), "" for none.
  case s.focusOf(sessionId)
  of ffNone: ""
  of ffComposer: SessionComposerFieldInput
  of ffAnswer: InboxAnswerFieldInput

proc focusedPath*(s: TuiSessionComposers; sessionId: string
                 ): tuple[scope, input: string] =
  ## The focused field's place on the focus path: the composer's input on
  ## the `sessionComposer` scope, the held card's answer field on the inbox
  ## page's scope; ("", "") for none.
  case s.focusOf(sessionId)
  of ffNone: ("", "")
  of ffComposer: (SessionComposerScope, SessionComposerFieldInput)
  of ffAnswer: (InboxPanelScope, InboxAnswerFieldInput)

proc composerEntry(s: TuiSessionComposers; sessionId: string): TextEntry =
  ## The composer field's text and caret, following its viewmodel.
  let vm = s.composerOf(sessionId)
  if vm.isNil: return nil
  result = s.entries.getOrDefault(sessionId)
  if result.isNil:
    result = newTextEntry(vm.text.val, proc(text: string) = vm.setText(text))
    s.entries[sessionId] = result
  result.follow(vm.text.val)

proc answerEntry(s: TuiSessionComposers; sessionId: string): TextEntry =
  ## The held page's answer field's text and caret, following the page.
  let page = s.heldPageOf(sessionId)
  if page.isNil: return nil
  result = s.answers.getOrDefault(sessionId)
  if result.isNil:
    result = newTextEntry(page.text.val, proc(text: string) = page.setText(text))
    s.answers[sessionId] = result
  result.follow(page.text.val)

proc entryOf(s: TuiSessionComposers; sessionId: string): TextEntry =
  case s.focusOf(sessionId)
  of ffNone: nil
  of ffComposer: s.composerEntry(sessionId)
  of ffAnswer: s.answerEntry(sessionId)

proc focusField*(s: TuiSessionComposers; sessionId: string; field: FieldFocus): bool =
  ## Gives session `sessionId`'s `field` the focus (`ffNone`: back to the
  ## activity); false, and nothing changed, when it has no such field.
  if s.isNil or sessionId.len == 0: return false
  case field
  of ffNone: discard
  of ffComposer:
    if s.composerEntry(sessionId).isNil: return false
  of ffAnswer:
    if s.answerEntry(sessionId).isNil: return false
  s.focus[sessionId] = field
  true

proc typeInto*(s: TuiSessionComposers; sessionId, text: string): bool =
  ## A typed character (or text) into the focused field; false with none.
  let e = s.entryOf(sessionId)
  if e.isNil: return false
  e.typeText(text)
  true

proc pasteInto*(s: TuiSessionComposers; sessionId, clipboard: string): bool =
  ## The clipboard's first line into the focused field; false with none.
  let e = s.entryOf(sessionId)
  if e.isNil: return false
  e.paste(clipboard)
  true

proc runFieldOperation*(s: TuiSessionComposers; sessionId, operation: string;
                        nowMs = -1'i64): bool =
  ## An operation the keys resolved while session `sessionId`'s tab is shown:
  ## `session-composer.focus` from its activity, or, while a field has the
  ## focus, the input table's: `input.commit` sends the instruction (or
  ## submits the answer), `input.cancel` gives the focus back to the
  ## activity (nothing sent, the text kept), the moves and deletes edit the
  ## field. False for any other, which the window's later layers take.
  if s.isNil or sessionId.len == 0: return false
  if operation == SessionComposerFocusOperation:
    return s.focusField(sessionId, ffComposer)
  let focus = s.focusOf(sessionId)
  if focus == ffNone: return false
  case operation
  of InputCommit:
    case focus
    of ffComposer:
      discard s.composerOf(sessionId).runSessionComposerOperation(SessionComposerSendOperation)
    of ffAnswer:
      let page = s.heldPageOf(sessionId)
      if not page.isNil: discard page.submit(nowMs)
    of ffNone: discard
    true
  of InputCancel:
    s.focus[sessionId] = ffNone
    true
  else:
    let e = s.entryOf(sessionId)
    not e.isNil and e.applyInputOperation(operation)

proc drawPartSwitch(c: var AhCanvas; parts: TabParts; row, width: int) =
  ## The switch line: the two parts' names a cell in, two cells apart, the
  ## one shown bold in the body ink, a press on the other showing it.
  let line = c.node(nil, row, 0, width, 1, [("session-parts", $parts.shown)])
  var x = 1
  for part in SessionPart:
    let active = part == parts.shown
    let w = widthOf($part)
    let n = c.node(line, row, x, w, 1, [("session-part", $part), ("active", $active)])
    discard c.text(n, row, x, w, $part, if active: c.p.textBody else: c.p.textLabel,
                   bold = active)
    if not active:
      let (show, other) = (parts.show, part)   # copies: `part` is borrowed
      c.target(row, x, w, 1, proc() = show(other))
    x += w + 2

proc drawTabPart(c: var AhCanvas; timeline: SessionTimelineVM; parts: TabParts;
                 width, height: int): int =
  ## The part of the tab above its card and composer, in `height` rows: the
  ## switch line when the tab has one, then the activity or the changes.
  ## Returns the rows the activity was given, 0 while it is not drawn.
  var top = 0
  if not parts.show.isNil and height > 0:
    c.drawPartSwitch(parts, 0, width)
    top = 1
  if height - top < MinActivityRows: return 0
  if parts.shown == spChanges and not parts.changes.isNil:
    c.drawChangesPanel(parts.changes, top, 0, width, height - top, parts.context, parts.state)
  elif not timeline.isNil:
    c.drawSessionActivity(timeline, top, 0, width, height - top)
    result = height - top

proc drawSessionTabBody*(c: var AhCanvas; s: TuiSessionComposers; sessionId: string;
                         timeline: SessionTimelineVM; width, height: int;
                         parts = TabParts()): int
                        {.discardable.} =
  ## Session `sessionId`'s tab body on `c`, `width` x `height` cells: its
  ## activity (or, with `parts`, the part of the two the tab shows, under
  ## the line that switches them), then a row apart the card of the item that holds it (if one
  ## does), then a row apart its composer at the foot. The composer comes
  ## first, then the card, and the activity takes the rows left. Returns the
  ## rows the activity was given (0 when it was not drawn). With no
  ## composer, the activity alone, as before.
  let composer = s.composerOf(sessionId)
  if composer.isNil:
    return c.drawTabPart(timeline, parts, width, height)
  let composerRows = composer.sessionComposerRows(width)
  if composerRows > height: return 0
  var above = height - composerRows - 1        # what the composer leaves
  let page = s.heldPageOf(sessionId)
  var heldRows = 0
  if not page.isNil and above > 0:
    heldRows = min(heldCardRows(page, width, c.p), above)
    let caret = if s.focusOf(sessionId) == ffAnswer: s.answerEntry(sessionId).caret else: -1
    let ctx = AgentHarborInboxItemContext(onOpenInAgentHarbor: s.openInAgentHarbor)
    let before = c.root.children.len
    discard c.drawHeldCard(page, nil, above - heldRows, 0, width, heldRows, ctx, caret)
    # A press on the answer field gives it the focus, as the keys do.
    for i in before ..< c.root.children.len:
      let field = c.root.children[i].first("answer-field")
      if not field.isNil:
        let id = sessionId
        c.target(field.row, field.col, field.width, field.height,
                 proc() = discard s.focusField(id, ffAnswer))
    above -= heldRows + 1
  result = c.drawTabPart(timeline, parts, width, above)
  let caret = if s.focusOf(sessionId) == ffComposer: s.composerEntry(sessionId).caret else: -1
  discard c.drawSessionComposer(composer, nil, height - composerRows, 0, width, caret)
  # A press on the composer's field (its first rows, above the buttons)
  # gives it the focus, as `a` does.
  let n = c.root.children[^1]
  if n.children.len > 0:
    let field = n.children[0]
    let id = sessionId
    c.target(field.row, field.col, field.width, field.height,
             proc() = discard s.focusField(id, ffComposer))

proc drawTabBody*(s: TuiSessionComposers; sessionId: string;
                  timeline: SessionTimelineVM; width, height: int;
                  p: AhPalette; parts = TabParts()
                 ): tuple[grid: StyledGrid, activityRows: int] =
  ## Session `sessionId`'s tab body drawn afresh (`drawSessionTabBody`),
  ## `width` x `height` cells in `p`, kept as the drawing a press on the tab
  ## reaches (`pressTabBody`).
  var c = newAhCanvas(width, height, p)
  result.activityRows = c.drawSessionTabBody(s, sessionId, timeline, width, height,
                                                 parts)
  result.grid = c.grid
  if not s.isNil: s.drawn[sessionId] = c

proc drawnBodyOf*(s: TuiSessionComposers; sessionId: string): AhCanvas =
  ## Session `sessionId`'s last drawn tab body (an empty canvas before the
  ## first).
  if s.isNil: return
  s.drawn.getOrDefault(sessionId)

proc pressTabBody*(s: TuiSessionComposers; sessionId: string; row, col: int): bool =
  ## A press at (`row`, `col`) of session `sessionId`'s last drawn tab body:
  ## runs the control drawn there; false when none is.
  if s.isNil or sessionId notin s.drawn: return false
  s.drawn[sessionId].press(row, col)
