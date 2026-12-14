## gpui/host/agent_harbor_session_composers.nim -- CTF-M13 (b): the composers
## of the GPUI window's opened Agent Harbor session tabs.
##
## One `SessionComposerVM` per opened session, kept while the window runs, so
## a session's typed instruction and the state of its last Send and Stop
## survive switching tabs; all of them share one `ActionTracker`, as the
## desktop's do (`ui/agent_harbor_session_composer`). They send through the
## window's live source (`AgentHarborSource.live`), the connected server's
## (no fleet server: `server` is ""). A different source (the window
## reconnected) starts them afresh.
##
## The held card: the window follows the server's inbox (an `InboxVM` over
## the same live source, which the window's `tick` pumps with everything
## else, sharing the composers' tracker), and the shown session's held item
## (`heldItemOf`: its question or permission gate) is drawn over its
## composer as that item's page (`InboxItemVM`). The page is made when the
## held item changes and disposed with it.
##
## Typing (Agent-Harbor-Front-End.md "Driving a session from its tab"): one of
## the tab's two fields may hold the focus, the composer's instruction or the
## held card's answer, through the window's one key pipeline, as the find
## field types. `session-composer.focus` (`a` in the activity) or a press on
## the composer's field gives it the focus; a press on the answer field gives
## that one. While a field has it, the window's scope path ends in that field
## (`fieldScopePath`: an input on the focus path, so the input table is
## active), a printable key is typed into it and the input table's
## operations edit it (`applyFieldResolution`, `runFieldOperation`), each
## edit handed to the field's viewmodel (`TextEntry`). Enter sends the
## instruction (or submits the answer); the cancel key gives the keys back
## to the activity, the text kept and nothing sent.

import std/[strutils, tables]
import isonim/core/signals
import nim_agents_isonim_viewmodels/agent_harbor/[data_source, action_tracker,
                                                  session_composer_vm, inbox_vm,
                                                  inbox_item_vm]
import nim_agents/agent_harbor/inbox
import ../../headless_app/agent_harbor_host
import ../../headless_app/welcome_tabs
import ./agent_harbor_window
import ../../viewmodel/input/text_entry
import ../../viewmodel/keymap/[editing_keymap, scope_path]
import ../../viewmodel/views/agent_harbor_session_composer_words

export text_entry

type
  ComposerField* = enum
    ## Which of a session tab's fields holds the keys.
    cfNone          ## neither: the activity has them
    cfInstruction   ## the composer's instruction
    cfAnswer        ## the held card's answer

  SessionComposers* = ref object
    source: AgentHarborDataSource
    tracker: ActionTracker
    composers: Table[string, SessionComposerVM]
    inbox: InboxVM            ## the source's inbox, followed once asked for
    heldId: string            ## the item `held` is the page of ("" for none)
    held: InboxItemVM
    field: ComposerField      ## the focused field, of `fieldSession`'s tab
    fieldSession: string
    entry: TextEntry          ## the focused field's text and caret

proc newSessionComposers*(): SessionComposers =
  SessionComposers(tracker: newActionTracker())

proc leaveField*(set: SessionComposers) =
  ## Gives the keys back to the activity; what was typed stays.
  if set.isNil: return
  set.field = cfNone
  set.fieldSession = ""
  set.entry = nil

proc dropHeld(set: SessionComposers) =
  if set.field == cfAnswer: set.leaveField()
  if not set.held.isNil: set.held.dispose()
  set.held = nil
  set.heldId = ""

proc follow(set: SessionComposers; source: AgentHarborDataSource) =
  ## Starts afresh over `source` when it is not the one followed: new
  ## composers, a new tracker, the inbox read again over it.
  if source == set.source: return
  set.leaveField()
  set.dropHeld()
  if not set.inbox.isNil: set.inbox.dispose()
  set.source = source
  set.tracker = newActionTracker()
  set.composers.clear()
  set.inbox = newInboxVM(source, tracker = set.tracker)
  set.inbox.load()

