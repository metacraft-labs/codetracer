import
  asyncjs, strformat, strutils, sequtils, jsffi, algorithm, options,
  state, editor, debug_toolbar, menu, status, command, search_results, shell, session_tabs, build, errors, step_list,
  welcome_screen,
  # Panes the component factory below creates; their views are mounted by
  # the panel host (`ui/panel_host`).
  trace, event_log, terminal_output,
  repl, request_panel, trace_log, scratchpad, filesystem,
  test_results, constraints, ci_panel, ci_log_tabs,
  frame_viewer, pixel_history, cell_history, shader_debug, video_player,
  vcs, unified_diff, verification,
  agent_activity, agent_workspace,
  session_switch, auto_hide, auto_hide_overlay,
  caption_bar_progress,
  ../[ types, renderer, config, utils ],
  ../index/layout_config_repair,
  # The per-mode layout register and its stores. `stateChanged` writes the
  # live arrangement into the current mode's cell; `loadLayoutSafely` degrades
  # to the current mode's DEFAULT rather than to the raw bundled tree.
  mode_layouts,
  ../lib/[ logging, misc_lib, jslib ]

# `panel_transfer` moves a pane between APPLICATION WINDOWS over Electron IPC,
# and its own guard declares it absent from a web build because `capMultiWindow`
# is absent — not because its call sites await migration. A tab has no second
# window to send a pane to.
#
# So this import is conditional rather than the module being ported, which is
# what its guard asks for. Every use of it here is guarded to match, so the
# web build simply never installs a handler for an event no web build can
# raise.
when not defined(ctWeb):
  import panel_transfer

import kdom except Location
# The panel host (Shared-DOM-Front-Ends D4): the factory below mounts the
# converted panes into the container it creates, and disposes them with it.
import ./panel_host
import ./editor_tab_title
import ./low_level_code_host
import ../viewmodel/input/dom_pointer
from ./session_viewmodels import tabScopedKey
from ./pane_host_lookup import findPaneHost
from isonim/web/dom_api import nil
from ct_docking_layout/layout_model import DockedPane
from ../headless_app/codetracer_panes import sharedDefaultDocked, pane
from ../headless_app/desktop_panes import PaneContent, paneOfContent
# Extensibility-Model.md §6.1, §11: an installed plugin's contributed pane.
from ./plugin_panes import mountPluginPane
from ./layout_renderer_flag import layoutRendererNative
from ./layout_bench_pane import isLayoutBenchPane, mountLayoutBenchPane
import ./native_dock
from ./tab_fit import keepEveryTab
from ./panel_menu import requestPanelTicks
from dom import Element, getAttribute, Node, preventDefault, document,
                getElementById, querySelectorAll, querySelector

template dispatchLayoutUpdated() =
  {.emit: """
    window.dispatchEvent(new CustomEvent('ct:layoutUpdated'));
  """.}

const RESULT_LIMIT = 20

var activeDraggedItem: GoldenContentItem

var document {.importc.}: js

proc enforceMinStackWidth*(layout: GoldenLayout) =
  ## Walk every stack in the layout tree and set each component item's
  ## minimum size to MIN_STACK_PX.
  ##
  ## GL uses the ACTIVE component's minSize as the stack's effective minimum,
  ## not the sum — so the minimum must be set on every component individually
  ## (not divided by n) to ensure the stack stays at least MIN_STACK_PX wide
  ## regardless of which tab is currently active.
  ## SizeUnitEnum.Pixel is the string "px" in GL 2.x.
  ##
  ## 50px is chosen deliberately: small enough that zooming in never causes
  ## the sum of minimums to exceed window.innerWidth and push panels
  ## off-screen (even at 4× zoom on a 1440p display, 6 panels × 50px = 300px
  ## << 360px available), while still large enough to prevent accidental
  ## drag-to-zero.
  {.emit: """
    const MIN_STACK_PX = 50;
    const MIN_STACK_PX_H = 30;
    function visit(item) {
      if (!item || !item.contentItems) return;
      if (item.isStack) {
        const n = item.contentItems.length;
        if (n > 0) {
          for (const ci of item.contentItems) {
            ci.minSize     = `layout`.isColumn ? MIN_STACK_PX_H : MIN_STACK_PX;
            ci.minSizeUnit = "px";
          }
        }
      } else {
        for (const ci of item.contentItems) visit(ci);
      }
    }
    if (`layout`.groundItem) visit(`layout`.groundItem);
  """.}

proc newGoldenLayout*(
  root: JsObject,
  bindComponentCallback: proc,
  unbindComponentCallback: proc
): GoldenLayout {.importjs: "new GoldenLayout(#, #, #)".}

proc convertTabTitle(content: cstring): cstring =
  ## Derive a human-readable uppercase tab title from a Content enum name.
  ## Special-case overrides are listed first; the generic fallback splits
  ## CamelCase into separate uppercase words (e.g. "EventLog" -> "EVENT LOG").
  if content == cstring"BuildErrors":
    return cstring"PROBLEMS"
  if content == cstring"VCS":
    return cstring"VCS"
  if content == cstring"Filesystem":
    return cstring"FILES"
  # TESTS, NOT "TEST RESULTS", and the shorter name is what the pane became
  # rather than a tidy-up. It now sits in the FILES stack beside FILES and VCS
  # (`paneHomesForMode`), where the tab strip is narrow and shared: two words
  # take a third of the strip from the two panes it is nested with, and a title
  # that has to be truncated is a title nobody reads. "TESTS" also says what the
  # pane IS — every test in the project, listed, whether or not a run has
  # happened — where "TEST RESULTS" describes only the state it is in after one.
  #
  # An override here rather than a rename of `Content.TestResults`: the enum
  # name is the wire identity, persisted inside every saved layout's
  # `componentState.content`, and this proc is exactly the seam that exists so a
  # caption can differ from it. `Filesystem` -> `FILES` above is the same move.
  if content == cstring"TestResults":
    return cstring"TESTS"
  if content == cstring"CI":
    return cstring"CI"
  if content == cstring"CiLog":
    return cstring"CI LOG"
  # VARIABLES, NOT "STATE" (Variable-State-Pane.md § Decisions, 2026-10-24:
  # the pane lists the variables and the watched expressions together, "the
  # Variables (formerly State panel)"). An override for the same reason as
  # `FILES` and `TESTS`: `Content.State` is the persisted wire identity.
  if content == cstring"State":
    return cstring"VARIABLES"

  var title: cstring = ""
  var label = content
  let pattern = regex("[A-Z][a-z0-9]*")
  var matches = label.matchAll(pattern)

  return (matches.mapIt(it[0].toUpperCase())).join(cstring" ")

proc clearSaveHistoryTimeout(editorService: EditorService) =
  if editorService.hasSaveHistoryTimeout:
    windowClearTimeout(editorService.saveHistoryTimeoutId)
    editorService.hasSaveHistoryTimeout = false
    editorService.saveHistoryTimeoutId = -1

proc addTabToHistory(editorService: EditorService, tab: EditorViewTabArgs) =
  cdebug "tabs: addTabToHistory " & $tab
  editorService.tabHistory = editorService.tabHistory.filterIt(
    it.name != tab.name
  )
  editorService.tabHistory.add(tab)
  editorService.historyIndex = editorService.tabHistory.len - 1
  cdebug "tabs: addTabToHistory: historyIndex -> " & $editorService.historyIndex


proc eventuallyUpdateTabHistory(editorService: EditorService, tab: EditorViewTabArgs) =
  editorService.clearSaveHistoryTimeout()
  editorService.saveHistoryTimeoutId = windowSetTimeout(
    proc = editorService.addTabToHistory(tab),
    editorService.switchTabHistoryLimit)
  editorService.hasSaveHistoryTimeout = true

type
  ContextMenuOption* = object
    label*: cstring
    action*: proc(container: GoldenContainer, state: GoldenItemState)

# ---------------------------------------------------------------------------
# M21: "Send to Window" context menu on GL tabs
# ---------------------------------------------------------------------------

proc addPanelTransferContextMenu(tab: GoldenTab, contentItem: GoldenContentItem) =
  ## Attach a right-click context menu to a GL tab element: pin
  ## (left/bottom/right), close and maximise, and on the desktop the
  ## Multi-Window-Tab-Management.md §"Panel Transfer" entries — "Send to:
  ## <window>" for each other window of this session, and "Send to New
  ## Window" (`panel_transfer.buildSendToWindowMenuItems`). `f214d703bc9`
  ## replaced the transfer menu with the pin menu and left the transfer
  ## entries without a caller; they are offered again beside the pin ones.
  let tabElement = tab.element
  if tabElement.isNil or tabElement.isUndefined:
    return

  # A right press on the tab is the pointer row `context-menu.open`, which
  # opens the menu the tab carries (`dom_pointer.setPressMenu`).
  setPressMenu(cast[JsObject](tabElement), proc(event: JsObject): bool =
    let x = event.clientX.to(int)
    let y = event.clientY.to(int)
    let capturedItem = contentItem
    let stack = cast[js](capturedItem.parent)
    let maxLabel =
      if cast[bool](stack.isMaximised): cstring"Minimise container"
      else: cstring"Maximise container"
    var items = @[
      ContextMenuItem(name: cstring"Pin to Left", hint: cstring"",
        handler: proc(ev: kdom.Event) =
          pinPanel(data.ui.layout, capturedItem, AutoHideEdge.Left)),
      ContextMenuItem(name: cstring"Pin to Bottom", hint: cstring"",
        handler: proc(ev: kdom.Event) =
          pinPanel(data.ui.layout, capturedItem, AutoHideEdge.Bottom)),
      ContextMenuItem(name: cstring"Pin to Right", hint: cstring"",
        handler: proc(ev: kdom.Event) =
          pinPanel(data.ui.layout, capturedItem, AutoHideEdge.Right)),
      ContextMenuItem(name: cstring"Close", hint: cstring"",
        handler: proc(ev: kdom.Event) =
          capturedItem.parent.removeChild(capturedItem)),
      ContextMenuItem(name: maxLabel, hint: cstring"",
        handler: proc(ev: kdom.Event) =
          let s = cast[js](capturedItem.parent)
          if cast[bool](s.isMaximised): s.minimise()
          else: s.maximise())
    ]
    when not defined(ctWeb):
      # The transfer entries follow the pin ones, for the pane's tab — the
      # tab on screen — and its replay. The other windows are the ones the
      # main process last reported (it says when one opens, closes or is
      # retitled: `panel_transfer.registerWindowListHandler`), so the menu
      # opens at once; it asks again too, for a list a missed message left
      # stale. "Send to New Window" needs no list.
      let session = data.activeSession
      let tabId = if session.isNil: 0 else: int(session.id)
      let replayId = if session.isNil: -1 else: session.replayId
      showContextMenu(items & buildSendToWindowMenuItems(capturedItem,
          tabId, replayId, knownOtherWindows), x, y)
      proc refreshWindows() {.async.} =
        knownOtherWindows = await requestWindowList()
      discard refreshWindows()
    else:
      showContextMenu(items, x, y)
    true)

let commonContextMenuOptions: seq[ContextMenuOption] = @[
  ContextMenuOption(
    label: "Duplicate Tab",
    action: proc(container: GoldenContainer, state: GoldenItemState) = cwarn "TODO create new tab of the same type")
]

let editorSpecificContextMenuOptions: seq[ContextMenuOption] = @[
  ContextMenuOption(
    label: "Copy full path",
    action: proc(container: GoldenContainer, state: GoldenItemState) = clipboardCopy(state.label))
]

proc createContextMenuFromOptions*(
  container: GoldenContainer,
  state: GoldenItemState,
  contextMenuOptions: seq[ContextMenuOption]
): ContextMenu =

  var
    options: JsAssoc[int, cstring] = JsAssoc[int, cstring]{}
    actions: JsAssoc[int, proc()] = JsAssoc[int, proc()]{}

  for i in 0 ..< contextMenuOptions.len:
    closureScope:
      let capturedOption = contextMenuOptions[i]
      options[i] = capturedOption.label
      actions[i] = proc() {.closure.} = capturedOption.action(container, state)

  return ContextMenu(
    options: options,
    actions: actions
  )

proc injectPinButton(tabElement: JsObject, onPin: proc()) =
  ## Insert a pin button to the left of the GL close button inside a tab element.
  ## Clicking it calls `onPin`, which sends the panel to the auto-hide sidebar.
  if tabElement.isNil or tabElement.isUndefined:
    return
  {.emit: """
    var _pinBtn = document.createElement('div');
    _pinBtn.className = 'lm_pin_tab';
    _pinBtn.title = 'Pin to the sidebar';
    var _closeEl = `tabElement`.querySelector('.lm_close_tab');
    if (_closeEl) {
      _closeEl.title = 'Close panel';
      `tabElement`.insertBefore(_pinBtn, _closeEl);
    } else {
      `tabElement`.appendChild(_pinBtn);
    }
    var _onPin = `onPin`;
    _pinBtn.addEventListener('click', function(e) {
      e.stopPropagation();
      _onPin();
    });
  """.}


proc markPanelTab(tabElement: JsObject, content: Content) =
  ## Stamp `data-ct-panel-content` on a GoldenLayout tab so a panel can find
  ## its own tab without matching on the title text.
  ##
  ## Matching on text is what the docked-panel outline and the auto-hide
  ## overlay do (`auto_hide.nim`, and `layout.nim`'s outline geometry), and it
  ## is the reason a tab title is effectively an identity key here: append one
  ## character to it and those lookups stop resolving, along with the several
  ## Playwright specs that compare `.lm_title` text exactly. A panel that wants
  ## to decorate its own tab — the calltrace busy state is the first — needs a
  ## handle that is not the title, or the decoration and the identity fight.
  if tabElement.isNil or tabElement.isUndefined:
    return
  let name = cstring($content)
  {.emit: """
    `tabElement`.setAttribute('data-ct-panel-content', `name`);
  """.}

proc setupDropdownDismissListeners() =
  ## Close an open dropdown when the pointer goes down outside it.  Without this the branch picker stayed open until its own
  ## trigger was clicked again, so it could be left hanging over the panel while
  ## the user worked elsewhere.
  ##
  ## Dismissal re-clicks the menu's own trigger rather than hiding the element:
  ## each dropdown's open state lives in its ViewModel, and hiding the DOM alone
  ## would leave that state saying "open" — the next click on the trigger would
  ## then appear to do nothing.
  ##
  ## Listeners are in the capture phase and never call `preventDefault`, so the
  ## click that dismisses a menu still reaches whatever it landed on.
  {.emit: """
    (function () {
      // One entry per dropdown:
      //   container — the whole control; a pointer landing inside it is not a
      //               dismissal, so the menu's own rows stay clickable;
      //   open      — a selector that exists only while the menu is open;
      //   trigger   — what to re-click to close it.  Null means "the element
      //               immediately before the open menu", which is how the
      //               event-log filters are built.
      //
      // Context menus are absent on purpose: `viewmodel/views/context_menu_bridge`
      // already dismisses them on Escape and on any document click, and driving
      // them from here as well would close them twice.
      var DISMISSIBLE = [
        { container: '.vcs-branch-picker',
          open: '.vcs-branch-current-open',
          trigger: '.vcs-branch-current-open' },
        { container: '.session-tab-bar',
          open: '.session-tab-bar.overflow-open',
          trigger: '.session-tab-bar.overflow-open .session-tab-overflow' },
        { container: '.ct-picker',
          open: '.ct-picker-trigger--open',
          trigger: '.ct-picker-trigger--open' },
        { container: '.hamburger-dropdown-container',
          open: '.hamburger-dropdown-container > .dropdown-list:not(.hidden)',
          trigger: null }
      ];

      function triggerFor(entry) {
        if (entry.trigger !== null) { return document.querySelector(entry.trigger); }
        var opened = document.querySelector(entry.open);
        return opened === null ? null : opened.previousElementSibling;
      }

      function closeOpenMenus(isInside) {
        for (var i = 0; i < DISMISSIBLE.length; i++) {
          var entry = DISMISSIBLE[i];
          if (document.querySelector(entry.open) === null) { continue; }
          if (isInside !== null && isInside(entry.container)) { continue; }
          var trigger = triggerFor(entry);
          if (trigger !== null) { trigger.click(); }
        }
      }

      document.addEventListener('mousedown', function (ev) {  // ir1-gate: outside press
        var target = ev.target;
        if (!target || !target.closest) { return; }
        closeOpenMenus(function (container) {
          return target.closest(container) !== null;
        });
      }, true);

      // Escape is not here: `views/keyboard_focus` closes every dropdown, and
      // the key router, which runs first, calls it.
    })();
  """.}

