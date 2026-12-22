## Auto-hide panes: panels that collapse to thin edge strips and expand
## on hover/click as slide-in overlays.
##
## The auto-hide system sits entirely at the application level, using
## Golden Layout v2.6.0's public `removeChild`/`addChild`/`addItem` APIs.
## No GL fork is required.
##
## Key design principle: LIVE DOM ELEMENT PRESERVATION.
## When a panel is pinned, its DOM element (containing the Monaco editor,
## rendered panel tree, scroll state, etc.) is captured and kept alive.
## The overlay shows this same element by reparenting it into the overlay
## container — no component recreation, no state loss. On unpin, the live
## element is reparented back into the GL layout.
##
## This follows the same pattern as VS Code's auto-hide and GL's own
## DragProxy: detach the DOM node, move it around, reattach it.
##
## Usage flow:
##   1. User clicks "Pin to Edge" in a stack's dropdown menu (added by
##      layout.nim's stackCreated handler).
##   2. `pinPanel` detaches the component from GL via `removeChild`,
##      captures the live DOM element from the GL container, and stores
##      both the element reference and serialised config in `AutoHideState`.
##   3. A thin strip tab appears on the chosen edge.
##   4. The strip tab has TWO gestures with two different results, and
##      this is the step most often misremembered (see the strip
##      callbacks' `onSelect` / `onHoverEnter` below):
##        - **Click** calls `showDockedPanel`, which reparents the LIVE
##          DOM element into `#auto-hide-docked-<edge>-content`, marks
##          the container `docked-open` and resizes GoldenLayout so the
##          panel takes space rather than floating. Clicking the same
##          tab again collapses it. `#auto-hide-overlay` is not involved.
##        - **Hover** (after `HOVER_PREVIEW_DELAY_MS`) calls
##          `showOverlayPreview` -> `showOverlay`, which reparents the
##          same live element into the floating overlay instead.
##      Either way content is visible immediately with full state
##      preserved. Before 2026-07 a click opened the overlay; a good
##      deal of the GUI suite still assumed that long after it stopped
##      being true, so do not restore the old wording without checking
##      `onSelect`.
##   5. Unpinning (`unpinPanel`) re-adds the component to GL via
##      `addItem`, then swaps the new container's content with the
##      preserved live DOM element. It is reached from the strip tab's
##      right-click context menu; the overlay header's own Unpin/Close
##      buttons are styled `display: none !important` and the per-tab
##      close/unpin buttons were removed, so the context menu is the
##      only affordance.
##
## Persistence: auto-hide state is saved alongside the GL layout config
## via `serializeAutoHideState` / `restoreAutoHideState`. A restored panel
## has no live DOM element — a DOM node cannot survive a process restart —
## so it is rebuilt from its stored component config on first reveal:
## `ensurePanelLiveElement` builds the host, and `ui/layout.nim`'s
## `onPanelShown` runs the same component-factory mount GoldenLayout would
## have run. That path is issue #691; before it existed the comment in
## `restoreAutoHideState` promised a "config fallback" that no code
## implemented, and every restored auto-hide tab expanded to a blank pane.

import
  std / [ jsffi, jsconsole, strformat, sequtils ],
  kdom,
  ../types,
  ../lib/[ jslib, logging ],
  ./auto_hide_panel_config
from std/options import isSome, get
import ../viewmodel/input/dom_pointer
from ../headless_app/desktop_panes import paneOfContent
# Node type comes from kdom; do not import dom.Node which conflicts.

when defined(js):
  import isonim/web/web_renderer
  import ../viewmodel/views/dismissals
  from isonim/web/dom_api import nil
  from std/strutils import nil
  from ../viewmodel/views/isonim_auto_hide_bottom_strip_view import
    AutoHideBottomStripRecord, AutoHideBottomStripCallbacks,
    renderAutoHideBottomStripInto
  from ../viewmodel/views/isonim_auto_hide_side_strip_view import
    AutoHideSideStripRecord, AutoHideSideStripCallbacks,
    renderAutoHideSideStripInto
  from ../viewmodel/views/isonim_auto_hide_collapsed_icons_view import
    AutoHideCollapsedIconRecord, AutoHideCollapsedIconCallbacks,
    renderAutoHideCollapsedIconsInto
  from ../viewmodel/views/isonim_auto_hide_overlay_tabs_view import
    AutoHideOverlayTabRecord, AutoHideOverlayTabsCallbacks,
    renderAutoHideOverlayTabsInto
  from ../viewmodel/views/context_menu_bridge import showContextMenu

# JS array helpers (not exported from any shared module).
proc newJsArray(): JsObject {.importjs: "(new Array())".}
proc push(arr: JsObject, item: JsObject) {.importjs: "#.push(#)".}

template dispatchLayoutUpdated() =
  {.emit: """
    window.dispatchEvent(new CustomEvent('ct:layoutUpdated'));
  """.}

# ---------------------------------------------------------------------------
# Types
# ---------------------------------------------------------------------------

type
  AutoHideEdge* = enum
    Left,
    Right,
    Bottom

  AutoHidePanel* = ref object
    ## A panel that has been detached from GL and pinned to an edge.
    edge*: AutoHideEdge
    title*: cstring
    content*: Content         ## The Content enum value (Trace, Events, etc.)
    componentId*: int         ## The component id within its Content group
    config*: JsObject         ## Serialised GL component config for re-attach
    domTab*: Element          ## The strip tab DOM element (for removal)
    liveElement*: Element     ## The preserved live DOM element from the GL container
    containerElement*: Element ## The GL container element (parent of liveElement)
    overlayWidth*: int   ## Remembered overlay pixel width for left/right panels (0 = CSS default)
    overlayHeight*: int  ## Remembered overlay pixel height for bottom panels (0 = CSS default)
    isUnpinning*: bool
    standalone*: bool
      ## True for panels that were never in GoldenLayout to begin with —
      ## BUILD, PROBLEMS, SEARCH RESULTS and REQUESTS, registered by
      ## `addStandaloneAutoHidePanel` from `ui/layout.nim` on every startup.
      ##
      ## They ARE persisted, like every other strip tab, because §6.3 of
      ## `Planned-Features/Auto-Hide-Panes.md` saves "which panels are
      ## auto-hidden, at which edge, in what order" with no exception for
      ## these four, and §6.1 calls "pinned by default" a starting position,
      ## not a category.  Skipping them is what sent a pane the user re-pinned
      ## to Left back to Bottom on the next launch (#807).  Their live
      ## element is still created fresh each launch: the restored entry has
      ## none, and `addStandaloneAutoHidePanel` ADOPTS it — taking its edge,
      ## position and overlay size — rather than leaving it to occupy the
      ## content slot (`findPanelByContent`) as a dead strip tab.
      ##
      ## They DO carry a re-attachable `config`, built by
      ## `standaloneComponentConfig` — that is issue #692's fix.  Being
      ## standalone says where the panel came from, not that it cannot be
      ## unpinned; §3.2 of `Planned-Features/Auto-Hide-Panes.md` gives every
      ## strip tab an Unpin affordance without a carve-out.
    instantiatedFromConfig*: bool
      ## True for a panel whose `liveElement` was BUILT FROM `config` by
      ## `instantiatePanelElement` rather than captured from a GoldenLayout
      ## container by `pinPanel`.
      ##
      ## Restored panels are the only ones in that state: persistence cannot
      ## carry a DOM node, so `restoreAutoHideState` produces a panel with a
      ## config and no element, and the host is built on first reveal.  The
      ## flag says the host is EMPTY — nothing has mounted into it yet, because
      ## the pane never passed through `ui/layout.nim`'s component factory —
      ## so `onPanelShown` must run that mount rather than assume a live
      ## IsoNim root is already rendering into it.  That is issue #691.

  AutoHideState* = ref object
    ## Central state for all auto-hidden panels.
    panels*: seq[AutoHidePanel]
    activeOverlay*: AutoHidePanel  ## Currently shown overlay, or nil
    lastActivePanel*: AutoHidePanel  ## Last panel shown in overlay (survives hideOverlay)
    lastPanelByEdge*: array[AutoHideEdge, AutoHidePanel]
    overlayVisible*: bool
    ## True when the overlay was opened via a click (stays open on mouse-leave).
    ## False when opened via hover-preview (auto-dismisses on mouse-leave).
    pinnedOpen*: bool
    ## Panel currently docked into the inline sidebar (not the overlay). nil if none.
    dockedPanel*: AutoHidePanel
    dockedVisible*: bool
    ## Presentation preferences belong to each edge, independent of window size.
    leftMinimal*: bool
    rightMinimal*: bool
    ## Callback to re-render strips after mutations.
    onChanged*: proc()
    ## Callback fired after a panel's overlay is shown (with the panel
    ## as argument). Used to trigger a Karax redraw so standalone panels
    ## display up-to-date content when first revealed.
    onPanelShown*: proc(panel: AutoHidePanel)

# ---------------------------------------------------------------------------
# Module-level state (one per window, like `data`)
# ---------------------------------------------------------------------------

var autoHideState*: AutoHideState = nil

## The GoldenLayout instance, stored so strip-tab callbacks (close/unpin)
## can call unpinPanel without re-threading layout through every call site.
## Set by wireOverlayButtons in auto_hide_overlay.nim during layout init.
var autoHideLayout*: GoldenLayout = nil

var nativeLayoutUpdateSize*: proc ()
  ## The native layout renderer's `updateSize` (`ui/layout.initNativeLayout`),
  ## asked wherever GoldenLayout's is; nil under GoldenLayout.

proc layoutToUnpinInto(): bool =
  ## Whether there is a layout for an unpin to put a pane back into:
  ## GoldenLayout, or the native layout renderer.
  not autoHideLayout.isNil or not nativeLayoutUpdateSize.isNil

## Timer ID for the pending hover-preview open. -1 when idle.
## Cancelled when the mouse leaves the tab before 200ms elapses.
var hoverPreviewTimerId: int = -1

## Set when the user explicitly closes a docked panel (tab toggle / close button).
## Prevents the hover preview from immediately re-opening while the mouse is
## still over the tab.  Cleared on the next mouseleave from that tab.
var suppressHoverAfterClose: bool = false

## Delay before a hover opens the overlay as a preview (ms).
const HOVER_PREVIEW_DELAY_MS* = 300

## Resize-drag state for docked sidebars (left/right — horizontal drag).
var dockedResizing: bool = false
var dockedResizeStartX: int = 0
var dockedResizeStartWidth: int = 0
var dockedResizeContainerId: cstring = cstring""
## True when dragging the left-panel handle (drag right = expand).
## False for the right-panel handle (drag left = expand).
var dockedResizeIsLeft: bool = true

## Resize-drag state for the bottom docked panel (vertical drag).
var dockedBottomResizing: bool = false
var dockedBottomResizeStartY: int = 0
var dockedBottomResizeStartHeight: int = 0

## Resize-drag state for the overlay (hover) panel.
## Works for both horizontal (left/right) and vertical (bottom) drags.
var overlayResizing: bool = false
var overlayResizeIsHorizontal: bool = true  ## true = left/right panel, false = bottom panel
var overlayResizeIsLeft: bool = true        ## true = left (drag right to expand), false = right
var overlayResizeStartX: int = 0
var overlayResizeStartY: int = 0
var overlayResizeStartSize: int = 0

proc initAutoHideState*() =
  ## Initialise the auto-hide state. Call once during layout init.
  if autoHideState.isNil:
    autoHideState = AutoHideState(
      panels: @[],
      activeOverlay: nil,
      overlayVisible: false,
      onChanged: nil
    )

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc panelsForEdge*(state: AutoHideState, edge: AutoHideEdge): seq[AutoHidePanel] =
  ## Return all panels pinned to a given edge.
  state.panels.filterIt(it.edge == edge and not it.isUnpinning)

proc findPanelByContent*(state: AutoHideState, content: Content): AutoHidePanel =
  ## Return the first auto-hidden panel matching the given Content type,
  ## or nil if no such panel is pinned.
  if state.isNil:
    return nil
  for panel in state.panels:
    if panel.content == content:
      return panel
  return nil

proc findPanelByContentAndId*(state: AutoHideState, content: Content, id: int): AutoHidePanel =
  ## Return the auto-hidden panel matching the given Content type and component ID,
  ## or nil if no such panel is pinned.
  if state.isNil:
    return nil
  for panel in state.panels:
    if panel.content == content and panel.componentId == id:
      return panel
  return nil

proc pinnedDocumentPath*(panel: AutoHidePanel): cstring =
  ## The layout path a pinned editor-area *document* is keyed by, or `""` when
  ## the panel has no document identity.
  ##
  ## Two sources, because `openLayoutTab` keys the two document shapes
  ## differently:
  ##
  ## * An **independent tab** (the VCS panel's per-target `View Diff` tabs)
  ##   carries its key on the component itself, in `independentTabPath` — the
  ##   GoldenLayout component state only gets the generated
  ##   `vcsComponent-<id>` label.  That method is the single definition of
  ##   "what this instance is keyed by", so it is consulted first.
  ## * An **editor tab** has no separate component identity: `openLayoutTab`
  ##   puts `editorTabPath(path, editorView)` straight into the component
  ##   state's `label`, which `pinPanel` copies into `panel.config`.
  ##
  ## Everything else answers a generated component label — `stateComponent-0`,
  ## `buildComponent-0` — which is not a document path.  `revealsPinnedPanel`
  ## never compares it: a singleton is not an `opensAsDocumentTab` content, so
  ## the pinned instance IS the panel the request asks for whatever this
  ## returns.  (Standalone panes answered `""` here until M46 gave them a real
  ## component config; both answers route identically, for that reason.)
  if panel.isNil:
    return cstring""

  # The live component, when it is still registered, is the authoritative
  # source of an independent tab's key.
  when defined(ctRenderer):
    if not data.isNil and not data.ui.isNil:
      let mapping = data.ui.componentMapping[panel.content]
      if not mapping.isNil and mapping.hasKey(panel.componentId):
        let component = mapping[panel.componentId]
        if not component.isNil:
          let independent = component.independentTabPath
          if not independent.isNil and independent.len > 0:
            return independent

  configComponentLabel(panel.config)

proc findPanelToRevealOnOpen*(
    state: AutoHideState;
    content: Content;
    isEditor: bool;
    layoutPath: cstring): AutoHidePanel =
  ## The pinned panel an `openLayoutTab(content, …)` request should reveal
  ## instead of opening a GoldenLayout tab, or nil if the request must go on to
  ## the normal layout path.
  ##
  ## This is the auto-hide half of the layout routing rule; the content-kind
  ## decision itself lives in `revealsPinnedPanel`
  ## (`common_types/codetracer_features/frontend.nim`) so it can be tested on
  ## the C backend, where `openLayoutTab` cannot go.
  ##
  ## Use this rather than `findPanelByContent` for open requests:
  ## `findPanelByContent` matches on the content kind alone, which is right for
  ## the singleton lookups it was written for (BUILD / PROBLEMS / SEARCH
  ## RESULTS / REQUESTS) and wrong for anything with per-document instances.
  if state.isNil:
    return nil
  for panel in state.panels:
    if panel.content != content:
      continue
    if panel.isUnpinning:
      # The panel is mid-unpin: it is on its way back into GoldenLayout and the
      # component registration callback is about to drop it from `panels`.
      # Answering an open request with it would reveal a panel that is about to
      # disappear, and would leave the request unserved.
      continue
    if revealsPinnedPanel(
        content, isEditor, layoutPath, panel.pinnedDocumentPath):
      return panel
  return nil

