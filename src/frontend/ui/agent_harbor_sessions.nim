## ui/agent_harbor_sessions.nim — the desktop window's Agent Harbor
## sessions: the session strip over the feed its main process serves
## (manager decision D92), the caption bar's item and the opened sessions'
## tabs (D88), the session list the item opens, and the view an opened
## session's tab shows in place of the panes: the session's facts and,
## beneath them, its activity, live (CTF-M3), one timeline per opened tab
## as the native hosts keep them (`headless_app/agent_harbor_timelines`),
## drawn by the Agent Activity view
## (`viewmodel/views/isonim_agent_harbor_session_activity_view`).
##
## What the bar holds, what a press names and what everything says are pure
## (`headless_app/agent_harbor_tab_records`, `agent_harbor_strip_views`);
## this module owns the window's half: the feed over Electron's IPC
## (`viewmodel/host/agent_harbor_window_feed`), redrawing the bar when the
## strip changes, the menu, and the session view's DOM. `ui/session_tabs`
## draws the bar. Desktop only: the web front-end has no main process to
## follow a server for it.
##
## The activity takes the keys and presses by the terminal's rule
## (`headless_app/agent_harbor_activity_input`): its element is the
## `sessionActivity` scope, so a key pressed with the focus in it resolves
## in the window's one key listener (`ui/key_router`) through the activity's
## own table first and the window's after it, and the activity's operations
## run on the shown timeline; a press on one of its elements is resolved by
## the page's pointer listener and runs on the element's target. Showing a
## session's tab gives its activity the focus. The wheel is the browser's
## own scrolling of the list.
##
## The session view carries `data-ah-*` facts (`surface`, `session-title`,
## `session-fact` with `session-value`, `session-note`), as the GPUI
## window's does, and the activity its lines' facts (`data-ah-line`, ...),
## so a test reads what it shows.

when not defined(js) or defined(ctWeb):
  {.error: "ui/agent_harbor_sessions is the desktop renderer's".}

import std/[jsffi, jsconsole]
import isonim/core/[owner, signals, computation]
import isonim/web/dom_api as isonim_dom
import kdom except Location
import nim_agents_isonim_viewmodels
import ../context_menu_item
from ../viewmodel/views/context_menu_bridge import showContextMenu
import ../viewmodel/host/[desktop_electron, agent_harbor_window_feed]
import ../headless_app/[agent_harbor_strip_views, agent_harbor_tab_records,
                        agent_harbor_timelines, agent_harbor_words]
import ../viewmodel/views/isonim_agent_harbor_session_activity_view
import ../viewmodel/keymap/editing_keymap
import ../viewmodel/input/[dom_pointer, dom_pane_presses]
import ../headless_app/agent_harbor_activity_input
import isonim/web/web_renderer
from ./key_router import registerHostOperation
from ../stories/dom_activity_presses import copyToClipboard

export agent_harbor_tab_records

const
  AgentHarborSessionViewId* = "agent-harbor-session-view"
    ## The element an opened session's tab shows, over the panes.
  AgentHarborSessionInfoId = "agent-harbor-session-info"
    ## Its facts, drawn again whenever the strip changes.
  AgentHarborSessionActivityId* = "agent-harbor-session-activity"
    ## Its activity, mounted once per shown timeline.

var
  feed: AgentHarborWindowFeed = nil
  strip: SessionTabStripVM = nil
  shown = ""
    ## The opened session whose tab is shown ("" while a recording's is).
  redraw: proc() = nil
  timelines: OpenedTimelines = nil
    ## One activity timeline per opened tab.
  mounted: SessionTimelineVM = nil
    ## The timeline the activity element shows (nil for none).
  unmount: proc() = nil
    ## Disposes the mounted activity view's root.
  focusPending = false
    ## A session's tab was shown: its activity takes the focus once drawn.

proc agentHarborStrip*(): SessionTabStripVM =
  ## The window's session strip; nil until the main process names a server.
  strip

proc shownAgentSession*(): string =
  ## The opened session whose tab is shown, "" while a recording's is.
  shown

proc documentBody(): isonim_dom.Node {.importjs: "document.body@".}

proc el(tag: string): isonim_dom.Element =
  isonim_dom.createElement(isonim_dom.document, cstring tag)

proc setText(e: isonim_dom.Element; text: string) =
  discard isonim_dom.appendChild(isonim_dom.Node(e),
    isonim_dom.Node(isonim_dom.createTextNode(isonim_dom.document, cstring text)))

proc fact(e: isonim_dom.Element; name, value: string) =
  isonim_dom.setAttribute(e, cstring("data-ah-" & name), cstring value)