proc setupSelectedPanelOutline() =
  ## Draw the selected panel's outline as ONE stroked SVG path.
  ##
  ## The tab's concave connectors are painted by box-shadows, and a shadow is a
  ## fill with no edge — nothing to put a border on.  Every CSS attempt to
  ## outline the shape therefore stroked some *other* rectangle and cut across
  ## the curve.  A single path sidesteps that entirely: tab, both connectors and
  ## the panel are one continuous outline, so the joins are exact by
  ## construction rather than by alignment.
  ##
  ## The path is rebuilt from measured geometry, so it follows any tab width,
  ## any radius and any panel size.  Stroke colour and width come from the
  ## stylesheet (`.ct-selected-outline`), keeping them on design tokens.
  {.emit: """
    (function () {
      var SVG_NS = 'http://www.w3.org/2000/svg';
      var OUTLINE_CLASS = 'ct-selected-outline';

      // Each corner carries its own radius: they are not interchangeable.  The
      // top-left is squared when the tab is flush against it, and reading one
      // corner for all four drew a square outline over a rounded panel.
      function buildPath(w, h, tabX0, tabX1, tabTop, panelTop, panelBottom,
                         tabTL, tabTR, panelTL, panelTR, panelBR, panelBL,
                         connR, inset, tabIsFirst, tabIsLast) {
        // Inset by half the stroke so the line sits INSIDE the shape: SVG
        // centres a stroke on its path.
        var l = inset, r = w - inset, b = panelBottom - inset, t = tabTop + inset;
        var x0 = tabX0 + inset, x1 = tabX1 - inset, pt = panelTop + inset;

        // Clockwise from the tab's top-left. Convex corners sweep 1, the two
        // concave connectors sweep 0 — that flag is the whole difference
        // between a rounded corner and the curve that flows into the panel.
        var d = [];
        d.push('M', x0 + tabTL, t);
        d.push('L', x1 - tabTR, t);
        d.push('A', tabTR, tabTR, 0, 0, 1, x1, t + tabTR);

        // THE RIGHT CONNECTOR NEEDS ROOM, AND A LAST TAB HAS NONE.
        //
        // Reported as *"when the last tab in a pane is selected, there is a
        // bit of discontinuity in the border on the right, just below the
        // point where the right border of the tabbar label for the tab
        // begins."*  Measured, on a 400-wide stack whose last tab is active:
        // the path ran `L 399.5 14.5`, arced to `405.5 20.5` — SIX PIXELS PAST
        // the panel's right edge at 399.5 — and then went `L 399.5 20.5`
        // straight back.  A spur out and back, starting just under the tab's
        // top-right corner.  That is the report, in the place the report puts
        // it.
        //
        // The stylesheet already knew: `golden_layout.styl` switches the last
        // active tab's `::after` connector off and squares the panel's
        // top-right radius, both keyed on `:last-child`.  Only the path
        // builder was never told, so it drew a connector into space that the
        // paint had already given up, and then a degenerate `A 0 0` where the
        // squared corner used to be.
        //
        // This is the mirror of the `tabIsFirst` branch below, which has
        // always been here.  It was written once already — on the branch this
        // outline came from — and lost in the same merge that dropped the
        // docked outline; grafted back with it.
        //
        // The `Math.min` is the general form rather than a special case for
        // the last tab: any tab whose right edge is within `connR` of the
        // panel's corner has less room than the curve needs, and the clamp is
        // what stops the path doubling back for all of them.
        var cRight = tabIsLast ? 0 : Math.max(0, Math.min(connR, r - panelTR - x1));
        if (cRight > 0.01) {
          d.push('L', x1, pt - cRight);
          d.push('A', cRight, cRight, 0, 0, 0, x1 + cRight, pt);
          d.push('L', r - panelTR, pt);
          d.push('A', panelTR, panelTR, 0, 0, 1, r, pt + panelTR);
        } else {
          // Flush: the tab's right edge and the panel's are one line, so run
          // straight down it.
          d.push('L', r, pt);
        }
        d.push('L', r, b - panelBR);
        d.push('A', panelBR, panelBR, 0, 0, 1, r - panelBR, b);
        d.push('L', l + panelBL, b);
        d.push('A', panelBL, panelBL, 0, 0, 1, l, b - panelBL);
        if (tabIsFirst) {
          // The tab is flush with the panel's left edge: one straight run from
          // the panel's bottom-left up the shared edge into the tab.  No corner
          // to round, and no connector — there is nothing to its left.
          d.push('L', l, t + tabTL);
        } else {
          d.push('L', l, pt + panelTL);
          d.push('A', panelTL, panelTL, 0, 0, 1, l + panelTL, pt);
          // The same clamp on the left, for the same reason: a tab that starts
          // within `connR` of the panel's top-left corner has no room for the
          // curve either, and an unclamped one doubles back past `l`.
          var cLeft = Math.max(0, Math.min(connR, x0 - panelTL - l));
          if (cLeft > 0.01) {
            d.push('L', x0 - cLeft, pt);
            d.push('A', cLeft, cLeft, 0, 0, 0, x0, pt - cLeft);
          } else {
            d.push('L', x0, pt);
          }
          d.push('L', x0, t + tabTL);
        }
        d.push('A', tabTL, tabTL, 0, 0, 1, x0 + tabTL, t);
        d.push('Z');
        return d.join(' ');
      }

      function radiusOf(el, pseudo, prop) {
        var v = parseFloat(window.getComputedStyle(el, pseudo || null)[prop]);
        return isFinite(v) ? v : 0;
      }

      // The connector radius, in pixels, for the docked outline below.
      //
      // A docked panel has no GoldenLayout tab to read a `::before` radius off,
      // so the value rides on the stroked path's own `border-top-left-radius`
      // (see golden_layout.styl) instead: that resolves to pixels, where a
      // custom property would come back as its raw `em`.
      function connectorRadius() {
        var probe = document.querySelector(
          '.ct-selected-outline path, .ct-docked-outline path, .ct-overlay-outline path');
        if (probe !== null) {
          var v = parseFloat(window.getComputedStyle(probe).borderTopLeftRadius);
          if (isFinite(v) && v > 0) { return v; }
        }
        return 4;
      }

      function clearOutlines(except) {
        var existing = document.querySelectorAll('.' + OUTLINE_CLASS);
        for (var i = 0; i < existing.length; i++) {
          if (existing[i] !== except) { existing[i].remove(); }
        }
      }

      function update() {
        // Exactly one outline is on screen at a time, and this is the order of
        // precedence: the slide-in overlay first, then a selected docked panel,
        // then the GoldenLayout stack.
        //
        // The overlay comes first because it is on top of everything else and
        // is only ever on screen while the user is pointing at it.  Nothing
        // clears `ct-docked-focused` or GL's `.lm_focused` when the overlay
        // opens — the strip tab that opens it is inside neither a
        // `.auto-hide-docked` nor an `.lm_stack`, so the click-to-focus
        // listener below does not fire — which means without this branch the
        // overlay's outline and the outline of whatever was focused before it
        // would both be drawn.  That is the same clash the docked branch
        // already exists to prevent, one level up.
        if (updateOverlayOutline()) {
          clearOutlines(null); removeDockedOutline(); return;
        }
        removeOverlayOutline();

        // A selected docked panel is outlined by `updateDockedOutline` below.
        // It lives outside the GoldenLayout tree, so GL keeps its own
        // `.lm_focused` while that is so, and drawing the stack outline as well
        // would put two selection cues on screen at once.
        //
        // A strip tab with keyboard focus outranks the selection: its open panel
        // gets the outline while the tab has focus (docs/UI-Design-Decisions.md,
        // D-22), and the selection's outline comes back when focus moves on.
        if (document.querySelector('.auto-hide-docked.ct-docked-focused') !== null ||
            dockedPanelOfKeyFocusedTab() !== null) {
          clearOutlines(null); updateDockedOutline(); return;
        }
        removeDockedOutline();
        markTracedTab(null);

        var stack = document.querySelector('.lm_stack:has(> .lm_header.lm_focused)');
        if (stack === null) { clearOutlines(null); return; }

        var tab = stack.querySelector(':scope > .lm_header .lm_tab.lm_active');
        var items = stack.querySelector(':scope > .lm_items');
        if (tab === null || items === null) { clearOutlines(null); return; }

        var sr = stack.getBoundingClientRect();
        var tr = tab.getBoundingClientRect();
        var ir = items.getBoundingClientRect();
        if (sr.width < 1 || ir.height < 1) { clearOutlines(null); return; }

        var svg = stack.querySelector(':scope > .' + OUTLINE_CLASS);
        if (svg === null) {
          svg = document.createElementNS(SVG_NS, 'svg');
          svg.setAttribute('class', OUTLINE_CLASS);
          svg.appendChild(document.createElementNS(SVG_NS, 'path'));
          stack.appendChild(svg);
        }
        clearOutlines(svg);

        var path = svg.firstChild;
        var strokeWidth = parseFloat(window.getComputedStyle(path).strokeWidth) || 1;

        svg.setAttribute('viewBox', '0 0 ' + sr.width + ' ' + sr.height);
        svg.setAttribute('width', sr.width);
        svg.setAttribute('height', sr.height);

        path.setAttribute('d', buildPath(
          sr.width, sr.height,
          tr.left - sr.left, tr.right - sr.left, tr.top - sr.top,
          ir.top - sr.top, ir.bottom - sr.top,
          radiusOf(tab, null, 'borderTopLeftRadius'),
          radiusOf(tab, null, 'borderTopRightRadius'),
          radiusOf(items, null, 'borderTopLeftRadius'),
          radiusOf(items, null, 'borderTopRightRadius'),
          radiusOf(items, null, 'borderBottomRightRadius'),
          radiusOf(items, null, 'borderBottomLeftRadius'),
          radiusOf(tab, '::before', 'borderBottomRightRadius') || 4,
          strokeWidth / 2,
          tab.parentElement !== null && tab.parentElement.firstElementChild === tab,
          tab.parentElement !== null && tab.parentElement.lastElementChild === tab));
      }

      // ---------------------------------------------------------------------
      // The same outline, for a docked auto-hide panel.
      //
      // A docked panel is the GoldenLayout case turned on its side: the strip
      // tab plays the part of the GL tab and juts out of the panel's edge, so
      // the line has to run around the tab and not stop at the panel.  Same
      // shape, same concave connectors, same tokens — only the axis differs.
      //
      // It is built here rather than in CSS for the same reason the GL outline
      // is: an inset shadow can only follow the one box it is set on, and the
      // panel and its tab are two boxes traced as one shape.
      // ---------------------------------------------------------------------
      var DOCKED_OUTLINE_CLASS = 'ct-docked-outline';

      function radii(el) {
        var cs = window.getComputedStyle(el);
        var f = function (v) { var n = parseFloat(v); return isFinite(n) ? n : 0; };
        return { tl: f(cs.borderTopLeftRadius), tr: f(cs.borderTopRightRadius),
                 br: f(cs.borderBottomRightRadius), bl: f(cs.borderBottomLeftRadius) };
      }

      // ---------------------------------------------------------------------
      // key-focus on a strip tab whose panel is open (D-22).
      //
      // The tab and its panel are one shape, so the tab's own ring would stop
      // at the panel's edge and be cut up by the curves that join the two.  The
      // outline that traces the shape turns key-focus instead, and the traced
      // tab leaves its own ring off (the catch-all in shared_widgets.styl skips
      // TRACED_TAB_CLASS).  The class is only set once the outline really runs
      // around the tab, so a tab can never end up with neither.
      // ---------------------------------------------------------------------
      var KEY_FOCUS_OUTLINE_CLASS = 'ct-outline--key-focus';
      var TRACED_TAB_CLASS = 'ct-key-focus-traced';

      function keyFocusedStripTab() {
        var el = document.activeElement;
        if (el === null || !el.classList.contains('auto-hide-strip-tab')) { return null; }
        if (document.documentElement.getAttribute('data-focus-mode') === 'mouse') { return null; }
        return el.matches(':focus-visible') ? el : null;
      }

      function dockedPanelOfKeyFocusedTab() {
        var tab = keyFocusedStripTab();
        var key = tab === null ? null : tab.getAttribute('data-ct-panel-key');
        if (!key) { return null; }
        var open = document.querySelectorAll('.auto-hide-docked.docked-open');
        for (var i = 0; i < open.length; i++) {
          if (open[i].getAttribute('data-ct-docked-key') === key) { return open[i]; }
        }
        return null;
      }

      // Only writes on a real change: `schedule` watches `class`, and a write
      // that changes nothing would still schedule the next pass.
      function markTracedTab(tab) {
        var old = document.querySelectorAll('.' + TRACED_TAB_CLASS);
        for (var i = 0; i < old.length; i++) {
          if (old[i] !== tab) { old[i].classList.remove(TRACED_TAB_CLASS); }
        }
        if (tab !== null && !tab.classList.contains(TRACED_TAB_CLASS)) {
          tab.classList.add(TRACED_TAB_CLASS);
        }
      }

      // `tab` is the tab the outline traces, or null. Call it before reading the
      // stroke width, which this class changes.
      function showKeyFocusOnOutline(svg, tab) {
        var on = tab !== null && tab === keyFocusedStripTab();
        if (svg.classList.contains(KEY_FOCUS_OUTLINE_CLASS) !== on) {
          svg.classList.toggle(KEY_FOCUS_OUTLINE_CLASS, on);
        }
        markTracedTab(on ? tab : null);
      }

      function removeDockedOutline() {
        // Document-wide: an outline left behind by an earlier build may still be
        // parked on the body rather than in `#root-container`.
        var old = document.querySelectorAll('.' + DOCKED_OUTLINE_CLASS);
        for (var i = 0; i < old.length; i++) { old[i].remove(); }
      }

      // The panel alone: a plain rounded rectangle.  Used whenever the tab that
      // opened the panel cannot be found.
      function dockedPanelOnlyPath(p, rr, inset) {
        var l = p.left + inset, r = p.right - inset, t = p.top + inset, b = p.bottom - inset;
        return ['M', l + rr.tl, t,
                'L', r - rr.tr, t, 'A', rr.tr, rr.tr, 0, 0, 1, r, t + rr.tr,
                'L', r, b - rr.br, 'A', rr.br, rr.br, 0, 0, 1, r - rr.br, b,
                'L', l + rr.bl, b, 'A', rr.bl, rr.bl, 0, 0, 1, l, b - rr.bl,
                'L', l, t + rr.tl, 'A', rr.tl, rr.tl, 0, 0, 1, l + rr.tl, t, 'Z'].join(' ');
      }

      // Panel plus the strip tab that juts out of one side of it.
      //
      // `side` is the side the tab is on: 'left' for the left strip, 'right'
      // for the right one.  The traversal is written for the left strip and
      // mirrored horizontally for the right, so the shape is described once.
      //
      // A tab flush with the panel's top or bottom has no room for a connector
      // on that end — the curve would reach past the panel and the path would
      // double back on itself.  There the tab and the panel share one straight
      // edge instead, which is what the GL outline does for a first tab.
      function dockedWithTabPath(p, tb, rr, tr_, inset, side) {
        var mirror = (side === 'right');
        // Reflection about the panel's own horizontal centre.  The traversal
        // below is written once, for a tab on the panel's LEFT, and `px` turns
        // it into the right-hand case on the way out.
        var px = function (x) { return mirror ? (p.left + p.right) - x : x; };
        // Every coordinate below is therefore in reflected space, where the
        // traversal always steps the same way; `px` alone does the flipping,
        // so there is no second direction to carry.
        var sgn = 1;
        var CV = mirror ? 0 : 1;   // convex corner sweep
        var CC = mirror ? 1 : 0;   // concave connector sweep

        // In reflected space the panel's tab-side edge is always its left one
        // and its far edge always its right, whichever strip it is docked
        // against: `px` maps `p.left` back onto `p.right` for a right strip,
        // because the panel's two edges are each other's reflection.
        var L  = p.left + inset;    // the panel edge the tab attaches to
        var R  = p.right - inset;   // the opposite edge
        var T  = p.top + inset, B = p.bottom - inset;
        // THE TAB IS NOT SYMMETRIC ABOUT THAT CENTRE, so unlike the panel's own
        // two edges it cannot be reflected by reading the other end of it — it
        // has to be reflected outright.
        //
        // This is the defect that was here.  `tb.right` was passed in
        // unreflected and then sent through `px` anyway, which put the tab at
        // its mirror image: hanging off the panel's INNER edge, into the
        // layout, instead of out to the strip it belongs to.  The panel
        // rectangle itself was traced correctly, so on the right-hand strip the
        // outline read as a line going somewhere strange rather than as a line
        // that was missing — and only on that one strip, since `mirror` is
        // false for the left one and this expression collapses to `tb.left`.
        var TO = (mirror ? (p.left + p.right) - tb.right : tb.left) + inset;
        var tT = tb.top + inset, tB = tb.bottom - inset;

        // Panel corners, and the two tab corners on its outer side.
        var pTL = mirror ? rr.tr : rr.tl, pTR = mirror ? rr.tl : rr.tr;
        var pBR = mirror ? rr.bl : rr.br, pBL = mirror ? rr.br : rr.bl;
        var tTL = mirror ? tr_.tr : tr_.tl, tBL = mirror ? tr_.br : tr_.bl;

        // One radius for every connector, clamped by the room actually there:
        // along the panel's edge (so the curve cannot run off its end) and
        // across the tab's edge (so it lands on the flat, not on its corner).
        var CONN = connectorRadius();
        var tabRoom = Math.abs(L - TO) - Math.max(tTL, tBL);
        var flushTop = (tT - T) < 1.5;
        var flushBot = (B - tB) < 1.5;
        var cT = flushTop ? 0 : Math.max(0, Math.min(CONN, tT - T, tabRoom));
        var cB = flushBot ? 0 : Math.max(0, Math.min(CONN, B - tB, tabRoom));

        var d = [];
        // Top edge — from the tab's outer corner when the two share it.
        if (flushTop) {
          d.push('M', px(TO + sgn * tTL), T);
        } else {
          d.push('M', px(L + sgn * pTL), T);
        }
        d.push('L', px(R - sgn * pTR), T);
        d.push('A', pTR, pTR, 0, 0, CV, px(R), T + pTR);
        d.push('L', px(R), B - pBR);
        d.push('A', pBR, pBR, 0, 0, CV, px(R - sgn * pBR), B);

        // Bottom edge, then up the left-hand profile.
        if (flushBot) {
          d.push('L', px(TO + sgn * tBL), B);
          d.push('A', tBL, tBL, 0, 0, CV, px(TO), B - tBL);
        } else {
          d.push('L', px(L + sgn * pBL), B);
          d.push('A', pBL, pBL, 0, 0, CV, px(L), B - pBL);
          d.push('L', px(L), tB + cB);
          if (cB > 0.01) { d.push('A', cB, cB, 0, 0, CC, px(L - sgn * cB), tB); }
          else { d.push('L', px(L), tB); }
          d.push('L', px(TO + sgn * tBL), tB);
          d.push('A', tBL, tBL, 0, 0, CV, px(TO), tB - tBL);
        }

        // Up the tab's outer edge.
        d.push('L', px(TO), (flushTop ? T : tT) + tTL);
        d.push('A', tTL, tTL, 0, 0, CV, px(TO + sgn * tTL), (flushTop ? T : tT));

        if (!flushTop) {
          d.push('L', px(L - sgn * cT), tT);
          if (cT > 0.01) { d.push('A', cT, cT, 0, 0, CC, px(L), tT - cT); }
          else { d.push('L', px(L), tT); }
          d.push('L', px(L), T + pTL);
          d.push('A', pTL, pTL, 0, 0, CV, px(L + sgn * pTL), T);
        }
        d.push('Z');
        return d.join(' ');
      }

      // The bottom edge: the panel sits above its tab rather than beside it, and
      // the tabs live in the status bar (`#auto-hide-bottom-strip`) instead of a
      // strip alongside.  Same shape, same connectors, turned a quarter turn.
      function dockedWithTabPathBottom(p, tb, rr, tr_, inset) {
        var L = p.left + inset, R = p.right - inset;
        var T = p.top + inset, B = p.bottom - inset;
        var tL = tb.left + inset, tR = tb.right - inset, tB = tb.bottom - inset;

        // Same radius as everywhere else, clamped by the room along the panel's
        // bottom edge and by the height of the tab's own side edge.
        var CONN = connectorRadius();
        var tabRoom = (tB - B) - Math.max(tr_.bl, tr_.br);
        var cL = Math.max(0, Math.min(CONN, tL - L, tabRoom));
        var cR = Math.max(0, Math.min(CONN, R - tR, tabRoom));

        var d = [];
        d.push('M', L + rr.tl, T);
        d.push('L', R - rr.tr, T);
        d.push('A', rr.tr, rr.tr, 0, 0, 1, R, T + rr.tr);
        d.push('L', R, B - rr.br);
        d.push('A', rr.br, rr.br, 0, 0, 1, R - rr.br, B);
        // Leftward along the panel's bottom, then down and around the tab.
        d.push('L', tR + cR, B);
        if (cR > 0.01) { d.push('A', cR, cR, 0, 0, 0, tR, B + cR); }
        else { d.push('L', tR, B); }
        d.push('L', tR, tB - tr_.br);
        d.push('A', tr_.br, tr_.br, 0, 0, 1, tR - tr_.br, tB);
        d.push('L', tL + tr_.bl, tB);
        d.push('A', tr_.bl, tr_.bl, 0, 0, 1, tL, tB - tr_.bl);
        d.push('L', tL, B + cL);
        if (cL > 0.01) { d.push('A', cL, cL, 0, 0, 0, tL - cL, B); }
        else { d.push('L', tL, B); }
        // And on along the panel's bottom to close.
        d.push('L', L + rr.bl, B);
        d.push('A', rr.bl, rr.bl, 0, 0, 1, L, B - rr.bl);
        d.push('L', L, T + rr.tl);
        d.push('A', rr.tl, rr.tl, 0, 0, 1, L + rr.tl, T);
        d.push('Z');
        return d.join(' ');
      }

      function updateDockedOutline() {
        var panel = dockedPanelOfKeyFocusedTab() ||
          document.querySelector('.auto-hide-docked.docked-open.ct-docked-focused');
        if (panel === null) { removeDockedOutline(); markTracedTab(null); return; }

        var pr = panel.getBoundingClientRect();
        if (pr.width < 1 || pr.height < 1) { removeDockedOutline(); markTracedTab(null); return; }

        // Trim the resize grip off the panel's edge.
        //
        // It is the divider between this panel and whatever it is docked
        // against — GoldenLayout's own `.lm_splitter` in all but name — but it
        // lives INSIDE the docked container, so the container's rect covers it
        // and the outline was drawn around the gap as though it were part of
        // the panel.  A GL panel's outline stops at its own edge and leaves the
        // splitter beside it alone; this one now does the same.
        var p = { left: pr.left, top: pr.top, right: pr.right, bottom: pr.bottom };
        var grip = panel.querySelector('.auto-hide-docked-resize-handle');
        if (grip !== null) {
          var g = grip.getBoundingClientRect();
          if (g.width > 0 && g.height > 0) {
            if (g.width < g.height) {
              // Upright grip: it hugs the left or the right edge.
              if (Math.abs(g.right - p.right) < 1) { p.right = g.left; }
              else if (Math.abs(g.left - p.left) < 1) { p.left = g.right; }
            } else {
              // Lying flat: the top or the bottom edge.
              if (Math.abs(g.top - p.top) < 1) { p.top = g.bottom; }
              else if (Math.abs(g.bottom - p.bottom) < 1) { p.bottom = g.top; }
            }
          }
        }

        var side = panel.id.indexOf('right') !== -1 ? 'right'
                 : panel.id.indexOf('bottom') !== -1 ? 'bottom' : 'left';

        // Into `#root-container`, NOT the body.  That element is
        // `position: fixed; z-index: 0`, so it opens a stacking context, and the
        // hover overlay lives inside it: parked on the body this outline would
        // be compared against root-container's own 0 and win every time,
        // painting across a hovered panel however high the overlay's z-index
        // was set.  Inside, the two are ordered against each other and the
        // overlay covers the outline where they meet.  `position: fixed` still
        // resolves against the viewport here (no transformed ancestor), so the
        // viewport coordinates below stay correct.
        var host = document.getElementById('root-container') || document.body;

        // REUSED, not rebuilt each pass: see the note on the overlay's outline.
        // Removing and re-adding it was a mutation that scheduled the next pass,
        // a loop that ran every frame for as long as a docked panel was selected.
        var svg = host.querySelector(':scope > .' + DOCKED_OUTLINE_CLASS);
        if (svg === null) {
          svg = document.createElementNS(SVG_NS, 'svg');
          svg.setAttribute('class', DOCKED_OUTLINE_CLASS);
          svg.appendChild(document.createElementNS(SVG_NS, 'path'));
          host.appendChild(svg);
        }
        var strays = document.querySelectorAll('.' + DOCKED_OUTLINE_CLASS);
        for (var si = 0; si < strays.length; si++) {
          if (strays[si] !== svg) { strays[si].remove(); }
        }
        var path = svg.firstChild;

        var w = window.innerWidth, h = window.innerHeight;
        svg.setAttribute('viewBox', '0 0 ' + w + ' ' + h);
        svg.setAttribute('width', w);
        svg.setAttribute('height', h);

        var rr = radii(panel);

        // The bottom strip is the status bar, and is named differently from the
        // two side strips.
        var stripSel = side === 'bottom' ? '#auto-hide-bottom-strip'
                                         : '#auto-hide-strip-' + side;

        // Find the tab by the docked panel's own title, not by `.active`.  That
        // class marks a tab whose panel is docked *or* being previewed in the
        // hover overlay, so while hovering two tabs carry it and picking the
        // first drew this border around whichever tab the pointer was over.
        // The border is for the docked panel alone.
        //
        // And by the panel's KEY, not its title: two panels of a kind open at
        // once (two UNIFIED DIFFs) share a title, and the first match drew the
        // border around the other one's tab.  stripTabFor below explains.
        var tab = stripTabFor(stripSel, panel.getAttribute('data-ct-docked-key'),
                              panel.getAttribute('data-ct-docked-title'));
        var tb = tab === null ? null : tab.getBoundingClientRect();
        if (tb !== null && (tb.width < 1 || tb.height < 1)) { tab = null; }
        showKeyFocusOnOutline(svg, tab);

        var strokeWidth = parseFloat(window.getComputedStyle(path).strokeWidth) || 1;
        var inset = strokeWidth / 2;
        if (tab === null) {
          path.setAttribute('d', dockedPanelOnlyPath(p, rr, inset));
          return;
        }
        path.setAttribute('d', side === 'bottom'
          ? dockedWithTabPathBottom(p, tb, rr, radii(tab), inset)
          : dockedWithTabPath(p, tb, rr, radii(tab), inset, side));
      }

      // The strip tab of one pinned panel, or null.
      //
      // By the data-ct-panel-key attribute (panelKey in ui/auto_hide.nim:
      // content kind + id), which no two pinned panels share.  The title is
      // only the fallback for a tab or panel that carries no key, because a
      // title can belong to two tabs: a first-match-by-title is how the
      // outline of the second UNIFIED DIFF ended up drawn around the first.
      function stripTabFor(stripSel, key, title) {
        var candidates = document.querySelectorAll(stripSel + ' .auto-hide-strip-tab');
        var ci;
        if (key) {
          for (ci = 0; ci < candidates.length; ci++) {
            if (candidates[ci].getAttribute('data-ct-panel-key') === key) { return candidates[ci]; }
          }
        }
        var wanted = (title || '').trim();
        if (wanted === '') { return null; }
        for (ci = 0; ci < candidates.length; ci++) {
          if (candidates[ci].textContent.trim() === wanted) { return candidates[ci]; }
        }
        return null;
      }

      // ---------------------------------------------------------------------
      // The same outline once more, for the slide-in overlay.
      //
      // Reported as: *"There is still a glitch with borders of the active tab
      // in the auto hidden panels positioned in the status bar.  The borders
      // display properly when I dock a panel, but not when it's focused in
      // auto-hide mode."*
      //
      // An open overlay is the docked case in every respect that matters here:
      // a panel flush against a strip, with one tab in that strip jutting out
      // of it, and the tab already painting the connector curves that join the
      // two into a single shape (`.auto-hide-strip-tab.active`'s `::before` /
      // `::after` box-shadows).  The app was drawing the FILL of that shape and
      // not its edge.  So this reuses the docked path builders unchanged rather
      // than describing the shape a second time — the reported defect is two
      // renderings of one panel disagreeing, and a second copy of the geometry
      // is how they would disagree again.
      //
      // WHEN: whenever the overlay is `.visible`, with no focus test.
      //
      // The overlay has a pinned/preview distinction (`pinnedOpen` in
      // `ui/auto_hide.nim`) and it is deliberately NOT used here.  In the
      // shipped app a strip tab's CLICK docks the panel and its HOVER opens the
      // overlay (the strip callbacks' `onSelect` is `showDockedPanel`,
      // `onHoverEnter` is `showOverlayPreview`), so the ordinary way to reach
      // the overlay — the way the report describes — leaves `pinnedOpen` false
      // throughout.  Keyed on it, this border would not appear in the case it
      // was written for.
      //
      // Unconditional is also the truthful rule.  The overlay is dismissed by
      // the pointer leaving it, by a backdrop click, or by Escape, so it is
      // never on screen unattended; visible and in-use are the same state.  And
      // the tab is `.active` for exactly as long, so the line and the curves it
      // continues appear and disappear together.
      // ---------------------------------------------------------------------
      var OVERLAY_OUTLINE_CLASS = 'ct-overlay-outline';

      function removeOverlayOutline() {
        var old = document.querySelectorAll('.' + OVERLAY_OUTLINE_CLASS);
        for (var i = 0; i < old.length; i++) { old[i].remove(); }
      }

      // Returns whether it drew, so `update` can tell "the overlay owns the
      // outline" from "fall through to the docked and stack cases".
      function updateOverlayOutline() {
        var overlay = document.getElementById('auto-hide-overlay');
        if (overlay === null || !overlay.classList.contains('visible')) {
          return false;
        }

        // The BODY, not the overlay.
        //
        // The outer element spans the resize handle as well, and the handle is
        // the divider between this panel and the GL content — the same thing
        // `updateDockedOutline` trims off a docked container's rect above, for
        // the same reason.  Here the trim is already done in the paint: the
        // body carries a margin on the handle's side (`auto_hide.styl`), so it
        // is the box the user sees as the panel.  It is also the box that is
        // actually rounded — `#auto-hide-overlay` deliberately has no
        // `overflow: hidden`, so that the handle keeps right-angle corners —
        // so reading the radii off it is what makes the line follow the paint.
        var body = document.getElementById('auto-hide-overlay-body');
        if (body === null) { removeOverlayOutline(); return false; }

        var pr = body.getBoundingClientRect();
        if (pr.width < 1 || pr.height < 1) { removeOverlayOutline(); return false; }
        var p = { left: pr.left, top: pr.top, right: pr.right, bottom: pr.bottom };

        var side = overlay.classList.contains('auto-hide-overlay-right') ? 'right'
                 : overlay.classList.contains('auto-hide-overlay-bottom') ? 'bottom'
                 : overlay.classList.contains('auto-hide-overlay-left') ? 'left'
                 : null;
        // No edge class means the overlay is mid-teardown: `hideOverlay` drops
        // all three before it drops `visible`.  There is no shape to draw.
        if (side === null) { removeOverlayOutline(); return false; }

        // Alongside the overlay in `#root-container`, for the reason given on
        // the docked outline: parked on the body it would be measured against
        // root-container's own z-index rather than against the overlay's.
        var host = document.getElementById('root-container') || document.body;

        // REUSED, not rebuilt each pass.
        //
        // `schedule` is driven by a MutationObserver watching the whole body
        // for childList changes, so an outline that removes and re-appends
        // itself every pass is a mutation that schedules the next pass: a
        // rAF loop that never settles, running for as long as the panel is on
        // screen.  Writing `d` / `viewBox` / `width` / `height` into an element
        // that is already in place mutates nothing the observer watches (its
        // `attributeFilter` is `class` alone), so a steady overlay costs one
        // update and then nothing.
        var svg = host.querySelector(':scope > .' + OVERLAY_OUTLINE_CLASS);
        if (svg === null) {
          svg = document.createElementNS(SVG_NS, 'svg');
          svg.setAttribute('class', OVERLAY_OUTLINE_CLASS);
          svg.appendChild(document.createElementNS(SVG_NS, 'path'));
          host.appendChild(svg);
        }
        // Any stray left elsewhere by an earlier build or an earlier host.
        var strays = document.querySelectorAll('.' + OVERLAY_OUTLINE_CLASS);
        for (var si = 0; si < strays.length; si++) {
          if (strays[si] !== svg) { strays[si].remove(); }
        }
        var path = svg.firstChild;

        var w = window.innerWidth, h = window.innerHeight;
        svg.setAttribute('viewBox', '0 0 ' + w + ' ' + h);
        svg.setAttribute('width', w);
        svg.setAttribute('height', h);

        var rr = radii(body);

        var stripSel = side === 'bottom' ? '#auto-hide-bottom-strip'
                                         : '#auto-hide-strip-' + side;

        // By title, not by `.active` — the same trap the docked outline
        // documents.  A tab is `active` when its panel is docked OR when it is
        // the one being previewed, so while a preview is open two tabs carry
        // the class; the overlay's tab is the one whose label matches the
        // title the overlay was opened with.
        // Keyed first, for the same reason (two panels can share a title).
        var titleEl = document.getElementById('auto-hide-overlay-title');
        var tab = stripTabFor(stripSel, overlay.getAttribute('data-ct-panel-key'),
                              titleEl === null ? '' : titleEl.textContent);
        var tb = tab === null ? null : tab.getBoundingClientRect();
        if (tb !== null && (tb.width < 1 || tb.height < 1)) { tab = null; }
        showKeyFocusOnOutline(svg, tab);

        var strokeWidth = parseFloat(window.getComputedStyle(path).strokeWidth) || 1;
        var inset = strokeWidth / 2;
        if (tab === null) {
          // No tab found: an overlay opened by a command rather than from a
          // strip, or a collapsed strip. The panel alone is still a shape.
          path.setAttribute('d', dockedPanelOnlyPath(p, rr, inset));
          return true;
        }
        path.setAttribute('d', side === 'bottom'
          ? dockedWithTabPathBottom(p, tb, rr, radii(tab), inset)
          : dockedWithTabPath(p, tb, rr, radii(tab), inset, side));
        return true;
      }

      var pending = false;
      function schedule() {
        if (pending) { return; }
        pending = true;
        window.requestAnimationFrame(function () { pending = false; update(); });
      }

      // Focus moves by a class change, wherever it came from — a tab click, the
      // click-to-focus listener, or GoldenLayout itself — so watch the class
      // rather than any one entry point.  Resizes and tab drags change the
      // geometry without touching focus, hence the resize hook too.
      var observer = new MutationObserver(schedule);
      observer.observe(document.body, {
        attributes: true, attributeFilter: ['class'], subtree: true, childList: true
      });
      window.addEventListener('resize', schedule);
      // Keyboard focus reaching or leaving a strip tab changes the outline's
      // look and, for an unselected panel, where it is drawn (D-22).
      document.addEventListener('focusin', schedule);
      document.addEventListener('focusout', schedule);

      // Dragging a docked panel's resize grip changes its width through inline
      // style, which the class-filtered observer above never sees.
      //
      // The overlay is dragged by its own grip and sized the same way — through
      // inline `width` / `height` on `#auto-hide-overlay`, written by the same
      // per-panel stored size — so its outline would otherwise stay where the
      // panel used to end.  Observing the body rather than the overlay: the body
      // is the box the outline is measured from, and it tracks the overlay.
      if (typeof ResizeObserver !== 'undefined') {
        var ro = new ResizeObserver(schedule);
        var docks = document.querySelectorAll('.auto-hide-docked');
        for (var di = 0; di < docks.length; di++) { ro.observe(docks[di]); }
        var overlayBody = document.getElementById('auto-hide-overlay-body');
        if (overlayBody !== null) { ro.observe(overlayBody); }
      }

      // The overlay slides in (`ct-overlay-slide-*`, auto_hide.styl), and a
      // transform moves it without resizing anything, so none of the hooks
      // above fire: the outline would stay where the panel was when it was
      // first measured, mid-slide.  Re-measure once the slide has finished.
      // (The outline is kept transparent until then — see `.ct-overlay-outline`.)
      var overlayEl = document.getElementById('auto-hide-overlay');
      if (overlayEl !== null) { overlayEl.addEventListener('animationend', schedule); }

      schedule();
    })();
  """.}