proc edgeCssClass*(edge: AutoHideEdge): cstring =
  case edge
  of Left:   cstring"auto-hide-strip-left"
  of Right:  cstring"auto-hide-strip-right"
  of Bottom: cstring"auto-hide-strip-bottom"

proc edgeOverlayCssClass*(edge: AutoHideEdge): cstring =
  case edge
  of Left:   cstring"auto-hide-overlay-left"
  of Right:  cstring"auto-hide-overlay-right"
  of Bottom: cstring"auto-hide-overlay-bottom"

# Forward declarations — defined in the docked sidebar section below.
# Placed here so pinPanel / unpinPanel can call them before they are defined.
proc clearDockedFocusClass() =
  ## Drop the selection class from every docked container.
  ##
  ## Only one panel is ever selected, and the three edges are independent
  ## containers, so opening one must clear whichever other one held it.
  for id in [cstring"auto-hide-docked-left", cstring"auto-hide-docked-right",
             cstring"auto-hide-docked-bottom"]:
    let el = document.getElementById(id)
    if not el.isNil:
      el.classList.remove(cstring"ct-docked-focused")

proc hideDockedPanel*()
proc cancelHoverPreview*()
proc hideOverlay*(slideOut = true)
proc deferredUpdateGLSize*()


# ---------------------------------------------------------------------------
# Pin / Unpin
# ---------------------------------------------------------------------------

proc pinPanel*(
  layout: GoldenLayout,
  contentItem: GoldenContentItem,
  edge: AutoHideEdge = Bottom
) =
  ## Detach a component from Golden Layout and add it to the auto-hide strip.
  ##
  ## `contentItem` must be a component-level item (isComponent == true).
  ## Its config is serialised before removal so it can be restored later.
  if autoHideState.isNil:
    initAutoHideState()

  if contentItem.isNil:
    cerror "auto_hide: pinPanel called with nil contentItem"
    return

  # Capture the component state before detaching so we can rebuild
  # the config later for re-attach.
  let resolvedConfig = contentItem.toConfig()
  let componentState = cast[GoldenItemState](resolvedConfig.componentState)
  let content = componentState.content
  let componentId = componentState.id

  # Build an unresolved component config that `addItem` can consume.
  # We cannot use `toConfig().toJs` directly because the resolved config
  # uses numeric type enums and `componentType` instead of the string-based
  # `type` and `componentName` that `addItem` expects.
  let componentName = if componentState.isEditor:
      cstring"editorComponent"
    else:
      cstring"genericUiComponent"
  let config = js{
    "type": cstring"component",
    "componentName": componentName,
    "componentState": js{
      "id": componentState.id,
      "label": componentState.label,
      "content": cint(ord(componentState.content)),
      "fullPath": componentState.fullPath,
      "name": componentState.name,
      "editorView": cint(ord(componentState.editorView)),
      "isEditor": componentState.isEditor,
      "noInfoMessage": componentState.noInfoMessage
    }
  }

  # Extract the display title from the GL tab header element, which
  # contains the user-visible label (e.g. "FILES") set by
  # layout.nim's tab creation logic. Falls back to the component
  # state label if the tab element is not available.
  let title = block:
    let tab = contentItem.tab
    if not tab.isNil and not tab.titleElement.isNil:
      let text = tab.titleElement.textContent
      if not text.isNil and not text.isUndefined:
        text.to(cstring)
      else:
        componentState.label
    else:
      componentState.label

  # Capture the live DOM element from the GL container BEFORE detaching.
  # GL's container.getElement() returns the wrapper div that holds the
  # component's rendered content (Monaco editor, Karax tree, etc.).
  # We must grab this reference before removeChild, because GL may
  # clean up container references during removal.
  var liveEl: Element = nil
  var containerEl: Element = nil
  if not contentItem.container.isNil:
    let glEl = contentItem.container.getElement()
    if not glEl.isNil and not glEl.isUndefined:
      containerEl = cast[Element](glEl)
      # The live content is the container element itself — it wraps
      # the component-container div with the Karax/Monaco content.
      liveEl = containerEl

  # Detach from GL.  The parent is typically a Stack.
  let parent = contentItem.parent
  if not parent.isNil:
    when defined(ctRenderer):
      if not data.ui.isNil:
        data.ui.isReparenting = true
    try:
      parent.removeChild(contentItem)
    finally:
      when defined(ctRenderer):
        if not data.ui.isNil:
          data.ui.isReparenting = false
  else:
    console.warn cstring"auto_hide: contentItem has no parent, skipping removeChild"

  # After removeChild, GL detaches the container element from the DOM tree
  # but does not destroy it. If we didn't capture it above, try again from
  # the now-orphaned contentItem.
  if liveEl.isNil and not contentItem.container.isNil:
    let glEl = contentItem.container.getElement()
    if not glEl.isNil and not glEl.isUndefined:
      containerEl = cast[Element](glEl)
      liveEl = containerEl

  if liveEl.isNil:
    console.warn cstring"auto_hide: could not capture live DOM element for panel"

  # Detach the live element from wherever GL left it so it doesn't get
  # garbage-collected or hidden. We'll reparent it on overlay show.
  if not liveEl.isNil and not liveEl.parentNode.isNil:
    liveEl.parentNode.removeChild(liveEl)

  let panel = AutoHidePanel(
    edge: edge,
    title: title,
    content: content,
    componentId: componentId,
    config: config,
    domTab: nil,  # will be set when strip is rendered
    liveElement: liveEl,
    containerElement: containerEl,
    isUnpinning: false
  )
  # ONE STRIP TAB PER PANEL (Nikolay, 2026-11-03).  A panel already on a
  # strip under the same `panelKey` is replaced, not joined: two entries
  # with one key drew a second, broken tab (a stray close mark, no content),
  # and every lookup by key found only the first.  The tab just pinned
  # carries the live pane, so it is the one kept.
  for old in autoHideState.panels:
    if old.content == content and old.componentId == componentId:
      if autoHideState.activeOverlay == old:
        hideOverlay(slideOut = false)
      if autoHideState.dockedPanel == old:
        hideDockedPanel()
  autoHideState.panels = autoHideState.panels.filterIt(
    not (it.content == content and it.componentId == componentId))
  autoHideState.panels.add(panel)

  cdebug fmt"auto_hide: pinned panel '{title}' to edge {edge}"

  if not autoHideState.onChanged.isNil:
    autoHideState.onChanged()

  # When the first panel is pinned to a side edge, the strip expands from
  # 0 to 2em, compressing #ROOT.  GL must recompute its size to fill the
  # narrower container; defer so the flex reflow is done first.
  deferredUpdateGLSize()
  dispatchLayoutUpdated()

proc labelsOf(container: dom_api.Element): seq[JsObject] {.importjs:
  "Array.from(#.querySelectorAll('[data-ct-strip-index]'))".}

proc setStripMenu(container: dom_api.Element;
                  menu: proc(index: int; x: int; y: int)) =
  ## What a right press on each of a strip's labels opens (its callbacks'
  ## `onContextMenu`, built with the strip's panels): the strip's views draw
  ## the labels and their `data-ct-strip-index` and open no menu themselves;
  ## the right press is the pointer row `context-menu.open`, which opens the
  ## menu each label carries (`dom_pointer.setPressMenu`).
  if menu.isNil:
    return
  let labels = labelsOf(container)
  for i in 0 ..< labels.len:
    # By index, not `for label in`: the loop's `lent` element cannot be
    # captured by `closureScope` under the test lanes' memory model.
    let label = labels[i]
    closureScope:
      let index = intAttributeOf(label, "data-ct-strip-index")
      setPressMenu(label, proc(event: JsObject): bool =
        menu(index, event.clientX.to(int), event.clientY.to(int))
        true)

proc markAutoHidePaneScope(host: Element; content: int) =
  ## A pane shown from the auto-hide state names its kind for the DOM pointer
  ## listener (`viewmodel/input/dom_pointer`, `data-ct-pane`), as a
  ## GoldenLayout pane's host does through its scope attributes
  ## (`layout.markPaneScope`): without it a press on the pane's rows has no
  ## pane to resolve against. (It is not a key scope: the panes shown here
  ## keep their keys as they were.)
  if host.isNil or not host.getAttribute(cstring"data-ct-pane").isNil:
    return
  let pane = paneOfContent(content)
  if pane.isSome:
    host.setAttribute(cstring"data-ct-pane", cstring($pane.get))

proc addStandaloneAutoHidePanel*(
  title: cstring,
  content: Content,
  componentId: int,
  liveElement: Element,
  componentLabel: cstring,
  edge: AutoHideEdge = Bottom
) =
  ## Register a panel directly in the auto-hide state without ever
  ## placing it in Golden Layout. Use this for panels that should
  ## start out as auto-hide panes (BUILD, PROBLEMS, FIND IN FILES,
  ## REQUESTS).
  ##
  ## `liveElement` is the DOM element that will be shown in the overlay.
  ## The caller is responsible for creating this element, attaching a
  ## Karax renderer to it, and keeping it alive (not attached to the
  ## visible DOM tree — the overlay will reparent it on show).
  ##
  ## `componentLabel` is the GoldenLayout component label the pane mounts
  ## into — `buildComponent-0`, `errorsComponent-0`, … — and it is
  ## REQUIRED, not optional, because it is the whole of issue #692.  These
  ## panes never pass through `pinPanel`, so nothing else ever captures a
  ## config for them; without one, `unpinPanel` hands GoldenLayout an empty
  ## object, `addItem` has no component to construct from it, and the Unpin
  ## action in the strip tab's context menu does nothing at all.
  ## `Planned-Features/Auto-Hide-Panes.md` §3.2 gives every strip tab that
  ## affordance with no carve-out, so the pane gets a config rather than the
  ## menu losing an entry.
  ##
  ## It is passed in rather than derived from `content` because the
  ## derivation does not hold: PROBLEMS is `Content.BuildErrors` and mounts
  ## into `errorsComponent-0`, not `buildErrorsComponent-0`.
  ##
  ## `edge` is the pane's DEFAULT position, used only when nothing was saved
  ## for it.  When `restoreAutoHideState` has already put an entry for this
  ## content in the state — the user re-pinned or resized the pane in an
  ## earlier session — that entry is ADOPTED: it keeps its edge, its place in
  ## the panel order and its overlay size, and gains the live element, the
  ## config and the `standalone` mark it could not carry across a restart.
  ## Registering a second entry instead would leave the restored one shadowing
  ## it in `findPanelByContent`; dropping the restored one would put the pane
  ## back at `edge`, which is #807.
  markAutoHidePaneScope(liveElement, ord(content))
  if autoHideState.isNil:
    initAutoHideState()

  let existing = autoHideState.findPanelByContent(content)
  if not existing.isNil:
    # Already live — registered earlier in this process, or a restored entry
    # the user revealed (and so instantiated from its config) before this
    # registration ran.  Either way there is a working pane; keep it.
    if existing.standalone or not existing.liveElement.isNil:
      cdebug fmt"auto_hide: standalone panel for content {content} already registered, skipping"
      return
    existing.title = title
    existing.componentId = componentId
    existing.config = standaloneComponentConfig(componentLabel, ord(content), componentId)
    existing.liveElement = liveElement
    existing.containerElement = nil
    existing.isUnpinning = false
    existing.standalone = true
    cdebug fmt"auto_hide: adopted the saved entry for standalone panel '{title}' at edge {existing.edge}"
    if not autoHideState.onChanged.isNil:
      autoHideState.onChanged()
    return

  let panel = AutoHidePanel(
    edge: edge,
    title: title,
    content: content,
    componentId: componentId,
    # A REAL GoldenLayout component config, so Unpin produces a dockable
    # panel like every other strip tab does (#692).
    config: standaloneComponentConfig(componentLabel, ord(content), componentId),
    domTab: nil,
    liveElement: liveElement,
    containerElement: nil,
    isUnpinning: false,
    standalone: true
  )
  autoHideState.panels.add(panel)

  cdebug fmt"auto_hide: added standalone panel '{title}' to edge {edge}"

  if not autoHideState.onChanged.isNil:
    autoHideState.onChanged()

type
  UnpinPanelTargetProc* = proc(layout: GoldenLayout, panel: AutoHidePanel) {.nimcall.}

var unpinPanelTarget*: UnpinPanelTargetProc

proc releaseReparentedPanel*(panel: AutoHidePanel) =
  ## The GoldenLayout half of an unpin: called by EVERY component
  ## registration in `layout.nim` (`editorComponent` and `genericUiComponent`)
  ## once it has moved `panel.liveElement`'s children into the new GL
  ## container.  From then on the pane lives in the layout, so it stops being
  ## an auto-hide panel and its strip tab goes.
  ##
  ## `unpinPanel`'s `finally` reads "still in `autoHideState.panels`" as "the
  ## re-attach did not complete" and puts the panel back on its strip.  A
  ## registration that reparents without calling this therefore leaves the
  ## pane in BOTH places — its GL tab and its strip tab.  That is what the
  ## editor registration did: an unpinned editor came back to the layout and
  ## kept its strip tab, where `Auto-Hide-Panes.md` §3.2-§3.3 has Unpin
  ## restore the panel to GL and nothing else.
  if autoHideState.isNil or panel.isNil:
    return
  autoHideState.panels = autoHideState.panels.filterIt(it != panel)
  if not autoHideState.onChanged.isNil:
    autoHideState.onChanged()

