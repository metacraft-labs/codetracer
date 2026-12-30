## viewmodel/views/event_log_filter_dropdown_setup.nim
##
## Shared Event Log filter-dropdown setup: the event-kind × tag mapping, the
## `KindSelection` helpers, and `setupFilterDropdown` that wires the pane's
## filter button (`#category-image`) to the drop-down.
##
## Extracted from `ui/event_log.nim` so both the desktop UI and the VS Code
## webview panel can call `setupFilterDropdown` without the desktop needing to
## import `renderer.nim` or Monaco. It is the only copy: the desktop kept its
## own until issue 1075, and the two had drifted apart.

when not defined(js):
  {.error: "event_log_filter_dropdown_setup runs in a JS context only".}

import std/[dom, strformat, jsconsole]
from isonim/web/dom_api import nil
from isonim/core/signals import val
from ../viewmodels/event_log_vm import EventLogVM, setSelectedKinds
from ../../../common/common_types/codetracer_features/events import
  EventLogKind, EventTag, EventDropDownBox
from ./isonim_event_log_filter_dropdown_view import
  FilterTabRecord, FilterTagRow, FilterKindRecord, FilterDropdownCallbacks,
  FilterDropdownContainerId, mountFilterDropdownInto

# ---------------------------------------------------------------------------
# Kind ↔ tag mapping
# ---------------------------------------------------------------------------

const
  EVENT_LOG_KIND_NAMES*: array[EventLogKind, string] = [
    "write",
    "write file",
    "write(other)",
    "read",
    "read file",
    "read(other)",
    "read dir",
    "open dir",
    "close dir",
    "socket",
    "open",
    "error",

    "trace log event",
    "messages",
    "write(stderr)",
    "exec",
    "read env",
    "write env",
    "stat",
    "create dir",
    "remove dir",
    "remove file",
    "rename",
    "change dir",
  ]
    ## The kinds' names in the Filter drop-down.

  EVENT_LOG_TAG_NAMES*: array[EventTag, string] = [
    "std streams",
    "read events",
    "write events",
    "network",
    "trace",
    "file",
    "errors",
    "evm events",
    "process"
  ]

  EVENT_LOG_BUTTON_NAMES*: array[EventDropDownBox, string] = [
    "Filter",
    "Trace events",
    "Recorded events",
    "_"
  ]

let kindTags*: array[EventLogKind, seq[EventTag]] = [
  @[EventWrites, EventStd],     #Write
  @[EventWrites, EventFiles],   #WriteFile
  @[EventWrites],               #WriteOther
  @[EventReads, EventStd],      #Read
  @[EventReads, EventFiles],    #ReadFile
  @[EventReads],                #ReadOther
  @[],                          #ReadDir
  @[],                          #OpenDir
  @[],                          #CloseDir
  @[EventNetwork],              #Socket
  @[EventFiles],                #Open
  @[EventErrorEvents],          #Error

  @[EventTrace],                #TraceLogEvent
  @[EventEvm],                  #EvmEvent
  @[EventWrites, EventStd],     #WriteStderr
  @[EventProcess],              #Exec
  @[EventReads, EventProcess],  #ReadEnv
  @[EventWrites, EventProcess], #WriteEnv
  @[EventReads, EventFiles],    #Stat
  @[EventWrites, EventFiles],   #CreateDir
  @[EventWrites, EventFiles],   #RemoveDir
  @[EventWrites, EventFiles],   #RemoveFile
  @[EventWrites, EventFiles],   #Rename
  @[EventProcess],              #ChangeDir
]

var tagKinds*: array[EventTag, seq[EventLogKind]]

for kind, tags in kindTags:
  for tag in tags:
    tagKinds[tag].add(kind)

# ---------------------------------------------------------------------------
# KindSelection helpers
# ---------------------------------------------------------------------------

type KindSelection* = array[EventLogKind, bool]
  ## One flag per kind, by ordinal — `EventLogVM.selectedKinds`, whose empty
  ## selection is every kind.

proc selectionOf*(vm: EventLogVM): KindSelection =
  let kinds = vm.selectedKinds.val
  for kind in EventLogKind:
    result[kind] = kinds.len == 0 or (ord(kind) < kinds.len and kinds[ord(kind)])

proc select*(vm: EventLogVM; selection: KindSelection) =
  var kinds = newSeq[bool](selection.len)
  for kind, selected in selection:
    kinds[ord(kind)] = selected
  vm.setSelectedKinds(kinds)

proc allTagged*(selection: var KindSelection; value: bool) =
  for tag in EventTag:
    for kind in tagKinds[tag]:
      selection[kind] = value

proc isTagSelected*(selection: KindSelection; tag: EventTag): bool =
  result = true
  for kind in tagKinds[tag]:
    result = selection[kind]
    if result:
      break

