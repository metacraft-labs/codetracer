## test_tab_lists_a11y.nim — every tab switcher tells a screen reader what it
## is (docs/UI-Design-Decisions.md, D-134).
##
## Each segmented tab switcher must render as the ARIA tabs pattern
## (https://www.w3.org/WAI/ARIA/apg/patterns/tabs/): the track is
## `role="tablist"` with an `aria-label`; each tab is `role="tab"` with
## `aria-selected` "true" on exactly the chosen one and "false" on the rest,
## and never `aria-pressed` (a toggle's state). After the choice changes, the
## markup follows it.
##
## The keyboard side (arrows, Home, End, one Tab stop) lives in
## `keyboard_focus.nim` and runs only in a browser; it is checked live in the
## app, not here.

import std/[strutils, tables, unittest]
import isonim/core/[owner, signals, computation]
import isonim/testing/mock_dom

import ../../backend/mock_backend
import ../../store/replay_data_store
import ../../viewmodels/[editor_vm, flow_vm, search_vm, ci_panel_vm, event_log_vm]
import ../../views/[isonim_flow_view, isonim_search_view, isonim_ci_panel_view,
                    isonim_chronology_view, isonim_event_log_filter_dropdown_view,
                    tab_list_a11y]

proc attr(n: MockNode; name: string): string =
  n.attributes.getOrDefault(name, "")

proc findByClass(n: MockNode; cls: string): MockNode =
  if n.isNil or n.kind != mnkElement: return nil
  if cls in n.attr("class").splitWhitespace(): return n
  for c in n.children:
    let f = findByClass(c, cls)
    if not f.isNil: return f
  nil

proc tabsOf(list: MockNode): seq[MockNode] =
  for c in list.children:
    if c.kind == mnkElement and c.attr("role") == TabRole:
      result.add c

proc textOf(n: MockNode): string =
  if n.kind == mnkText: return n.text
  for c in n.children: result.add textOf(c)

proc checkTabList(root: MockNode; cls, label: string; tabCount: int;
                  selected: string) =
  ## The track `cls` is a tab list named `label`, with `tabCount` tabs, only
  ## the one whose words start with `selected` chosen, and no `aria-pressed`.
  let list = findByClass(root, cls)
  check not list.isNil
  if list.isNil: return
  check list.attr("role") == TabListRole
  check list.attr("aria-label") == label
  let tabs = tabsOf(list)
  check tabs.len == tabCount
  var chosen: seq[string]
  for t in tabs:
    check t.attr("aria-selected") in ["true", "false"]
    check not t.attributes.hasKey("aria-pressed")
    if t.attr("aria-selected") == "true":
      chosen.add textOf(t).strip()
  check chosen.len == 1
  if chosen.len == 1:
    check chosen[0].startsWith(selected)

proc makeStore(): ReplayDataStore =
  createReplayDataStore(newMockBackendService(autoRespond = true).toBackendService())

suite "D-134: every tab switcher is a tab list for screen readers":

  test "Flow: Call / Line / Function, following the mode":
    createRoot proc(dispose: proc()) =
      let vm = createFlowVM(makeStore())
      let panel = renderFlowPanel[MockRenderer, MockNode](MockRenderer(), vm)
      checkTabList(panel, "flow-mode-selector", "Flow mode", 3,
                   textOf(tabsOf(findByClass(panel, "flow-mode-selector"))[0]).strip())
      vm.setMode(fmFunction)
      checkTabList(panel, "flow-mode-selector", "Flow mode", 3,
                   textOf(tabsOf(findByClass(panel, "flow-mode-selector"))[2]).strip())
      dispose()

  test "Search: the four modes, following the mode":
    createRoot proc(dispose: proc()) =
      let vm = createSearchVM(makeStore())
      let panel = renderSearchPanel[MockRenderer, MockNode](MockRenderer(), vm)
      let first = textOf(tabsOf(findByClass(panel, "search-mode-selector"))[0]).strip()
      checkTabList(panel, "search-mode-selector", "Search mode", 4, first)
      vm.setMode(smFile)
      let second = textOf(tabsOf(findByClass(panel, "search-mode-selector"))[1]).strip()
      checkTabList(panel, "search-mode-selector", "Search mode", 4, second)
      dispose()

  test "CI: the run-status filters are tabs, not pressed toggles":
    createRoot proc(dispose: proc()) =
      let editor = createEditorVM(makeStore())
      let vm = createCiPanelVM(editor)
      vm.setAuthenticated("dev@acme.test", "default", @[
        CiTenantItem(tenantId: "t1", slug: "acme", displayName: "Acme", role: "Owner")])
      let root = renderCiPanel[MockRenderer, MockNode](MockRenderer(), vm)
      checkTabList(root, "ci-panel-filters", "Run status", 4, "All")
      vm.setStatusFilter("Failed")
      checkTabList(root, "ci-panel-filters", "Run status", 4, "Failed")
      dispose()

  test "Chronology: High-level / All":
    createRoot proc(dispose: proc()) =
      let vm = createEventLogVM(makeStore())
      let panel = renderChronologyPanel[MockRenderer, MockNode](MockRenderer(), vm)
      let list = findByClass(panel, "ct-chron-importance")
      check not list.isNil
      if not list.isNil:
        let want = if vm.importanceFilter.val == ifAll: "All" else: "High-level"
        checkTabList(panel, "ct-chron-importance", "Event importance", 2, want)
      dispose()

  test "Event Log filter menu: Trace events / Recorded events":
    let panel = renderFilterDropdownPanel[MockRenderer, MockNode](MockRenderer(), @[
      FilterTabRecord(label: "Trace events", isSelected: false),
      FilterTabRecord(label: "Recorded events", isSelected: true)], @[])
    checkTabList(panel, "ct-filter-tabs", "Events shown", 2, "Recorded events")

  test "Event Log filter menu: the tab list holds only the tabs; the switch is heard (#1075)":
    let panel = renderFilterDropdownPanel[MockRenderer, MockNode](MockRenderer(), @[
      FilterTabRecord(label: "Trace events", isSelected: true),
      FilterTabRecord(label: "Recorded events", isSelected: false)], @[],
      filtersEnabled = true)
    # Nothing but tabs in the tab list.
    let list = findByClass(panel, "ct-filter-tabs")
    check not list.isNil
    if not list.isNil:
      for c in list.children:
        if c.kind == mnkElement:
          check c.attr("role") == TabRole
    # The switch is a named switch, and nothing around it hides it.
    let track = findByClass(panel, "ct-toggle")
    let sw = findByClass(panel, "ct-toggle-input")
    check not track.isNil and not sw.isNil
    if not track.isNil and not sw.isNil:
      check not track.attributes.hasKey("aria-hidden")
      check sw.attr("role") == "switch"
      check sw.attr("aria-label") == FilterSwitchLabel
    # And it is not inside the tab list.
    check findByClass(list, "ct-toggle-input").isNil

  test "ariaSelected says true or false, nothing else":
    check ariaSelected(true) == "true"
    check ariaSelected(false) == "false"