proc unpinPanel*(layout: GoldenLayout, panel: AutoHidePanel) =
  ## Re-attach a pinned panel back into Golden Layout and remove it
  ## from the auto-hide state. The live DOM element is reparented into
  ## the newly created GL container, preserving all component state.
  ##
  ## Two failure modes this proc is written against, both of them issue #692:
  ##
  ## * **Nothing to rebuild.** GoldenLayout's `addItem` constructs a component
  ##   from the config it is handed; a config naming no component type adds
  ##   nothing and does not say so.  `isReattachableConfig` asks first, and a
  ##   config that cannot work is refused out loud instead of being attempted.
  ## * **A panel latched mid-unpin.** `isUnpinning` hides the panel's strip tab
  ##   (`panelsForEdge`) and drops it from the persisted state
  ##   (`serializeAutoHideState`), so a panel left with the flag set is gone
  ##   from the strip AND absent from the layout — invisible and unreachable
  ##   until the next restart.  The `except` arm used to be the only place that
  ##   cleared it, which covers a raise and nothing else; the `finally` below
  ##   covers every exit.
  if autoHideState.isNil or panel.isNil:
    return
  # No GoldenLayout on the native renderer: its placement is the
  # `unpinPanelTarget` hook's (`layout.initLayout`).
  if layout.isNil and unpinPanelTarget.isNil:
    return

  if not isReattachableConfig(panel.config):
    # Not a silent return: this is the state the reporter hit, and a log line
    # naming the panel is the difference between "Unpin does nothing" and a
    # diagnosis.
    cerror "auto_hide: cannot unpin '" & $panel.title &
      "' — its stored GoldenLayout config names no component to rebuild; " &
      "leaving it pinned"
    panel.isUnpinning = false
    if not autoHideState.onChanged.isNil:
      autoHideState.onChanged()
    return

  panel.isUnpinning = true
  if not autoHideState.onChanged.isNil:
    autoHideState.onChanged()

  # Detach the live element from the docked sidebar if it's currently there.
  if autoHideState.dockedVisible and autoHideState.dockedPanel == panel:
    hideDockedPanel()

  # Detach the live element from the overlay if it's currently shown there.
  if autoHideState.activeOverlay == panel:
    let contentEl = document.getElementById(cstring"auto-hide-overlay-content")
    if not contentEl.isNil and not panel.liveElement.isNil:
      if panel.liveElement.parentNode == cast[Node](contentEl):
        contentEl.removeChild(panel.liveElement)
    autoHideState.activeOverlay = nil
    autoHideState.overlayVisible = false

  # Re-add to GL via addItem — this creates a new GL container + component
  # shell. We'll then swap the new container's content with our preserved
  # live DOM element.
  when defined(ctRenderer):
    if not data.ui.isNil:
      data.ui.isReparenting = true

  # Set isReparenting to true in the panel's component state so the GoldenLayout registration callback
  # knows it needs to reparent the live DOM element.
  {.emit: """
  if (`panel`.config && `panel`.config.componentState) {
    `panel`.config.componentState.isReparenting = true;
  }
  """.}

  var reattached = false
  try:
    if not unpinPanelTarget.isNil:
      unpinPanelTarget(layout, panel)
    else:
      let ground = layout.groundItem
      if ground.isNil:
        # `ground.addItem` on a nil ground is a native `TypeError`, not a
        # fallback.  Say what is wrong instead of throwing from the "recovery"
        # branch of an error path.
        raise newException(ValueError,
          "no GoldenLayout ground item to re-attach the panel to")
      elif ground.contentItems.len > 0:
        let target = ground.contentItems[0]
        discard target.addItem(panel.config)
      else:
        console.warn cstring"auto_hide: no existing container — adding to root"
        discard ground.addItem(panel.config)
    reattached = true
  except:
    cerror "auto_hide: failed to re-add panel to GL: " & getCurrentExceptionMsg()
  finally:
    when defined(ctRenderer):
      if not data.ui.isNil:
        data.ui.isReparenting = false

    # THE FLAG IS CLEARED ON EVERY EXIT, not only on a raise.
    #
    # A successful re-attach is the one case that may leave it set, and only
    # because the panel is no longer in `autoHideState.panels` at all by then:
    # the `layout.nim` registration (`editorComponent` or
    # `genericUiComponent`) runs synchronously inside `addItem`, reparents the
    # live element and calls `releaseReparentedPanel`, which filters the
    # panel out.
    # If the panel is STILL registered, the re-attach did not complete —
    # `addItem` added nothing, or the registration did not take the
    # reparenting branch — and the panel must go back to being an ordinary
    # pinned one rather than vanish from both the strip and the layout.
    if not reattached or autoHideState.panels.anyIt(it == panel):
      panel.isUnpinning = false
      if not autoHideState.onChanged.isNil:
        autoHideState.onChanged()

  if reattached:
    cdebug fmt"auto_hide: unpinned panel '{panel.title}'"

  # When the last panel is unpinned from a side edge, the strip collapses
  # back to 0, widening #ROOT.  GL must recompute its size; defer so the
  # flex reflow and GL's addItem DOM changes are settled first.
  deferredUpdateGLSize()
  dispatchLayoutUpdated()

proc repinPanelToEdge*(panel: AutoHidePanel, newEdge: AutoHideEdge) =
  ## Move an already-pinned panel to a different auto-hide strip without
  ## restoring it to the GL layout.  Hides the panel if currently visible,
  ## then updates its edge and triggers a strip re-render.
  if autoHideState.isNil or panel.isNil:
    return
  if autoHideState.dockedPanel == panel and autoHideState.dockedVisible:
    hideDockedPanel()
  if autoHideState.activeOverlay == panel:
    hideOverlay()
  panel.edge = newEdge
  if not autoHideState.onChanged.isNil:
    autoHideState.onChanged()

# ---------------------------------------------------------------------------
# Instantiate-from-config — the fallback a restored panel is rebuilt through.
# ---------------------------------------------------------------------------
#
# `Planned-Features/Auto-Hide-Panes.md` §6.3 step 3 promises it: "For each
# auto-hidden panel: create the auto-hide tab in the appropriate strip, STORE
# ITS COMPONENT CONFIG FOR LATER INSTANTIATION".  Until issue #691 nothing
# instantiated.  `restoreAutoHideState` built the panel with
# `liveElement: nil, # ... will use config fallback` and there was no config
# fallback anywhere in the module: `showDockedPanel` cleared the pane, found
# no live element, logged a `console.warn` nobody sees and left it blank.
#
# M41 (#608) fixed SERIALIZATION — the state reaches disk and comes back.  The
# tab is restored and the pane behind it is empty, which is what the reporter
# sees.

proc jsCreatePanelHost(label: cstring): Element {.importjs: """
(function (label) {
  var wrapper = document.createElement('div');
  wrapper.className = 'auto-hide-restored-container';
  wrapper.style.width = '100%';
  wrapper.style.height = '100%';
  var inner = document.createElement('div');
  inner.setAttribute('id', label);
  inner.setAttribute('class', 'component-container');
  wrapper.appendChild(inner);
  return wrapper;
})(#)""".}
  ## The DOM a pane mounts into, in the shape both of its producers build.
  ##
  ## It is `ui/layout.nim`'s `mountComponentContainer` — a single
  ## `.component-container` div carrying the component label as its id —
  ## wrapped the way that file's standalone registration wraps it, so a panel
  ## rebuilt here and one registered by `addStandaloneAutoHidePanel` present
  ## the same two-level element to `showDockedPanel` and to the overlay.
  ##
  ## Written against the ambient `document` rather than `kdom`'s so the
  ## headless suite can supply one: under `-d:nodejs` Nim's `std/dom` swaps in
  ## an in-memory emulation whose `createElement` returns an element with a
  ## NULL `style` and a NULL `classList`, and the very next thing
  ## `showDockedPanel` does to a live element is write four style properties.
  ## See `CONTRIBUTING.md`, "Frontend JS tests: `-d:nodejs` hands you a DOM
  ## that is not the DOM".  In the renderer this is the real `document`.
  ##
  ## `setAttribute` rather than an interpolated `innerHTML` string, for the
  ## reason `mountComponentContainer` gives: a label can be a native absolute
  ## path, and one containing a space and `onmouseover=` becomes an event
  ## handler when it is interpolated into an unquoted attribute.

proc instantiatePanelElement*(panel: AutoHidePanel): bool =
  ## Build `panel`'s live DOM host from its stored GoldenLayout config.
  ##
  ## Returns true when the panel now has a `liveElement`.  False means the
  ## config cannot produce one, and the caller must SAY SO rather than show an
  ## empty pane — see `showPanelUnavailable`.
  ##
  ## Two configs are refused, both of them out loud:
  ##
  ## * One GoldenLayout could not rebuild either (`isReattachableConfig`): no
  ##   component type, or no `componentState.label` to use as the mount id.
  ##   A host with no id is a div no pane can find.
  ## * An `editorComponent` one.  An editor tab is built by a SEPARATE
  ##   GoldenLayout registration that creates a Monaco instance against the
  ##   container, keyed by the file path; there is no path from a component
  ##   state alone to a working editor, and mounting the generic container
  ##   would reproduce exactly the blank pane this proc exists to remove.
  ##   `Planned-Features/Auto-Hide-Panes.md` §6.1 lists Editor as the one pane
  ##   that is NOT an auto-hide candidate, so this is a corner rather than the
  ##   case, but every tab carries a pin button and the corner is reachable.
  if panel.isNil:
    return false
  if not panel.liveElement.isNil:
    return true

  if not isReattachableConfig(panel.config):
    cerror "auto_hide: cannot rebuild '" & $panel.title &
      "' — its stored component config names no component to mount"
    return false

  let componentName = configComponentName(panel.config)
  if componentName != GenericComponentName:
    cerror "auto_hide: cannot rebuild '" & $panel.title &
      "' — it was pinned as a '" & $componentName &
      "' component, which is rebuilt by GoldenLayout and not from a " &
      "stored config"
    return false

  let label = configComponentLabel(panel.config)
  panel.liveElement = jsCreatePanelHost(label)
  panel.containerElement = panel.liveElement
  let state = panel.config[cstring"componentState"]
  if not state.isNil and not state.isUndefined:
    let content = state[cstring"content"]
    if not content.isNil and not content.isUndefined:
      markAutoHidePaneScope(panel.liveElement, content.to(int))
  panel.instantiatedFromConfig = true
  cdebug fmt"auto_hide: rebuilt host for restored panel '{panel.title}' ({label})"
  true

proc ensurePanelLiveElement*(panel: AutoHidePanel): bool =
  ## Whether `panel` has a live DOM element to show, building one from its
  ## config if it does not.  The single entry point every reveal path uses, so
  ## the docked sidebar and the hover overlay cannot drift apart on it.
  if panel.isNil:
    return false
  if not panel.liveElement.isNil:
    return true
  instantiatePanelElement(panel)

proc showPanelUnavailable(contentEl: Element, panel: AutoHidePanel) =
  ## Put a visible, readable explanation where the panel's content would go.
  ##
  ## THE POINT IS THAT IT IS VISIBLE.  Both reveal paths used to answer a nil
  ## live element with `console.warn` and an empty container, which is
  ## indistinguishable from a pane that rendered nothing — the user sees a
  ## blank rectangle and has no way to learn why.  A message in the pane is
  ## the only report that reaches them.
  ##
  ## `textContent`, never `innerHTML`: `panel.title` is user data for an
  ## editor tab (it is the file path — see `pinnedDocumentPath`), and
  ## `src/frontend/tests/htmlSinks.test.mjs` asserts that no source writes
  ## panel titles as markup.
  if contentEl.isNil:
    return
  let notice = kdom.document.createElement(cstring"div")
  notice.class = cstring"auto-hide-panel-unavailable"
  notice.textContent = cstring"This panel could not be restored. Its saved " &
    cstring"layout entry does not describe a panel CodeTracer can rebuild. " &
    cstring"Right-click its tab and choose Unpin to remove it, or reset the " &
    cstring"saved layout to start from the default one."
  contentEl.appendChild(notice)
  cerror "auto_hide: no content for panel '" & $panel.title &
    "' and none can be built from its stored config"

# ---------------------------------------------------------------------------
# Docked sidebar — inline panel that pushes GL content sideways (click open).
# ---------------------------------------------------------------------------

proc dockedContainerId(edge: AutoHideEdge): cstring =
  case edge
  of Left:   cstring"auto-hide-docked-left"
  of Right:  cstring"auto-hide-docked-right"
  of Bottom: cstring"auto-hide-docked-bottom"

proc dockedContentId(edge: AutoHideEdge): cstring =
  case edge
  of Left:   cstring"auto-hide-docked-left-content"
  of Right:  cstring"auto-hide-docked-right-content"
  of Bottom: cstring"auto-hide-docked-bottom-content"

proc getElementOffsetWidth(el: Element): int {.importjs: "#.offsetWidth".}
proc getElementOffsetHeight(el: Element): int {.importjs: "#.offsetHeight".}

proc updateGLSize() =
  ## Tell GoldenLayout to recompute its size after the docked sidebar
  ## changes width.  autoHideLayout is set by wireOverlayButtons once
  ## the layout is initialised.
  if not autoHideLayout.isNil:
    {.emit: "`autoHideLayout`.updateSize();".}
  elif not nativeLayoutUpdateSize.isNil:
    nativeLayoutUpdateSize()

proc deferredUpdateGLSize*() =
  ## Schedule two GL size updates: one on the next animation frame (so the
  ## browser has reflowed the new docked-panel width before GL reads it)
  ## and one after the 150ms CSS transition completes.  Both are needed:
  ## the first corrects the initial reflow, the second catches the final
  ## post-transition size.
  if autoHideLayout.isNil:
    if not nativeLayoutUpdateSize.isNil:
      # The native renderer, on the same two ticks.
      let update = nativeLayoutUpdateSize
      {.emit: ["requestAnimationFrame(function() { ", update, "(); });"].}
      discard windowSetTimeout(proc() = updateGLSize(), 200)
    return
  # `autoHideLayout` in the emit already names the variable's CURRENT value
  # (the JS backend boxes a global, and the backtick expands to the box's
  # element), read when the frame runs. Indexing it again (`[0]`) read a
  # property of the layout, and threw `Cannot read properties of null` once
  # the layout was reset between the request and the frame.
  {.emit: """
    requestAnimationFrame(function() {
      if (`autoHideLayout`) `autoHideLayout`.updateSize();
    });
  """.}
  discard windowSetTimeout(proc() = updateGLSize(), 200)

proc hideDockedPanel*() =
  ## Collapse the docked sidebar back to nothing.
  if autoHideState.isNil or not autoHideState.dockedVisible:
    return

  let panel = autoHideState.dockedPanel
  if not panel.isNil:
    let contentEl = document.getElementById(dockedContentId(panel.edge))
    if not contentEl.isNil and not panel.liveElement.isNil:
      if panel.liveElement.parentNode == cast[Node](contentEl):
        contentEl.removeChild(panel.liveElement)
    let containerEl = document.getElementById(dockedContainerId(panel.edge))
    if not containerEl.isNil:
      containerEl.classList.remove(cstring"docked-open")
      # Hand the selection back to GoldenLayout: with no docked panel selected
      # the outline builder resumes and re-outlines the focused stack.
      containerEl.classList.remove(cstring"ct-docked-focused")
      containerEl.removeAttribute(cstring"data-ct-docked-title")
      containerEl.removeAttribute(cstring"data-ct-docked-key")

  autoHideState.dockedPanel = nil
  autoHideState.dockedVisible = false
  suppressHoverAfterClose = true

  if not autoHideState.onChanged.isNil:
    autoHideState.onChanged()

  deferredUpdateGLSize()
  dispatchLayoutUpdated()