proc setupClickToFocusListeners() =
  ## Focus the panel the user clicks *into*, not only the one whose tab they hit.
  ##
  ## GoldenLayout only focuses a stack from its tab, so clicking straight into a
  ## panel's body left the selected-panel surface behind on whichever tab was
  ## touched last — the highlight pointed at a panel the user was not working in.
  ##
  ## The click is forwarded to the stack's already-active tab rather than the
  ## focus class being set directly, so GoldenLayout's own focus bookkeeping runs
  ## (it blurs the previously focused item and emits its focus event); setting the
  ## class here would leave the two disagreeing.
  ##
  ## A docked auto-hide panel counts as a panel here too.  It lives outside the
  ## GoldenLayout tree, so GL has no way to focus it and no way to know it was
  ## clicked; `ct-docked-focused` is the equivalent, and the GL outline builder
  ## stands down while it is set so exactly one panel is ever outlined.
  ##
  ## Listens in the capture phase and never calls `preventDefault`, so the click
  ## still reaches whatever was clicked — this only runs alongside it.
  {.emit: """
    function ctClearDockedFocus(except) {
      var docked = document.querySelectorAll('.auto-hide-docked.ct-docked-focused');
      for (var i = 0; i < docked.length; i++) {
        if (docked[i] !== except) { docked[i].classList.remove('ct-docked-focused'); }
      }
    }

    document.addEventListener('mousedown', function (ev) {  // ir1-gate: focus (the docked panel's focus mark)
      var target = ev.target;
      if (!target || !target.closest) return;

      var docked = target.closest('.auto-hide-docked');
      if (docked !== null) {
        ctClearDockedFocus(docked);
        // A docked panel that is not open is a zero-size container; only an
        // open one can be the selected panel.
        if (docked.classList.contains('docked-open')) {
          docked.classList.add('ct-docked-focused');
        }
        return;
      }

      var stack = target.closest('.lm_stack');
      if (stack === null) return;

      // Clicking back into the layout hands the selection to GoldenLayout.
      ctClearDockedFocus(null);

      // Header clicks are GoldenLayout's own business: tabs, the close and pin
      // buttons and the stack menu all live there and already focus correctly.
      if (target.closest('.lm_header') !== null) return;

      // Already the selected panel — nothing to do.
      if (stack.querySelector(':scope > .lm_header.lm_focused') !== null) return;

      var activeTab = stack.querySelector(':scope > .lm_header .lm_tab.lm_active');
      if (activeTab !== null) {
        activeTab.click();
      }
    }, true);
  """.}

proc setupDragToPinListeners(layout: GoldenLayout) =
  ## Wire drag-to-pin listener.
  ## Coordinates mousemove/mouseup events when a tab is dragged to check
  ## if it intersects with the Left, Right, or Bottom auto-hide drop zones.
  {.emit: """
    (function() {
      var isActuallyDragging = false;
      window.addEventListener('mousemove', function(e) {
        if (!`activeDraggedItem`) return;
        if (document.querySelector('.lm_dragProxy') !== null) {
          isActuallyDragging = true;
        }
        if (!isActuallyDragging) return;

        var x = e.clientX;
        var y = e.clientY;
        var width = window.innerWidth;
        var height = window.innerHeight;

        var leftStrip = document.getElementById('auto-hide-strip-left');
        var rightStrip = document.getElementById('auto-hide-strip-right');
        var bottomStrip = document.getElementById('auto-hide-bottom-strip');

        if (leftStrip) leftStrip.classList.remove('drag-over');
        if (rightStrip) rightStrip.classList.remove('drag-over');
        if (bottomStrip) bottomStrip.classList.remove('drag-over');

        if (x >= 0 && x <= 40) {
          if (leftStrip) leftStrip.classList.add('drag-over');
        } else if (x >= width - 40 && x <= width) {
          if (rightStrip) rightStrip.classList.add('drag-over');
        } else if (y >= height - 40 && y <= height) {
          if (bottomStrip) bottomStrip.classList.add('drag-over');
        }
      });

      window.addEventListener('mouseup', function(e) {
        var wasDragging = isActuallyDragging;
        isActuallyDragging = false;

        if (!`activeDraggedItem`) return;

        var x = e.clientX;
        var y = e.clientY;
        var width = window.innerWidth;
        var height = window.innerHeight;

        var leftStrip = document.getElementById('auto-hide-strip-left');
        var rightStrip = document.getElementById('auto-hide-strip-right');
        var bottomStrip = document.getElementById('auto-hide-bottom-strip');

        if (leftStrip) leftStrip.classList.remove('drag-over');
        if (rightStrip) rightStrip.classList.remove('drag-over');
        if (bottomStrip) bottomStrip.classList.remove('drag-over');

        if (wasDragging) {
          var edge = -1;
          if (x >= 0 && x <= 40) {
            edge = 0; // Left
          } else if (x >= width - 40 && x <= width) {
            edge = 1; // Right
          } else if (y >= height - 40 && y <= height) {
            edge = 2; // Bottom
          }

          if (edge !== -1) {
            `pinPanel`(`layout`, `activeDraggedItem`, edge);
          }
        }

        `activeDraggedItem` = null;
      });
    })();
  """.}


proc mountComponentContainer(host: Element, componentId: cstring) =
  ## Replace `host`'s children with the single `.component-container` div a
  ## GoldenLayout component mounts into.
  ##
  ## NOT EXPORTED, and that is asserted rather than incidental. Its three
  ## callers are the two `genericUiComponent` registrations below and nothing
  ## else — `grep -rn mountComponentContainer src` finds this module, a test
  ## that reads this module's SOURCE TEXT, and no importer. It carried a `*`
  ## until 2026-09-04, and while it did, `ci/test/frontend-reachability.sh`
  ## counted it: b59186fa0 added a test that mentions the name, which moved it
  ## out of the uncounted "only its own module reaches it" bucket and into the
  ## counted "tested, and no product module reaches it" one, taking the
  ## repository from the recorded ceiling of 1228 to 1229 and reddening
  ## `lint-nim` for a second reason nobody had reported. An export nobody
  ## outside can use is what that guard exists to find.
  ##
  ## Built with `createElement` + `setAttribute` rather than
  ## `innerHTML = fmt"<div id={componentId} class=...>"`, which is what this
  ## used to be.  `componentId` is a panel label, and the editor registration's
  ## labels are native absolute paths — interpolated into an UNQUOTED `id=`
  ## attribute, a path containing a space and `onmouseover=` became an event
  ## handler on this div.  `setAttribute` cannot leave the attribute it is
  ## given, whatever the value contains.
  host.innerHTML = cstring""
  let inner = kdom.document.createElement(cstring"div")
  inner.setAttribute(cstring"id", componentId)
  inner.setAttribute(cstring"class", cstring"component-container")
  host.appendChild(inner)


proc watchEditorStackActivation(stack: GoldenContentItem)

proc reconcileCiLogTabsAfterSwap(data: Data) =
  ## After `swapLayout` built the new layout: only a CI log tab that is the
  ## shown tab of its stack keeps its file active
  ## (`ci_log_tabs.ciLogTabsRearranged`), and every stack that holds source or
  ## CI log tabs gets the activation listener. The editor registration
  ## attaches that listener only when its tab is the first open editor
  ## (`openComponentIds[EditorView].len == 1`), which a swap does not make
  ## true again, so without this a stack of the new layout would not report
  ## its tab changes.
  if data.ui.layout.isNil or data.ui.layout.groundItem.isNil:
    return
  var shown: seq[int] = @[]
  var pending: seq[GoldenContentItem] = @[data.ui.layout.groundItem]
  while pending.len > 0:
    let item = pending.pop()
    if item.isNil:
      continue
    if item.isComponent:
      let state = cast[GoldenItemState](item.toConfig().componentState)
      let stack = item.parent
      if not state.isNil and state.content in {Content.EditorView, Content.CiLog} and
         not stack.isNil and stack.isStack:
        watchEditorStackActivation(stack)
        if state.content == Content.CiLog and stack.getActiveContentItem() == item:
          shown.add state.id
    for child in item.contentItems:
      pending.add child
  ci_log_tabs.ciLogTabsRearranged(
    ci_log_tabs.ciLogTabIds(data.ui.componentMapping[Content.CiLog]), shown)

proc swapLayout*(data: Data, config: GoldenLayoutResolvedConfig) =
  ## Hand GoldenLayout a WHOLE new layout, and say so while it happens.
  ##
  ## `loadLayout` destroys the current tree before it builds the new one, and
  ## GoldenLayout announces each destruction with `itemDestroyed`. That handler
  ## cannot tell the two situations apart on its own, and they could not be
  ## more different:
  ##
  ##   * THE USER CLOSED A TAB — the file is finished with, so
  ##     `closeEditorTab` drops it from `data.ui.editors`, drops its entry from
  ##     `EditorService.open`, and adds it to the closed-tabs list.
  ##   * A MODE TRANSITION SWAPPED THE LAYOUT — the same file is coming back,
  ##     often in the very next layout, and everything the user has typed into
  ##     it is in that editor's buffer.
  ##
  ## Treating the second as the first is why a Run and a Stop left an editor
  ## PANE with no editor in it. Measured on the assembled bundle: after Stop the
  ## edit layout came back with its `src/main.nr` tab and an 880x902
  ## `editorComponent-0` host, `document.querySelectorAll(".view-line").length`
  ## was 0, and the single `monaco.editor.getEditors()` entry was detached and
  ## still carried the replay's `readOnly: true`. `closeEditorTab` had run
  ## during the swap and taken the tab out of `data.ui.editors`, so the mount
  ## that followed built a SECOND, empty component instead of finding the one
  ## that owned the file — and `ci/test/noir-mode-roundtrip.sh` read the result
  ## as "the editors are writable again" failing on every trip.
  ##
  ## `isReparenting` is the same idea one case earlier: auto-hide moves a panel
  ## between two places in the tree, and the destruction it causes is not a
  ## close either. This adds the second such case rather than inventing a
  ## mechanism.
  if data.ui.layout.isNil:
    return
  data.ui.isLoadingLayout = true
  try:
    data.ui.layout.loadLayout(config)
  finally:
    data.ui.isLoadingLayout = false
  reconcileCiLogTabsAfterSwap(data)

proc unpinAllPanels*(data: Data) =
  ## Put every panel pinned to a screen edge back into the GoldenLayout tree.
  ##
  ## PLAT-45's desktop reset calls this BEFORE it swaps in the shared default:
  ## a pinned panel lives outside the tree, so a swap alone would leave it
  ## pinned AND bring a second copy of it back with the default arrangement.
  ## Unpinned first, it is an ordinary tab of the outgoing tree, and the swap
  ## replaces it like every other pane. `unpinPanel` owns the reparenting and
  ## the auto-hide bookkeeping; this only walks a copy of the list, because
  ## each unpin removes its panel from `autoHideState.panels`.
  if autoHideState.isNil or data.ui.isNil or data.ui.layout.isNil:
    return
  let pinned = autoHideState.panels
  for panel in pinned:
    try:
      unpinPanel(data.ui.layout, panel)
    except CatchableError:
      cwarn "layout: reset could not unpin '" & $panel.title & "': " &
        getCurrentExceptionMsg()