proc composerOf*(set: SessionComposers; source: AgentHarborDataSource;
                 sessionId: string): SessionComposerVM =
  ## The composer of the session `sessionId` over `source`, made the first
  ## time it is asked for; nil with no source, session or set.
  if set.isNil or source.isNil or sessionId.len == 0: return nil
  set.follow(source)
  result = set.composers.getOrDefault(sessionId)
  if result.isNil:
    result = newSessionComposerVM(source, sessionId, tracker = set.tracker)
    set.composers[sessionId] = result

proc shownSession*(w: AgentHarborWindow; tabs: WelcomeTabs
                  ): tuple[source: AgentHarborDataSource, id: string] =
  ## The shown Agent Harbor session's tab's live source and session id; nil
  ## and "" while no such tab is shown (or its server is not connected).
  if w.isNil or w.source.isNil or w.source.live.isNil: return
  if not w.shownView(tabs).shown: return
  (AgentHarborDataSource(w.source.live), tabs.shownTab.agentSessionId)

proc shownComposer*(set: SessionComposers; w: AgentHarborWindow;
                    tabs: WelcomeTabs): SessionComposerVM =
  ## The composer of the shown Agent Harbor session's tab, nil while no such
  ## tab is shown.
  let shown = shownSession(w, tabs)
  if shown.id.len == 0: return nil
  set.composerOf(shown.source, shown.id)

proc heldPageOf*(set: SessionComposers; source: AgentHarborDataSource;
                 sessionId: string): InboxItemVM =
  ## The page of the inbox item that holds the session `sessionId` over
  ## `source` (its question or permission gate), loaded; nil while none
  ## does. A page is kept while the same item holds the session.
  if set.isNil or source.isNil or sessionId.len == 0: return nil
  set.follow(source)
  let held = heldItemOf(set.inbox, "", sessionId)
  if not held.found:
    set.dropHeld()
    return nil
  if held.item.id != set.heldId:
    set.dropHeld()
    set.held = newInboxItemVM(source, InboxItemRef(server: "", id: held.item.id),
                              sessionId, tracker = set.tracker)
    set.held.load()
    set.heldId = held.item.id
  set.held

proc shownHeld*(set: SessionComposers; w: AgentHarborWindow;
                tabs: WelcomeTabs): InboxItemVM =
  ## The held item's page of the shown Agent Harbor session's tab, nil while
  ## none (or no such tab).
  let shown = shownSession(w, tabs)
  if shown.id.len == 0: return nil
  set.heldPageOf(shown.source, shown.id)

# ---------------------------------------------------------------------------
# Typing into the fields
# ---------------------------------------------------------------------------

proc focusedField*(set: SessionComposers; sessionId: string): ComposerField =
  ## The field of `sessionId`'s tab that holds the keys (`cfNone`: none).
  if set.isNil or sessionId.len == 0 or set.fieldSession != sessionId: cfNone
  else: set.field

proc fieldCaret*(set: SessionComposers; sessionId: string; field: ComposerField): int =
  ## Where the caret of `field` in `sessionId`'s tab is drawn: a byte offset
  ## into its text; -1 while that field does not hold the keys.
  if set.focusedField(sessionId) != field or field == cfNone or set.entry.isNil: -1
  else: set.entry.caret

proc fieldText(set: SessionComposers; source: AgentHarborDataSource;
               sessionId: string): string =
  ## The focused field's viewmodel's text.
  case set.focusedField(sessionId)
  of cfInstruction: set.composerOf(source, sessionId).text.val
  of cfAnswer: (if set.held.isNil: "" else: set.held.text.val)
  of cfNone: ""