proc panelKey*(panel: AutoHidePanel): string =
  ## A name for `panel` that no other pinned panel shares, for the outline
  ## builder in `ui/layout.nim` to find the panel's strip tab by.
  ##
  ## The title is not one: two panels of a kind open at once — two UNIFIED
  ## DIFFs — carry the same label, and a lookup by title always landed on the
  ## first, drawing the docked / overlay outline around the wrong tab.  The
  ## content kind plus its id within that kind is what GoldenLayout itself
  ## tells components apart by (`componentState.content` / `.id`); standalone
  ## panels all use id 0, but each is a different content kind.
  $panel.content & ":" & $panel.componentId

proc showDockedPanel*(panel: AutoHidePanel) =
  ## Expand the inline docked sidebar for `panel` (triggered by tab click).
  ## The panel content is reparented into the sidebar, pushing GL content
  ## sideways.  Clicking the same tab again collapses the sidebar.
  if autoHideState.isNil:
    return

  cancelHoverPreview()

  # Toggle: clicking the same tab closes it.
  if autoHideState.dockedVisible and autoHideState.dockedPanel == panel:
    hideDockedPanel()
    return

  # If a different panel is already docked, close it first.
  if autoHideState.dockedVisible:
    hideDockedPanel()

  # If this panel is currently shown in the hover overlay, close that too —
  # at once, without the slide-out.  It is a hand-off, not a close: the panel's
  # content moves from the overlay into the docked area right below, in the
  # same place, so a slide-out only swept an emptied grey overlay down across
  # the panel that had just docked (Nikolay, 2026-10-15: footer tab glitch).
  if autoHideState.overlayVisible and autoHideState.activeOverlay == panel:
    hideOverlay(slideOut = false)

  let contentEl = document.getElementById(dockedContentId(panel.edge))
  let containerEl = document.getElementById(dockedContainerId(panel.edge))
  if contentEl.isNil or containerEl.isNil:
    cerror fmt"auto_hide: docked elements not found for edge {panel.edge}"
    return

  # Reparent the live DOM element — same live-element preservation as overlay.
  #
  # A panel restored from `auto_hide_state.json` arrives here with NO live
  # element, because a DOM node cannot be persisted.  `ensurePanelLiveElement`
  # is the config fallback `restoreAutoHideState` has always claimed to have
  # (#691); the `else` below is now reached only when even the config cannot
  # produce one, and it SAYS SO IN THE PANE instead of leaving it blank.
  contentEl.innerHTML = cstring""
  if ensurePanelLiveElement(panel):
    contentEl.appendChild(panel.liveElement)
    panel.liveElement.style.display = cstring"block"
    panel.liveElement.style.width = cstring"100%"
    panel.liveElement.style.height = cstring"100%"
    panel.liveElement.style.position = cstring"relative"
    cdebug fmt"auto_hide: docked live element for '{panel.title}'"
  else:
    showPanelUnavailable(contentEl, panel)

  containerEl.classList.add(cstring"docked-open")

  # Opening a docked panel selects it — the user clicked its tab to work in it.
  # `ct-docked-focused` is this panel's equivalent of GoldenLayout's
  # `.lm_header.lm_focused`: the outline builder in `ui/layout.nim` stands down
  # while it is set, so the docked panel carries the only selection outline.
  clearDockedFocusClass()
  containerEl.classList.add(cstring"ct-docked-focused")

  # Which panel is docked here, for the outline builder in `ui/layout.nim`.
  #
  # It cannot read that off the strip: a tab is marked `active` when its panel
  # is docked *or* when it is being previewed in the hover overlay, so during a
  # hover two tabs carry the class and the outline would follow whichever came
  # first.  The border marks the docked panel only, so the docked tab has to be
  # named outright.
  containerEl.setAttribute(cstring"data-ct-docked-title", panel.title)
  # The title can be shared by two panels; the key cannot (`panelKey`).
  containerEl.setAttribute(cstring"data-ct-docked-key", cstring(panelKey(panel)))

  # Restore the remembered size so docked and overlay share the same dimensions.
  # Without this the CSS default (360px/280px) always wins on first dock.
  case panel.edge:
  of Left, Right:
    if panel.overlayWidth > 0:
      containerEl.style.width = cstring($panel.overlayWidth & "px")
  of Bottom:
    if panel.overlayHeight > 0:
      containerEl.style.height = cstring($panel.overlayHeight & "px")

  autoHideState.dockedPanel = panel
  autoHideState.lastPanelByEdge[panel.edge] = panel
  autoHideState.dockedVisible = true

  if not autoHideState.onChanged.isNil:
    autoHideState.onChanged()

  if not autoHideState.onPanelShown.isNil:
    autoHideState.onPanelShown(panel)
    let shownPanel = panel
    discard windowSetTimeout(proc() =
      if not autoHideState.isNil and autoHideState.dockedPanel == shownPanel:
        if not autoHideState.onPanelShown.isNil:
          autoHideState.onPanelShown(shownPanel)
    , 50)

  deferredUpdateGLSize()
  dispatchLayoutUpdated()

proc setupDockedResizeHandles*() =
  ## Wire drag-to-resize for left, right, and bottom docked panels.
  ## Must be called once after the DOM is ready.

  # Left / right side panels — horizontal drag (ew-resize).
  document.addEventListener(cstring"mousemove", proc(ev: Event) =
    if not dockedResizing:
      return
    let mouseEv = cast[JsObject](ev)
    let clientX = mouseEv.clientX.to(int)
    let dx = if dockedResizeIsLeft: clientX - dockedResizeStartX
             else: dockedResizeStartX - clientX
    let newWidth = max(150, min(800, dockedResizeStartWidth + dx))
    let containerEl = document.getElementById(dockedResizeContainerId)
    if not containerEl.isNil:
      containerEl.style.width = cstring($newWidth & "px")
    # Save back so overlay and docked share the same remembered size.
    if not autoHideState.isNil and not autoHideState.dockedPanel.isNil:
      autoHideState.dockedPanel.overlayWidth = newWidth
    updateGLSize())

  document.addEventListener(cstring"mouseup", proc(ev: Event) =
    if dockedResizing:
      dockedResizing = false
      let bodyEl = cast[JsObject](document.body)
      bodyEl.style.userSelect = cstring""
      let lh = document.getElementById(cstring"auto-hide-docked-left-resize")
      let rh = document.getElementById(cstring"auto-hide-docked-right-resize")
      if not lh.isNil: lh.classList.remove(cstring"resizing")
      if not rh.isNil: rh.classList.remove(cstring"resizing"))

  proc attachResizeHandle(handleId: cstring; containerId: cstring; isLeft: bool) =
    let handle = document.getElementById(handleId)
    let container = document.getElementById(containerId)
    if handle.isNil or container.isNil:
      return
    handle.addEventListener(cstring"mousedown", proc(ev: Event) =  # ir1-gate: gesture (the docked panel's resize drag)
      let mouseEv = cast[JsObject](ev)
      dockedResizing = true
      dockedResizeIsLeft = isLeft
      dockedResizeStartX = mouseEv.clientX.to(int)
      dockedResizeStartWidth = getElementOffsetWidth(container)
      dockedResizeContainerId = containerId
      let bodyEl = cast[JsObject](document.body)
      bodyEl.style.userSelect = cstring"none"
      handle.classList.add(cstring"resizing"))

  attachResizeHandle(
    cstring"auto-hide-docked-left-resize",
    cstring"auto-hide-docked-left",
    true)
  attachResizeHandle(
    cstring"auto-hide-docked-right-resize",
    cstring"auto-hide-docked-right",
    false)

  # Bottom panel — vertical drag (ns-resize). Dragging UP increases height.
  document.addEventListener(cstring"mousemove", proc(ev: Event) =
    if not dockedBottomResizing:
      return
    let mouseEv = cast[JsObject](ev)
    let clientY = mouseEv.clientY.to(int)
    let dy = dockedBottomResizeStartY - clientY  # drag up = positive delta
    let newHeight = max(100, min(600, dockedBottomResizeStartHeight + dy))
    let containerEl = document.getElementById(cstring"auto-hide-docked-bottom")
    if not containerEl.isNil:
      containerEl.style.height = cstring($newHeight & "px")
    # Save back so overlay and docked share the same remembered size.
    if not autoHideState.isNil and not autoHideState.dockedPanel.isNil:
      autoHideState.dockedPanel.overlayHeight = newHeight
    updateGLSize())

  document.addEventListener(cstring"mouseup", proc(ev: Event) =
    if dockedBottomResizing:
      dockedBottomResizing = false
      let bodyEl = cast[JsObject](document.body)
      bodyEl.style.userSelect = cstring""
      let bh = document.getElementById(cstring"auto-hide-docked-bottom-resize")
      if not bh.isNil: bh.classList.remove(cstring"resizing"))

  let bottomHandle = document.getElementById(cstring"auto-hide-docked-bottom-resize")
  let bottomContainer = document.getElementById(cstring"auto-hide-docked-bottom")
  if not bottomHandle.isNil and not bottomContainer.isNil:
    bottomHandle.addEventListener(cstring"mousedown", proc(ev: Event) =  # ir1-gate: gesture (the bottom panel's resize drag)
      let mouseEv = cast[JsObject](ev)
      dockedBottomResizing = true
      dockedBottomResizeStartY = mouseEv.clientY.to(int)
      dockedBottomResizeStartHeight = getElementOffsetHeight(bottomContainer)
      let bodyEl = cast[JsObject](document.body)
      bodyEl.style.userSelect = cstring"none"
      bottomHandle.classList.add(cstring"resizing"))

proc setupOverlayResizeHandle*() =
  ## Wire drag-to-resize for the hover overlay panel.
  ## Size changes are stored per-panel so each tab independently remembers
  ## the width (left/right) or height (bottom) the user last set.
  ## Must be called once after the DOM is ready.

  document.addEventListener(cstring"mousemove", proc(ev: Event) =
    if not overlayResizing:
      return
    let mouseEv = cast[JsObject](ev)
    let overlayEl = document.getElementById(cstring"auto-hide-overlay")
    if overlayEl.isNil:
      return
    let panel = if not autoHideState.isNil: autoHideState.activeOverlay else: nil
    if overlayResizeIsHorizontal:
      let clientX = mouseEv.clientX.to(int)
      let dx = if overlayResizeIsLeft: clientX - overlayResizeStartX
               else: overlayResizeStartX - clientX
      let newWidth = max(150, min(800, overlayResizeStartSize + dx))
      overlayEl.style.width = cstring($newWidth & "px")
      if not panel.isNil:
        panel.overlayWidth = newWidth
    else:
      let clientY = mouseEv.clientY.to(int)
      let dy = overlayResizeStartY - clientY  # drag up = positive delta = taller
      let newHeight = max(100, min(600, overlayResizeStartSize + dy))
      overlayEl.style.height = cstring($newHeight & "px")
      if not panel.isNil:
        panel.overlayHeight = newHeight)

  document.addEventListener(cstring"mouseup", proc(ev: Event) =
    if overlayResizing:
      overlayResizing = false
      let bodyEl = cast[JsObject](document.body)
      bodyEl.style.userSelect = cstring""
      let handle = document.getElementById(cstring"auto-hide-overlay-resize")
      if not handle.isNil:
        handle.classList.remove(cstring"resizing"))

  let handle = document.getElementById(cstring"auto-hide-overlay-resize")
  if handle.isNil:
    return
  handle.addEventListener(cstring"mousedown", proc(ev: Event) =  # ir1-gate: gesture (the resize drag)
    let mouseEv = cast[JsObject](ev)
    let overlayEl = document.getElementById(cstring"auto-hide-overlay")
    if overlayEl.isNil:
      return
    let panel = if not autoHideState.isNil: autoHideState.activeOverlay else: nil
    if panel.isNil:
      return
    case panel.edge:
    of Left:
      overlayResizeIsHorizontal = true
      overlayResizeIsLeft = true
      overlayResizeStartX = mouseEv.clientX.to(int)
      overlayResizeStartSize = getElementOffsetWidth(overlayEl)
    of Right:
      overlayResizeIsHorizontal = true
      overlayResizeIsLeft = false
      overlayResizeStartX = mouseEv.clientX.to(int)
      overlayResizeStartSize = getElementOffsetWidth(overlayEl)
    of Bottom:
      overlayResizeIsHorizontal = false
      overlayResizeStartY = mouseEv.clientY.to(int)
      overlayResizeStartSize = getElementOffsetHeight(overlayEl)
    overlayResizing = true
    let bodyEl = cast[JsObject](document.body)
    bodyEl.style.userSelect = cstring"none"
    handle.classList.add(cstring"resizing"))

proc closePanelFromStrip*(panel: AutoHidePanel) =
  ## Remove a panel from the auto-hide strip entirely, discarding it.
  ## Unlike unpinPanel, the panel is NOT re-added to Golden Layout —
  ## the user can re-open it via the menu if they want it back.
  if autoHideState.isNil:
    return

  # If this panel is currently docked, collapse the sidebar.
  if autoHideState.dockedVisible and autoHideState.dockedPanel == panel:
    hideDockedPanel()

  # If this panel is currently shown in the overlay, detach its live
  # element first so the overlay is cleaned up.
  if autoHideState.activeOverlay == panel:
    let contentEl = document.getElementById(cstring"auto-hide-overlay-content")
    if not contentEl.isNil and not panel.liveElement.isNil:
      if panel.liveElement.parentNode == cast[Node](contentEl):
        contentEl.removeChild(panel.liveElement)
    autoHideState.activeOverlay = nil
    autoHideState.overlayVisible = false
    let overlayEl = document.getElementById(cstring"auto-hide-overlay")
    if not overlayEl.isNil:
      overlayEl.classList.remove(cstring"visible")
      overlayEl.classList.remove(cstring"auto-hide-overlay-left")
      overlayEl.classList.remove(cstring"auto-hide-overlay-right")
      overlayEl.classList.remove(cstring"auto-hide-overlay-bottom")
      overlayEl.classList.remove(cstring"collapsed-overlay")

  autoHideState.panels = autoHideState.panels.filterIt(it != panel)

  cdebug fmt"auto_hide: closed panel '{panel.title}' from strip"

  if not autoHideState.onChanged.isNil:
    autoHideState.onChanged()

  dispatchLayoutUpdated()

# ---------------------------------------------------------------------------
# Overlay show / hide
# ---------------------------------------------------------------------------

proc cancelHoverPreview*() =
  ## Cancel any pending hover-preview open timer.
  if hoverPreviewTimerId != -1:
    windowClearTimeout(hoverPreviewTimerId)
    hoverPreviewTimerId = -1