type
  PinnedNode = ref object
    ## One container of a side panel `toggleSidePanels` pinned — a row, a
    ## column or a stack — so the same key rebuilds the side as it was
    ## rather than one stack per panel (`unpinPanel`'s own placement).
    kind: cstring
      ## GoldenLayout's item type: "row", "column" or "stack".
    size: cstring
      ## Its GoldenLayout size ("20%"), so the rebuilt container is as large.
    parent: PinnedNode
    children: seq[PinnedNode]
      ## A row's or column's containers, in order.
    panels: seq[AutoHidePanel]
      ## A stack's panels, in tab order.
    active: int
      ## A stack's active tab.
    live: GoldenContentItem
      ## The container rebuilt for it, once its first panel is back.

  PinnedSide = object
    index: int
      ## The side's position in the editor's row.
    root: PinnedNode

var sidePanelsPinned: seq[PinnedSide] = @[]
  ## What `toggleSidePanels` pinned, to bring back on the next toggle.

var placeRestored: proc(config: JsObject)
  ## Where the panel being restored goes; read by `placeRestoredPanel`, the
  ## `unpinPanelTarget` hook (a `nimcall`, so it cannot capture).

proc placeRestoredPanel(layout: GoldenLayout; panel: AutoHidePanel) {.nimcall.} =
  placeRestored(panel.config)

proc editorRow(layout: GoldenLayout): tuple[row, editorColumn: GoldenContentItem] =
  ## The ROW the editor's column sits in — the nearest horizontal container
  ## above the editor pane (found by its scope element, `markPaneScope`): its
  ## other children are the side panels. Nil when the editor has none.
  let editorPane = kdom.document.querySelector(
    cstring"[data-scope-kind='pane'][data-scope-id='editor']")
  if editorPane.isNil:
    return
  proc holdsEditor(item: GoldenContentItem): bool =
    let el = item.toJs.element
    not el.isNil and not el.isUndefined and
      el.contains(editorPane.toJs).to(bool)
  var chain: seq[GoldenContentItem] = @[]
  var item = layout.groundItem
  while not item.isNil and holdsEditor(item):
    chain.add item
    var next: GoldenContentItem = nil
    for c in item.contentItems:
      if holdsEditor(c): next = c
    item = next
  for i in countdown(chain.len - 2, 0):
    if chain[i].toJs.isRow.to(bool):
      return (chain[i], chain[i + 1])

proc sizeOf(item: GoldenContentItem): cstring =
  let size = item.toJs.size
  let unit = item.toJs.sizeUnit
  if size.isUndefined or unit.isUndefined:
    return cstring""
  cstring($size.to(float) & $unit.to(cstring))

proc childrenOf(item: GoldenContentItem): seq[GoldenContentItem] =
  ## A COPY of `item`'s children: pinning removes them from GoldenLayout's
  ## own array (and an emptied container with it) while the walk is on it.
  for i in 0 ..< item.contentItems.len:
    result.add item.contentItems[i]

proc pinTree(layout: GoldenLayout; item: GoldenContentItem; edge: AutoHideEdge;
             parent: PinnedNode): PinnedNode =
  ## Pin every panel under `item`, recording its containers. Nil when
  ## nothing under it could be pinned.
  result = PinnedNode(size: sizeOf(item), parent: parent)
  if item.isComponent or item.isStack:
    result.kind = cstring"stack"
    let comps = if item.isComponent: @[item] else: childrenOf(item)
    let current = if item.isStack: item.getActiveContentItem() else: nil
    for c in comps:
      let before = if autoHideState.isNil: 0 else: autoHideState.panels.len
      let wasActive = c == current
      pinPanel(layout, c, edge)
      if not autoHideState.isNil and autoHideState.panels.len > before:
        if wasActive: result.active = result.panels.len
        result.panels.add autoHideState.panels[^1]
    if result.panels.len == 0:
      return nil
  else:
    result.kind = if item.toJs.isRow.to(bool): cstring"row" else: cstring"column"
    for c in childrenOf(item):
      let child = pinTree(layout, c, edge, result)
      if not child.isNil:
        result.children.add child
    if result.children.len == 0:
      return nil

proc restorePanel(row: GoldenContentItem; at: int; stack: PinnedNode;
                  panel: AutoHidePanel; layout: GoldenLayout) =
  ## Put `panel` back into `stack`, rebuilding the containers above it that
  ## are not back yet: the outermost missing one is added to its rebuilt
  ## parent (or to `row` at `at`), holding the chain down to the panel.
  var missing: seq[PinnedNode] = @[]
  var node = stack
  while not node.isNil and node.live.isNil:
    missing.add node
    node = node.parent
  let host = if node.isNil: row else: node.live
  let index = if node.isNil: min(at, row.contentItems.len)
              else: host.contentItems.len
  placeRestored = proc(config: JsObject) =
    if missing.len == 0:
      discard host.addItem(config.to(js), host.contentItems.len)
      return
    var cfg = config
    for i in 0 ..< missing.len:
      let wrapped = js{"type": missing[i].kind, "content": toJs(@[cfg])}
      if missing[i].size.len > 0: wrapped.size = missing[i].size
      cfg = wrapped
    discard host.addItem(cfg.to(js), index)
  unpinPanel(layout, panel)
  if missing.len > 0 and index < host.contentItems.len:
    var live = host.contentItems[index]
    for i in countdown(missing.len - 1, 0):
      missing[i].live = live
      if i > 0:
        if live.contentItems.len == 0: break
        live = live.contentItems[0]

proc restoreTree(row: GoldenContentItem; at: int; node: PinnedNode;
                 layout: GoldenLayout) =
  if node.kind == cstring"stack":
    for panel in node.panels:
      if autoHideState.isNil or panel notin autoHideState.panels:
        continue   # unpinned (or closed) by hand in the meantime
      restorePanel(row, at, node, panel, layout)
    let live = node.live
    if not live.isNil and live.isStack and node.active < live.contentItems.len:
      live.setActiveContentItem(live.contentItems[node.active])
  else:
    for child in node.children:
      restoreTree(row, at, child, layout)

proc unpinTree(layout: GoldenLayout; node: PinnedNode) =
  ## The fallback when the editor's row is gone: each panel goes back
  ## wherever `unpinPanel` puts it rather than stay pinned.
  for panel in node.panels:
    if not autoHideState.isNil and panel in autoHideState.panels:
      unpinPanel(layout, panel)
  for child in node.children:
    unpinTree(layout, child)

proc toggleSidePanels*(data: Data) =
  ## PLAT-68: `layout.toggle-side-panels` — CUA's `Ctrl+B`, VS Code's Toggle
  ## Side Bar. The sides of the editor's row are pinned to their screen edge
  ## (`auto_hide.pinPanel`: out of the way, a hover away, every panel's state
  ## kept), and the same key puts exactly those panels back, where and as they
  ## were.
  if data.isNil or data.ui.isNil or data.ui.layout.isNil:
    return
  let layout = data.ui.layout
  let (row, editorColumn) = editorRow(layout)
  if sidePanelsPinned.len > 0:
    let pinned = sidePanelsPinned
    sidePanelsPinned = @[]
    let previous = unpinPanelTarget
    try:
      for side in pinned:
        if row.isNil:
          unpinPanelTarget = previous
          unpinTree(layout, side.root)
        else:
          unpinPanelTarget = placeRestoredPanel
          restoreTree(row, side.index, side.root, layout)
    finally:
      unpinPanelTarget = previous
      placeRestored = nil
    return
  if row.isNil:
    return
  # Sides are pinned from the last to the first, so each recorded index is
  # its place in the row once the sides before it are back.
  let sides = childrenOf(row)
  var editorAt = -1
  for i, item in sides:
    if item == editorColumn: editorAt = i
  for i in countdown(sides.len - 1, 0):
    if i == editorAt: continue
    let root = pinTree(layout, sides[i], (if i < editorAt: Left else: Right), nil)
    if not root.isNil:
      sidePanelsPinned.insert(PinnedSide(index: i, root: root), 0)

proc markPaneScope(element: Element; state: GoldenItemState) =
  ## PLAT-68: a GoldenLayout pane is a PANE element of the scope path
  ## (`ui/key_router.desktopScopePath` reads the DOM focus chain): its kind,
  ## in the shared vocabulary's name, and focusable — so a click into its
  ## body focuses it (the browser focuses the nearest focusable ancestor of
  ## what was pressed), and its keys are the pane's.
  let kind =
    if state.isEditor: "editor"
    else:
      let p = paneOfContent(ord(state.content))
      if p.isSome: $p.get else: ""
  if kind.len == 0:
    return
  element.setAttribute(cstring"data-scope-kind", cstring"pane")
  element.setAttribute(cstring"data-scope-id", cstring(kind))
  if element.getAttribute(cstring"tabindex").isNil:
    element.setAttribute(cstring"tabindex", cstring"-1")

proc closeLayoutTab*(data: Data, content: Content, id: int) =
  ## A TAB WITH NO COMPONENT BEHIND IT IS CLOSED, NOT AN ERROR.
  ##
  ## This used to `raise` when `componentMapping[content]` had no entry for
  ## `id`, and its only caller is the `itemDestroyed` layout event — which
  ## GoldenLayout fires from INSIDE `loadLayout`, while it tears the previous
  ## layout down. So the raise did not report a closed tab that could not be
  ## found; it ABORTED THE LOAD, half-way through, leaving whatever GoldenLayout
  ## had built so far on screen.
  ##
  ## Measured on the assembled bundle, three round trips: trip 3's Run reported
  ## `replay: could not load the debugging layout: There is not any component
  ## with the given id.` and the tab sat on the debugger topbar with ZERO
  ## debugger panes; the Stop that followed reported the same message about the
  ## edit layout. The state that produced it is ordinary on the web, where
  ## `createUIComponents` walks `resolvedConfig` once at startup and every pane
  ## a later layout names — Files, VCS, the source tab — therefore has a
  ## GoldenLayout container and no Nim component.
  ##
  ## What remains to do for such a tab is the bookkeeping that is not about the
  ## component: the legacy renderer instance and the open-id register. Both run
  ## below.
  let hasComponent = data.ui.componentMapping[content].hasKey(id)
  if not hasComponent:
    cwarn "layout: closing " & $content & "/" & $id &
      " which has no component; unregistering nothing"

  # Detach the component from the event bus BEFORE it leaves the registry.
  # Dropping the reference alone is not enough: the component's handlers live
  # on its private mediator, which is itself registered as a subscriber of
  # `data.viewsApi`, so a closed panel keeps receiving (and acting on) every
  # event it ever subscribed to.  Re-opening the panel then adds a second
  # live handler, and each closed generation multiplies the effect — this is
  # what made "Add to Scratchpad" append the same value once per generation
  # (#612).  `itemDestroyed` suppresses this path while auto-hide is
  # reparenting a panel, so a pinned panel is never unregistered here.
  if hasComponent:
    let closedComponent = data.ui.componentMapping[content][id]
    if not closedComponent.isNil:
      closedComponent.unregister()

  # A closed diff tab drops its ViewModel and its source-text cache with it, so
  # a re-opened tab starts with no hunk selection, no context expansion and no
  # cached blobs — DR-R5: "Expansion state resets when the tab is closed and
  # does not leak between files."
  if content == Content.UnifiedDiff:
    unified_diff.forgetDocumentSections(id)
    unified_diff.forgetUnifiedDiffTab(tabScopedKey(data.activeSession, id))

  # A closed CI log tab closes its virtual file in the `EditorVM` it rendered
  # from. Left open, that file stayed the active one, so the tab's
  # `activeFileName` (the source identity `SourceVM` reads) named the
  # `ct-ci://` log for good.
  if content == Content.CiLog:
    ci_log_tabs.ciLogTabClosed(id)

  # remove component from registry
  discard jsDelete(data.ui.componentMapping[content][id])

  # remove component renderer instance (only for remaining legacy-backed
  # components, e.g. editor tabs; IsoNim GL components no longer register one)
  let label = convertComponentLabel(content, id)
  renderer.removeLegacyRendererInstance(label)

  # remove component from open components registry from the same content type (if there is any)
  let idx = data.ui.openComponentIds[content].find(id)
  if idx != -1:
    data.ui.openComponentIds[content].delete(idx)

# Track whether the shared (non-GL) global renderers have been initialised.
# Menu/status/session-tab-bar/fixed-search are refreshed directly; the global
# search-results footer placeholder is static and no longer has a Karax stub.
var sharedRenderersInitialised = false

# Coalescing state for the `window.resize` -> menu re-render below.
#
# MODULE level, deliberately, not per `initLayout` call: `initLayout` runs
# once per session (`ui_js.nim` on load, `session_switch.nim` on first
# activation of each new session) and the `resize` listener it installs is
# never removed, so a workspace with N sessions has N listeners.  Holding the
# throttle here means those N listeners still collapse to a single menu
# render per window, instead of N renders per resize event.
var menuResizeRenderPending = false

proc ensureSharedRenderers() =
  ## Set up the shared global chrome elements that live outside individual
  ## session GL containers. Safe to call multiple times — it only acts on the
  ## first invocation.
  if sharedRenderersInitialised:
    return
  sharedRenderersInitialised = true

  renderer.sharedDirectRedraw = proc() =
    if not data.ui.menu.isNil:
      try:
        data.ui.menu.requestMenuRender()
      except:
        cerror "layout: menu redraw failed: " & getCurrentExceptionMsg()
    if not data.ui.status.isNil:
      try:
        data.ui.status.requestStatusRender()
      except:
        cerror "layout: status redraw failed: " & getCurrentExceptionMsg()
    try:
      requestFixedSearchRender()
    except:
      cerror "layout: fixed search redraw failed: " & getCurrentExceptionMsg()
  if not data.ui.menu.isNil:
    discard windowSetTimeout(proc() = data.ui.menu.requestMenuRender(), 0)
  discard windowSetTimeout(proc() = requestFixedSearchRender(), 0)
  # Session tab bar: the menu shell owns the flex-row host and
  # ui/session_tabs.nim creates it defensively for older shells/tests;
  # explicit session/trace mutation sites refresh the direct IsoNim mount.
  discard windowSetTimeout(proc() = requestSessionTabsRender(data), 50)

  if not data.ui.status.isNil:
    discard windowSetTimeout(proc() = data.ui.status.requestStatusRender(), 0)

## The layout shipped with CodeTracer, embedded at compile time.
##
## It is the last-resort fallback for `loadLayoutSafely`: if the persisted
## layout AND its repaired form are both rejected by GoldenLayout, we still
## have to hand `loadLayout` *something*, because everything after it in
## `initLayout` — auto-hide init, the `stateChanged` / `itemDestroyed`
## handlers, standalone panel registration — must still run.  Reading it
## from disk here would need another IPC round trip during startup; the file
## is ~6 KB, so embedding it is cheaper than the mechanism to fetch it.
const bundledDefaultLayoutJson = staticRead("../../config/default_layout.json")

proc tryParseLayoutJson(raw: cstring): js {.importjs:
  """(function(raw) {
    try { return JSON.parse(raw); } catch (error) { return null; }
  })(#)""".}

proc callLoadLayoutUnchecked(layout: GoldenLayout,
                             config: GoldenLayoutResolvedConfig) =
  ## Thin wrapper that calls `loadLayout` as a normal Nim call, so
  ## `loadLayoutOnce` can reference the call site from inside a JS-level
  ## try/catch without emit-level name-resolution issues.  Mirrors
  ## `ui/session_switch.nim`'s `callInitLayoutUnchecked`.
  layout.loadLayout(config)

proc loadLayoutOnce(layout: GoldenLayout, config: GoldenLayoutResolvedConfig,
                    what: cstring): bool =
  ## Apply a config to GoldenLayout, reporting failure instead of propagating
  ## it.  The try/catch is raw JavaScript on purpose: GoldenLayout signals a
  ## rejected config with a native `Error` (`ActiveItemIndex out of range`,
  ## `ConfigurationError`, a `TypeError` from an unknown component type), and
  ## Nim's `except` catches only Nim-derived exceptions — the same reason
  ## `ui/session_switch.nim:97-116` uses this pattern around `initLayout`.
  if config.isNil:
    return false
  {.emit: """
    try {
      `callLoadLayoutUnchecked`(`layout`, `config`);
      `result` = true;
    } catch (e) {
      console.warn("layout: loadLayout rejected " + `what` + ": " +
        (e && e.message ? e.message : String(e)));
      `result` = false;
    }
  """.}

proc loadLayoutSafely(layout: GoldenLayout,
                      initialLayout: GoldenLayoutResolvedConfig): bool
                     {.discardable.} =
  ## Apply the session's layout, degrading rather than aborting.
  ##
  ## A config that GoldenLayout rejects used to throw straight out of
  ## `initLayout`, *after* `data.ui.layout` had been assigned but *before*
  ## auto-hide init, the event handlers and the standalone panels were
  ## installed — a half-initialised, unusable window that reappeared on every
  ## launch because nothing rewrote the offending file (issue #608).
  ##
  ## Three attempts, in decreasing fidelity to what the user arranged:
  ## the saved config, its repaired form, then the bundled default.
  if loadLayoutOnce(layout, initialLayout, cstring"the saved layout"):
    return true

  let repair = repairLayoutConfig(cast[js](initialLayout))
  if repair.ok:
    for issue in repair.issues:
      cwarn "layout: repairing the rejected layout: " & $issue
    if loadLayoutOnce(layout,
                      cast[GoldenLayoutResolvedConfig](repair.config),
                      cstring"the repaired layout"):
      cwarn "layout: restored the saved layout after repairing it"
      return true

  # THE MODE'S DEFAULT, NOT THE RAW BUNDLED TREE.
  #
  # The bundled `default_layout.json` is nobody's layout: it is the input both
  # modes' defaults are derived from, and handing it over verbatim gives an
  # edit session the replay-only panels it has no data for, and a debug session
  # the standing TEST RESULTS and CONSTRAINTS columns that
  # `paneHomesForMode` exists to re-home. A fallback that lands the user in a
  # layout neither mode declares is a third arrangement invented at the worst
  # possible moment.
  let modeDefault = mode_layouts.bundledLayoutForMode(data.ui.mode)
  if not modeDefault.isNil and
      loadLayoutOnce(layout, cast[GoldenLayoutResolvedConfig](modeDefault),
                     cstring"the mode's default layout"):
    cerror "layout: the saved layout could not be restored; " &
      "fell back to the default layout for " & $data.ui.mode
    return true

  # AND ONLY THEN THE BUNDLED TREE, which is worse but is still a workspace.
  let bundled = tryParseLayoutJson(cstring(bundledDefaultLayoutJson))
  if not bundled.isNil and
      loadLayoutOnce(layout, cast[GoldenLayoutResolvedConfig](bundled),
                     cstring"the bundled default layout"):
    cerror "layout: the saved layout could not be restored and neither could " &
      "the default for " & $data.ui.mode & "; fell back to the bundled tree"
    return true

  cerror "layout: no layout config could be applied; " &
    "continuing with an empty GoldenLayout so the rest of the UI still mounts"
  return false

proc persistAutoHideState*() =
  ## Send the current pinned-panel set to the index process, which writes it
  ## to `~/.config/codetracer/auto_hide_state.json`.
  ##
  ## The panels a user pins are REMOVED from the GoldenLayout tree, so they
  ## are not part of the layout config and cannot ride along with it — they
  ## need their own persisted file, and this is the only writer.
  if ipc.isNil or ipc.isUndefined:
    return
  let serialized = serializeAutoHideState()
  if serialized.isNil or serialized.isUndefined:
    return
  ipc.send "CODETRACER::save-auto-hide-state", js{
    state: JSON.stringify(serialized)
  }

var autoHideStateRestored = false
  ## Guards the once-per-process restore in `initLayout`; see the call site.

proc requestSavedAutoHideState(): JsObject =
  ## Read back the auto-hide (pinned panel) state the index process persisted.
  ##
  ## Synchronous on purpose.  The standalone auto-hide panels are registered
  ## on a 500 ms timer whose `findPanelByContent` skip is what keeps a
  ## restored panel from being duplicated, so the restore has to have
  ## happened before `initLayout` returns; an async round trip would make
  ## that a race.  The payload is a few hundred bytes, read once per window.
  ##
  ## Returns `undefined` when there is no saved state, when the IPC bridge is
  ## absent (server builds render without Electron), or when the payload does
  ## not parse — every one of which is an ordinary first-run situation.
  {.emit: """
    `result` = undefined;
    try {
      if (`ipc` && typeof `ipc`.sendSync === 'function') {
        const raw = `ipc`.sendSync("CODETRACER::request-auto-hide-state");
        if (typeof raw === 'string' && raw.length > 0) {
          `result` = JSON.parse(raw);
        }
      }
    } catch (e) {
      console.warn("layout: could not read the saved auto-hide state: " +
        (e && e.message ? e.message : String(e)));
    }
  """.}