proc viewHost(): isonim_dom.Element =
  ## The session view's element, created over `#root-container` on first use.
  result = isonim_dom.getElementById(isonim_dom.document,
                                     cstring AgentHarborSessionViewId)
  if not isonim_dom.isNodeNil(isonim_dom.Node(result)): return
  result = el("div")
  isonim_dom.setAttribute(result, cstring"id", cstring AgentHarborSessionViewId)
  isonim_dom.setAttribute(result, cstring"class", cstring"agent-harbor-session-view")
  let root = isonim_dom.getElementById(isonim_dom.document, cstring"root-container")
  let parent = if isonim_dom.isNodeNil(isonim_dom.Node(root)): documentBody()
               else: isonim_dom.Node(root)
  discard isonim_dom.appendChild(parent, isonim_dom.Node(result))

proc clear(e: isonim_dom.Element) =
  let node = isonim_dom.Node(e)
  while not isonim_dom.isNodeNil(node.firstChild):
    discard isonim_dom.removeChild(node, node.firstChild)

proc childOf(host: isonim_dom.Element; id, class: string): isonim_dom.Element =
  ## `host`'s child `id`, created (with `class`) on first use.
  result = isonim_dom.getElementById(isonim_dom.document, cstring id)
  if not isonim_dom.isNodeNil(isonim_dom.Node(result)): return
  result = el("div")
  isonim_dom.setAttribute(result, cstring"id", cstring id)
  isonim_dom.setAttribute(result, cstring"class", cstring class)
  discard isonim_dom.appendChild(isonim_dom.Node(host), isonim_dom.Node(result))

proc shownTimeline(): SessionTimelineVM =
  ## The shown session's timeline; nil while none is shown or made.
  if shown.len == 0 or timelines.isNil: nil else: timelines.timelineOf(shown)

proc focusElement(e: isonim_dom.Element) {.importjs: "#.focus({preventScroll: true})".}

proc focusActivity(activity: isonim_dom.Element) =
  ## Gives the shown activity the focus, once, after its tab was shown: the
  ## keys then resolve in the activity's scope. The activity's own element
  ## takes it (its lines are drawn only once the timeline has loaded, and a
  ## focus given then would come too late).
  if not focusPending: return
  focusPending = false
  focusElement(activity)

proc drawActivity(host: isonim_dom.Element) =
  ## Mounts the shown session's timeline in the activity element, once per
  ## timeline: the view keeps itself up to date, and its scroll place, while
  ## it stays mounted. A session whose timeline is not made yet shows none.
  let activity = host.childOf(AgentHarborSessionActivityId,
                              "agent-harbor-session-activity")
  # The focus inside it is the activity's key scope, and it can take the
  # focus itself (not in the Tab order).
  WebRenderer().stampActivityKeyScope(activity)
  isonim_dom.setAttribute(activity, cstring"tabindex", cstring"-1")
  let timeline = shownTimeline()
  if timeline == mounted: return
  if not unmount.isNil:
    unmount()
    unmount = nil
  activity.clear()
  mounted = timeline
  if timeline.isNil: return
  createDetachedRoot proc(disposeRoot: proc()) =
    unmount = disposeRoot
    mountAgentHarborSessionActivityPanel(activity, timeline)

proc drawSessionView() =
  ## Draws the shown session's view, or hides it when none is shown.
  let host = viewHost()
  let info = host.childOf(AgentHarborSessionInfoId, "agent-harbor-session-info")
  info.clear()
  host.drawActivity()
  if shown.len == 0 or strip.isNil:
    isonim_dom.setAttribute(host, cstring"hidden", cstring"")
    return
  isonim_dom.removeAttribute(host, cstring"hidden")
  # Only now: the browser gives no focus inside a hidden element.
  host.childOf(AgentHarborSessionActivityId,
               "agent-harbor-session-activity").focusActivity()
  # The desktop window draws the session's activity beneath its facts.
  let view = sessionViewOf(strip, shown,
    serverNote = (if feed.isNil: "" else: agentHarborServerNote(feed.label)),
    activityShown = true)
  host.fact("surface", "agent-harbor-session-tab")
  let title = el("div")
  isonim_dom.setAttribute(title, cstring"class", cstring"agent-harbor-session-title")
  title.fact("session-title", "true")
  title.setText(view.title)
  discard isonim_dom.appendChild(isonim_dom.Node(info), isonim_dom.Node(title))
  for f in view.facts:
    if f.value.len == 0: continue
    let line = el("div")
    isonim_dom.setAttribute(line, cstring"class", cstring"agent-harbor-session-fact")
    line.fact("session-fact", f.label)
    line.fact("session-value", f.value)
    let label = el("span")
    isonim_dom.setAttribute(label, cstring"class", cstring"agent-harbor-session-label")
    label.setText(f.label)
    let value = el("span")
    value.setText(f.value)
    discard isonim_dom.appendChild(isonim_dom.Node(line), isonim_dom.Node(label))
    discard isonim_dom.appendChild(isonim_dom.Node(line), isonim_dom.Node(value))
    discard isonim_dom.appendChild(isonim_dom.Node(info), isonim_dom.Node(line))
  if view.note.len > 0:
    let note = el("div")
    isonim_dom.setAttribute(note, cstring"class", cstring"agent-harbor-session-note")
    note.fact("session-note", "true")
    note.setText(view.note)
    discard isonim_dom.appendChild(isonim_dom.Node(info), isonim_dom.Node(note))