## REVEALED EDGES.  A minimal (collapsed) edge is drawn as a thin line, but
## while one of its panels is open the edge is REVEALED: its strip comes back
## with its ordinary tabs, floating over the layout rather than pushing it
## aside, and the panel opens attached to its tab exactly as on an expanded
## edge (Nikolay, 2026-10-15).  So there is one tab-and-panel design, hidden
## until you reach for it, instead of a second one — the collapsed overlay's
## own tab column (`overlay side tabs`), which a revealed edge never shows.
##
## Set whenever an overlay opens on a minimal edge (`doShowOverlayImpl`) and
## cleared when that overlay has finished closing (`hideOverlay`'s teardown).
## `revealClosing` covers the slide-out in between, so the strip leaves with
## the panel.
var edgeRevealed: array[AutoHideEdge, bool]
var revealClosing: array[AutoHideEdge, bool]

proc isEdgeMinimal*(edge: AutoHideEdge): bool =
  ## The edge's saved presentation preference: a thin line instead of a strip.
  ## Unaffected by a temporary reveal — this is what the « / » toggle and the
  ## saved state mean.
  if autoHideState.isNil:
    return false
  case edge
  of Left:   autoHideState.leftMinimal
  of Right:  autoHideState.rightMinimal
  of Bottom: false  # Bottom uses status bar icons, not 1px strip

proc isEdgeRevealed*(edge: AutoHideEdge): bool =
  edge != Bottom and edgeRevealed[edge]

proc isEdgeRevealClosing*(edge: AutoHideEdge): bool =
  edge != Bottom and revealClosing[edge]

proc isEdgeCollapsed*(edge: AutoHideEdge): bool =
  ## Returns true when the given edge should render in collapsed (thin line)
  ## mode right now: minimal, and not revealed by an open panel.
  isEdgeMinimal(edge) and not isEdgeRevealed(edge)

## Set when a click on a collapsed line CLOSES its overlay; cleared once the
## pointer leaves the hover zone (auto_hide_overlay.nim, `ctZoneUpdate`).
## Closing re-renders the strip, which puts a fresh line element under the
## pointer, and the browser reports that as the pointer entering the line —
## which would start the hover preview and reopen the panel just closed.
var suppressLineHoverUntilLeave* = false

proc clickModeActive*(edge: AutoHideEdge): bool =
  ## A panel of THIS edge — a sidebar or the status bar — is open BY CLICK:
  ## pinned open in the overlay, or docked.  While one is, hovering that
  ## edge's tabs (and a sidebar's collapsed line) opens nothing: the tab text
  ## only brightens to say it is clickable, and another panel opens on a
  ## click.  Scoped to the edge: a panel held open on another edge leaves
  ## this one opening on hover as before (Nikolay, 2026-10-15).
  if autoHideState.isNil:
    return false
  (autoHideState.overlayVisible and autoHideState.pinnedOpen and
     not autoHideState.activeOverlay.isNil and
     autoHideState.activeOverlay.edge == edge) or
  (autoHideState.dockedVisible and not autoHideState.dockedPanel.isNil and
     autoHideState.dockedPanel.edge == edge)

proc clearLineHoverSuppress*() =
  suppressLineHoverUntilLeave = false
  # Off the strips altogether: the tab-level pause is over too (it is normally
  # cleared on leaving its tab, which a collapsing revealed strip removes).
  suppressHoverAfterClose = false

## How long the overlay takes to slide out when it closes — the same as it
## takes to slide in (`OVERLAY_SLIDE_DURATION`, auto_hide.styl; keep the two
## equal).  The panel stays on screen, content and all, for this long.
const OVERLAY_SLIDE_OUT_MS = 100

## Pending end-of-slide cleanup for a closing overlay; -1 when none.
var overlayCloseTimerId = -1

var pendingOverlayTeardown: proc() = nil
  ## The teardown of the hide whose slide-out is under way, until it has run
  ## or a reopen has cancelled it (`cancelOverlayClose`).

proc finishPendingOverlayClose() =
  ## Complete a hide whose slide-out is still under way, now.
  if overlayCloseTimerId != -1:
    windowClearTimeout(overlayCloseTimerId)
    overlayCloseTimerId = -1
  let teardown = pendingOverlayTeardown
  pendingOverlayTeardown = nil
  if not teardown.isNil:
    teardown()

proc cancelOverlayClose() =
  ## A panel is opening while the previous one is still sliding out: drop the
  ## pending cleanup (the opening panel owns the overlay now) and the slide-out.
  pendingOverlayTeardown = nil
  if overlayCloseTimerId != -1:
    windowClearTimeout(overlayCloseTimerId)
    overlayCloseTimerId = -1
  let overlayEl = document.getElementById(cstring"auto-hide-overlay")
  if not overlayEl.isNil:
    overlayEl.classList.remove(cstring"closing")

proc onSlideOutEnd(el: kdom.Element; done: proc()) {.importjs: """
  (function (el, done) {
    function onEnd(ev) {
      if (!String(ev.animationName || '').endsWith('-out')) return;
      el.removeEventListener('animationend', onEnd);
      done();
    }
    el.addEventListener('animationend', onEnd);
  })(#, #)""".}
  ## `done` when `el`'s slide-out animation (`ct-overlay-slide-*-out`,
  ## auto_hide.styl) ends.

proc hideOverlay*(slideOut = true) =
  ## Hide the currently visible auto-hide overlay.
  ##
  ## `slideOut = false` removes it at once — for a hand-off such as docking
  ## the same panel (`showDockedPanel`), where there is nothing to animate.
  ## The live DOM element is detached from the overlay but NOT destroyed —
  ## it remains referenced by the AutoHidePanel and will be reparented
  ## back into the overlay on next show, or into GL on unpin.
  ##
  ## A visible overlay slides back out to its edge first (`closing`,
  ## auto_hide.styl), the way it slid in (Nikolay, 2026-10-15).  The STATE is
  ## closed at once — every caller and the strip re-render see a closed
  ## overlay immediately — and only the DOM teardown waits out the slide, so
  ## the panel leaves with its content rather than emptying first.
  if autoHideState.isNil:
    return

  # A previous hide still sliding out is completed first: its teardown puts
  # its revealed strip back and detaches its content, which a second hide
  # would otherwise never do (it used to clear the first one's timer and lose
  # its teardown).
  finishPendingOverlayClose()

  cancelHoverPreview()
  autoHideState.pinnedOpen = false

  let activePanel = autoHideState.activeOverlay
  autoHideState.activeOverlay = nil
  autoHideState.overlayVisible = false
  let revealedEdge = if not activePanel.isNil and isEdgeRevealed(activePanel.edge):
      activePanel.edge
    else:
      Bottom

  let overlayEl = document.getElementById(cstring"auto-hide-overlay")

  var tornDown = false
  proc teardown() =
    if tornDown:
      return
    tornDown = true
    if pendingOverlayTeardown == teardown:
      pendingOverlayTeardown = nil
    if overlayCloseTimerId != -1:
      windowClearTimeout(overlayCloseTimerId)
      overlayCloseTimerId = -1
    # Re-opened while sliding out: the overlay belongs to the new panel now,
    # and `doShowOverlayImpl` has already detached this one if it had to.
    if autoHideState.overlayVisible:
      return
    # The revealed strip leaves with its panel: back to the thin line.
    if revealedEdge != Bottom:
      edgeRevealed[revealedEdge] = false
      revealClosing[revealedEdge] = false
      if not autoHideState.onChanged.isNil:
        autoHideState.onChanged()
    # Detach the live element from the overlay so it survives. We must NOT use
    # innerHTML = "" which would destroy child nodes.
    let contentEl = document.getElementById(cstring"auto-hide-overlay-content")
    if not contentEl.isNil and not activePanel.isNil and not activePanel.liveElement.isNil:
      # Detach the live element — removeChild returns the node, keeping it alive.
      if activePanel.liveElement.parentNode == cast[Node](contentEl):
        contentEl.removeChild(activePanel.liveElement)
    elif not contentEl.isNil:
      # No live element to preserve — safe to clear.
      contentEl.innerHTML = cstring""

    # Remove the "visible" CSS class from the overlay container.
    if not overlayEl.isNil:
      overlayEl.classList.remove(cstring"visible")
      overlayEl.classList.remove(cstring"closing")
      # Remove edge-specific classes.
      overlayEl.classList.remove(cstring"auto-hide-overlay-left")
      overlayEl.classList.remove(cstring"auto-hide-overlay-right")
      overlayEl.classList.remove(cstring"auto-hide-overlay-bottom")
      overlayEl.classList.remove(cstring"collapsed-overlay")

  if slideOut and not overlayEl.isNil and overlayEl.classList.contains(cstring"visible"):
    overlayEl.classList.add(cstring"closing")
    if revealedEdge != Bottom:
      revealClosing[revealedEdge] = true
    # The hide completes when the slide-out animation ends (`animationend`),
    # with the timer as the fallback for a slide that does not run (reduced
    # motion). A timer alone left the overlay half-way off screen whenever
    # the renderer's timers were held back longer than the slide: Escape on a
    # minimal sidebar's overlay then failed to close it within 15 s in 3 of 6
    # realistic scenario runs (codetracer-pm 21830530), the teardown measured
    # 12 s after Escape in a passing one.
    pendingOverlayTeardown = teardown
    overlayCloseTimerId = windowSetTimeout(teardown, OVERLAY_SLIDE_OUT_MS)
    # Only while this hide is still the pending one: a reopen cancels it
    # (`cancelOverlayClose`), and its listener must not tear down the panel
    # that reopened when a later slide-out ends.
    onSlideOutEnd(overlayEl, proc() =
      if pendingOverlayTeardown == teardown:
        finishPendingOverlayClose())
  else:
    teardown()

  if not autoHideState.onChanged.isNil:
    autoHideState.onChanged()

proc setEdgeMinimal*(edge: AutoHideEdge; minimal: bool) =
  ## Change one edge without destroying live panel contents or disturbing the
  ## opposite edge. Resize/maximize never overrides these saved preferences.
  if edge == Bottom:
    return
  initAutoHideState()
  if isEdgeMinimal(edge) == minimal:
    return
  cancelHoverPreview()
  if edge == Left:
    autoHideState.leftMinimal = minimal
  else:
    autoHideState.rightMinimal = minimal
  # A reveal belongs to minimal mode; an edge leaving it has nothing to reveal.
  if not minimal:
    edgeRevealed[edge] = false
    revealClosing[edge] = false
  if minimal:
    if not autoHideState.activeOverlay.isNil and autoHideState.activeOverlay.edge == edge:
      hideOverlay()
    if not autoHideState.dockedPanel.isNil and autoHideState.dockedPanel.edge == edge:
      hideDockedPanel()
  # A visible minimal preview can stay open when normal tabs return, but its
  # chrome must follow the new mode (including removal of overlay side tabs).
  if not minimal and not autoHideState.activeOverlay.isNil and autoHideState.activeOverlay.edge == edge:
    let overlayEl = document.getElementById(cstring"auto-hide-overlay")
    if not overlayEl.isNil:
      overlayEl.classList.remove(cstring"collapsed-overlay")
  if not autoHideState.onChanged.isNil:
    autoHideState.onChanged()
  deferredUpdateGLSize()

proc doShowOverlayImpl(panel: AutoHidePanel) =
  ## Internal: perform the DOM manipulation to show `panel` in the overlay.
  ## Callers must set `autoHideState.pinnedOpen` before calling.
  ## Capture the previously active panel before updating state, so we can
  ## safely detach its live element from the overlay without destroying it.
  let previousPanel = autoHideState.lastActivePanel

  # A panel may still be sliding out (`hideOverlay`); this one takes over.
  cancelOverlayClose()

  # Opening on a minimal edge reveals that edge's strip (see `edgeRevealed`);
  # any other edge still revealed by the previous panel goes back to its line.
  for e in [Left, Right]:
    revealClosing[e] = false
    if e != panel.edge:
      edgeRevealed[e] = false
  if isEdgeMinimal(panel.edge):
    edgeRevealed[panel.edge] = true

  autoHideState.activeOverlay = panel
  autoHideState.lastActivePanel = panel
  autoHideState.lastPanelByEdge[panel.edge] = panel
  autoHideState.overlayVisible = true

  let overlayEl = document.getElementById(cstring"auto-hide-overlay")
  if overlayEl.isNil:
    cerror "auto_hide: #auto-hide-overlay not found in DOM"
    return

  # Set the title.
  #
  # `textContent`, not `innerHTML`, and NOT because panel titles are literals —
  # four of them are, and the rest are not.  `pinPanel` above builds `title`
  # from `contentItem.tab.titleElement.textContent`, falling back to
  # `componentState.label`.  For a pinned EDITOR tab, `ui/layout.nim` sets that
  # tab title from `state.label`, which is a native absolute path (see the
  # comment there, and `pinnedDocumentPath`'s: "`openLayoutTab` puts
  # `editorTabPath(path, editorView)` straight into the component state's
  # `label`").  Every tab carries a pin button (`layout.injectPinButton`), so
  # pinning an editor and opening its overlay is a two-click path from a path
  # on disk to this assignment.  The title is also serialised into the saved
  # layout and read back by `deserializeAutoHidePanel`, so it survives a
  # restart.  `htmlSinks.test.mjs` asserts this line, the origin above it, and
  # that no source writes this element as markup.
  let titleEl = document.getElementById(cstring"auto-hide-overlay-title")
  if not titleEl.isNil:
    titleEl.textContent = panel.title
  # Which strip tab this overlay belongs to, for the outline builder in
  # `ui/layout.nim` — by key, since two open panels can share a title.
  overlayEl.setAttribute(cstring"data-ct-panel-key", cstring(panelKey(panel)))

  # Apply edge-specific class and make visible.
  overlayEl.classList.remove(cstring"auto-hide-overlay-left")
  overlayEl.classList.remove(cstring"auto-hide-overlay-right")
  overlayEl.classList.remove(cstring"auto-hide-overlay-bottom")
  overlayEl.classList.add(edgeOverlayCssClass(panel.edge))
  overlayEl.classList.add(cstring"visible")

  # Restore per-panel stored size so each tab remembers what the user set.
  # Always clear BOTH dimensions first: a stale inline width from a previous
  # left/right overlay would shrink a bottom overlay (whose CSS uses left:0/right:0
  # to span the full window), and vice versa.
  case panel.edge:
  of Left, Right:
    overlayEl.style.height = cstring""  # clear any stale height from a bottom panel
    if panel.overlayWidth > 0:
      overlayEl.style.width = cstring($panel.overlayWidth & "px")
    else:
      overlayEl.style.width = cstring""  # let CSS default (360px) take effect
  of Bottom:
    overlayEl.style.width = cstring""   # clear any stale width from a left/right panel
    if panel.overlayHeight > 0:
      overlayEl.style.height = cstring($panel.overlayHeight & "px")
    else:
      overlayEl.style.height = cstring""  # let CSS default (280px) take effect

  # In collapsed mode, add "collapsed-overlay" class to hide the header
  # row and show the floating pin button instead.
  if isEdgeCollapsed(panel.edge):
    overlayEl.classList.add(cstring"collapsed-overlay")
  else:
    overlayEl.classList.remove(cstring"collapsed-overlay")

  # Reparent the live DOM element into the overlay content area.
  # This preserves all component state (scroll position, Monaco editor
  # content, Karax tree state, event listeners, etc.).
  let contentEl = document.getElementById(cstring"auto-hide-overlay-content")
  if not contentEl.isNil:
    # If a different panel's live element is still in the overlay, detach it
    # safely (don't use innerHTML="" which would destroy it).
    if not previousPanel.isNil and
       previousPanel != panel and
       not previousPanel.liveElement.isNil:
      let prevEl = previousPanel.liveElement
      if prevEl.parentNode == cast[Node](contentEl):
        contentEl.removeChild(prevEl)
    # Clear any remaining non-live content.
    contentEl.innerHTML = cstring""
    # Same config fallback as `showDockedPanel` — a restored panel is revealed
    # by hover just as often as by click, and the two paths must not disagree
    # about whether it has any content (#691).
    if ensurePanelLiveElement(panel):
      contentEl.appendChild(panel.liveElement)
      # Ensure the reparented element is visible and fills the overlay.
      panel.liveElement.style.display = cstring"block"
      panel.liveElement.style.width = cstring"100%"
      panel.liveElement.style.height = cstring"100%"
      panel.liveElement.style.position = cstring"relative"
      cdebug fmt"auto_hide: reparented live DOM element into overlay for '{panel.title}'"
    else:
      showPanelUnavailable(contentEl, panel)

    # In collapsed mode, inject a floating pin button in the content area.
    # This replaces the full header row (hidden via CSS).
    if isEdgeCollapsed(panel.edge):
      var pinBtn = document.getElementById(cstring"overlay-floating-pin-btn")
      if pinBtn.isNil:
        pinBtn = kdom.document.createElement("div")
        pinBtn.id = cstring"overlay-floating-pin-btn"
        pinBtn.class = cstring"overlay-floating-pin"
        pinBtn.setAttribute(cstring"title", cstring"Unpin (restore to layout)")
        # No content: `.overlay-floating-pin` (auto_hide.styl) draws the same
        # crossed-out pin as the strip tabs' unpin button. This used to be an
        # `innerHTML` ✕, which the overlay header's own close button also uses —
        # one icon for "close" there and "unpin" here, two different outcomes.
        pinBtn.addEventListener(cstring"click", proc(ev: Event) =
          # Trigger the same unpin logic as the header button.
          let unpinTarget = if not autoHideState.isNil and not autoHideState.activeOverlay.isNil:
              autoHideState.activeOverlay
            elif not autoHideState.isNil:
              autoHideState.lastActivePanel
            else:
              nil
          if not unpinTarget.isNil:
            hideOverlay())
      contentEl.appendChild(pinBtn)

  if not autoHideState.onChanged.isNil:
    autoHideState.onChanged()

  # Notify layout code so it can trigger a Karax redraw for the panel.
  # This ensures standalone panels (not backed by a GL container) show
  # up-to-date content when the overlay first appears.
  #
  # We fire the callback both immediately (so the content is available
  # as soon as possible) and after a short delay. The delayed call
  # ensures the browser has committed the reparented DOM element to
  # the layout before the direct renderer refreshes it; without this, the
  # first render can target a zero-size element and leave an empty overlay.
  if not autoHideState.onPanelShown.isNil:
    autoHideState.onPanelShown(panel)
    let shownPanel = panel
    discard windowSetTimeout(proc() =
      if not autoHideState.isNil and autoHideState.activeOverlay == shownPanel:
        if not autoHideState.onPanelShown.isNil:
          autoHideState.onPanelShown(shownPanel)
    , 50)