# Triage: rename to initGoldenLayout
proc bindLayoutItemForTab(state: GoldenItemState; container: GoldenContainer) =
  ## Give the component this tab belongs to a handle on its GoldenLayout item.
  ##
  ## THE COMPONENT IS THE ONE THE TAB NAMES, not "the most recently opened one
  ## of this content". Both `registerComponent` bodies used to read
  ## `componentMapping[state.content][openComponentIds[state.content][^1]]`,
  ## and that heuristic is wrong in two ways at once:
  ##
  ##   * WITH SEVERAL TABS OF ONE CONTENT it hands every tab's layout item to
  ##     the same component — the last one opened — so the other components end
  ##     up with a stale item or none, and `closeAuxiliaryPanels` then removes
  ##     the wrong pane.
  ##   * WHEN THE LAST OPENED ID HAS NO COMPONENT AT ALL the lookup answers
  ##     `undefined` and the assignment THROWS. Measured on the assembled
  ##     bundle, driving Run and then Stop in a browser: `layout: GoldenLayout
  ##     rejected the edit layout: Cannot read properties of undefined (reading
  ##     'layoutItem')`, thrown from inside `loadLayout` after GoldenLayout had
  ##     already torn the debug layout down and mounted five of the edit
  ##     layout's components. The restore aborted half-way and left the
  ##     workspace EMPTY: no editor, no Files, no VCS, no tabs at all. The
  ##     mode-roundtrip gate saw that as "the editors are writable again"
  ##     failing on every trip — there was no editor pane left to be writable —
  ##     and as a caret that never moved, because there was no source view to
  ##     paint it in.
  ##
  ## `state.id` is the authority the same handler already uses two lines further
  ## down for `Content.UnifiedDiff`, and that `findPanelByContentAndId(
  ## state.content, state.id)` uses above.
  ##
  ## A MISSING COMPONENT IS NAMED RATHER THAN THROWN. A tab can legitimately
  ## exist with no component behind it — `web_replay_host` loads a debugging
  ## layout that declares a retired `Content.Trace` pane and deliberately skips
  ## constructing it — and one such pane must not abort the load of every other.
  if data.ui.openComponentIds[state.content].find(state.id) == -1:
    data.ui.openComponentIds[state.content].add(state.id)

  let similarComponents = data.ui.componentMapping[state.content]
  if not similarComponents.hasKey(state.id):
    cwarn "layout: tab for " & $state.content & "/" & $state.id &
      " has no component; its layout item is not bound"
    return
  let component = similarComponents[state.id]
  if component.isNil:
    cwarn "layout: tab for " & $state.content & "/" & $state.id &
      " maps to a nil component; its layout item is not bound"
    return
  component.layoutItem = cast[GoldenContentItem](container.tab.contentItem)

proc mountPaneForState(state: GoldenItemState; host: Element = nil) =
    ## Mount the pane `state` names into `host` — the `.component-container`
    ## div the caller built — or, without one, into the container carrying
    ## `state.label` as its id in the active tab; creating the pane's
    ## `Component` first if nothing has.
    ##
    ## EXTRACTED FROM `genericUiComponent`'s registration below, which is its
    ## first caller and passes the container it has just built.  It
    ## has a second caller since issue #691: an auto-hide panel restored from
    ## `auto_hide_state.json` never passes through GoldenLayout at all, so the
    ## factory never ran for it and its pane came back blank.  That path
    ## rebuilds the container from the panel's persisted component config
    ## (`auto_hide.instantiatePanelElement`) and then calls THIS, so a restored
    ## pane is mounted by the same dispatch as a GoldenLayout one rather than
    ## by a second copy of it.  A second copy is what
    ## `viewmodel/tests/unit/test_every_mountable_pane_has_a_factory_arm.nim`
    ## exists to prevent: it asserts that every direct-mount `Content` has an
    ## arm HERE, and an arm it cannot see is an arm nobody maintains.
    ##
    ## A `GoldenItemState` suits both callers: GoldenLayout hands one to the
    ## registration, and a restored panel's `config.componentState` IS one —
    ## `pinPanel` builds that object out of a live item's state and
    ## persistence round-trips it as JSON.
    ##
    ## The registration mounts synchronously into the container it built
    ## (Shared-DOM-Front-Ends D4); the auto-hide path reveals the panel — which
    ## reparents the rebuilt host into the docked sidebar or the overlay —
    ## before `onPanelShown` calls this, so the container is found per tab
    ## (`pane_host_lookup.findPaneHost`).
    # Components that still enter the generic GoldenLayout route mount
    # directly into the GoldenLayout container. Editor tabs are built by the
    # separate `editorComponent` registration and never reach here.
    let isDirectMountComponent = state.content in {
      Content.Calltrace,
      Content.State,
      Content.EventLog,
      Content.Build,
      Content.BuildErrors,
      Content.SearchResults,
      Content.Shell,
      Content.CaptionBarProgress,
      Content.TerminalOutput,
      Content.StepList,
      Content.Repl,
      Content.LowLevelCode,
      Content.RequestPanel,
      Content.TraceLog,
      # NS9's two panes. Listed here, and NOT in `editModeHiddenContentIds`,
      # which together is the whole of "both platforms get them": edit mode
      # shows them on the desktop and in a browser from one declaration.
      Content.TestResults,
      Content.Constraints,
      Content.CI,
      Content.CiLog,
      Content.SequenceDiagram,
      Content.ExtensionsPage,
      # PLAT-40: an IsoNim view over the session's `PointListVM`.
      Content.PointList,
      Content.Scratchpad,
      Content.Filesystem,
      Content.CommandPalette,
      Content.VCS,
      Content.UnifiedDiff,
      Content.Verification,
      Content.AgentActivity,
      Content.AgentActivityDeepReview,
      Content.AgentWorkspace,
      # Content.FrameViewer was retired in M3 — the Video Player pane
      # supersedes it.  ``FrameViewerVM`` remains as the data source the
      # Video Player wraps; see ``viewmodel/viewmodels/frame_viewer_vm.nim``.
      Content.PixelHistory,
      Content.CellHistory,
      Content.ShaderDebug,
      Content.VideoPlayer,
      # Value origin (D-119): drawn by `ui/state` through the panel host.
      Content.ValueOrigin,
      # The notification history: drawn by the status component, which
      # owns the notices (`status.renderNotificationPanel`).
      Content.Notifications,
    }

    var containerId: cstring
    containerId = state.label
    let paneHost =
      if not host.isNil: host
      else: cast[Element](findPaneHost(containerId, data.activeSessionIndex))

    if not data.ui.componentMapping[state.content].hasKey(state.id):
      discard data.makeComponent(state.content, state.id)
    if not data.ui.componentMapping[state.content][state.id].isNil:
      let component = data.ui.componentMapping[state.content][state.id]

      if not isDirectMountComponent:
        cwarn "layout: genericUiComponent has no direct mount for " &
          $state.content & " id " & $state.id

      # Polling for the container from a pane's `register` or
      # `initXVMFromSession` loses: on the desktop `register` runs at
      # component-construction time (`types.createUIComponents` in `onInit`),
      # before GoldenLayout builds the container. Measured on 25 Electron
      # session logs (2026-09): the State, Call Trace and Timeline containers
      # were absent at the first retry in all 25, and those panes stayed
      # blank. So every direct-mount pane is mounted from here, where the
      # container is known to exist.
      #
      # The panel host's panes: reached here only for a container rebuilt
      # outside GoldenLayout (an auto-hide panel restored from its saved
      # state), which the factory never saw.
      # A pane whose container is not in the active tab has nothing to mount
      # into here; GoldenLayout's factory mounts it when it builds one.
      if paneHost.isNil:
        cwarn "layout: no container " & $containerId & " for " &
          $state.content & " in the active tab"
      else:
        if state.content in PanelHostKinds:
          ensurePanelMounted(cast[dom_api.Element](paneHost), state.content)

        # CaptionBarProgress: rendered by its IsoNim view directly into the
        # container. Progress and hover mutation paths refresh it explicitly.
        if state.content == Content.CaptionBarProgress:
          mountCaptionBarProgress(
            cast[dom_api.Element](paneHost),
            CaptionBarProgressComponent(component))

        # Notifications: the status component draws the history into every
        # container of the pane on its next render pass.
        if state.content == Content.Notifications:
          if not data.ui.status.isNil: data.ui.status.redraw()

      # ``Content.AgentActivityDeepReview`` has no renderer of its own since
      # AA-1 deleted the roll-up.  The id survives as the review's layout
      # identity for the Agent Activity pillar (see the note on the
      # ``Content`` enum), so a layout persisted by an older build still
      # constructs its component and gets an empty pane; there is nothing to
      # mount into it until AA-2/AA-3 render the session's own content.

      # Content.FrameViewer pane dispatch was retired in M3.  The legacy
      # frame_viewer.nim now only owns the FrameViewerVM bootstrap that
      # other panes (Video Player, Pixel History, Shader Debug) share.

      discard component.afterInit()


proc mountGenericPaneInto(element: Element; state: GoldenItemState) =
  ## Build the pane's `.component-container` inside `element` and mount the
  ## pane `state` names into it. The one mount both layout renderers use: the
  ## GoldenLayout registration of `genericUiComponent` below, and the native
  ## renderer (`ui/native_dock`) for each pane it places.
  let editorLabel = state.label
  element.mountComponentContainer(editorLabel)
  # The layout-renderer performance harness's fixed-content pane
  # (`ui/layout_bench_pane`), only when the harness asked for it.
  if isLayoutBenchPane(state):
    mountLayoutBenchPane(cast[kdom.Element](element.firstChild), state)
    return
  # THE PANEL HOST (Shared-DOM-Front-Ends D4): the container exists now,
  # because it was just built, so the pane is mounted into it now.
  if state.content in PanelHostKinds:
    # The pane's component (its key handling, its legacy state) exists
    # before its view does, as `mountPaneForState` ensured for it.
    if not data.ui.componentMapping[state.content].hasKey(state.id):
      discard data.makeComponent(state.content, state.id)
    discard mountPanel(cast[dom_api.Element](element.firstChild),
                       state.content)
  else:
    # The panes the panel host does not render (the caption bar
    # progress), mounted now into the same container.
    mountPaneForState(state, cast[Element](element.firstChild))

# `editorTabText` and `setEditorTabTitle`, which writes a GoldenLayout editor tab's title as
# text, live in `ui/editor_tab_title`: `ui/editor` sets that title too, and it cannot import
# this module.

proc editorComponentFor(state: GoldenItemState): Component =
  ## THE EDITOR THAT ALREADY OWNS THIS PATH, IF THERE IS ONE. `state.label`
  ## is the tab's full path, and `data.ui.editors` is keyed by exactly that.
  ## When a mode transition destroys the editor pane and a later one rebuilds
  ## it, the component holding the loaded source, the tab info and the live
  ## Monaco instance is STILL in `data.ui.editors` — only its GoldenLayout
  ## container went. Building a second, empty `EditorViewComponent` on a
  ## `componentMapping` miss left an editor pane with no editor in it after
  ## Stop (`ci/test/noir-mode-roundtrip.sh`); reusing the live one carries its
  ## Monaco instance into the new container (`reattachMonacoIfDetached`).
  if data.ui.editors.hasKey(state.label):
    return data.ui.editors[state.label]
  if not data.ui.componentMapping[state.content].hasKey(state.id):
    discard data.makeComponent(state.content, state.id)
  data.ui.componentMapping[state.content][state.id]

proc registerOpenComponent(state: GoldenItemState) =
  ## Record component `state.id` of `state.content` as open, as
  ## `bindLayoutItemForTab` does for a GoldenLayout tab.
  if data.ui.openComponentIds[state.content].find(state.id) == -1:
    data.ui.openComponentIds[state.content].add(state.id)

proc sourceTabShown() =
  ## A source tab is shown, so no CI log of this tab group is the active file.
  ci_log_tabs.sourceTabActivated(
    ci_log_tabs.ciLogTabIds(data.ui.componentMapping[Content.CiLog]))

proc editorTabActivated(editorPath: cstring) =
  ## An editor tab became its stack's active tab (GoldenLayout's
  ## `activeContentItemChanged` on the editor's stack, or the native
  ## renderer's): the editor service, the flow, the generated-code listing
  ## and the tab history follow it.
  sourceTabShown()
  if not data.ui.editors.hasKey(editorPath): return
  cdebug "layout: tab changed: active = " & $editorPath
  data.services.editor.active = editorPath
  let editor = data.ui.editors[editorPath]
  editor.refreshFlowAfterActivation()

  # A GENERATED-CODE LISTING FOLLOWS THE ACTIVE SOURCE TAB.
  # `Generated-Code-Listing.md` §6.2: the leader is the document the
  # user last interacted with, and switching tabs IS that
  # interaction. The line travels with the path because each tab
  # carries its own cursor — a consumer told only the path would
  # keep the previous tab's line under the new tab's name until the
  # user happened to move the caret.
  #
  # Read from the Monaco instance rather than from `tabInfo
  # .viewLine`, which is a scroll target and not a caret: they agree
  # after a jump and diverge the moment a user clicks a line.
  if not editorActiveTabChangedHook.isNil:
    var activeLine = 1
    if not editor.monacoEditor.isNil:
      let position = editor.monacoEditor.getPosition()
      if not position.isNil:
        activeLine = cast[int](position.lineNumber)
    editorActiveTabChangedHook(editorPath, activeLine)
  let tab = EditorViewTabArgs(name: editorPath, editorView: editor.editorView)
  # check if current active tab is newly created or it exists in tab history
  if data.services.editor.tabHistory.find(tab) == -1:
    # if the tab is newly created it needs to be added to history without time limit (immediately)
    data.services.editor.addTabToHistory(tab)
  else:
    # if it is existing (already is in the history), the tab history time limit should expire
    # because existing tab is added to history only if the user keeps it open
    # if the user switch to another tab before the limit expires - the tab should not be added to history
    data.services.editor.eventuallyUpdateTabHistory(tab)

proc editorStackItemActivated(item: GoldenContentItem) =
  ## A tab became the active tab of a stack that holds source or CI log
  ## tabs (GoldenLayout's `activeContentItemChanged`).
  let componentState = item.toConfig().componentState
  case componentState.content.to(Content)
  of Content.EditorView:
    editorTabActivated(componentState.fullPath.to(cstring))
  of Content.CiLog:
    ci_log_tabs.ciLogTabActivated(componentState.id.to(int))
  else:
    discard

proc jsHasActivationWatch(stack: GoldenContentItem): bool {.importjs: "(#.__ctActivationWatched === true)".}
proc jsSetActivationWatch(stack: GoldenContentItem) {.importjs: "#.__ctActivationWatched = true".}

proc watchEditorStackActivation(stack: GoldenContentItem) =
  ## Listens, once per stack, for the stack's active tab changing. Once: an
  ## editor and a CI log tab can share a stack, and a second listener would
  ## activate every tab twice.
  if stack.isNil or jsHasActivationWatch(stack):
    return
  jsSetActivationWatch(stack)
  stack.toJs.on(cstring"activeContentItemChanged") do (event: GoldenContentItem):
    editorStackItemActivated(event)

proc genericTabTitle(state: GoldenItemState): cstring =
  ## A generic pane's tab title, as both layout renderers set it: a diff's
  ## names its target, every other pane its kind's caption.
  if state.content == Content.CiLog:
    let component = data.ui.componentMapping[state.content][state.id]
    if not component.isNil:
      let logComp = CiLogTabComponent(component)
      if not logComp.logUri.isNil and logComp.logUri.len > 0:
        return cstring(ci_panel.ciLogTabTitle($logComp.logUri))
    return cstring"CI LOG"
  if state.content == Content.UnifiedDiff:
    let component = data.ui.componentMapping[state.content][state.id]
    if not component.isNil:
      let diffComp = UnifiedDiffComponent(component)
      if not diffComp.diffTarget.isNil and ($diffComp.diffTarget).startsWith("diff:"):
        let target = ($diffComp.diffTarget)[5 .. ^1]
        if target == "Working Tree":
          return "Diff: Working Tree"
        elif target.startsWith("file:"):
          let filepath = target[5 .. ^1]
          let slashIdx = filepath.rfind('/')
          let baseName = if slashIdx >= 0: filepath[slashIdx + 1 .. ^1] else: filepath
          return cstring("Diff: " & baseName)
        elif target.startsWith("agent-diff:"):
          return cstring"LiveDiff"
        elif target.startsWith("commit:"):
          let commitPart = target[7 .. ^1]
          let colonIdx = commitPart.find(':')
          if colonIdx >= 0:
            let filepath = commitPart[colonIdx + 1 .. ^1]
            let slashIdx = filepath.rfind('/')
            let baseName = if slashIdx >= 0: filepath[slashIdx + 1 .. ^1] else: filepath
            return cstring("Diff: " & baseName & " (" & commitPart[0 ..< min(6, colonIdx)] & ")")
          else:
            return cstring("Diff: " & commitPart[0 ..< min(6, commitPart.len)])
        else:
          return cstring("Diff: " & target)
      else:
        return cstring(convertTabTitle($state.content))
    else:
      return cstring(convertTabTitle($state.content))
  else:
    return cstring(convertTabTitle($state.content))

proc mountNativePane(host: kdom.Element; state: GoldenItemState;
                     item: JsObject) =
  ## The native renderer's mount (`ui/native_dock`): what the GoldenLayout
  ## registrations of `editorComponent` and `genericUiComponent` do when they
  ## mount a pane, into the `lm_content` element the renderer made for it,
  ## and what their `tab` handlers do (`bindLayoutItemForTab`): the component
  ## gets the pane's item.
  let element = cast[Element](host)
  markPaneScope(element, state)
  registerOpenComponent(state)
  # An unpin (`auto_hide.unpinPanel`): the pinned pane's live content moves
  # into the new pane, as both registrations move it.
  let panel = if not autoHideState.isNil: autoHideState.findPanelByContentAndId(state.content, state.id) else: nil
  let isReparenting = not panel.isNil and not panel.liveElement.isNil and
    (data.ui.isReparenting or state.isReparenting)
  {.emit: """
  if (`state`) {
    delete `state`.isReparenting;
  }
  """.}
  if isReparenting:
    element.innerHTML = cstring""
    while panel.liveElement.childNodes.len > 0:
      element.appendChild(panel.liveElement.childNodes[0])
    releaseReparentedPanel(panel)
    dispatchLayoutUpdated()
    if state.isEditor and state.content == Content.EditorView:
      let component = editorComponentFor(state)
      if not component.isNil:
        component.layoutItem = cast[GoldenContentItem](item)
    elif data.ui.componentMapping[state.content].hasKey(state.id):
      let component = data.ui.componentMapping[state.content][state.id]
      if not component.isNil:
        component.layoutItem = cast[GoldenContentItem](item)
    return
  if state.isEditor and state.content == Content.EditorView:
    element.mountComponentContainer(cstring(fmt"editorComponent-{state.id}"))
    let component = editorComponentFor(state)
    if not component.isNil:
      component.layoutItem = cast[GoldenContentItem](item)
      EditorViewComponent(component).renderTopLevelEditorDirect(
        cast[dom_api.Element](element.firstChild))
  else:
    mountGenericPaneInto(element, state)
    if data.ui.componentMapping[state.content].hasKey(state.id):
      let component = data.ui.componentMapping[state.content][state.id]
      if not component.isNil:
        component.layoutItem = cast[GoldenContentItem](item)

proc notOnNativeRenderer(what: string): proc (ev: kdom.Event) =
  ## A tab menu entry whose behaviour comes with a later slice of the native
  ## renderer: it is listed as on GoldenLayout, and says so when chosen.
  result = proc (ev: kdom.Event) =
    cwarn cstring("layout: " & what & " is not done by the native layout " &
      "renderer yet")

proc addNativeTabMenu(tab: kdom.Element; item: JsObject) =
  ## `addPanelTransferContextMenu`'s menu on a native tab: the same entries in
  ## the same order. Pinning pins the pane to that edge, Close closes it and
  ## the "Send to" entries move it to another window (PLAT-104 S7);
  ## maximising comes with zoom (S8) and reports that until then.
  setPressMenu(cast[JsObject](tab), proc(event: JsObject): bool =
    let x = event.clientX.to(int)
    let y = event.clientY.to(int)
    var items = @[
      ContextMenuItem(name: cstring"Pin to Left", hint: cstring"",
        handler: proc(ev: kdom.Event) =
          pinPanel(nil, cast[GoldenContentItem](item), AutoHideEdge.Left)),
      ContextMenuItem(name: cstring"Pin to Bottom", hint: cstring"",
        handler: proc(ev: kdom.Event) =
          pinPanel(nil, cast[GoldenContentItem](item), AutoHideEdge.Bottom)),
      ContextMenuItem(name: cstring"Pin to Right", hint: cstring"",
        handler: proc(ev: kdom.Event) =
          pinPanel(nil, cast[GoldenContentItem](item), AutoHideEdge.Right)),
      ContextMenuItem(name: cstring"Close", hint: cstring"",
        handler: proc(ev: kdom.Event) =
          discard item.remove()),
      ContextMenuItem(name: cstring"Maximise container", hint: cstring"",
        handler: notOnNativeRenderer("maximising a container"))
    ]
    when not defined(ctWeb):
      let session = data.activeSession
      let tabId = if session.isNil: 0 else: int(session.id)
      let replayId = if session.isNil: -1 else: session.replayId
      # The pane leaves through its item, `toConfig()` and
      # `parent.removeChild`, as on GoldenLayout (`detachAndSendPanel`).
      let sendTo = buildSendToWindowMenuItems(cast[GoldenContentItem](item),
        tabId, replayId, knownOtherWindows)
      showContextMenu(items & sendTo, x, y)
      proc refreshWindows() {.async.} =
        knownOtherWindows = await requestWindowList()
      discard refreshWindows()
    else:
      showContextMenu(items, x, y)
    true)