proc focusInstruction*(set: SessionComposers; source: AgentHarborDataSource;
                       sessionId: string) =
  ## The composer's field of `sessionId`'s tab takes the keys, its caret at
  ## the end of what it holds.
  let vm = set.composerOf(source, sessionId)
  if vm.isNil: return
  set.field = cfInstruction
  set.fieldSession = sessionId
  let target = vm
  set.entry = newTextEntry(vm.text.val, proc(text: string) = target.setText(text))

proc focusAnswer*(set: SessionComposers; source: AgentHarborDataSource;
                  sessionId: string) =
  ## The held card's answer field of `sessionId`'s tab takes the keys; none
  ## when nothing holds the session.
  let page = set.heldPageOf(source, sessionId)
  if page.isNil: return
  set.field = cfAnswer
  set.fieldSession = sessionId
  let target = page
  set.entry = newTextEntry(page.text.val, proc(text: string) = target.setText(text))

proc fieldScopePath*(set: SessionComposers; sessionId: string): ScopePath =
  ## The end of the window's scope path while a field of `sessionId`'s tab
  ## holds the keys: its pane and the field, an input on the focus path; empty
  ## while none does (the activity's path applies).
  case set.focusedField(sessionId)
  of cfInstruction: @[pane(SessionComposerScope), element(ekInput, SessionComposerFieldInput)]
  of cfAnswer: @[pane(InboxPanelScope), element(ekInput, InboxAnswerFieldInput)]
  of cfNone: @[]

proc typeIntoField*(set: SessionComposers; source: AgentHarborDataSource;
                    sessionId, text: string): bool =
  ## Types `text` at the focused field's caret; false while none has the keys.
  if set.focusedField(sessionId) == cfNone or set.entry.isNil: return false
  set.entry.follow(set.fieldText(source, sessionId))
  set.entry.typeText(text)
  true

proc runFieldOperation*(set: SessionComposers; source: AgentHarborDataSource;
                        sessionId, operation: string;
                        clipboard: proc(): string = nil; nowMs = -1'i64): bool =
  ## Performs the input operation `operation` on the focused field of
  ## `sessionId`'s tab: an edit or a move (`TextEntry`), a paste of the
  ## clipboard's first line, Enter (the instruction sent, or the answer
  ## submitted) or the cancel key (the keys back to the activity). False
  ## while no field has the keys, or for an operation the field does not take.
  let field = set.focusedField(sessionId)
  if field == cfNone or set.entry.isNil: return false
  set.entry.follow(set.fieldText(source, sessionId))
  case operation
  of InputCommit:
    case field
    of cfInstruction:
      discard set.composerOf(source, sessionId).runSessionComposerOperation(
        SessionComposerSendOperation)
    of cfAnswer:
      if not set.held.isNil: discard set.held.submit(nowMs)
    of cfNone: discard
    # An instruction sent empties the field: the caret follows.
    if not set.entry.isNil: set.entry.follow(set.fieldText(source, sessionId))
    true
  of InputCancel:
    set.leaveField()
    true
  of InputPaste:
    set.entry.paste(if clipboard.isNil: "" else: clipboard())
    true
  else:
    if not operation.startsWith("input."): return false
    set.entry.applyInputOperation(operation)

proc applyFieldResolution*(set: SessionComposers; source: AgentHarborDataSource;
                           sessionId: string; res: EditingResolution;
                           clipboard: proc(): string = nil; nowMs = -1'i64): bool =
  ## A key's resolution in `sessionId`'s tab, applied as the window's key
  ## handler applies it: `session-composer.focus` focuses the composer's
  ## field; while a field has the keys a printable key is typed into it and an
  ## input operation edits it. False for a resolution none of these take.
  case res.kind
  of erCharacter:
    set.typeIntoField(source, sessionId, res.character)
  of erOperation:
    if res.operation == SessionComposerFocusOperation:
      set.focusInstruction(source, sessionId)
      set.focusedField(sessionId) == cfInstruction
    else:
      set.runFieldOperation(source, sessionId, res.operation, clipboard, nowMs)
  else: false
