## ui/agent_harbor_session_composer.nim — the desktop window's composer at
## the foot of an opened Agent Harbor session's tab (CTF-M13 (b)): the
## follow-up field, `Send` and `Stop`, drawn by the shared view
## (`viewmodel/views/isonim_agent_harbor_session_composer_view`) under the
## session's activity.
##
## The session view (`ui/agent_harbor_sessions`) calls
## `drawSessionComposer` once per draw, with the window's source and the
## shown session; this module keeps one composer viewmodel per session (what
## was typed in a tab stays with it while another tab is shown), all sharing
## one action tracker, and mounts the shown session's composer once while it
## stays shown. Its writes go through the source's `submitAction`, which
## the window's host-fed source sends over the main process's action
## channel (manager decision D92: no window holds the server's key).
##
## Above the composer, the held card: the page of the inbox item that holds
## the shown session on the operator, a question or a permission gate
## (`heldItemOf`), drawn by the inbox's own page
## (`isonim_agent_harbor_session_composer_view.renderHeldCard`). The window's
## inbox (`InboxVM`) is read and followed over the same source, which the
## main process serves (`CODETRACER::agent-harbor-inbox-read` and
## `-inbox-follow`). An approval decided only in Agent Harbor offers `Open in
## Agent Harbor` where the platform can open it
## (`capOpenAgentHarborTask`, `ShellFacade.openAgentHarborTask`); elsewhere
## its link is shown.
##
## Presses are routed: `Send` and `Stop` carry their operations, bound on
## their elements (`element_operations.bindElementOperation`), which the
## page's one pointer listener runs. Desktop only.

# The desktop renderer's: only `ui/agent_harbor_sessions`, which the web build
# never imports, draws it.
when not defined(js):
  {.error: "ui/agent_harbor_session_composer is the desktop renderer's".}

import std/tables
import isonim/core/[owner, computation, batch]
import isonim/web/dom_api as isonim_dom
import isonim/web/web_renderer
import nim_agents_isonim_viewmodels
import ../viewmodel/views/isonim_agent_harbor_session_composer_view
import ../viewmodel/views/agent_harbor_changes_inbox_words
import ../viewmodel/platform/platform
from ../platform_host import ctPlatform

const
  SessionComposerHostId* = "agent-harbor-session-composer-host"
    ## The element the composer is mounted in, the session view's last child.
  HeldCardSlotClass* = "agent-harbor-held-slot"
    ## The held card's place, above the composer in the same host.

var
  composers = initTable[string, SessionComposerVM]()
  composerSource: AgentHarborDataSource = nil
  actions: ActionTracker = nil
  inbox: InboxVM = nil
    ## The window's inbox over the composers' source, read once per source.
  mountedFor = ""
    ## The session whose composer is mounted ("" for none).
  unmount: proc() = nil

proc composerOf(source: AgentHarborDataSource; sessionId: string): SessionComposerVM =
  ## The session's composer over `source`, made on first use. A new source
  ## (the window's feed started again) starts every composer afresh.
  if source != composerSource:
    composers.clear()
    if not inbox.isNil: inbox.dispose()
    composerSource = source
    actions = newActionTracker()
    inbox = newInboxVM(source, tracker = actions)
    inbox.load()
  if sessionId notin composers:
    composers[sessionId] = newSessionComposerVM(source, sessionId, tracker = actions)
  composers[sessionId]

proc composerHost(view: isonim_dom.Element): isonim_dom.Element =
  result = isonim_dom.getElementById(isonim_dom.document, cstring SessionComposerHostId)
  if not isonim_dom.isNodeNil(isonim_dom.Node(result)): return
  result = isonim_dom.createElement(isonim_dom.document, cstring"div")
  isonim_dom.setAttribute(result, cstring"id", cstring SessionComposerHostId)
  isonim_dom.setAttribute(result, cstring"class", cstring SessionComposerHostId)
  discard isonim_dom.appendChild(isonim_dom.Node(view), isonim_dom.Node(result))

proc openInAgentHarbor(): proc(sessionId: string) =
  ## The held card's `Open in Agent Harbor`, where the platform can open an
  ## Agent Harbor session (the Electron desktop); nil elsewhere, so the card
  ## shows the link alone.
  let host = ctPlatform()
  if host.isNil or not host.can(capOpenAgentHarborTask): return nil
  result = proc(sessionId: string) =
    discard host.shell.openAgentHarborTask(sessionId)

proc mountHeldCard(slot: isonim_dom.Element; source: AgentHarborDataSource;
                   sessionId: string) =
  ## Keeps `slot` showing the card of the item that holds `sessionId`, if
  ## any: the item's page is made afresh when the held item changes, and
  ## disposed with it.
  let held = createMemo(proc(): string =
    let found = heldItemOf(inbox, "", sessionId)
    if found.found: found.item.id else: "")
  let ctx = AgentHarborInboxItemContext(onOpenInAgentHarbor: openInAgentHarbor())
  createRenderEffect proc() =
    let itemId = held.val
    let node = isonim_dom.Node(slot)
    while not isonim_dom.isNodeNil(node.firstChild):
      discard isonim_dom.removeChild(node, node.firstChild)
    if itemId.len == 0: return
    untrack proc() =
      let page = newInboxItemVM(source, InboxItemRef(server: "", id: itemId),
                                sessionId, tracker = actions)
      onCleanup proc() = page.dispose()
      page.load()
      let card = renderHeldCard[WebRenderer, isonim_dom.Element](WebRenderer(), page, ctx)
      discard isonim_dom.appendChild(node, isonim_dom.Node(card))

proc drawSessionComposer*(view: isonim_dom.Element; source: AgentHarborDataSource;
                          shown: string) =
  ## Mounts the composer of `shown` (the session whose tab is shown; "" for
  ## none) at the foot of the session view `view`, over `source` (nil while
  ## the window has none: nothing is drawn).
  let host = view.composerHost()
  let wanted = if source.isNil: "" else: shown
  if wanted == mountedFor and (wanted.len == 0 or source == composerSource): return
  if not unmount.isNil:
    unmount()
    unmount = nil
  let node = isonim_dom.Node(host)
  while not isonim_dom.isNodeNil(node.firstChild):
    discard isonim_dom.removeChild(node, node.firstChild)
  mountedFor = wanted
  if wanted.len == 0: return
  let vm = composerOf(source, wanted)
  createDetachedRoot proc(disposeRoot: proc()) =
    unmount = disposeRoot
    # The held card between the activity and the composer (Note 767's
    # placement), then the composer.
    let slot = isonim_dom.createElement(isonim_dom.document, cstring"div")
    isonim_dom.setAttribute(slot, cstring"class", cstring HeldCardSlotClass)
    discard isonim_dom.appendChild(node, isonim_dom.Node(slot))
    mountHeldCard(slot, source, wanted)
    let composer = renderSessionComposer[WebRenderer, isonim_dom.Element](WebRenderer(), vm)
    discard isonim_dom.appendChild(node, isonim_dom.Node(composer))