proc decorateNativeTab(tab: kdom.Element; state: GoldenItemState;
                       item: JsObject) =
  ## What the GoldenLayout registrations' `tab` handlers give a tab, on a tab
  ## the native renderer made: the title (`Tab.setTitle` writes the text into
  ## `lm_title` and the full title on the tab), the tab menu, the pane marker
  ## and the pin button, which pins the pane to the left edge; and for an
  ## editor's tab, the editor's stack as the active editor panel. What a press
  ## on the tab does is its operation's (`native_dock.wireTab`,
  ## `nativeTabPressed`), not a listener here.
  let title = cast[kdom.Element](tab.toJs.querySelector(cstring".lm_title"))
  let isEditor = state.isEditor and state.content == Content.EditorView
  let full =
    if isEditor: state.label
    else: genericTabTitle(state)
  tab.setAttribute(cstring"title", full)
  if not title.isNil:
    title.textContent = if isEditor: editorTabText(state.label) else: full
  addNativeTabMenu(tab, item)
  if isEditor:
    let panel = cast[GoldenContentItem](item.parent)
    data.ui.activeEditorPanel = panel
    for view, _ in data.ui.editorPanels:
      data.ui.editorPanels[view] = panel
  else:
    markPanelTab(tab.toJs, state.content)
    # The pane a tab drag starts from, for the drag-to-pin listener
    # (`setupDragToPinListeners`): set on a press, as the generic
    # registration's tab handler sets it; an editor's tab never sets it.
    let pressed = cast[GoldenContentItem](item)
    tab.addEventListener(cstring"mousedown", proc(ev: kdom.Event) =  # ir1-gate: gesture (the tab drag)
      activeDraggedItem = pressed)
  let pinned = cast[GoldenContentItem](item)
  injectPinButton(tab.toJs, proc() =
    pinPanel(nil, pinned, AutoHideEdge.Left))

proc nativePaneClosed(host: kdom.Element; state: GoldenItemState) =
  ## A pane the native renderer closed: GoldenLayout's `itemDestroyed`
  ## handler's work (`wireGoldenLayoutEvents`) and the component container's
  ## `destroy` (its panels disposed with it).
  if not host.isNil:
    disposePanelsIn(cast[dom_api.Element](host))
  if not data.ui.isNil and data.ui.isReparenting:
    # A pin moving the pane to an edge strip, not a close (`itemDestroyed`
    # is suppressed the same way).
    return
  if state.isEditor:
    let id = state.fullPath
    if data.services.editor.open.hasKey(id):
      data.closeEditorTab(id)
  data.closeLayoutTab(state.content, state.id)
  data.ui.saveLayout = true
  dispatchLayoutUpdated()

proc nativeTabPressed(host: kdom.Element; state: GoldenItemState) =
  ## A press on a native tab activated its pane (`layout.activate-tab`): what
  ## the editor registration's tab `click` handler does on GoldenLayout — the
  ## file becomes the active editor and its flow is refreshed, now and after
  ## the layout has settled.
  if not (state.isEditor and state.content == Content.EditorView):
    return
  let editorPathForTab = state.label
  if data.ui.editors.hasKey(editorPathForTab):
    let editor = data.ui.editors[editorPathForTab]
    data.services.editor.active = editorPathForTab
    editor.refreshFlowAfterActivation()
    discard setTimeout(proc() =
      editor.refreshFlowAfterActivation()
    , 250)
    discard setTimeout(proc() =
      editor.refreshFlowAfterActivation()
    , 1000)

proc nativePaneActivated(host: kdom.Element; state: GoldenItemState) =
  ## A pane became its stack's active tab on the native renderer: for an
  ## editor's file, what the editor stack's `activeContentItemChanged`
  ## handler does.
  if state.content == Content.EditorView and state.isEditor:
    editorTabActivated(state.fullPath)
  elif state.content == Content.CiLog:
    ci_log_tabs.ciLogTabActivated(state.id)

const PaneFrameRem* = 0.25
  ## The thickness of the gap between two panes, in `rem`: `PANE_FRAME` in
  ## `styles/components/golden_layout.styl`, which the stylesheet forces on
  ## every `.lm_splitter` over the inline size GoldenLayout writes. Change
  ## one, change the other.

proc goldenLayoutSplitterSize*(fontSize: int): float =
  ## The splitter thickness in CSS pixels at root font size `fontSize`: what
  ## GoldenLayout's `dimensions.borderWidth` has to be for its arithmetic to
  ## match what the stylesheet draws (`PaneFrameRem`).
  float(fontSize) * PaneFrameRem

proc applyGoldenLayoutSplitterSize*(layout: GoldenLayout; fontSize: int) =
  ## Tell GoldenLayout how thick its splitters are at root font size
  ## `fontSize`. Call it whenever the root font size changes, before
  ## `updateSize`.
  ##
  ## WHY: a row divides its width among its children after subtracting one
  ## `borderWidth` per splitter, and lays children and splitters out as
  ## `float: left` boxes. The stylesheet sizes the splitter in `rem`, so a
  ## zoom (`ui_js.updateLayout` changes the root font size) thickens every
  ## splitter while GoldenLayout still budgets the old pixel value. The
  ## children then add up to more than the row, and the last float wraps
  ## onto a line below the row, outside the window: the panes on the right
  ## of the layout disappeared on the first Ctrl+=.
  ##
  ## `dimensions.borderWidth` covers rows and columns made from now on. The
  ## live ones read it once, in their constructor
  ## (`RowOrColumn._splitterSize`, golden-layout 2.6.0
  ## `src/ts/items/row-or-column.ts`), and GoldenLayout has no public setter,
  ## so that field is written here; their `Splitter`s keep the same number
  ## (`_size`) for consistency, though they only read it when constructed.
  ##
  ## Total: a nil layout, or one that is not initialised yet, is left alone,
  ## and a failure is logged instead of ending the zoom.
  if layout.isNil:
    return
  let size = goldenLayoutSplitterSize(fontSize)
  {.emit: """
  try {
    var lm_ = `layout`;
    if (lm_.layoutConfig && lm_.layoutConfig.dimensions) {
      lm_.layoutConfig.dimensions.borderWidth = `size`;
    }
    var pending_ = lm_.groundItem ? [lm_.groundItem] : [];
    while (pending_.length > 0) {
      var item_ = pending_.pop();
      if (!item_) { continue; }
      if (typeof item_._splitterSize === 'number') {
        item_._splitterSize = `size`;
        var splitters_ = item_._splitter || [];
        for (var s_ = 0; s_ < splitters_.length; s_++) {
          if (splitters_[s_]) { splitters_[s_]._size = `size`; }
        }
      }
      var kids_ = item_.contentItems || [];
      for (var k_ = 0; k_ < kids_.length; k_++) { pending_.push(kids_[k_]); }
    }
  } catch (e) {
    console.warn('layout: could not apply the splitter size: ' +
      (e && e.message ? e.message : String(e)));
  }
  """.}

proc updateNativeLayoutSize*() =
  ## The native renderer's `updateSize`, for the places that call
  ## GoldenLayout's (`ui_js`); nothing under GoldenLayout.
  let dock = nativeDockOf(data)
  if not dock.isNil:
    dock.updateSize()

when not defined(ctWeb):
  proc windowHasTab(sessionId: int): bool =
    ## Whether this window has the tab a pane from another window is for
    ## (`panel_transfer.registerPanelAttachHandler`); a pane for another tab
    ## is refused, on either renderer.
    for session in data.sessions:
      if not session.isNil and int(session.id) == sessionId:
        return true
    false

proc initNativeLayout(root: kdom.Element;
                      initialLayout: GoldenLayoutResolvedConfig): bool =
  ## The `layoutRenderer: native` path (`ui/layout_renderer_flag`): draw the
  ## layout with the shared docking core's renderer (`ui/native_dock`) instead
  ## of GoldenLayout. False when that renderer cannot draw the layout; the
  ## caller then sets GoldenLayout up as usual, so the window is never blank.
  let dock = newNativeDock(root, initialLayout.toJs, mountNativePane,
                           decorateNativeTab)
  if dock.isNil:
    cwarn "layout: the native layout renderer cannot draw this layout; " &
      "using GoldenLayout"
    return false
  dock.closed = nativePaneClosed
  dock.activated = nativePaneActivated
  dock.tabPressed = nativeTabPressed
  data.ui.nativeDock = dock
  dock.render()
  # Resized where GoldenLayout would be (`NativeDock.updateSize`); the
  # auto-hide docks ask through this hook, as they ask GoldenLayout through
  # `autoHideLayout`.
  nativeLayoutUpdateSize = proc() = dock.updateSize()
  # A pane sent from another window ("Send to: <window>") is placed as
  # GoldenLayout's `handlePanelAttach` places it: `addItem` on the top item,
  # at index 0, the binding's default index (`types.GoldenContentItem.addItem`;
  # GoldenLayout's own default is the end) (PLAT-104 S7). Desktop only, as on
  # GoldenLayout.
  when not defined(ctWeb):
    registerPanelAttachHandler(proc(config: JsObject) =
      let state = cast[GoldenItemState](config.componentState)
      if state.isNil:
        cwarn "panel_transfer: a pane arrived without its state"
        return
      let kind = paneOfContent(ord(state.content))
      if kind.isNone:
        cwarn "panel_transfer: the native layout renderer has no pane for '" &
          $config.title.to(cstring) & "'"
        return
      let title = if config.title.isNil or config.title.isUndefined: cstring""
                  else: config.title.to(cstring)
      discard dock.restorePane(state, kind.get, atStart = true, title = title),
      windowHasTab)
  true

proc initGoldenLayout(root: kdom.Element;
                      initialLayout: GoldenLayoutResolvedConfig): GoldenLayout =
  ## The GoldenLayout half of `initLayout`: create GoldenLayout in `root`,
  ## register its components and load `initialLayout` into it.
  var layout = newGoldenLayout(
    cast[JsObject](root),
    proc() = (cdebug "layout: component binded"),
    proc() = (cdebug "layout: component unbinded")
  )

  # EMPTY THE STACK HEADER'S CONTROL BAR, AND STOP RESERVING WIDTH FOR IT.
  #
  # `b31dbcc0` removed the stack-header three-dots dropdown — every command it
  # carried is on the tab's right-click menu (`addPanelTransferContextMenu`),
  # and it cost 1.7em of header width per stack. It deleted BOTH halves: the
  # Nim that built it and the `.layout-buttons-container` rule in
  # `shared_widgets.styl`. The merge `69e881ca` then resurrected the Nim half
  # alone — both its parents have zero occurrences of
  # `layout-buttons-container` in this file, the merge result has four — so an
  # empty, unstyled `div.layout-buttons-container` was still being appended
  # into `section.lm_tabs` on every stack. Measured on the shipped build
  # (`1a427e3e`, noirstudio.dev): it is a 0x0 flex child of a strip whose
  # `gap` is 0.25em, so it still bought a full gap. With one tab that gap sat
  # at the end of the strip — the 4px of "awkward empty space" — and once
  # GoldenLayout re-appended the tabs around it, it landed between the first
  # and second tab, which is why exactly one inter-tab gap measured 8px while
  # every other measured 4px.
  #
  # It also defeated `golden_layout.styl`'s `.lm_tab.lm_active:last-child`
  # rules: the stray div, not the last tab, was `:last-child`, so the
  # connector curve that is meant to be switched off at the panel's edge was
  # drawn anyway.
  #
  # This finishes the removal. The control bar is still emptied — GL's own
  # maximise/popout/close buttons are not part of this design — but the width
  # GL reserves for controls is now zeroed to match. `tabControlOffset`
  # defaults to 10px and is subtracted in `Header._updateTabSizes`:
  #
  #     availableWidth = header.offsetWidth - controls.offsetWidth - tabControlOffset
  #
  # while `golden_layout.styl` gives `.lm_tab` `flex: 1`, so the tabs always
  # expand to fill the whole strip. The measured total therefore always
  # exceeded `availableWidth` by that reserved 10px, and `tabOverlapAllowance`
  # defaults to 0, which makes the guard `overlap < tabOverlapAllowance`
  # unsatisfiable — so EVERY non-active tab was moved to
  # `ul.lm_tabdropdown_list`. That list is `display: none`, and the
  # `.lm_tabdropdown` button that opens it lives in the control bar this
  # handler empties, so an exiled tab was invisible AND unreachable.
  #
  # That is the whole of "the VCS panel is not drawn in the tab bar next to
  # FILES": `default_layout.json` puts Filesystem and VCS in one stack, and
  # VCS — the non-active one — was exiled at layout load. Measured on the
  # shipped build it was present in the DOM at 0x0 inside the hidden list. It
  # "shows up when I unpin FILES" because pinning removes FILES from the
  # stack, leaving VCS as the sole and therefore active tab, and an active tab
  # is never exiled. The same exile is why a panel dropped onto an existing
  # tab bar does not appear.
  #
  # The offset is zeroed per stack rather than only in the bundled layout
  # settings because a user's SAVED layout file carries its own `settings`
  # block, written before `tabControlOffset` was set there, and would
  # otherwise keep GoldenLayout's 10px default forever.
  layout.on(cstring"stackCreated") do (ev: Event):
    let controlsContainer = ev.toJs.target.element.childNodes[0].childNodes[1]

    while cast[kdom.Element](controlsContainer).childNodes.len() > 0:
      controlsContainer.removeChild(controlsContainer.childNodes[0])

    # Bracket access, not dot access: `_tabControlOffset` begins with an
    # underscore and Nim's lexer rejects that as an identifier.
    let header = ev.toJs.target.header
    if not header.isNil and not header.isUndefined:
      header[cstring"_tabControlOffset"] = toJs(0)
      # Even with the offset at 0, a strip too narrow for its tabs' icons
      # (a pin and an × each) still sent tabs to that hidden list: CI in a
      # 1400px window, FILES and CI in a 1000px one.  `ui/tab_fit` now keeps
      # every tab in the strip and turns a squeezed one into a "⋯" (D-122).
      keepEveryTab(header)

  data.ui.layout = layout
  data.ui.layoutConfig = cast[GoldenLayoutConfigClass](window.toJs.LayoutConfig)
  data.ui.contentItemConfig = cast[GoldenLayoutItemConfigClass](window.toJs.ItemConfig)

  # A CONTRIBUTED PANE (`desktop_panes.PluginPaneComponent`): an installed
  # plugin's pane, drawn from the tree its plugin pushed. Registered on every
  # layout, so a saved layout that holds one loads whether or not its plugin
  # is running now (the pane then says why it is empty).
  layout.registerComponent(cstring"pluginPaneComponent") do (container: GoldenContainer, state: GoldenItemState):
    mountPluginPane(container.toJs, state.toJs)

  layout.registerComponent(cstring"editorComponent") do (container: GoldenContainer, state: GoldenItemState):
    if state.label.len == 0:
      return

    let componentLabel = cstring(fmt"editorComponent-{state.id}")
    var element = cast[Element](container.getElement())
    markPaneScope(element, state)

    let panel = if not autoHideState.isNil: autoHideState.findPanelByContentAndId(state.content, state.id) else: nil
    let isReparenting = not panel.isNil and not panel.liveElement.isNil and (data.ui.isReparenting or state.isReparenting)

    cdebug "[EDITOR_REG] label=" & $state.label & " content=" & $state.content & " id=" & $state.id & " panelIsNil=" & $(panel.isNil) & " liveElIsNil=" & $(if panel.isNil: true else: panel.liveElement.isNil) & " uiIsRep=" & $(data.ui.isReparenting) & " stateIsRep=" & $(state.isReparenting) & " isReparenting=" & $isReparenting

    # Clean up the transient reparenting property from state so it is not saved to the layout database.
    {.emit: """
    if (`state`) {
      delete `state`.isReparenting;
    }
    """.}

    if isReparenting:
      cdebug "[EDITOR_REG] Reparenting: liveElement childNodes.len=" & $(panel.liveElement.childNodes.len)
      element.innerHTML = cstring""
      while panel.liveElement.childNodes.len > 0:
        element.appendChild(panel.liveElement.childNodes[0])
      cdebug "[EDITOR_REG] Reparenting completed. element childNodes.len=" & $(element.childNodes.len)
      # The editor is a layout pane again, so it leaves the strip — see
      # `releaseReparentedPanel` for what skipping this used to do.
      releaseReparentedPanel(panel)
      dispatchLayoutUpdated()
    else:
      cdebug "[EDITOR_REG] Regular mount (non-reparenting)"
      element.mountComponentContainer(componentLabel)

    container.on(cstring"tab") do (tab: GoldenTab):
      data.ui.saveLayout = true
      #componentMapping -> all registered components in data
      #content -> enum {TERMINAL, TRACELOG etc..}
      bindLayoutItemForTab(state, container)

      tab.setTitle(state.label)

      # `textContent`, not `innerHTML`: this label is a native absolute path,
      # and a path is not markup.  Written as markup, a source file under a
      # directory named `<img src=x onerror=...>` executes in the Electron
      # renderer the moment its tab is drawn.
      setEditorTabTitle(tab.titleElement, state.label)

      let editorPathForTab = state.label
      tab.element.addEventListener(cstring"click", proc(event: JsObject) =
        if data.ui.editors.hasKey(editorPathForTab):
          let editor = data.ui.editors[editorPathForTab]
          data.services.editor.active = editorPathForTab
          editor.refreshFlowAfterActivation()
          discard setTimeout(proc() =
            editor.refreshFlowAfterActivation()
          , 250)
          discard setTimeout(proc() =
            editor.refreshFlowAfterActivation()
          , 1000))

      data.ui.activeEditorPanel = cast[GoldenContentItem](tab.contentItem.parent)

      # get latest editorPanel
      let editorPanel = data.viewerPanel()

      if not editorPanel.isNil:
        # set all editor view types panels to latest editorPanel
        for view, nilPanel in data.ui.editorPanels:
          data.ui.editorPanels[view] = editorPanel

        # setup active editor panel: used for switch/closing active tab actions: ctrl-tab/ctrl-w and other shortcuts(configurable)
          data.ui.activeEditorPanel = editorPanel

        if data.ui.openComponentIds[state.content].len == 1:
          watchEditorStackActivation(editorPanel)

      # M21: Attach "Send to Window" context menu to the tab.
      addPanelTransferContextMenu(tab, cast[GoldenContentItem](tab.contentItem))
      let editorContentItem = cast[GoldenContentItem](tab.contentItem)
      injectPinButton(tab.element, proc() =
        pinPanel(cast[GoldenLayout](layout), editorContentItem, AutoHideEdge.Left))

    let panelObj = if not autoHideState.isNil: autoHideState.findPanelByContentAndId(state.content, state.id) else: nil
    let isReparentingObj = isReparenting

    if not isReparentingObj:
      # THE EDITOR IS MOUNTED HERE, NOW, into the container just built
      # (Shared-DOM-Front-Ends D4) — not after a timer, and not by looking the
      # container up by id later.
      #
      # The editor that already owns this path, if there is one
      # (`editorComponentFor`).
      let component = editorComponentFor(state)

      if not component.isNil:
        EditorViewComponent(component).renderTopLevelEditorDirect(
          cast[dom_api.Element](element.firstChild))

  layout.registerComponent(cstring"genericUiComponent") do (container: GoldenContainer, state: GoldenItemState):
    if state.label.len == 0:
      return
    let editorLabel = state.label
    var element = cast[Element](container.getElement())
    markPaneScope(element, state)

    let panel = if not autoHideState.isNil: autoHideState.findPanelByContentAndId(state.content, state.id) else: nil
    let isReparenting = not panel.isNil and not panel.liveElement.isNil and (data.ui.isReparenting or state.isReparenting)

    cdebug "[GENERIC_REG] label=" & $state.label & " content=" & $state.content & " id=" & $state.id & " panelIsNil=" & $(panel.isNil) & " liveElIsNil=" & $(if panel.isNil: true else: panel.liveElement.isNil) & " uiIsRep=" & $(data.ui.isReparenting) & " stateIsRep=" & $(state.isReparenting) & " isReparenting=" & $isReparenting

    # Clean up the transient reparenting property from state so it is not saved to the layout database.
    {.emit: """
    if (`state`) {
      delete `state`.isReparenting;
    }
    """.}

    if isReparenting:
      cdebug "[GENERIC_REG] Reparenting: liveElement childNodes.len=" & $(panel.liveElement.childNodes.len)
      element.innerHTML = cstring""
      while panel.liveElement.childNodes.len > 0:
        element.appendChild(panel.liveElement.childNodes[0])
      cdebug "[GENERIC_REG] Reparenting completed. element childNodes.len=" & $(element.childNodes.len)

      # The pane is a layout pane again, so it leaves the strip.
      releaseReparentedPanel(panel)

      dispatchLayoutUpdated()
    else:
      cdebug "[GENERIC_REG] Regular mount (non-reparenting)"
      mountGenericPaneInto(element, state)

    # Whatever pane is still inside this container when GoldenLayout destroys
    # it is disposed with it (a reparented pane has already moved out).
    container.on(cstring"destroy") do ():
      disposePanelsIn(cast[dom_api.Element](element))

    container.on(cstring"tab") do (tab: GoldenTab):
      # prepare layout to be saved on upcoming stateChanged event
      data.ui.saveLayout = true

      # add contentItem to the component this tab names, and register the id as
      # open — both in `bindLayoutItemForTab`, which the editor registration
      # above shares.
      bindLayoutItemForTab(state, container)

      tab.setTitle(genericTabTitle(state))

      # M21: Attach "Send to Window" context menu to the tab.
      addPanelTransferContextMenu(tab, cast[GoldenContentItem](tab.contentItem))
      let genericContentItem = cast[GoldenContentItem](tab.contentItem)
      markPanelTab(tab.element, state.content)
      injectPinButton(tab.element, proc() =
        pinPanel(cast[GoldenLayout](layout), genericContentItem, AutoHideEdge.Left))
      if state.content == Content.CiLog:
        # A CI log tab can open in a stack no editor has been in, and the
        # stack's active tab is what makes its log the active file.
        watchEditorStackActivation(cast[GoldenContentItem](tab.contentItem.parent))
      if state.content == Content.LowLevelCode:
        let curSession = panelSession()
        if not curSession.isNil and not curSession.lowLevelCodeVM.isNil:
          syncLowLevelTabChrome(tab.element, curSession.lowLevelCodeVM)

      let tabEl = cast[Element](tab.element)
      if not tabEl.isNil:
        tabEl.addEventListener(cstring"mousedown", proc(ev: Event) =  # ir1-gate: gesture (the tab drag)
          activeDraggedItem = genericContentItem
        )


  # NEVER call `loadLayout` directly here: a config GoldenLayout rejects
  # throws a native JS Error that Nim cannot catch, which would abort the
  # rest of this proc (auto-hide, event handlers, standalone panels) and
  # leave a half-initialised window — issue #608.
  loadLayoutSafely(layout, initialLayout)
  enforceMinStackWidth(layout)

  # M21: Register IPC handler for receiving panels from other windows.
  # Desktop only: a web build has no second window to receive a pane FROM, so
  # there is no event to handle. See this file's `panel_transfer` import.
  when not defined(ctWeb):
    registerPanelAttachHandler(layout, windowHasTab)
  layout