proc showOverlayPreview*(panel: AutoHidePanel) =
  ## Show the overlay as a hover preview — auto-dismisses on mouse-leave.
  ## Does nothing if the overlay is already pinned open or the panel is docked.
  if autoHideState.isNil:
    return
  # Don't show preview for a panel that's already visible in the sidebar.
  if autoHideState.dockedVisible and autoHideState.dockedPanel == panel:
    return
  # Don't override a click-pinned overlay with a preview.
  if autoHideState.overlayVisible and autoHideState.pinnedOpen:
    return
  # Same panel already shown in preview — nothing to do.
  if autoHideState.activeOverlay == panel and autoHideState.overlayVisible:
    return
  autoHideState.pinnedOpen = false
  doShowOverlayImpl(panel)

proc showOverlay*(panel: AutoHidePanel) =
  ## Show the overlay pinned open (via click).
  ## Clicking the same panel again toggles it closed.
  ## Clicking a different panel while in preview mode upgrades to pinned.
  ##
  ## The overlay container is a pre-existing DOM element in index.html
  ## (#auto-hide-overlay). We inject the component content into
  ## #auto-hide-overlay-content and apply edge-specific CSS classes
  ## for positioning/animation.
  if autoHideState.isNil:
    return

  cancelHoverPreview()

  if autoHideState.activeOverlay == panel and autoHideState.overlayVisible:
    if autoHideState.pinnedOpen:
      # Already pinned open for this panel — toggle it closed.
      hideOverlay()
    else:
      # Currently a preview — upgrade to pinned without re-rendering.
      autoHideState.pinnedOpen = true
      if not autoHideState.onChanged.isNil:
        autoHideState.onChanged()
    return

  autoHideState.pinnedOpen = true
  doShowOverlayImpl(panel)

proc revealOverlay*(panel: AutoHidePanel) =
  ## Show `panel` because something asked for it to be *opened* — a command, a
  ## jump-to-location, a search that produced results, a build that failed.
  ##
  ## Unlike `showOverlay` this is IDEMPOTENT and never toggles.  `showOverlay`
  ## implements the strip tab's click gesture, where a second click on the same
  ## tab is a request to close; an open request is not.
  ## `Planned-Features/Auto-Hide-Panes.md` §3.3 enumerates the ways the overlay
  ## is dismissed — pointer leaving the overlay and tab, a backdrop click,
  ## Escape, and Unpin — and an open request is not among them.
  ##
  ## This matters beyond correctness of a single call.  Several callers fire
  ## repeatedly (one per search-result batch, one per debugger step that
  ## re-opens the current source file), and routing those through `showOverlay`
  ## alternates show/hide.  Every one of those transitions runs
  ## `autoHideState.onChanged`, and `layout.nim` rebuilds the whole edge strip
  ## from scratch there — so the strip tabs are continuously destroyed and
  ## recreated, which is both a visible flicker and an element no pointer
  ## (or `locator.hover`) can ever land on.
  if autoHideState.isNil or panel.isNil:
    return

  cancelHoverPreview()

  # Already docked inline: the panel is on screen and holds layout space.
  # `showDockedPanel` would toggle it closed, which is the opposite of what an
  # open request means.
  if autoHideState.dockedVisible and autoHideState.dockedPanel == panel:
    return

  if autoHideState.activeOverlay == panel and autoHideState.overlayVisible:
    # Already visible.  Promote a hover preview to a click-pinned overlay so it
    # survives the pointer leaving.  `pinnedOpen` now feeds the strip (the ×
    # shows on a pinned tab only), so the promotion re-renders it — once: a
    # repeat call finds it pinned already and returns without signalling.
    if not autoHideState.pinnedOpen:
      autoHideState.pinnedOpen = true
      if not autoHideState.onChanged.isNil:
        autoHideState.onChanged()
    return

  autoHideState.pinnedOpen = true
  doShowOverlayImpl(panel)

# ---------------------------------------------------------------------------
# Strip rendering (called from layout.nim or a dedicated Karax renderer)
# ---------------------------------------------------------------------------

proc isPanelPinnedOpen*(panel: AutoHidePanel): bool =
  ## `panel` is open because it was clicked open — docked, or in the overlay
  ## pinned open — not shown as a hover preview.  A strip tab shows its × only
  ## then (Nikolay, 2026-10-17): a preview goes away by itself.
  not autoHideState.isNil and not panel.isNil and (
    (autoHideState.dockedVisible and autoHideState.dockedPanel == panel) or
    (autoHideState.overlayVisible and autoHideState.pinnedOpen and
     autoHideState.activeOverlay == panel))

proc contentIcon*(content: Content): cstring =
  ## Return a Unicode icon character for a Content type, used in the
  ## status bar icon zone when strips are in collapsed mode.
  ##
  ## The characters are written out, NOT as `\x` escapes: `cstring"..."`
  ## is a generalized RAW string literal (`ident"..."` means `ident(r"...")`),
  ## so an escape here is never decoded — it reached the status bar as the
  ## literal text `\xF0\x9F\x93\x81`.
  case content
  of Content.Filesystem:
    cstring"📁" # file folder
  of Content.Calltrace:
    cstring"🔍" # magnifying glass
  of Content.EventLog:
    cstring"📋" # clipboard
  of Content.State:
    cstring"🔢" # input numbers
  of Content.Build:
    cstring"⚙" # gear
  of Content.BuildErrors:
    cstring"⚠" # warning sign
  of Content.SearchResults:
    cstring"🔎" # magnifying glass right
  of Content.TerminalOutput:
    cstring"🖥" # desktop computer
  of Content.Shell:
    cstring"💻" # laptop
  of Content.Notifications:
    cstring"🔔" # bell
  else:
    cstring"▣" # square with dot


proc sideAutoHideTabsModel*(edge: AutoHideEdge): tuple[
    panels: seq[AutoHidePanel];
    collapsed: bool] =
  ## Derive left/right side-strip state from explicit presentation preferences.
  let panels = if not autoHideState.isNil:
      autoHideState.panelsForEdge(edge)
    else:
      @[]
  (panels: panels, collapsed: isEdgeCollapsed(edge))

when defined(js):
  proc requestAutoHideSideStripRender*(containerId: cstring, edge: AutoHideEdge) =
    ## Refresh one left/right auto-hide strip through IsoNim direct DOM.
    let container = dom_api.getElementById(dom_api.document, containerId)
    if dom_api.isNodeNil(dom_api.Node(container)):
      return

    let model = sideAutoHideTabsModel(edge)
    var records: seq[AutoHideSideStripRecord] = @[]
    for panel in model.panels:
      # Tab is active when the panel is docked OR shown in the overlay.
      let isActive = not autoHideState.isNil and (
        (not autoHideState.dockedPanel.isNil and autoHideState.dockedPanel == panel) or
        (not autoHideState.activeOverlay.isNil and autoHideState.activeOverlay == panel))
      records.add(AutoHideSideStripRecord(title: $panel.title, key: panelKey(panel),
        active: isActive, pinned: isPanelPinnedOpen(panel)))

    let panels = model.panels
    let callbacks = AutoHideSideStripCallbacks(
      # No mode button on the strip: the sidebar toggle is in the status bar
      # in both modes (`requestCollapsedIconZoneRender`).
      # On a minimal edge the tabs are only up while a panel is open, so a tab
      # click opens (pins) that panel in the overlay rather than docking it:
      # docking would put the strip back to its line and leave a panel with
      # no tab.  An expanded edge docks, as before.
      onSelect: proc(index: int) =
        if index >= 0 and index < panels.len:
          if isEdgeMinimal(edge):
            showOverlay(panels[index])
          else:
            showDockedPanel(panels[index]),
      onClose: proc(index: int) =
        if index >= 0 and index < panels.len:
          closePanelFromStrip(panels[index]),
      onUnpin: proc(index: int) =
        if layoutToUnpinInto() and index >= 0 and index < panels.len:
          hideOverlay()
          hideDockedPanel()
          unpinPanel(autoHideLayout, panels[index]),
      # The × on the active tab: hide the panel, docked or in the overlay, and
      # keep the tab pinned — as the × in the status bar's tab-list menu does
      # (Nikolay, 2026-10-16).  Not `closePanelFromStrip`, which discards it.
      onHide: proc(index: int) =
        if index >= 0 and index < panels.len:
          let panel = panels[index]
          if autoHideState.dockedVisible and autoHideState.dockedPanel == panel:
            hideDockedPanel()
          if autoHideState.overlayVisible and autoHideState.activeOverlay == panel:
            hideOverlay(),
      # Clicking the collapsed line opens the edge's last panel (or its first)
      # in the overlay, which on a collapsed edge carries the edge's tabs down
      # its side (`requestOverlaySideEdgeTabsRender`) — so the click reveals
      # the sidebar's tabs and you pick the panel.  It used to dock the panel
      # inline: with the strip collapsed that panel had no tab and no title,
      # so an empty one (Scratchpad) read as nothing having opened (Nikolay,
      # 2026-10-15).  `showOverlay` is the click path: pinned open, and a
      # second click on the line closes it again.
      onCollapsedSelect: proc() =
        if panels.len > 0:
          let target = if not autoHideState.isNil and
                          autoHideState.lastPanelByEdge[edge] in panels:
              autoHideState.lastPanelByEdge[edge]
            else:
              panels[0]
          # This click closes it (pinned and showing → `showOverlay` toggles
          # it off): keep the hover from reopening it until the pointer leaves.
          let closing = not autoHideState.isNil and autoHideState.overlayVisible and
                        autoHideState.pinnedOpen and autoHideState.activeOverlay == target
          if closing:
            suppressLineHoverUntilLeave = true
          showOverlay(target),
      # Hovering the line opens the same overlay as a preview, after the same
      # delay as a tab (Nikolay, 2026-10-15): the edge's tabs appear on hover,
      # and the preview closes again when the pointer leaves the line and the
      # overlay (`.collapsed-strip-line` is in the hover zone,
      # auto_hide_overlay.nim).  A click while it is up pins it open.
      onCollapsedHoverEnter: proc() =
        # Only the line's own pause applies here.  `suppressHoverAfterClose`
        # belongs to a strip tab and is cleared when the pointer leaves that
        # tab — but a revealed strip's tabs are gone once it collapses back to
        # the line, so that leave never comes and the line would stay dead.
        if panels.len > 0 and not suppressLineHoverUntilLeave and
            not clickModeActive(edge):
          let target = if not autoHideState.isNil and
                          autoHideState.lastPanelByEdge[edge] in panels:
              autoHideState.lastPanelByEdge[edge]
            else:
              panels[0]
          cancelHoverPreview()
          hoverPreviewTimerId = windowSetTimeout(proc() =
            hoverPreviewTimerId = -1
            showOverlayPreview(target)
          , HOVER_PREVIEW_DELAY_MS),
      onHoverEnter: proc(index: int) =
        if index >= 0 and index < panels.len:
          # Its panel is already on screen, docked, so there is nothing to
          # preview here — and any preview still up belongs to another tab.
          # Returning alone left that one hanging open while the pointer sat
          # on the docked tab.
          if autoHideState.dockedVisible and autoHideState.dockedPanel == panels[index]:
            cancelHoverPreview()
            if autoHideState.overlayVisible and not autoHideState.pinnedOpen:
              hideOverlay()
            return
          # Suppress re-open if the panel was just explicitly closed; wait for
          # the mouse to leave and re-enter before allowing the hover preview.
          if suppressHoverAfterClose or clickModeActive(edge):
            return
          cancelHoverPreview()
          let capturedPanel = panels[index]
          hoverPreviewTimerId = windowSetTimeout(proc() =
            hoverPreviewTimerId = -1
            showOverlayPreview(capturedPanel)
          , HOVER_PREVIEW_DELAY_MS),
      onHoverLeave: proc(index: int) =
        suppressHoverAfterClose = false
        cancelHoverPreview(),
      onContextMenu: proc(index: int; x: int; y: int) =
        if index >= 0 and index < panels.len:
          let capturedPanel = panels[index]
          var items: seq[ContextMenuItem]
          if edge != AutoHideEdge.Left:
            items.add(ContextMenuItem(
              name: cstring"Pin to Left", hint: cstring"",
              handler: proc(ev: kdom.Event) =
                repinPanelToEdge(capturedPanel, AutoHideEdge.Left)))
          if edge != AutoHideEdge.Bottom:
            items.add(ContextMenuItem(
              name: cstring"Pin to Bottom", hint: cstring"",
              handler: proc(ev: kdom.Event) =
                repinPanelToEdge(capturedPanel, AutoHideEdge.Bottom)))
          if edge != AutoHideEdge.Right:
            items.add(ContextMenuItem(
              name: cstring"Pin to Right", hint: cstring"",
              handler: proc(ev: kdom.Event) =
                repinPanelToEdge(capturedPanel, AutoHideEdge.Right)))
          items.add(ContextMenuItem(
            name: cstring"Unpin", hint: cstring"",
            handler: proc(ev: kdom.Event) =
              if layoutToUnpinInto():
                hideOverlay()
                hideDockedPanel()
                unpinPanel(autoHideLayout, capturedPanel)))
          items.add(ContextMenuItem(
            name: cstring"Close", hint: cstring"",
            handler: proc(ev: kdom.Event) =
              closePanelFromStrip(capturedPanel)))
          showContextMenu(items, x, y))
    let r = WebRenderer()
    # The strip's footprint in the layout row: none, the thin line (also what
    # a revealed strip keeps), or a full expanded strip.  When it changes, the
    # layout's room changes with it — and GoldenLayout sizes itself from
    # JavaScript, so it has to be told; otherwise it keeps the old width and
    # runs under the line until the next window resize.  Not on a reveal: that
    # floats over the layout and leaves the footprint as it was.
    proc footprint(cls: cstring): int =
      let c = if cls.isNil: "" else: $cls
      if strutils.contains(c, "collapsed-mode") or strutils.contains(c, "revealed"): 1
      elif strutils.contains(c, "has-tabs"): 2
      else: 0
    let before = footprint(dom_api.getAttribute(container, cstring"class"))
    renderAutoHideSideStripInto(
      r, container, records, model.collapsed, callbacks,
      revealed = isEdgeRevealed(edge), revealClosing = isEdgeRevealClosing(edge))
    setStripMenu(container, callbacks.onContextMenu)
    if footprint(dom_api.getAttribute(container, cstring"class")) != before:
      deferredUpdateGLSize()