proc tagState*(selection: KindSelection; tag: EventTag): string =
  ## A tag's check: all of its kinds, some, or none.
  var count = 0
  for kind in tagKinds[tag]:
    if selection[kind]:
      count += 1
  if count > 0 and count == tagKinds[tag].len: "checked"
  elif count != 0: "indeterminate"
  else: "unchecked"

proc anyDeselected*(selection: KindSelection): bool =
  for tag in EventTag:
    for kind in tagKinds[tag]:
      if not selection[kind]:
        return true

proc isOnlyTrace*(selection: KindSelection): bool =
  for tag in EventTag:
    for kind in tagKinds[tag]:
      if selection[kind] != (tag == EventTrace):
        return false
  true

const
  RecordedEventTags* = [EventReads, EventFiles, EventNetwork, EventWrites,
                        EventErrorEvents, EventProcess]
    ## The "Recorded events" preset: the kinds a recording makes.
  NonRecordedEventTags* = [EventTrace, EventEvm]

proc isOnlyRecorded*(selection: KindSelection): bool =
  for tag in RecordedEventTags:
    for kind in tagKinds[tag]:
      if not selection[kind]:
        return false
  for tag in NonRecordedEventTags:
    for kind in tagKinds[tag]:
      if selection[kind]:
        return false
  true

proc onlyTrace*(): KindSelection =
  result.allTagged(false)
  for kind in tagKinds[EventTrace]:
    result[kind] = true

proc onlyRecorded*(): KindSelection =
  result.allTagged(false)
  for tag in RecordedEventTags:
    for kind in tagKinds[tag]:
      result[kind] = true

const FilterDropdownTriggerGap* = 6.0
  ## Pixels between the filter button and the menu it opens.  Mirrors
  ## `DROPDOWN_TRIGGER_GAP` in styles/components/shared_widgets.styl, which
  ## every menu positioned by CSS uses; this menu is positioned from JavaScript,
  ## so it cannot read that value.

# ---------------------------------------------------------------------------
# Keyboard and focus (#1075)
# ---------------------------------------------------------------------------
#
# The menu follows the Focus rules (docs/UI-Design-Decisions.md) like every
# other dropdown:
#
#   * it opens when it is asked to: a click, Enter or Space on `Filter`, or ↓.
#     Tabbing past `Filter` on the way to something else no longer opens it;
#   * opening puts the focus on the chosen tab (rule 7);
#   * inside, ← → move between the tabs (keyboard_focus, D-134), Tab moves on
#     to the switch and then to the boxes, ↑ ↓ move between the boxes, and
#     Space ticks one;
#   * the menu is attached at the end of the page, not beside `Filter`, so Tab
#     is steered here: from `Filter` into the menu, from the menu's last stop
#     to whatever follows `Filter`, and Shift+Tab from its first stop back to
#     `Filter`;
#   * Escape closes it and returns to `Filter` (rule 10); focus leaving both
#     the menu and `Filter` closes it (rule 11).
#
# Before, it opened when `Filter` got the focus and closed when `Filter` lost
# it, so the keyboard could never get inside.

const MenuStops = "[role=\"tab\"], .ct-toggle-input, .ct-checkmark-input"
  ## What the keyboard can land on inside the menu, in page order.

proc menuStopIndex(menu: Element): int {.importjs: """
  (function (m, sel) {
    return Array.prototype.indexOf.call(m.querySelectorAll(sel), document.activeElement);
  })(#, '""" & MenuStops & """')""".}
  ## Where the focus is among the menu's stops; -1 when it is not in the menu.

proc focusMenuStop(menu: Element; index: int) {.importjs: """
  (function (m, i, sel) {
    var stops = m.querySelectorAll(sel);
    var el = stops[Math.min(i, stops.length - 1)];
    if (el) el.focus();
  })(#, #, '""" & MenuStops & """')""".}

proc focusChosenTab(menu: Element) {.importjs: """
  (function (m) {
    var to = m.querySelector('[role="tab"][aria-selected="true"]') ||
             m.querySelector('[role="tab"]') || m.querySelector('.ct-toggle-input');
    if (to) to.focus();
  })(#)""".}
  ## Opening lands on the chosen tab, else the first (Focus rule 7).

proc menuEdge(menu: Element): int {.importjs: """
  (function (m, sel) {
    // The stops Tab can reach: keyboard_focus has already set each roving
    // group's one stop (its Tab handler runs first, in the capture phase).
    var stops = Array.prototype.filter.call(m.querySelectorAll(sel), function (e) {
      return e.tabIndex >= 0 && !e.disabled;
    });
    var at = stops.indexOf(document.activeElement);
    if (at < 0) return 0;
    return at === 0 ? -1 : at === stops.length - 1 ? 1 : 0;
  })(#, '""" & MenuStops & """')""".}
  ## -1 on the first stop Tab reaches in the menu, 1 on the last, else 0.