proc wireGoldenLayoutEvents(layout: GoldenLayout) =
  ## The GoldenLayout half of `initLayout`'s last step: what happens when
  ## GoldenLayout reports a change of its arrangement.
  # THE SHUTDOWN SEAM. `renderer.saveCurrentLayoutConfig` runs on
  # `beforeunload` and cannot reach `mode_layouts` (the import runs the other
  # way), so it calls this. Assigned here, beside the layout it is about, and
  # only once a layout exists to snapshot.
  persistModeLayoutHook = proc(d: Data) =
    mode_layouts.rememberModeLayout(d, d.ui.mode)

  layout.on(cstring"stateChanged") do (event: js):
    cdebug "layout event: stateChanged"
    # enforceMinStackWidth is intentionally NOT called here: calling it on
    # every stateChanged (including window resize from browser zoom) causes GL
    # to fire another stateChanged when item.minSize is mutated, which then
    # saves the layout with wrong proportions (75% of original instead of
    # 100%). Min sizes are set once after loadLayout and re-applied only after
    # panels are explicitly added (see below).

    # check if only one tab is left and prevent user from close/drag it
    # groundItem.contentItems can be empty during loadLayout/swapLayout
    # (GL2 defers stateChanged via rAF, so it can fire after the old tree
    # is destroyed but before the new one is built).
    if data.ui.layout.groundItem.contentItems.len > 0:
      let mainContainer = data.ui.layout.groundItem.contentItems[0]
      if mainContainer.contentItems.len == 1 and
        mainContainer.contentItems[0].isStack and
        mainContainer.contentItems[0].contentItems.len == 1 and
        mainContainer.contentItems[0].contentItems[0].isComponent:
        mainContainer.contentItems[0].contentItems[0]
          .tab.element.style.pointerEvents = cstring"none"
      else:
        let tabElements = jqAll(".lm_tab")
        for element in tabElements:
          element.style.pointerEvents = cstring"auto"
    if not data.ui.layout.isNil and data.ui.saveLayout:
      data.ui.resolvedConfig = data.ui.layout.saveLayout()
      # Strip minSize/minSizeUnit from every component before persisting:
      # enforceMinStackWidth writes these onto live items and GL serializes
      # them back; if they reach the saved JSON, GL enforces them on the next
      # load which causes panels to overflow (and disappear) when zoomed in.
      {.emit: """
        (function stripMinSizes(node) {
          if (!node) return;
          if (typeof node.minSize !== 'undefined') delete node.minSize;
          if (typeof node.minSizeUnit !== 'undefined') delete node.minSizeUnit;
          if (Array.isArray(node.content)) node.content.forEach(stripMinSizes);
        })(`data`.ui.resolvedConfig);
      """.}
      data.saveConfig(data.ui.layoutConfig.fromResolved(data.ui.resolvedConfig))
      # AND INTO THE CURRENT MODE'S OWN CELL AND STORE.
      #
      # `saveConfig` above is the DESKTOP's persistence: it sends the layout to
      # the index process, which picks the file by mode. A browser has no index
      # process, so before this line a web user's arrangement reached nothing
      # that survived the tab — every drag was forgotten by the next reload,
      # and "saved between sessions" was true of one platform.
      #
      # It is also what keeps the register current between switches. Without
      # it, `applyModeLayout` would snapshot the live layout at the moment of
      # the switch and that would be enough — but only for a session that
      # switches. A user who arranges Edit mode and reloads without ever
      # entering Debug mode has made an arrangement that nothing recorded.
      #
      # `data.ui.mode` is the right mode to read HERE, unlike at a transition:
      # this fires on a user gesture in a settled session, so the layout on
      # screen is by definition the current mode's.
      mode_layouts.rememberModeLayout(data, data.ui.mode)
      data.ui.saveLayout = false

      # Persist auto-hide panel state alongside the GL layout config.
      # It travels on its own IPC channel and lands in its own file because
      # a pinned panel is precisely a panel the GoldenLayout config no
      # longer contains.  `autoHideState.onChanged` writes it too — this
      # call additionally covers changes that never reach that hook, such
      # as a resized overlay.
      persistAutoHideState()

    dispatchLayoutUpdated()

  # A TAB PRESSED WHILE IT IS ALREADY ITS STACK'S SHOWN TAB changes no
  # stack's active tab, so `activeContentItemChanged` is silent; GoldenLayout
  # 2.6 still focuses it (`Tab.notifyFocus` -> `Stack.setActiveComponentItem
  # (item, true)` -> `setFocusedComponentItem` -> `ComponentItem.setFocused`),
  # and that emits the bubbling `focus` this hears. It is how a CI log shown
  # in one stack becomes the active file again after a source tab of another
  # stack was shown. A source tab here only clears the CI logs: on a press
  # that does change the shown tab, `focus` follows the stack's
  # `activeContentItemChanged`, which already ran `editorTabActivated`, and a
  # second run would count the tab in the tab history twice. Neither handler
  # activates or focuses a GoldenLayout item, so they cannot feed each other.
  layout.on(cstring"focus") do (event: js):
    let target = cast[GoldenContentItem](event.target)
    if target.isNil or not target.isComponent:
      return
    let state = cast[GoldenItemState](target.toConfig().componentState)
    if state.isNil:
      return
    if state.content == Content.CiLog:
      ci_log_tabs.ciLogTabActivated(state.id)
    elif state.content == Content.EditorView:
      sourceTabShown()

  layout.on(cstring"stackCreated") do (event: js):
    cdebug "layout event: stackCreated"

    # prepare layout to be saved on upcoming stateChanged event
    data.ui.saveLayout = true

  layout.on(cstring"columnCreated") do (event: js):
    cdebug "layout event: columnCreated"

    # prepare layout to be saved on upcoming stateChanged event
    data.ui.saveLayout = true

  layout.on(cstring"rowCreated") do (event: js):
    cdebug "layout event: rowCreated"

    # prepare layout to be saved on upcoming stateChanged event
    data.ui.saveLayout = true

  layout.on(cstring"itemDestroyed") do (event: js):
    cdebug "layout event: itemDestroyed"
    if data.ui.isNil or data.ui.layout != layout:
      # Another session tab's layout, destroyed with that tab
      # (`session_switch.closeSession`). What follows works on the shown tab,
      # whose panes can have the same ids.
      cdebug "layout event: itemDestroyed - of another tab's layout"
      return
    if not data.ui.isNil and data.ui.isReparenting:
      cdebug "layout event: itemDestroyed - suppressed during reparenting"
      return
    if not data.ui.isNil and data.ui.isLoadingLayout:
      # A wholesale layout swap is not the user closing tabs — see `swapLayout`.
      cdebug "layout event: itemDestroyed - suppressed during a layout swap"
      return

    let eventTarget = cast[GoldenContentItem](event.target)

    if eventTarget.isComponent:
      let componentState = cast[GoldenItemState](eventTarget.toConfig().componentState)

      if componentState.isEditor:
        let id = componentState.fullPath
        let editorService = data.services.editor

        if editorService.open.hasKey(id):
          data.closeEditorTab(id)

      data.closeLayoutTab(componentState.content, componentState.id)

    data.ui.saveLayout = true
    dispatchLayoutUpdated()

