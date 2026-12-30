## headless_app/agent_harbor_strip_views.nim — what every front-end shows
## from the Agent Harbor session strip: the session list the item opens
## (`sessionsMenuOf`), the item's words (`itemWordsOf`) and an opened
## session's tab (`sessionViewOf`).
##
## They read only the strip (nim-agents-isonim-viewmodels'
## `SessionTabStripVM`), so the terminal and the GPUI window (through
## `agent_harbor_host`, which owns their native live source) and the desktop
## app's renderer (whose source its main process feeds, manager decision
## D92) say the same things. The words are `agent_harbor_words`'. Pure:
## native and JavaScript. Tested by
## `viewmodel/tests/unit/test_ctf_m3_agent_harbor_strip_views.nim`.

import isonim/core/signals
# The strip's own module (it exports `session_items`), not the umbrella
# `nim_agents_isonim_viewmodels`, which links `std/osproc` through
# `activity_vm`; `viewmodels/agent_harbor_tab_records` imports this module
# and has to stay host-free (ci/test/hostfree-build.sh).
import nim_agents_isonim_viewmodels/agent_harbor/session_tabs_vm
import ./[agent_harbor_words, agent_session_model, context_menu_model]

export agent_harbor_words, agent_session_model

proc unavailable*(strip: SessionTabStripVM): bool =
  ## The server refused the listing or could not be read.
  not strip.isNil and strip.state.val == asError

proc itemWordsOf*(strip: SessionTabStripVM): tuple[full, short: string] =
  ## The item's words in a window, full and short ("" draws no item).
  if strip.isNil: return ("", "")
  agentHarborItemWords(strip.listedSessions.len, strip.unavailable)

proc sessionsMenuOf*(strip: SessionTabStripVM): ContextMenuModel =
  ## The session list, as the menu the item opens: one entry per listed
  ## session without a tab, carrying its id and called by its title (the
  ## label chain, nim-agents' `titleOf`). The sessions needing input come
  ## first, then the running ones, then the rest, each group in launch order
  ## (the viewmodels' `listedSessions`). Then, while
  ## only the newest part of the fleet is held, the "showing newest N of M"
  ## line. With no session waiting, one disabled line says so. When the
  ## server refused or could not be read, one disabled line says which,
  ## with the server's answer as its reason, never an empty list.
  result = ContextMenuModel(kind: cmkAgentHarborSessions)
  if strip.isNil: return
  if strip.unavailable:
    let error = strip.error.val
    result.entries.add ContextMenuEntry(label: agentHarborErrorWords(error),
      action: caNone, enabled: false, reason: error)
    return
  for item in strip.listedSessions:
    var hint = item.statusLabel
    if item.originShort.len > 0: hint.add " · " & item.originShort
    result.entries.add ContextMenuEntry(label: item.title, hint: hint,
      action: caOpenAgentHarborSession, enabled: true,
      carriesValue: true, value: item.id)
  if result.entries.len == 0:
    result.entries.add ContextMenuEntry(
      label: "No Agent Harbor session waiting", action: caNone,
      enabled: false, reason: "every listed session has a tab")
  let note = strip.partialListingNote
  if note.len > 0:
    result.entries.add ContextMenuEntry(label: note, action: caNone,
      enabled: false, reason: "the server lists more sessions than one page")

proc sessionViewOf*(strip: SessionTabStripVM; id: string;
                    serverNote: string; activityShown = false): AgentSessionView =
  ## What session `id`'s tab shows: the facts the session strip knows, and
  ## `serverNote` (which server it came from, said by the host that knows),
  ## followed, for a host that does not draw the session's activity
  ## (`activityShown` false), by the note that it is not shown yet. A session
  ## with no tab shows its id alone.
  result = AgentSessionView(shown: true, title: id)
  if strip.isNil: return
  for tab in strip.tabs:
    if tab.id != id: continue
    result.title = tab.title
    result.facts = @[
      AgentSessionFact(label: "State", value: tab.statusLabel),
      AgentSessionFact(label: "Waiting", value: tab.waitText),
      AgentSessionFact(label: "Started in", value: tab.originLabel),
      AgentSessionFact(label: "Initiative", value: tab.initiativeTitle),
      AgentSessionFact(label: "Session", value: tab.id)]
    result.note =
      if activityShown: serverNote
      elif serverNote.len > 0: serverNote & " The session's activity is not shown here yet."
      else: "The session's activity is not shown here yet."
    return
