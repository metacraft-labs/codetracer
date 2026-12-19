## viewmodel/views/event_log_filter_dropdown_setup.nim
##
## Shared Event Log filter-dropdown setup: the event-kind × tag mapping, the
## `KindSelection` helpers, and `setupFilterDropdown` that wires the pane's
## filter button (`#category-image`) to the drop-down.
##
## Extracted from `ui/event_log.nim` so both the desktop UI and the VS Code
## webview panel can call `setupFilterDropdown` without the desktop needing to
## import `renderer.nim` or Monaco.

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
# Filter button setup
# ---------------------------------------------------------------------------

proc setupFilterDropdown*(host: Element; vm: EventLogVM) =
  ## Wire the pane's filter button (`#category-image`) to the event-kind
  ## drop-down. The drop-down's container is appended once to the document
  ## (hidden) and placed under the button each time it opens; its content is
  ## remounted from the ViewModel's selection on every change.
  let filterBtn = host.querySelector(cstring"#category-image")
  if filterBtn.isNil:
    console.warn(cstring"event_log: the filter button is not in the pane")
    return
  var open = false
  var focused = false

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
    var container = document.getElementById(cstring FilterDropdownContainerId)
    if container.isNil:
      # Created once; a mousedown inside it does not blur the filter button,
      # which keeps the menu open while a box is checked.
      container = document.createElement(cstring"div")
      container.setAttribute(cstring"id", cstring FilterDropdownContainerId)
      container.setAttribute(cstring"class", cstring"dropdown-container")
      container.addEventListener(cstring"mousedown", proc(e: Event) =  # ir1-gate: propagation
        e.preventDefault())
      document.body.appendChild(container)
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
    container.style.left = &"{rect.left}px"
    container.style.zIndex = "1000".cstring
    container.style.display = "block"
    filterBtn.classList.add(cstring"open")
    filterBtn.focus()

  proc hideDropdown() =
    let container = document.getElementById(cstring FilterDropdownContainerId)
    if not container.isNil:
      container.style.display = "none"
    filterBtn.classList.remove(cstring"open")

  filterBtn.addEventListener(cstring"focus", proc(e: Event) =
    focused = true
    showDropdown())
  filterBtn.addEventListener(cstring"blur", proc(e: Event) =
    if open or focused:
      focused = false
      open = false
      hideDropdown())
  filterBtn.addEventListener(cstring"click", proc(e: Event) =
    open = not open
    if not open and focused:
      cast[Element](e.target).blur())
  # Escape closes it with every other drop-down (`views/keyboard_focus`), by
  # blurring the button: the button holds the focus while the menu is open.