proc initLayout*(initialLayout: GoldenLayoutResolvedConfig,
                 containerElement: kdom.Element = nil) =
  ## Initialise GoldenLayout for the active session.
  ##
  ## ``containerElement`` is the DOM element GL will bind to.  When nil
  ## (the default, used during initial page load) we look up
  ## ``session-container-<activeSessionIndex>`` inside ``#ROOT``.
  ## For new sessions created at runtime the caller passes the freshly
  ## created container element directly.
  echo "initLayout"
  echo data.ui.layout.isNil

  if data.startOptions.shellUi:
    renderer.sharedDirectRedraw = proc() =
      if not data.ui.menu.isNil:
        try:
          data.ui.menu.requestMenuRender()
        except:
          cerror "layout: menu redraw failed: " & getCurrentExceptionMsg()
      if not data.ui.status.isNil:
        try:
          data.ui.status.requestStatusRender()
        except:
          cerror "layout: status redraw failed: " & getCurrentExceptionMsg()
      try:
        requestFixedSearchRender()
      except:
        cerror "layout: fixed search redraw failed: " & getCurrentExceptionMsg()
    if not data.ui.menu.isNil:
      discard windowSetTimeout(proc() = data.ui.menu.requestMenuRender(), 0)
    discard windowSetTimeout(proc() = requestFixedSearchRender(), 0)
    return

  # DeepReview mode: uses the normal GL layout path.  The DeepReview-specific
  # layout config (built in onStartDeepReview) includes a Modified Files
  # panel and an empty editor stack.  The DeepReviewComponent is registered
  # as a genericUiComponent and rendered inside the GL container like any
  # other panel.  File selection in the sidebar opens editor tabs via
  # data.openTab with diff decorations applied by the component.

  # Shared chrome must be available even when this session mounts the welcome
  # screen instead of GoldenLayout.
  ensureSharedRenderers()

  if data.startOptions.welcomeScreen and data.trace.isNil:
    clog "initLayout: mounting IsoNim welcome screen"
    if not data.ui.welcomeScreen.isNil:
      data.ui.welcomeScreen.syncLegacyWelcomeScreenIntoVM()
    welcome_screen.mountWelcomeScreen()
    return

  # Determine the GL container element.
  # On initial load (session 0) there is no session-container-0 in the DOM
  # yet.  We create it here so that hide/show session switching can toggle
  # its visibility without special-casing the first session.
  let root = if not containerElement.isNil:
      containerElement
    else:
      let containerId = cstring("session-container-" & $data.activeSessionIndex)
      var el = document.getElementById(containerId)
      if el.isNil:
        # Create the container inside #ROOT.
        el = document.createElement("div")
        el.id = containerId
        el.class = cstring"session-container"
        let rootEl = document.getElementById(cstring"ROOT")
        if not rootEl.isNil:
          rootEl.appendChild(el)
      el

  # The session tab is a scope element (Base-Keymaps §5.2: window, session
  # tab, pane, …), as on the terminal and GPUI, so the scope path the desktop
  # reads off the DOM focus chain (`key_router.desktopScopePath`) has it too.
  # Stamped here because the first tab's container comes from `index.html`;
  # `session_switch.createSessionContainer` stamps the ones it makes.
  let rootElement = cast[kdom.Element](root)
  if not rootElement.isNil and
     rootElement.getAttribute(cstring"data-scope-kind").isNil:
    rootElement.setAttribute(cstring"data-scope-kind", cstring"tab")
    rootElement.setAttribute(cstring"data-scope-id",
                             cstring("tab:" & $(data.activeSessionIndex + 1)))

  # Widen the splitter grab zone so it is easier to grab with the mouse, and
  # size the stack headers to the font. Set before either renderer reads the
  # dimensions.
  # The per-stack minimum width is enforced dynamically by enforceMinStackWidth
  # (called after loadLayout and on every stateChanged) so it stays constant
  # regardless of how many tabs are open in the stack.
  {.emit: """
    if (!`initialLayout`.dimensions) `initialLayout`.dimensions = {};
    `initialLayout`.dimensions.borderGrabWidth = 8;
    `initialLayout`.dimensions.headerHeight = `data`.ui.fontSize * 2;
  """.}

  # THE ONE FORK between the two layout renderers (`layoutRenderer`,
  # `ui/layout_renderer_flag`): GoldenLayout below, unless the native
  # renderer was asked for and can draw this layout.
  let native = layoutRendererNative(data.config) and
    initNativeLayout(rootElement, initialLayout)
  var layout: GoldenLayout = nil
  if not native:
    # The splitter thickness GoldenLayout budgets is the one the stylesheet
    # draws at this font size (`applyGoldenLayoutSplitterSize`), not the
    # config's: a layout saved while zoomed carries that zoom's value, and a
    # session tab opened while zoomed needs the current one.
    let splitterSize = goldenLayoutSplitterSize(data.ui.fontSize)
    {.emit: "`initialLayout`.dimensions.borderWidth = `splitterSize`;".}
    layout = initGoldenLayout(rootElement, initialLayout)

  # Auto-hide panes: initialise state and set up the edge strip renderer
  # and overlay event handlers.
  initAutoHideState()

  # Restore the panels the user pinned to a screen edge in an earlier
  # session.  This has to happen here — after `initAutoHideState`, before the
  # 500 ms standalone-panel registration below — because that loop skips any
  # content already present in the auto-hide state (`findPanelByContent`),
  # which is what stops a restored BUILD/PROBLEMS/SEARCH/REQUESTS panel from
  # being duplicated as a fresh standalone one.
  #
  # Before this call `restoreAutoHideState` had zero call sites and the state
  # was posted to an IPC channel nobody listened on, so pinning a panel never
  # survived a restart (issue #608).
  #
  # Once per renderer process, not once per `initLayout`: creating or
  # switching to another session calls this proc again against the SAME
  # module-level `autoHideState`, and `restoreAutoHideState` appends, so a
  # second restore would duplicate every pinned panel in the strips.
  if not autoHideStateRestored:
    autoHideStateRestored = true
    # Apply `autoHide:` config defaults before the saved-state restore so
    # that `restoreAutoHideState` wins when the user has previously toggled
    # the mode via the UI, while a fresh session picks up the config value
    # (issue #810).
    if not data.config.isNil and not data.config.autoHide.isNil and
        not autoHideState.isNil:
      autoHideState.leftMinimal  = data.config.autoHide.leftMinimal
      autoHideState.rightMinimal = data.config.autoHide.rightMinimal
    let savedAutoHideState = requestSavedAutoHideState()
    if not savedAutoHideState.isNil and not savedAutoHideState.isUndefined:
      restoreAutoHideState(savedAutoHideState)

  # Pinning by drag: on either renderer, a tab released within 40 px of the
  # window's left, right or bottom edge is pinned there, after the drop the
  # layout made of it (`layout` is nil on the native renderer, which
  # `pinPanel` does not need).
  setupDragToPinListeners(layout)
  setupClickToFocusListeners()
  setupSelectedPanelOutline()
  setupDropdownDismissListeners()
  auto_hide.unpinPanelTarget = proc(layout: GoldenLayout, panel: AutoHidePanel) =
    # NO SPECULATIVE READ OF `panel.config.componentState` HERE.
    #
    # This proc used to open with
    # `let isEditor = panel.config.componentState.isEditor.to(bool)`, binding a
    # value nothing below ever read.  On a standalone pane — whose config was
    # an empty object until M46 — `config.componentState` is `undefined` and
    # the next `.` threw a native `TypeError`, so the whole unpin failed on
    # line one and never reached `addItem` at all.  That is the inner half of
    # issue #692; `auto_hide.unpinPanel` now validates the config before
    # calling this, but a dead dereference should not be here either way.
    if layout.isNil:
      # The native renderer: the same placement, by GoldenLayout's
      # `addItem(config, index)` rules (`NativeDock.restorePane`).
      let dock = nativeDockOf(data)
      if dock.isNil:
        return
      let state = cast[GoldenItemState](panel.config.componentState)
      let kind = paneOfContent(ord(state.content))
      if kind.isNone:
        cwarn "auto_hide: the native layout renderer has no pane for '" &
          $panel.title & "'"
        return
      discard dock.restorePane(state, kind.get, panel.edge == AutoHideEdge.Left)
      return
    let edge = panel.edge
    # Place the panel in its own new standalone group at the correct edge.
    # We call addItem(config, index) directly on the main row/column —
    # GL2 wraps the component in a fresh stack automatically.
    #
    # `AutoHideEdge` is `Left, Right, Bottom`, so its ordinals are 0, 1, 2.
    # (This comment used to say "Bottom=0, Left=1, Right=2", which is the
    # order nothing in the codebase uses; the `case` below never depended on
    # it, but a saved `auto_hide_state.json` stores the ordinal and a reader
    # who trusted the comment would decode every edge wrongly.)
    let ground = layout.groundItem
    if ground.isNil or ground.contentItems.len == 0:
      discard ground.addItem(panel.config)
      return

    let main = ground.contentItems[0]

    case edge:
    of AutoHideEdge.Left:
      # Prepend: insert at position 0 of the main row.
      discard main.addItem(panel.config, 0)
    of AutoHideEdge.Right:
      # Append: insert after all existing children.
      discard main.addItem(panel.config, main.contentItems.len)
    of AutoHideEdge.Bottom:
      # If the main container is already a column, append the panel as a new
      # standalone stack at the very bottom.  For a flat row (the common case)
      # append it at the end of the row — it still gets its own group and GL
      # avoids the restructuring that causes the component to disappear.
      discard main.addItem(panel.config, main.contentItems.len)
  # When an auto-hide panel's overlay is shown, refresh that panel's mounted
  # surface so it displays current content after reparenting.
  autoHideState.onPanelShown = proc(panel: AutoHidePanel) =
    # Map Content type to the renderer label used by standalone panels.
    let label = case panel.content
      of Content.Build:         cstring"buildComponent-0"
      of Content.BuildErrors:   cstring"errorsComponent-0"
      of Content.SearchResults: cstring"searchResultsComponent-0"
      of Content.RequestPanel:  cstring"requestPanelComponent-0"
      else:
        # For panels pinned from GL, try the standard label format.
        convertComponentLabel(panel.content, panel.componentId)
    # Standalone auto-hide panels are direct IsoNim mounts.  Opening the
    # overlay reparents their existing wrapper, so refresh the specific
    # ViewModel-backed mount in place.
    if panel.content == Content.Build:
      let buildComp = data.ui.componentMapping[Content.Build][0]
      if not buildComp.isNil:
        build.syncLegacyBuildIntoVM(BuildComponent(buildComp))
      ensurePanelMountedById(convertComponentLabel(panel.content, 0),
                             Content.Build, data.activeSessionIndex)
      return
    if panel.content == Content.BuildErrors:
      let errorsComp = data.ui.componentMapping[Content.BuildErrors][0]
      if not errorsComp.isNil:
        errors.syncLegacyErrorsIntoVM(ErrorsComponent(errorsComp))
      ensurePanelMountedById(convertComponentLabel(panel.content, 0),
                             Content.BuildErrors, data.activeSessionIndex)
      return
    if panel.content in PanelHostKinds:
      # The panel host's panes: the mount survives the reparenting, and a
      # host it has not reached yet is mounted now.
      ensurePanelMountedById(label, panel.content, data.activeSessionIndex)
      return
    if panel.content == Content.RequestPanel:
      # The panel host's pane, in the container the reveal just built.
      ensurePanelMountedById(cstring"requestPanelComponent-0",
                             Content.RequestPanel, data.activeSessionIndex)
      return
    # A PANEL RESTORED FROM `auto_hide_state.json` HAS NEVER BEEN MOUNTED.
    #
    # Persistence cannot carry a DOM node, so `restoreAutoHideState` produces
    # a panel with a component config and no live element, and the pane never
    # passed through the `genericUiComponent` registration that would
    # otherwise have mounted it.  `auto_hide.ensurePanelLiveElement` has just
    # built its container from that config and the reveal has put the
    # container in the document, so this is the mount — the SAME dispatch
    # GoldenLayout's factory runs, not a second copy of it.
    #
    # Guarded on the flag rather than run for every reveal: a pinned panel's
    # live element already carries a mounted IsoNim root, and re-running
    # `afterInit` on it every time the user hovers a strip tab is work nobody
    # asked for.  Issue #691.
    if panel.instantiatedFromConfig:
      mountPaneForState(cast[GoldenItemState](panel.config["componentState"]))
      return
    # Pinned GoldenLayout panels already carry a liveElement that showOverlay()
    # reparents into the overlay. Remaining legacy-backed GL panels (currently
    # Editor) keep their renderer instance behind renderer.nim; IsoNim-owned
    # panels have no instance and need no work here.
    discard renderer.redrawLegacyRendererInstance(label)

  auto_hide.autoHideRenderStrips = proc() =
    # Re-render the side strip tabs whenever the auto-hide state changes,
    # and when a session tab switch swaps in another tab's strips.
    # Left and right strip hosts are static DOM nodes in the layout row; their
    # contents and sizing classes are now refreshed through IsoNim directly.
    requestAutoHideSideStripRender(
      cstring"auto-hide-strip-left",
      AutoHideEdge.Left)
    requestAutoHideSideStripRender(
      cstring"auto-hide-strip-right",
      AutoHideEdge.Right)
    # The bottom strip lives in #status-base. Ask the status bar to refresh
    # so the #auto-hide-bottom-strip host exists, then mount the strip into
    # it. Once the host exists the status render no longer destroys it (it
    # patches values in place — see `ui/status.nim`), so the mount below is
    # what actually updates the tabs; when the host is still missing the
    # mount is a no-op and the status render's own rebuild path re-mounts
    # the strip as soon as it has created the host.
    if not data.ui.status.isNil:
      data.ui.status.requestStatusRender()
    requestAutoHideBottomStripRender(cstring"auto-hide-bottom-strip")
    # Each edge owns its footer directory; status-shell rebuilds remount both.
    requestCollapsedIconZoneRender(cstring"auto-hide-collapsed-icon-zone")
    requestCollapsedIconZoneRender(cstring"auto-hide-collapsed-icon-zone-right", AutoHideEdge.Right)

  autoHideState.onChanged = proc() =
    auto_hide.autoHideRenderStrips()
    # A strip panel expanded or collapsed: View's panel ticks (D-107).
    requestPanelTicks()
    # Persist here rather than only from the `stateChanged` handler below.
    # Pinning is a REPARENT, and `itemDestroyed` deliberately returns early
    # while `data.ui.isReparenting` is set, so a pin can complete without
    # ever setting `data.ui.saveLayout` — the flag that gates the save in
    # `stateChanged`.  Hanging the write off the auto-hide state's own
    # change hook makes the persistence follow the thing being persisted.
    persistAutoHideState()

  requestAutoHideSideStripRender(
    cstring"auto-hide-strip-left",
    AutoHideEdge.Left)
  requestAutoHideSideStripRender(
    cstring"auto-hide-strip-right",
    AutoHideEdge.Right)
  requestAutoHideBottomStripRender(cstring"auto-hide-bottom-strip")

  # Wire overlay header buttons and dismissal handlers (on either renderer:
  # `layout` is nil on the native one).
  setupAutoHideOverlay(layout)

  # Register the standalone auto-hide bottom panes — BUILD, PROBLEMS,
  # SEARCH RESULTS and REQUESTS. These panels are not part of the GL layout
  # — they live exclusively in the auto-hide state and appear as clickable
  # labels in the status bar footer.
  #
  # `standaloneAutoHidePanels` below is the single source of this set, and
  # its LENGTH is an observable contract: it is the tab count every
  # auto-hide GUI spec measures a pin against, mirrored in
  # `src/tests/gui/page-objects/auto-hide-strip.ts` as
  # `DEFAULT_BOTTOM_TAB_TITLES`. Adding or removing an entry here must be
  # mirrored there, or those specs fail on the count rather than on what
  # they meant to test.
  #
  # We use a short timeout to run after GL has finished creating all
  # component containers from the layout config. This lets us detect
  # whether these panels exist as GL tabs (from a saved layout that
  # still includes them) and pin them from GL, or create standalone
  # auto-hide panels if they were never in GL (the default layout).
  # Create a hidden container in the DOM to host standalone auto-hide panel
  # elements. The auto-hide overlay reparents the wrapper elements when shown.
  var autoHideHost = kdom.document.getElementById(cstring"auto-hide-standalone-host")
  if autoHideHost.isNil:
    autoHideHost = kdom.document.createElement("div")
    autoHideHost.id = cstring"auto-hide-standalone-host"
    # Use offscreen positioning instead of display:none so mounts keep
    # measurable host dimensions while hidden.
    autoHideHost.style.position = cstring"absolute"
    autoHideHost.style.left = cstring"-9999px"
    autoHideHost.style.width = cstring"1px"
    autoHideHost.style.height = cstring"1px"
    autoHideHost.style.overflow = cstring"hidden"
    kdom.document.body.appendChild(autoHideHost)

  discard windowSetTimeout(proc() =
    type AutoHidePanelDef = tuple
      content: Content
      title: cstring
      label: cstring   ## The component label used as DOM id and renderer key
      edge: AutoHideEdge  ## The DEFAULT edge; a restored entry keeps its own

    # PLAT-48: THE FOOTER IS THE SHARED DEFAULT'S DOCKED PANES
    # (`codetracer_panes.sharedDefaultDocked`), translated through the one table
    # that relates a `PaneKind` to the desktop's `Content` and component
    # label (`desktop_panes.PaneContent`). The terminal and the GPUI window
    # draw the same list as their bottom dock strip, so the three front-ends
    # cannot disagree about which panels the footer holds.
    var standaloneAutoHidePanels: seq[AutoHidePanelDef] = @[]
    for docked in sharedDefaultDocked():
      let row = PaneContent[docked.pane]
      # `desktop_panes` names `common/types.Content`; this module's is the
      # frontend's `include`d copy of the same enum, so the ordinal carries.
      standaloneAutoHidePanels.add (content: Content(ord(row.content)),
                                    title: cstring(docked.title),
                                    label: cstring(row.label),
                                    edge: AutoHideEdge.Bottom)
    # The notification history starts in the RIGHT sidebar, as a side panel
    # (slide-out, pin, dock) rather than a popover over the status bar.
    standaloneAutoHidePanels.add (content: Content.Notifications,
                                  title: cstring"NOTIFICATIONS",
                                  label: cstring"notificationsComponent-0",
                                  edge: AutoHideEdge.Right)

    let host = kdom.document.getElementById(cstring"auto-hide-standalone-host")

    for panelDef in standaloneAutoHidePanels:
      # Skip if this content already has a LIVE pane in the auto-hide state
      # (registered earlier in this process, or a restored entry the user
      # revealed before this timer fired).
      #
      # A restored entry with no live element is NOT skipped and NOT dropped:
      # it is what the previous session saved about this pane — its edge, its
      # place in the strip order, its overlay size — and
      # `addStandaloneAutoHidePanel` below adopts it.  This used to drop it
      # and register the pane on Bottom, on the strength of a comment saying
      # a standalone pane "has no GL config to re-attach from"; M46 (#692)
      # gave these four a real `standaloneComponentConfig`, and dropping the
      # entry is what sent a pane re-pinned to Left back to Bottom (#807).
      var restoredEntry: AutoHidePanel = nil
      if not autoHideState.isNil:
        let existing = autoHideState.findPanelByContent(panelDef.content)
        if not existing.isNil:
          if existing.standalone or not existing.liveElement.isNil:
            continue
          restoredEntry = existing

      # Check if GL created a container for this component (from a saved
      # layout that still includes it). If so, find the GL content item
      # and pin it rather than creating a standalone panel.
      let glContainerDiv = kdom.document.getElementById(panelDef.label)
      if not glContainerDiv.isNil and not glContainerDiv.parentNode.isNil:
        # The component exists in GL. Find its content item by walking
        # up from the component mapping's layoutItem.
        #
        # THE `continue` IS AT THIS LEVEL DELIBERATELY, and it used to be one
        # level deeper. The question this branch answers is "did GoldenLayout
        # already emit a container carrying this id?", and once the answer is
        # yes there is nothing below that may run — the code below creates a
        # div with `id = panelDef.label`, so reaching it would put a SECOND
        # element with the same id in the document.
        #
        # That is not hypothetical. `layoutItem` is assigned only from GL's tab
        # callback (`:1013`, `:1174`) and the component itself is built inside
        # a deferred `windowSetTimeout` (`:1264`), while this loop runs on its
        # own fixed 500 ms timer — so on a layout saved with the pane docked,
        # "container exists, `layoutItem` not populated yet" is an ordinary
        # race outcome, not a corner. Measured before this change with the
        # container present and `layoutItem` nil: two `#errorsComponent-0`
        # nodes, the GL one holding the mounted panel and an empty duplicate
        # parked in the offscreen host at x = -9999.
        #
        # One id, one node: a pane is looked up by its id (the auto-hide
        # reveal, `ensurePanelMountedById`), and a second element carrying it
        # would make which one is mounted depend on document order.
        # A saved layout that holds the pane as a GoldenLayout tab is the
        # newer statement of where it is, so a restored auto-hide entry for
        # the same content is stale; leaving it would shadow the pin below
        # in `findPanelByContent`.
        if not restoredEntry.isNil:
          cwarn "auto_hide: dropping a restored auto-hide entry for '" &
            $panelDef.title & "': the saved layout holds it as a tab"
          autoHideState.panels = autoHideState.panels.filterIt(it != restoredEntry)
        let component = data.ui.componentMapping[panelDef.content][0]
        if (not layout.isNil or not data.ui.nativeDock.isNil) and
           not component.isNil and not component.layoutItem.isNil:
          cdebug "auto_hide: pinning GL panel '" & $panelDef.title & "' to " &
            $panelDef.edge & " auto-hide"
          pinPanel(layout, component.layoutItem, panelDef.edge)
        else:
          # GL owns the container but we cannot reach its content item yet, so
          # there is nothing to pin. Say so rather than falling through: a
          # silent skip here is indistinguishable from a pane that was pinned,
          # and the duplicate this used to create was the only evidence the
          # state had been reached at all.
          cwarn "auto_hide: '" & $panelDef.title & "' has a GoldenLayout " &
            "container but no resolvable layoutItem; not pinning, and NOT " &
            "creating a standalone duplicate of id '" & $panelDef.label & "'"
        continue

      # Panel is not in GL — create a standalone auto-hide panel with
      # its own DOM container. Build/BuildErrors/SearchResults are now
      # IsoNim-migrated and mount via the IsoNim reactive root, so they
      # need no redraw hook.

      # Create a wrapper element that the auto-hide overlay will
      # reparent when the panel is shown.
      let wrapper = kdom.document.createElement("div")
      wrapper.id = cstring("auto-hide-standalone-" & $panelDef.label)
      wrapper.class = cstring"auto-hide-standalone-container"
      wrapper.style.width = cstring"100%"
      wrapper.style.height = cstring"100%"

      # Inner div matching the component label id.
      let innerDiv = kdom.document.createElement("div")
      innerDiv.id = panelDef.label
      innerDiv.class = cstring"component-container"
      wrapper.appendChild(innerDiv)

      # Attach to the hidden host so getElementById can find the element.
      if not host.isNil:
        host.appendChild(wrapper)

      # Every standalone auto-hide panel (Build, BuildErrors,
      # SearchResults, RequestPanel) is an IsoNim view, mounted by the panel
      # host into the inner div just built; its reactive root keeps the DOM
      # in sync.
      if panelDef.content in PanelHostKinds:
        # The panel host mounts the pane into the container just built.
        discard mountPanel(cast[dom_api.Element](innerDiv), panelDef.content)
      elif panelDef.content == Content.RequestPanel:
        # The panel host's pane, in the standalone host just built.
        ensurePanelMountedById(cstring"requestPanelComponent-0",
                               Content.RequestPanel, data.activeSessionIndex)
      elif panelDef.content == Content.Notifications:
        # Drawn by the status component on its next render pass.
        if not data.ui.status.isNil:
          data.ui.status.redraw()
      addStandaloneAutoHidePanel(
        panelDef.title,
        panelDef.content,
        componentId = 0,
        liveElement = wrapper,
        # The label is what makes Unpin work for these four (#692): it is the
        # GoldenLayout component label the pane's config is built around, and
        # it cannot be derived from the content — PROBLEMS is
        # `Content.BuildErrors` and mounts into `errorsComponent-0`.
        componentLabel = panelDef.label,
        # The DEFAULT edge only: a restored entry keeps the edge it was saved
        # with (#807).
        edge = panelDef.edge)
  , 500)  # 500ms delay lets GL finish its internal layout cycle

  # Expose redrawAll on window so E2E tests can trigger Karax re-renders
  # after injecting data into component state.
  # Also expose a helper to re-render a specific auto-hide panel by content ID.
  # Expose helper functions on window for E2E tests.
  proc renderAutoHidePanelById(contentId: int) =
    ## Re-render a standalone auto-hide panel by content ID.
    ## Build, BuildErrors, and SearchResults are all IsoNim views:
    ## sync any legacy state (E2E tests inject directly into
    ## ``build.output`` / ``build.problems`` / search service results)
    ## into the VM and then re-mount.
    if contentId == int(Content.Build):
      # The view is reactive: replaying the injected legacy state into the
      # session's ViewModel is the whole re-render.
      let buildComp = data.ui.componentMapping[Content.Build][0]
      if not buildComp.isNil:
        build.syncLegacyBuildIntoVM(BuildComponent(buildComp))
      return
    if contentId == int(Content.BuildErrors):
      # ``syncLegacyBuildIntoVM`` already pushed the bulk-replay path
      # for the Build panel into both ``BuildVM`` and ``ErrorsVM``;
      # explicitly re-syncing here covers the case where E2E tests
      # call ``__ctRenderPanel(21)`` after mutating
      # ``build.problems`` directly without re-rendering the Build
      # panel first.
      let errorsComp = data.ui.componentMapping[Content.BuildErrors][0]
      if not errorsComp.isNil:
        errors.syncLegacyErrorsIntoVM(ErrorsComponent(errorsComp))
      return
    if contentId == int(Content.SearchResults):
      ensurePanelMountedById(cstring"searchResultsComponent-0",
                             Content.SearchResults, data.activeSessionIndex)
      return

  # Expose a helper to pin a GL content item to an auto-hide edge.
  # Used by E2E tests to bypass the dropdown UI which has blur race issues.
  # Edge: 0 = Left, 1 = Right, 2 = Bottom.
  proc pinContentItemToEdge(contentItemJs: js, edgeInt: int) =
    let edge = AutoHideEdge(edgeInt)
    let contentItem = cast[GoldenContentItem](contentItemJs)
    if not layout.isNil:
      pinPanel(layout, contentItem, edge)

  # Expose a helper to create a new session tab.
  # Used by E2E tests because the "+" button is hidden when only one
  # session exists (the tab bar in the caption bar has `display: none`
  # via `.single-session`).
  proc createNewSessionHelper() =
    createNewSession(data)

  # Backwards-compatible force-both helper. Production controls change one edge.
  proc forceCollapsedMode(enable: bool) =
    setEdgeMinimal(AutoHideEdge.Left, enable)
    setEdgeMinimal(AutoHideEdge.Right, enable)

  # Render side-edge tabs into the overlay's side-tab container.
  # Called from onPanelShown and whenever the overlay edge changes.
  proc renderOverlaySideTabs() =
    requestOverlaySideEdgeTabsRender(cstring"auto-hide-overlay-side-tabs")

  # Wire onPanelShown to also render side-edge tabs.
  let originalOnPanelShown = autoHideState.onPanelShown
  autoHideState.onPanelShown = proc(panel: AutoHidePanel) =
    if not originalOnPanelShown.isNil:
      originalOnPanelShown(panel)
    renderOverlaySideTabs()

  {.emit: """
    window.__ctRedrawAll = function() {
      `redrawAll`();
    };
    window.__ctRenderPanel = function(contentId) {
      `renderAutoHidePanelById`(contentId);
    };
    window.__ctPinPanel = function(contentItemJs, edgeInt) {
      `pinContentItemToEdge`(contentItemJs, edgeInt);
    };
    window.__ctCreateNewSession = function() {
      `createNewSessionHelper`();
    };
    window.__ctRequestSessionTabsRender = function() {
      `requestSessionTabsRender`(`data`);
    };
    window.__ctForceCollapsedMode = function(enable) {
      `forceCollapsedMode`(enable);
    };
  """.}

  proc requestMenuRenderAfterResize() =
    ## Refresh the caption bar after a resize, at most once per 50 ms.
    ##
    ## The menu has to be re-rendered on resize because `model.maximized` is
    ## recomputed only at render time (`ui/menu.nim`'s
    ## `isWindowMaximizedForMenu`), so the maximize/restore glyph goes stale
    ## otherwise.
    ##
    ## THROTTLED, because `requestMenuRender` is not cheap and not coalesced
    ## itself: each call clears and rebuilds `#menu` wholesale and then
    ## cascades into the session tab bar, the debug shell, the command
    ## palette and the debug controls.  A drag-resize emits `resize`
    ## continuously, so calling it per event rebuilds the entire caption
    ## chrome dozens of times a second and destroys the command-palette
    ## input's focus and caret along with it.
    ##
    ## 50 ms mirrors `ui/session_tabs.nim`'s `installResizeRender`, which
    ## throttles the tab bar against the same event for the same reason;
    ## `ui/status.nim`'s `requestStatusRender` is the other precedent.
    if menuResizeRenderPending:
      return
    menuResizeRenderPending = true
    discard windowSetTimeout(proc() =
      menuResizeRenderPending = false
      if not data.ui.menu.isNil:
        data.ui.menu.requestMenuRender(),
      50)

  {.emit: """
    window.addEventListener('resize', function() {
      `requestMenuRenderAfterResize`();
    });
  """.}

  if not layout.isNil:
    wireGoldenLayoutEvents(layout)

# Layout-Gestures §5.5 (Hyprland / i3 nearest-quadrant pane resize):
# Ctrl+Alt + right-drag inside any GoldenLayout pane grabs the nearest
# vertical or horizontal `.lm_splitter` for the pointer's quadrant and drags
# it smoothly until release, suppressing the context menu for that gesture.
proc installModifierPaneResize() {.importjs: """
(function() {
  if (typeof document === 'undefined' || window.__ctModifierPaneResizeInstalled) return;
  window.__ctModifierPaneResizeInstalled = true;
  var activeDrag = null;
  var suppressContextUntil = 0;
  var dispatching = false;

  function findNearestSplitter(paneRect, clientX, clientY) {
    var splitters = document.querySelectorAll('.lm_splitter');
    if (!splitters || splitters.length === 0) return null;
    var rightHalf = clientX >= (paneRect.left + paneRect.width * 0.5);
    var bottomHalf = clientY >= (paneRect.top + paneRect.height * 0.5);
    var targetX = rightHalf ? paneRect.right : paneRect.left;
    var targetY = bottomHalf ? paneRect.bottom : paneRect.top;
    var bestV = null, bestVDist = 1e9;
    var bestH = null, bestHDist = 1e9;
    for (var i = 0; i < splitters.length; i++) {
      var s = splitters[i];
      var r = s.getBoundingClientRect();
      if (r.width === 0 && r.height === 0) continue;
      var isVert = r.height >= r.width;
      if (isVert) {
        if (clientY >= r.top - 24 && clientY <= r.bottom + 24) {
          var d = Math.abs((r.left + r.right) * 0.5 - targetX);
          if (d < bestVDist) { bestVDist = d; bestV = {el: s, rect: r}; }
        }
      } else {
        if (clientX >= r.left - 24 && clientX <= r.right + 24) {
          var dh = Math.abs((r.top + r.bottom) * 0.5 - targetY);
          if (dh < bestHDist) { bestHDist = dh; bestH = {el: s, rect: r}; }
        }
      }
    }
    if (bestV && bestVDist <= 64) return bestV;
    if (bestH && bestHDist <= 64) return bestH;
    return bestV || bestH;
  }

  function firePointerAndMouse(target, pType, mType, clientX, clientY, buttons) {
    dispatching = true;
    try {
      if (typeof PointerEvent === 'function') {
        target.dispatchEvent(new PointerEvent(pType, {
          bubbles: true, cancelable: true, isPrimary: true, pointerId: 1,
          pointerType: 'mouse', button: 0, buttons: buttons,
          clientX: clientX, clientY: clientY
        }));
      }
      target.dispatchEvent(new MouseEvent(mType, {
        bubbles: true, cancelable: true, button: 0, buttons: buttons,
        clientX: clientX, clientY: clientY
      }));
    } finally {
      dispatching = false;
    }
  }

  document.addEventListener('mousedown', function(ev) {
    if (dispatching) return;
    if (ev.button !== 2 || !ev.ctrlKey || !ev.altKey || ev.shiftKey) return;
    var target = ev.target;
    var stack = target && target.closest ? target.closest('.lm_stack') : null;
    if (!stack) return;
    var hit = findNearestSplitter(stack.getBoundingClientRect(), ev.clientX, ev.clientY);
    if (!hit) return;
    ev.preventDefault();
    ev.stopPropagation();
    suppressContextUntil = Date.now() + 800;
    var sx = (hit.rect.left + hit.rect.right) * 0.5;
    var sy = (hit.rect.top + hit.rect.bottom) * 0.5;
    activeDrag = {
      splitter: hit.el,
      offsetX: sx - ev.clientX,
      offsetY: sy - ev.clientY
    };
    firePointerAndMouse(hit.el, 'pointerdown', 'mousedown', sx, sy, 1);
  }, true);

  document.addEventListener('mousemove', function(ev) {
    if (dispatching || !activeDrag) return;
    ev.preventDefault();
    var nx = ev.clientX + activeDrag.offsetX;
    var ny = ev.clientY + activeDrag.offsetY;
    firePointerAndMouse(document, 'pointermove', 'mousemove', nx, ny, 1);
  }, true);

  document.addEventListener('mouseup', function(ev) {
    if (dispatching || !activeDrag) return;
    var d = activeDrag;
    activeDrag = null;
    suppressContextUntil = Date.now() + 300;
    var nx = ev.clientX + d.offsetX;
    var ny = ev.clientY + d.offsetY;
    firePointerAndMouse(document, 'pointerup', 'mouseup', nx, ny, 0);
  }, true);

  document.addEventListener('contextmenu', function(ev) {
    if (activeDrag || Date.now() < suppressContextUntil) {
      ev.preventDefault();
      ev.stopPropagation();
    }
  }, true);
})()""".}

installModifierPaneResize()

# Wire the initLayout proc into session_switch to break the circular
# import dependency (layout -> session_tabs -> session_switch -> layout).
setInitLayoutProc(initLayout)

# Wire the tab-bar setup so that switchSession can ensure and refresh the
# direct IsoNim mount for ``#session-tab-bar`` even when initLayout is not
# called (e.g. for empty sessions).
proc ensureTabBarRenderer() =
  requestSessionTabsRender(data)
  # Use a short delay as a fallback for paths where the surrounding shell has
  # just been mounted and the flex-row host may not be available until the next
  # tick.
  discard windowSetTimeout(proc() = requestSessionTabsRender(data), 50)
setEnsureTabBarRendererProc(ensureTabBarRenderer)