proc focusAfter(button: Element) {.importjs: """
  (function (b) {
    // The control Tab would reach after `b` if the menu were not open: the
    // next one in page order that takes the focus, outside the menu.
    var all = Array.prototype.filter.call(
      document.querySelectorAll('button, input, select, textarea, a[href], [tabindex]'),
      function (e) {
        return e.tabIndex >= 0 && !e.disabled && e.getClientRects().length > 0 &&
               !e.closest('[id="dropdown-container-id"]');
      });
    var next = all[all.indexOf(b) + 1];
    (next || b).focus();
  })(#)""".}

proc focusIsWithin(button, menu: Element): bool {.importjs: """
  (function (b, m) {
    var a = document.activeElement;
    return !!a && (b.contains(a) || (!!m && m.contains(a)));
  })(#, #)""".}

proc afterFrame(fn: proc()) {.importjs: "requestAnimationFrame(#)".}

proc keepInWindow(el: Element) {.importjs:
  "(window.__ctKeepInWindow && window.__ctKeepInWindow(#))".}
  ## ui/keep_in_window's check (D-63), called through the hook it installs, so
  ## this shared file does not import the desktop's `ui/` (the VS Code panel
  ## runs it too; without the hook it does nothing).

proc setGlobalCloser(fn: proc()) {.importjs: "globalThis.__ctCloseEventLogFilter = #".}
  ## keyboard_focus's Escape calls it (its DROPDOWNS list, `category-image`).

type OpenMenu = object
  button: Element
  close: proc(focusButton: bool)

var openMenu: OpenMenu
  ## The one open filter menu, if any. The menu's container is shared by every
  ## Event Log pane (one id), so its own listeners act on whichever is open.

proc menuContainer(): Element =
  ## The menu's container, made once: appended to the page and positioned under
  ## the button that opens it.
  result = document.getElementById(cstring FilterDropdownContainerId)
  if not result.isNil:
    return
  result = document.createElement(cstring"div")
  result.setAttribute(cstring"id", cstring FilterDropdownContainerId)
  result.setAttribute(cstring"class", cstring"dropdown-container")
  result.style.display = "none"
  let menu = result
  # A press inside does not move the focus, so a box clicked with the mouse
  # leaves the focus where it was and the menu open.
  menu.addEventListener(cstring"mousedown", proc(e: Event) =  # ir1-gate: propagation
    e.preventDefault())
  menu.addEventListener(cstring"keydown", proc(e: Event) =
    let ev = cast[KeyboardEvent](e)
    if ev.key != "Tab" or openMenu.button.isNil:
      return
    let edge = menuEdge(menu)
    if ev.shiftKey and edge == -1:
      # Back to `Filter`; the menu stays open, and Tab comes back in.
      e.preventDefault()
      openMenu.button.focus()
    elif not ev.shiftKey and edge == 1:
      # On past the menu, to what follows `Filter` on the page.
      e.preventDefault()
      let button = openMenu.button
      openMenu.close(false)
      focusAfter(button))
  menu.addEventListener(cstring"focusout", proc(e: Event) =
    let button = openMenu.button
    if button.isNil: return
    # Decided a frame later: a pick draws the menu again and removes the
    # element that had the focus before `showDropdown` puts it back.
    afterFrame(proc() =
      if openMenu.button == button and not focusIsWithin(button, menu):
        openMenu.close(false)))
  document.body.appendChild(menu)

# ---------------------------------------------------------------------------
# Filter button setup
# ---------------------------------------------------------------------------

