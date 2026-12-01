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
## Presses are routed: `Send` and `Stop` carry their operations, bound on
## their elements (`element_operations.bindElementOperation`), which the
## page's one pointer listener runs. Desktop only.

when not defined(js) or defined(ctWeb):
  {.error: "ui/agent_harbor_session_composer is the desktop renderer's".}

import std/tables
import isonim/core/owner
import isonim/web/dom_api as isonim_dom
import isonim/web/web_renderer
import nim_agents_isonim_viewmodels
import ../viewmodel/views/isonim_agent_harbor_session_composer_view

const
  SessionComposerHostId* = "agent-harbor-session-composer-host"
    ## The element the composer is mounted in, the session view's last child.

var
  composers = initTable[string, SessionComposerVM]()
  composerSource: AgentHarborDataSource = nil
  actions: ActionTracker = nil
  mountedFor = ""
    ## The session whose composer is mounted ("" for none).
  unmount: proc() = nil

proc composerOf(source: AgentHarborDataSource; sessionId: string): SessionComposerVM =
  ## The session's composer over `source`, made on first use. A new source
  ## (the window's feed started again) starts every composer afresh.
  if source != composerSource:
    composers.clear()
    composerSource = source
    actions = newActionTracker()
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
    let composer = renderSessionComposer[WebRenderer, isonim_dom.Element](WebRenderer(), vm)
    discard isonim_dom.appendChild(node, isonim_dom.Node(composer))