else:
  proc requestAutoHideSideStripRender*(containerId: cstring, edge: AutoHideEdge) =
    discard

proc bottomStripModel*(): seq[AutoHidePanel] =
  ## Derive bottom-pinned panels for the status-bar bottom strip.
  if autoHideState.isNil:
    return @[]
  autoHideState.panelsForEdge(AutoHideEdge.Bottom)

when defined(js):
  proc requestAutoHideBottomStripRender*(containerId: cstring) =
    ## Refresh the bottom auto-hide strip through IsoNim direct DOM.
    let container = dom_api.getElementById(dom_api.document, containerId)
    if dom_api.isNodeNil(dom_api.Node(container)):
      return

    let panels = bottomStripModel()
    var records: seq[AutoHideBottomStripRecord] = @[]
    for panel in panels:
      let isActive = not autoHideState.isNil and (
        (not autoHideState.dockedPanel.isNil and autoHideState.dockedPanel == panel) or
        (not autoHideState.activeOverlay.isNil and autoHideState.activeOverlay == panel))
      records.add(AutoHideBottomStripRecord(title: $panel.title, key: panelKey(panel),
        active: isActive, pinned: isPanelPinnedOpen(panel)))

    let callbacks = AutoHideBottomStripCallbacks(
      onSelect: proc(index: int) =
        if index >= 0 and index < panels.len:
          showDockedPanel(panels[index]),
      onClose: proc(index: int) =
        if index >= 0 and index < panels.len:
          closePanelFromStrip(panels[index]),
      onUnpin: proc(index: int) =
        if layoutToUnpinInto() and index >= 0 and index < panels.len:
          hideOverlay()
          hideDockedPanel()
          unpinPanel(autoHideLayout, panels[index]),
      # The × on the active tab, as on the side strips: hide the panel and
      # keep the tab pinned (Nikolay, 2026-10-17).
      onHide: proc(index: int) =
        if index >= 0 and index < panels.len:
          let panel = panels[index]
          if autoHideState.dockedVisible and autoHideState.dockedPanel == panel:
            hideDockedPanel()
          if autoHideState.overlayVisible and autoHideState.activeOverlay == panel:
            hideOverlay(),
      onHoverEnter: proc(index: int) =
        if index >= 0 and index < panels.len:
          # Its panel is already on screen, docked, so there is nothing to
          # preview here — and any preview still up belongs to another tab.
          # Returning alone left that one hanging open while the pointer sat
          # on the docked tab.
          if autoHideState.dockedVisible and autoHideState.dockedPanel == panels[index]:
            cancelHoverPreview()
            if autoHideState.overlayVisible and not autoHideState.pinnedOpen:
              hideOverlay()
            return
          if suppressHoverAfterClose or clickModeActive(Bottom):
            return
          cancelHoverPreview()
          let capturedPanel = panels[index]
          hoverPreviewTimerId = windowSetTimeout(proc() =
            hoverPreviewTimerId = -1
            showOverlayPreview(capturedPanel)
          , HOVER_PREVIEW_DELAY_MS),
      onHoverLeave: proc(index: int) =
        suppressHoverAfterClose = false
        cancelHoverPreview(),
      onContextMenu: proc(index: int; x: int; y: int) =
        if index >= 0 and index < panels.len:
          let capturedPanel = panels[index]
          showContextMenu(@[
            ContextMenuItem(
              name: cstring"Pin to Left", hint: cstring"",
              handler: proc(ev: kdom.Event) =
                repinPanelToEdge(capturedPanel, AutoHideEdge.Left)),
            ContextMenuItem(
              name: cstring"Pin to Right", hint: cstring"",
              handler: proc(ev: kdom.Event) =
                repinPanelToEdge(capturedPanel, AutoHideEdge.Right)),
            ContextMenuItem(
              name: cstring"Unpin", hint: cstring"",
              handler: proc(ev: kdom.Event) =
                if layoutToUnpinInto():
                  hideOverlay()
                  hideDockedPanel()
                  unpinPanel(autoHideLayout, capturedPanel)),
            ContextMenuItem(
              name: cstring"Close", hint: cstring"",
              handler: proc(ev: kdom.Event) =
                closePanelFromStrip(capturedPanel))
          ], x, y))
    let r = WebRenderer()
    renderAutoHideBottomStripInto(r, container, records, callbacks)
    setStripMenu(container, callbacks.onContextMenu)
else:
  proc requestAutoHideBottomStripRender*(containerId: cstring) =
    discard

## Keep old name as an alias so any lingering call sites don't break.
proc requestBottomAutoHideTabsRender*(containerId: cstring) =
  requestAutoHideBottomStripRender(containerId)

proc collapsedIconZoneModel*(edge: AutoHideEdge = Left): seq[AutoHidePanel] =
  ## Derive side-pinned panels that should appear in the collapsed status-bar
  ## icon zone. Bottom panels keep their separate text tabs.
  if autoHideState.isNil:
    return @[]

  if edge == Bottom or not isEdgeMinimal(edge):
    return @[]
  autoHideState.panelsForEdge(edge)

## The status bar's tab-list dropdown (Figma `icons-lg=tab_list_sm`, beside
## each sidebar toggle): which edge's menu is open, if any.  One at a time.
var tabListOpenEdge: array[AutoHideEdge, bool]

when defined(js):
  proc requestCollapsedIconZoneRender*(containerId: cstring, edge: AutoHideEdge = Left)

  proc refreshTabListZones() =
    requestCollapsedIconZoneRender(cstring"auto-hide-collapsed-icon-zone", Left)
    requestCollapsedIconZoneRender(cstring"auto-hide-collapsed-icon-zone-right", Right)

  proc closeTabLists*() =
    ## Close whichever tab-list menu is open (outside click, Escape, a pick).
    if tabListOpenEdge[Left] or tabListOpenEdge[Right]:
      tabListOpenEdge[Left] = false
      tabListOpenEdge[Right] = false
      refreshTabListZones()

  proc clearTabListMenus(edge: AutoHideEdge) {.importjs: """
    (function(left) {
      document.querySelectorAll('body > .auto-hide-tablist-menu' +
        (left ? '.align-left' : '.align-right')).forEach(m => m.remove());
    })(# == 0)""".}
    ## Drop this edge's lifted menu before the zone is drawn again.

  proc liftTabListMenu(zone: js; left: bool) {.importjs: """
    (function(zone, left) {
      const menu = zone.querySelector('.auto-hide-tablist-menu');
      if (!menu) return;
      const z = zone.getBoundingClientRect();
      document.body.appendChild(menu);
      menu.style.bottom = (window.innerHeight - z.top + 6) + 'px';
      if (left) menu.style.left = (z.left + 6) + 'px';
      else menu.style.right = (window.innerWidth - z.right + 6) + 'px';
    })(#, #)""".}
    ## ON TOP OF EVERY PANEL (Nikolay, 2026-10-16): the menu is moved out of
    ## the status bar to the top of the page and placed with fixed
    ## coordinates — 6px (DROPDOWN_TRIGGER_GAP) above the zone, inset 6px from
    ## its outer edge.  Inside the bar it was trapped in the layout's own
    ## layering, and a panel docked at the bottom covered it.  Its rows keep
    ## their handlers; the dismissal test finds it by class wherever it is.

  var tabListDismissInstalled = false

  proc installTabListDismiss() =
    ## Once: a press outside an open menu (and its button) or Escape closes it,
    ## as every dropdown in the app does.
    if tabListDismissInstalled: return
    tabListDismissInstalled = true
    # Escape-first (D-21): keyboard_focus.nim's DROPDOWNS closes this menu
    # through the same proc, before a pane's own Escape can take the key.
    proc publishClose(f: proc()) {.importjs: "globalThis.__ctCloseTabLists = #".}
    publishClose(closeTabLists)
    proc inTabList(ev: kdom.Event): bool {.importjs: """
      (function(e) { const t = e && e.target;
        return !!(t && t.closest &&
          t.closest('.auto-hide-tablist-menu, .auto-hide-tablist-button')); })(#)""".}
    kdom.document.addEventListener(cstring"mousedown", proc(ev: kdom.Event) =  # ir1-gate: outside press (closes the tab lists)
      if not inTabList(ev): closeTabLists(), true)
    registerDismissal(proc(): bool =
      closeTabLists()
      false)

  proc requestCollapsedIconZoneRender*(containerId: cstring, edge: AutoHideEdge = Left) =
    ## Refresh the collapsed status-bar icon zone through IsoNim direct DOM.
    let container = dom_api.getElementById(dom_api.document, containerId)
    if dom_api.isNodeNil(dom_api.Node(container)):
      return

    let panels = collapsedIconZoneModel(edge)
    var records: seq[AutoHideCollapsedIconRecord] = @[]
    for panel in panels:
      records.add(AutoHideCollapsedIconRecord(
        icon: $contentIcon(panel.content),
        title: $panel.title))

    # The sidebar toggle lives here in BOTH modes, at the zone's outer end
    # (first on the left, last on the right), so it never moves when the
    # sidebar switches between expanded and minimal or gains icons (Nikolay,
    # 2026-10-15).  Shown only for an edge that has panels to toggle.
    let minimal = isEdgeMinimal(edge)
    let side = if edge == Left: "left" else: "right"
    let hasPanels = edge != Bottom and not autoHideState.isNil and
                    autoHideState.panelsForEdge(edge).len > 0
    var onToggle: proc() = nil
    if hasPanels:
      onToggle = proc() = setEdgeMinimal(edge, not minimal)
    var callbacks = AutoHideCollapsedIconCallbacks(
      restoreFirst: edge == Left,
      sidebarOpen: not minimal,
      restoreLabel: (if minimal: "Use normal " else: "Use minimal ") & side & " sidebar",
      onRestore: onToggle,
      onSelect: proc(index: int) =
        if index >= 0 and index < panels.len:
          showOverlay(panels[index]))
    # The tab-list dropdown: this sidebar's pinned tabs, in strip order.  A pick
    # opens the panel exactly as its strip tab would — in the overlay on a
    # minimal edge, docked on a normal one (`onSelect` of the side strip).
    # Only while the sidebar is collapsed (minimal): expanded, its tabs are
    # on the strip already, so the button goes (Nikolay, 2026-10-16).  A menu
    # left open when the sidebar expands goes with it.
    if not minimal:
      tabListOpenEdge[edge] = false
    if hasPanels and minimal:
      installTabListDismiss()
      let pinned = autoHideState.panelsForEdge(edge)
      var titles: seq[string] = @[]
      var active = -1
      for i, panel in pinned:
        titles.add($panel.title)
        if (autoHideState.dockedVisible and autoHideState.dockedPanel == panel) or
           (autoHideState.overlayVisible and autoHideState.activeOverlay == panel):
          active = i
      callbacks.tabListLabel = "Pinned " & side & " sidebar tabs"
      callbacks.tabListOpen = tabListOpenEdge[edge]
      callbacks.tabListItems = titles
      callbacks.tabListActive = active
      callbacks.onTabList = proc() =
        let opening = not tabListOpenEdge[edge]
        tabListOpenEdge[Left] = false
        tabListOpenEdge[Right] = false
        tabListOpenEdge[edge] = opening
        refreshTabListZones()
      # The × on the selected row: close the panel that is showing — hide it,
      # docked or in the overlay — leaving the tab pinned (Nikolay,
      # 2026-10-16).  Not `closePanelFromStrip`, which discards the tab.
      callbacks.onTabListClose = proc() =
        closeTabLists()
        if active >= 0 and active < pinned.len:
          let panel = pinned[active]
          if autoHideState.dockedVisible and autoHideState.dockedPanel == panel:
            hideDockedPanel()
          if autoHideState.overlayVisible and autoHideState.activeOverlay == panel:
            hideOverlay()
          refreshTabListZones()
      callbacks.onTabListSelect = proc(index: int) =
        closeTabLists()
        if index >= 0 and index < pinned.len:
          if isEdgeMinimal(edge): showOverlay(pinned[index])
          else: showDockedPanel(pinned[index])
    let r = WebRenderer()
    clearTabListMenus(edge)
    renderAutoHideCollapsedIconsInto(r, container, records, callbacks)
    liftTabListMenu(cast[js](container), edge == Left)