proc setupFilterDropdown*(host: Element; vm: EventLogVM) =
  ## Wire the pane's filter button (`#category-image`) to the event-kind
  ## drop-down. The drop-down's container is appended once to the document
  ## (hidden) and placed under the button each time it opens; its content is
  ## remounted from the ViewModel's selection on every change. How the
  ## keyboard reaches it: "Keyboard and focus", above.
  let filterBtn = host.querySelector(cstring"#category-image")
  if filterBtn.isNil:
    console.warn(cstring"event_log: the filter button is not in the pane")
    return
  if filterBtn.hasAttribute(cstring"data-ct-filter-menu"):
    return  # already wired; a second set of listeners would open it twice
  filterBtn.setAttribute(cstring"data-ct-filter-menu", cstring"wired")
  var open = false

  proc showDropdown()

  proc apply(selection: KindSelection) =
    vm.select(selection)
    showDropdown()

  proc callbacks(): FilterDropdownCallbacks =
    FilterDropdownCallbacks(
      onTabClick: proc(tabIndex: int) =
        case tabIndex
        of 0: apply(onlyTrace())
        of 1: apply(onlyRecorded())
        else: discard,
      onTagToggle: proc(tagIndex: int) =
        var selection = vm.selectionOf
        let tag = EventTag(tagIndex)
        let checked = not selection.isTagSelected(tag)
        for kind in tagKinds[tag]:
          selection[kind] = checked
        apply(selection),
      onKindToggle: proc(tagIndex, kindIndex: int) =
        var selection = vm.selectionOf
        let kind = tagKinds[EventTag(tagIndex)][kindIndex]
        selection[kind] = not selection[kind]
        apply(selection),
      onToggleEnabled: proc() =
        ## Every kind on when any is off; every kind off otherwise.
        var selection = vm.selectionOf
        selection.allTagged(selection.anyDeselected)
        apply(selection))

  proc showDropdown() =
    let selection = vm.selectionOf
    let container = menuContainer()
    # The menu is drawn again on every pick; the focus goes back to the same
    # place in the new one (a tab, the switch or a box), not to the button.
    let focusedAt = menuStopIndex(container)
    var rows: seq[FilterTagRow] = @[]
    for tag in EventTag:
      var kinds: seq[FilterKindRecord] = @[]
      for kind in tagKinds[tag]:
        kinds.add FilterKindRecord(
          label: EVENT_LOG_KIND_NAMES[kind],
          checkState: if selection[kind]: "checked" else: "unchecked")
      rows.add FilterTagRow(label: EVENT_LOG_TAG_NAMES[tag],
                            checkState: selection.tagState(tag),
                            kinds: kinds)
    mountFilterDropdownInto(
      cast[dom_api.Element](container),
      @[FilterTabRecord(label: EVENT_LOG_BUTTON_NAMES[OnlyTrace],
                        isSelected: selection.isOnlyTrace),
        FilterTabRecord(label: EVENT_LOG_BUTTON_NAMES[OnlyRecordedEvent],
                        isSelected: selection.isOnlyRecorded)],
      rows,
      not selection.anyDeselected,
      callbacks())
    let rect = filterBtn.getBoundingClientRect()
    container.style.position = "absolute"
    container.style.top = &"{rect.bottom + FilterDropdownTriggerGap}px"
    container.style.zIndex = "1000".cstring
    container.style.display = "block"
    # Right edge on the button's right edge, as the Columns menu beside it:
    # the button sits at the toolbar's right end since 2026-12-14 (Find event,
    # Filter, Columns), and a menu hung from its LEFT edge ran off the window.
    # Measured once shown; never past the window's left edge.
    let menuWidth = container.getBoundingClientRect().width
    container.style.left = &"{max(0.0, rect.right - menuWidth)}px"
    # And inside the window, as every drop-down (D-63, ui/keep_in_window):
    # this list has no shared reveal, so it asks for the check itself.
    keepInWindow(container)
    filterBtn.classList.add(cstring"open")
    if focusedAt >= 0:
      focusMenuStop(container, focusedAt)

  proc hideDropdown() =
    let container = document.getElementById(cstring FilterDropdownContainerId)
    if not container.isNil:
      container.style.display = "none"
    filterBtn.classList.remove(cstring"open")

  proc closeMenu(focusButton: bool) =
    if not open: return
    open = false
    if openMenu.button == filterBtn:
      openMenu = OpenMenu()
    hideDropdown()
    if focusButton:
      filterBtn.focus()

  proc openMenuIn() =
    ## Opens the menu and puts the focus on the chosen tab.
    if not openMenu.button.isNil and openMenu.button != filterBtn:
      openMenu.close(false)  # another pane's menu: one at a time
    open = true
    openMenu = OpenMenu(button: filterBtn, close: closeMenu)
    setGlobalCloser(proc() = closeMenu(true))
    showDropdown()
    focusChosenTab(menuContainer())

  # A click, or Enter / Space (which click a button), opens and closes it.
  filterBtn.addEventListener(cstring"click", proc(e: Event) =
    if open: closeMenu(false)
    else: openMenuIn())
  filterBtn.addEventListener(cstring"keydown", proc(e: Event) =
    let ev = cast[KeyboardEvent](e)
    if ev.key == "ArrowDown" or (ev.key == "Tab" and not ev.shiftKey and open):
      # ↓ opens it (or goes back into it); Tab from `Filter` goes into the
      # open menu rather than past it.
      e.preventDefault()
      if open: focusChosenTab(menuContainer())
      else: openMenuIn())
  filterBtn.addEventListener(cstring"focusout", proc(e: Event) =
    if not open: return
    afterFrame(proc() =
      if open and not focusIsWithin(filterBtn, menuContainer()):
        closeMenu(false)))
