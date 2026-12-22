## View menu: the panels that are open carry a tick (D-107), as View > Fonts
## and View > Theme tick the choice in force (`ui/code_font`,
## `ui/theme_menu`). Nikolay, 2026-12-22: "Add to the View menu ticks for the
## panels that are open".
##
## What "open" means:
##
## - a panel in the layout (a tab group, GoldenLayout's or the native
##   renderer's) is open while it is there, also behind another tab;
## - a panel on an edge strip (the right sidebar's Notifications, anything the
##   user pinned to an edge) is open only while it is expanded by a click,
##   docked or pinned open: its strip tab alone is how one opens it, and a
##   hover preview goes away by itself (`auto_hide.isPanelPinnedOpen`).
##
## Desktop only, like Theme: the shared tree (`product_menu`) keeps plain
## items, because the terminal and GPUI front ends do not tick panels;
## `markPanelsChecked` makes the desktop's rows toggles when the menu is built
## and again whenever the layout changes (`requestPanelTicks`).

import std/jsffi
import ../types
from ../utils import isAttachedToLayout
from ./auto_hide import autoHideState, isPanelPinnedOpen
import ./native_dock

proc seqIsNil[T](s: seq[T]): bool {.importjs: "(# == null)".}
proc deferToNextTask(cb: proc()) {.importjs: "setTimeout(#, 0)".}

const PanelMenuRows* = [
  (ClientAction.aFilesystem, Content.Filesystem),
  (ClientAction.aFullCalltrace, Content.Calltrace),
  (ClientAction.aState, Content.State),
  (ClientAction.aEventLog, Content.EventLog),
  (ClientAction.aTerminal, Content.TerminalOutput),
  (ClientAction.aScratchpad, Content.Scratchpad),
  (ClientAction.aPointList, Content.PointList),
  (ClientAction.aVcs, Content.VCS),
  (ClientAction.aVerification, Content.Verification),
  (ClientAction.aConstraints, Content.Constraints),
  (ClientAction.aNotifications, Content.Notifications),
  (ClientAction.aAgentActivity, Content.AgentActivity)]
  ## Each View-menu panel row's action and the panel it opens (the actions'
  ## `openLayoutTab` / `toggleNotificationsPane` in `ui_js`).

func panelRowIndex(action: ClientAction): int =
  for i, row in PanelMenuRows:
    if row[0] == action: return i
  -1

proc isPanelAction*(node: MenuNode): bool =
  not node.isNil and node.kind == MenuElement and
    panelRowIndex(node.action) >= 0

proc isPanelOpen*(data: Data; content: Content): bool =
  ## Whether a panel of `content` is open in the active tab's window.
  if data.isNil or data.ui.isNil: return false
  if not autoHideState.isNil:
    for panel in autoHideState.panels:
      if panel.content == content and isPanelPinnedOpen(panel):
        return true
  let dock = data.nativeDockOf()
  if not dock.isNil:
    for pane in dock.panes:
      if not pane.isNil and not pane.state.isNil and
         pane.state.content == content:
        return true
    return false
  if data.ui.layout.isNil: return false
  for _, comp in data.ui.componentMapping[content]:
    if not comp.isNil and not comp.layoutItem.isNil and
       isAttachedToLayout(comp.layoutItem, data.ui.layout):
      return true
  false

proc isPanelChecked*(data: Data; node: MenuNode): bool =
  ## The tick of one View-menu panel row now.
  if node.isNil: return false
  let i = panelRowIndex(node.action)
  i >= 0 and isPanelOpen(data, PanelMenuRows[i][1])

proc markPanelsChecked*(node: MenuNode; data: Data): bool =
  ## Tick the panel rows whose panel is open (the native macOS menu is built
  ## from this tree; the in-page menu asks `isPanelChecked`). True when any
  ## tick changed, so the caller re-sends the native menu only then.
  if node.isNil: return false
  if isPanelAction(node):
    let on = isPanelChecked(data, node)
    if not node.checkable or node.checked != on:
      node.checkable = true
      node.checked = on
      result = true
  if node.kind == MenuFolder and not seqIsNil(node.elements):
    for child in node.elements:
      if markPanelsChecked(child, data): result = true

var
  onPanelTicks*: proc()
    ## What brings the ticks up to date (`ui_js`: mark the menu tree, re-send
    ## the native menu if a tick changed).
  panelTicksPending = false

proc requestPanelTicks*() =
  ## The layout changed: bring the ticks up to date once the change has
  ## settled. Several requests in one task cost one refresh — a pin, for one,
  ## reports itself more than once, and `showOverlay` marks a panel pinned
  ## open only after it announced the overlay.
  if panelTicksPending or onPanelTicks.isNil: return
  panelTicksPending = true
  deferToNextTask(proc() =
    panelTicksPending = false
    if not onPanelTicks.isNil: onPanelTicks())

proc addLayoutUpdatedListener(cb: proc()) {.importjs:
  "window.addEventListener('ct:layoutUpdated', #)".}

var listening = false

proc listenForLayoutChanges*() =
  ## Refresh the ticks on every `ct:layoutUpdated` — the announcement every
  ## open, close, pin and unpin makes (`ui/layout`, `ui/auto_hide`). Once per
  ## window, however often the window configures itself.
  if listening: return
  listening = true
  addLayoutUpdatedListener(proc() = requestPanelTicks())