else:
  proc requestCollapsedIconZoneRender*(containerId: cstring, edge: AutoHideEdge = Left) =
    discard

proc overlaySideTabsModel*(): tuple[
    visible: bool;
    edgeClass: string;
    panels: seq[AutoHidePanel]] =
  ## Derive the render model for collapsed overlay side tabs from the live
  ## auto-hide state. Kept separate so the direct IsoNim renderer and tests can
  ## exercise the same visibility / edge-class rules.
  if autoHideState.isNil or
     autoHideState.activeOverlay.isNil:
    return (visible: false, edgeClass: "", panels: @[])

  let activeEdge = autoHideState.activeOverlay.edge
  if not isEdgeCollapsed(activeEdge):
    return (visible: false, edgeClass: "", panels: @[])

  let edgeClass = case activeEdge
    of Left:  " side-tabs-left"
    of Right: " side-tabs-right"
    of Bottom: ""

  (visible: true,
   edgeClass: edgeClass,
   panels: autoHideState.panelsForEdge(activeEdge))

when defined(js):
  proc requestOverlaySideEdgeTabsRender*(containerId: cstring) =
    ## Refresh the collapsed overlay side tabs through IsoNim direct DOM.
    ## This owns the overlay tab refresh that layout.nim requests when the
    ## active collapsed edge changes.
    let container = dom_api.getElementById(dom_api.document, containerId)
    if dom_api.isNodeNil(dom_api.Node(container)):
      return

    let model = overlaySideTabsModel()
    var records: seq[AutoHideOverlayTabRecord] = @[]
    for panel in model.panels:
      records.add(AutoHideOverlayTabRecord(
        title: $panel.title,
        active: panel == autoHideState.activeOverlay))

    let panels = model.panels
    let callbacks = AutoHideOverlayTabsCallbacks(
      onSelect: proc(index: int) =
        if index >= 0 and index < panels.len:
          showOverlay(panels[index]))
    let r = WebRenderer()
    renderAutoHideOverlayTabsInto(
      r, container, records, model.visible, model.edgeClass, callbacks)
else:
  proc requestOverlaySideEdgeTabsRender*(containerId: cstring) =
    discard

# ---------------------------------------------------------------------------
# Serialisation for layout save/load
# ---------------------------------------------------------------------------

proc serializeAutoHideState*(): JsObject =
  ## Serialise the auto-hide state to a JSON-compatible object, persisted by
  ## the index process to ``~/.config/codetracer/auto_hide_state.json``.
  ##
  ## Only the fields that can survive a process restart are written.
  ## ``domTab``, ``liveElement`` and ``containerElement`` are live DOM nodes —
  ## ``JSON.stringify`` cannot round-trip them and a DOM tree is cyclic, so
  ## including them would either lose them silently or throw.  A panel is
  ## rebuilt from its persisted GoldenLayout component ``config`` instead
  ## (``restoreAutoHideState`` leaves ``liveElement`` nil for exactly that
  ## reason).
  ##
  ## ``overlayWidth`` / ``overlayHeight`` carry the size the user dragged the
  ## overlay to; without them a restored panel silently reverts to the CSS
  ## default on every launch.
  ##
  ## A panel with ``isUnpinning`` set is mid-animation on its way *back* into
  ## the layout — persisting it would resurrect a panel the user just
  ## un-pinned.
  ##
  ## A ``standalone`` panel (BUILD, PROBLEMS, SEARCH RESULTS, REQUESTS) IS
  ## written, with the config `standaloneComponentConfig` built for it: §6.3
  ## of `Planned-Features/Auto-Hide-Panes.md` persists every auto-hidden
  ## panel's edge and order, and these four used to be skipped, so a pane
  ## re-pinned to Left came back on Bottom after a restart (#807).  The next
  ## launch's registration adopts the restored entry
  ## (`addStandaloneAutoHidePanel`) instead of being suppressed by it.
  if autoHideState.isNil:
    return js{"panels": newJsArray(), "leftMinimal": false, "rightMinimal": false}

  var panelArray = newJsArray()
  # Index rather than `for panel in ...`: the loop variable of a `for x in seq`
  # binds as `lent AutoHidePanel`, and the `js{...}` constructor below captures
  # its fields into a closure, which Nim rejects ("'panel' is of type
  # <lent AutoHidePanel> which cannot be captured").
  for panelIndex in 0 ..< autoHideState.panels.len:
    let panel = autoHideState.panels[panelIndex]
    if panel.isUnpinning:
      continue
    let edge = panel.edge
    let title = panel.title
    let content = panel.content
    let componentId = panel.componentId
    let config = panel.config
    let obj = js{
      "edge": cint(ord(edge)),
      "title": title,
      "content": cint(ord(content)),
      "componentId": componentId,
      "overlayWidth": panel.overlayWidth,
      "overlayHeight": panel.overlayHeight,
      "config": config
    }
    panelArray.push(obj)

  # Nim's JS backend can store bools in Uint8Arrays as 0/1. Persist JSON
  # booleans so strict validation on restore also accepts those internal values.
  proc jsonBoolean(value: bool): bool {.importjs: "Boolean(#)".}
  return js{"panels": panelArray,
    "leftMinimal": jsonBoolean(autoHideState.leftMinimal),
    "rightMinimal": jsonBoolean(autoHideState.rightMinimal)}

proc restoreAutoHideState*(saved: JsObject) =
  ## Restore auto-hide panels from a previously serialised state.
  ## Call after layout init but before rendering strips.
  if saved.isNil or saved.isUndefined:
    return

  initAutoHideState()
  # Only literal booleans are valid; malformed fields fall back independently.
  proc savedMode(value: JsObject): bool {.importjs: "(# === true)".}
  autoHideState.leftMinimal = savedMode(saved["leftMinimal"])
  autoHideState.rightMinimal = savedMode(saved["rightMinimal"])

  let panelArray = saved["panels"]
  if panelArray.isNil or panelArray.isUndefined:
    return

  let panelLen = cast[int](panelArray.length)
  for i in 0 ..< panelLen:
    let obj = panelArray[i]
    if obj.isNil or obj.isUndefined:
      continue
    # A panel whose component config did not survive cannot be re-attached,
    # and a half-restored entry would shadow the standalone panel that would
    # otherwise be created for the same content.  Skip it instead.
    if obj["config"].isNil or obj["config"].isUndefined:
      cwarn "auto_hide: skipping restored panel with no component config"
      continue
    # `edgeCssClass` and friends `case` over AutoHideEdge without an `else`,
    # so an out-of-range ordinal from a hand-edited or downgraded state file
    # would produce a panel that crashes the strip renderer.
    let edgeOrdinal = obj["edge"].to(int)
    if edgeOrdinal < ord(AutoHideEdge.low) or edgeOrdinal > ord(AutoHideEdge.high):
      cwarn "auto_hide: skipping restored panel with an unknown edge"
      continue
    let overlayWidth = obj["overlayWidth"]
    let overlayHeight = obj["overlayHeight"]
    let panel = AutoHidePanel(
      edge: AutoHideEdge(edgeOrdinal),
      title: obj["title"].to(cstring),
      content: Content(obj["content"].to(int)),
      componentId: obj["componentId"].to(int),
      config: obj["config"],
      overlayWidth:
        if overlayWidth.isNil or overlayWidth.isUndefined: 0
        else: overlayWidth.to(int),
      overlayHeight:
        if overlayHeight.isNil or overlayHeight.isUndefined: 0
        else: overlayHeight.to(int),
      domTab: nil,
      # No live element for a restored panel: a DOM node cannot be persisted.
      # It is built from `config` on first reveal, by
      # `ensurePanelLiveElement` -> `instantiatePanelElement`, and filled by
      # `ui/layout.nim`'s `onPanelShown`.  Until #691 that fallback was
      # described here and implemented nowhere, and the pane came back empty.
      liveElement: nil,
      containerElement: nil,
      isUnpinning: false
    )
    autoHideState.panels.add(panel)

  cdebug fmt"auto_hide: restored {autoHideState.panels.len} pinned panels"

# ---------------------------------------------------------------------------
# One set of strips per session tab
# ---------------------------------------------------------------------------

var autoHideRenderStrips*: proc() = nil
  ## Redraw every strip from `autoHideState`, without persisting it.  Set by
  ## `ui/layout.nim`'s `initLayout`, which owns the strip hosts.

var parkedSessionStrips: seq[tuple[sessionId: int, state: AutoHideState,
                                   layout: GoldenLayout]] = @[]
  ## The strips of every session tab that is not shown, by session id.

proc switchAutoHideSession*(fromSessionId, toSessionId: int) =
  ## Swap the strips over to another session tab.  Call as the tab changes,
  ## before the target's layout is first built.
  ##
  ## Each session tab has its own GoldenLayout, so its pinned panels are its
  ## own too.  With one set of strips for the whole window a panel pinned in
  ## one tab showed in the other, could be pinned again from that tab's
  ## layout (two tabs of one panel), and Unpin sent it into whichever tab was
  ## shown (Nikolay, 2026-11-03).  `autoHideState` and `autoHideLayout` are
  ## always the shown tab's; the rest wait here.
  ##
  ## A tab seen for the first time starts with the window's standalone panes
  ## only — BUILD, PROBLEMS, FIND IN FILES, REQUESTS.  Those four are built
  ## once per window (their element ids carry no tab), so a later tab's
  ## `initLayout` finds them already there and registers nothing; without
  ## them here its footer came up empty.
  if not autoHideState.isNil:
    hideOverlay(slideOut = false)
    hideDockedPanel()
  var target: tuple[state: AutoHideState, layout: GoldenLayout]
  for parked in parkedSessionStrips:
    if parked.sessionId == toSessionId:
      target = (state: parked.state, layout: parked.layout)
  if target.state.isNil and not autoHideState.isNil:
    target.state = AutoHideState(
      panels: autoHideState.panels.filterIt(it.standalone),
      leftMinimal: autoHideState.leftMinimal,
      rightMinimal: autoHideState.rightMinimal)
  parkedSessionStrips = parkedSessionStrips.filterIt(
    it.sessionId != fromSessionId and it.sessionId != toSessionId) &
    @[(sessionId: fromSessionId, state: autoHideState, layout: autoHideLayout)]
  autoHideState = target.state
  autoHideLayout = target.layout
  if not autoHideRenderStrips.isNil:
    autoHideRenderStrips()
  deferredUpdateGLSize()

proc forgetAutoHideSession*(sessionId: int) =
  ## Drop a closed session tab's strips.
  parkedSessionStrips = parkedSessionStrips.filterIt(it.sessionId != sessionId)

# ---------------------------------------------------------------------------
# Keyboard / backdrop dismissal
# ---------------------------------------------------------------------------

proc pointerRestsOnStripTab(): bool {.importjs:
  "(document.querySelector('.auto-hide-strip-tab:hover, .collapsed-strip-line:hover') !== null)".}
  ## Whether the pointer is on a strip tab or a collapsed strip line now — the
  ## elements whose `mouseenter` opens a hover preview.

proc setupOverlayDismissal*() =
  ## Set up global event handlers for dismissing the auto-hide overlay:
  ## - Escape key
  ## - Click on the backdrop element
  ## - Mouse-leave from the overlay (with a short delay)
  ##
  ## Call once after DOM is ready.

  # Escape key handler.
  #
  # Escape dismisses the overlay wherever the pointer is (Auto-Hide-Panes.md
  # §3.3), and that includes the strip tab whose hover opened it. Closing the
  # overlay re-renders the strip, so the tab under a resting pointer is a NEW
  # element, and Chromium answers the next layout with `mouseenter` on it —
  # which started a fresh hover preview, and the overlay was back 300 ms
  # later. So when the pointer rests on a tab (or a collapsed line), hovering
  # it opens nothing again until the pointer has left it, as after a docked
  # panel is closed from its tab.
  registerDismissal(proc(): bool =
    if not autoHideState.isNil and autoHideState.overlayVisible:
      if pointerRestsOnStripTab():
        suppressHoverAfterClose = true
        suppressLineHoverUntilLeave = true
      hideOverlay()
      return true
    false)

  # Backdrop click handler.
  let backdrop = document.getElementById(cstring"auto-hide-backdrop")
  if not backdrop.isNil:
    backdrop.addEventListener(cstring"click", proc(ev: Event) =
      hideOverlay())

    # AND A RIGHT-CLICK DISMISSES IT TOO, because otherwise it is a gesture
    # that does nothing at all.
    #
    # This element is transparent, `position: fixed`, `top/left/right/bottom:
    # 0` and z-index 98, so while an overlay is open it covers the ENTIRE
    # viewport and takes every pointer event aimed at the workspace. That is
    # deliberate — it is how click-to-dismiss works — but it was wired for
    # `click` ALONE, and the asymmetry is the defect: a left-click dismissed
    # the overlay and got the user moving again, while a right-click was
    # swallowed here and did nothing whatsoever. It did not open a menu,
    # because the pane underneath never saw the event, and it did not dismiss
    # the thing that was blocking it, so repeating the gesture repeated the
    # nothing.
    #
    # TWO USER REPORTS have now been traced to this element. It answered
    # `elementFromPoint` for the first file-tree click after entering Debug
    # mode, and it answered it again for the right-click behind "in Debug mode
    # there is no context menu at all" — where it was measured at 1440x900
    # over an editor that was 474x802 and `isConnected`, with CodeTracer's
    # `onContextMenu` never firing and `defaultPrevented` false, so the user
    # got the BROWSER's menu. Those read as two unrelated defects and are one
    # dead pointer trap.
    #
    # DISMISS RATHER THAN PASS THROUGH, and the choice is deliberate. The
    # event has already been routed to this element, so "let it through" would
    # mean re-dispatching a synthetic `contextmenu` at the same coordinates to
    # whatever `elementFromPoint` answers once the backdrop is gone — a
    # second, untrusted event, delivered to a target picked after a layout
    # change, on a path no other gesture in this product takes. Dismissing
    # costs the user one gesture and makes the second one land on a normal
    # workspace with normal handlers; that trade is the one the overlay's own
    # left-click dismiss already makes.
    #
    # `preventDefault` IS REQUIRED, not incidental. Without it the native menu
    # is drawn over a workspace that is in the middle of dismissing an
    # overlay, which is precisely the "I see both the browser menu and the
    # CodeTracer menu" report this product already fixed once
    # (`ui/editor.nim`'s `onContextMenu`). A dismiss shows no menu; the next
    # right-click shows ours.
    backdrop.addEventListener(cstring"contextmenu", proc(ev: Event) =
      ev.preventDefault()
      hideOverlay())