proc changed() =
  ## The strip or the shown tab changed: the shown session may have lost its
  ## tab (the server removed it), and the bar and the view are drawn again.
  if shown.len > 0 and not strip.isNil:
    var still = false
    for tab in strip.tabs:
      if tab.id == shown: still = true
    if not still: shown = ""
  drawSessionView()
  if not redraw.isNil: redraw()

proc routeActivityInput() =
  ## The activity's operations, run on the shown timeline: a key's, which
  ## the window's key listener resolves in the activity's scope
  ## (`registerHostOperation`), and a press's, which the page's pointer
  ## listener resolves (`registerElementOperation`), on the pressed
  ## element's target.
  for operation in ActivityOperations:
    closureScope:
      let op = operation
      registerHostOperation(op, proc() =
        discard shownTimeline().runActivityKey(
          EditingResolution(kind: erOperation, operation: op)))
  for operation in ActivityPressOperations:
    closureScope:
      let op = operation
      registerElementOperation(op, proc(p: ElementPress): bool =
        shownTimeline().runActivityPressOf(op,
          readerOf(p.element)(PressTargetAttribute), copyToClipboard))

proc startAgentHarborSessions*(onChange: proc()) =
  ## Starts the window's feed once; `onChange` redraws the caption bar.
  if not feed.isNil: return
  routeActivityInput()
  redraw = onChange
  feed = newAgentHarborWindowFeed(mainProcessIpc())
  feed.start(proc(source: AgentHarborDataSource) =
    let window = feed
    timelines = newOpenedTimelines(source,
      proc(sessionId: string) = window.unfollowSession(sessionId))
    createRoot proc(disposeRoot: proc()) =
      strip = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      createEffect proc() =
        discard strip.revision.val
        discard strip.state.val
        # Every opened tab has its timeline before the view is drawn.
        discard timelines.sync(strip)
        changed()
      strip.load())
  if not feed.found and feed.reason.len > 0:
    console.log cstring"agent harbor: no server: ", cstring feed.reason

proc showAgentSession*(id: string) =
  ## Shows opened session `id`'s tab in place of the panes.
  if strip.isNil: return
  shown = id
  focusPending = true
  discard strip.activate(id)
  changed()

proc showRecordings*() =
  ## A recording's tab was chosen: the session view is hidden.
  if shown.len == 0: return
  shown = ""
  changed()

proc closeAgentSessionTab*(id: string) =
  ## Closes session `id`'s tab: the session goes back to the list and is
  ## not stopped.
  if strip.isNil: return
  if shown == id: shown = ""
  discard strip.close(id)
  changed()

proc sessionChosenHandler(id: string): proc(ev: kdom.Event) =
  ## What choosing session `id` in the session list does: opens its tab and
  ## shows it ("" is a row that names no session, which does nothing). Made
  ## by a proc of its own so each row's handler keeps its own `id`: a closure
  ## built in the menu's loop shares the loop's variable, and every row
  ## opened the last session listed.
  result = proc(ev: kdom.Event) =
    if id.len > 0 and strip.openSession(id):
      showAgentSession(id)

proc afterThisEvent(action: proc()) {.importjs: "setTimeout(#, 0)".}
  ## Runs `action` once the event being dispatched has finished propagating.

proc openAgentHarborSessionList*(x, y: int) =
  ## The session list, as a menu at (`x`, `y`): choosing a session opens its
  ## tab and shows it.
  ##
  ## The item opens it on a left click, unlike the right-click menus that
  ## share `showContextMenu`, and `showContextMenu` closes its menu on the
  ## next `click` anywhere in the document. Shown from inside the item's own
  ## click, the menu was closed by that same click as it bubbled to the
  ## document, before it was ever drawn; so it is shown once the press has
  ## finished propagating.
  if strip.isNil: return
  var items: seq[ContextMenuItem]
  for entry in sessionsMenuOf(strip).entries:
    items.add ContextMenuItem(name: cstring entry.label, hint: cstring entry.hint,
      disabled: not entry.enabled, handler: sessionChosenHandler(entry.value))
  afterThisEvent(proc() = showContextMenu(items, x, y))
