## test_calltrace_view.nim
##
## The Call Trace panel is ONE view generic over the renderer
## (Shared-DOM-Front-Ends D3). This suite renders the very proc Electron, the
## web page and the VS Code webviews render, under `MockRenderer`, and checks
## the markup the Playwright page objects read (`CallTracePane`,
## `CallTraceEntry`), driven through the ViewModel: the rows follow the
## section the store holds, a row's arguments follow its call, the selection
## and the expand state follow the VM, and the search results follow the
## engine's answer.
##
## The backend is a `MockBackendService`; what is asserted is the DOM and the
## requests a click makes.

import std/[json, options, strutils, tables, unittest]

import isonim/core/[signals, owner, async_compat]
import isonim/testing/mock_dom

import backend/[backend_service, mock_backend]
import store/[replay_data_store, types]
import session_vm
import viewmodels/[calltrace_vm, calltrace_navigation]
import views/isonim_calltrace_view
import input/[element_press, pane_presses]
import keymap/[base_keymaps, context_keys, editing_keymap, keymap_router,
               scope_path]
import viewmodels/product_mode
from ../../../../common/key_names import kpNative

proc byId(node: MockNode; id: string): MockNode =
  if node.isNil: return nil
  if node.attributes.getOrDefault("id", "") == id: return node
  for child in node.children:
    let found = byId(child, id)
    if not found.isNil: return found

proc byClass(node: MockNode; cls: string; found: var seq[MockNode]) =
  if node.isNil: return
  if cls in node.attributes.getOrDefault("class", "").split(' '):
    found.add node
  for child in node.children:
    byClass(child, cls, found)

proc allByClass(node: MockNode; cls: string): seq[MockNode] =
  byClass(node, cls, result)

proc line(index: int; name: string; depth = 0; children = false;
          key = ""): CallLine =
  CallLine(index: index.int64, name: name, depth: depth,
           hasChildren: children, callKey: (if key.len > 0: key else: $index),
           location: Location(file: "/src/main.py", line: index + 1),
           rrTicks: uint64(index + 1))

proc setup(): (ReplayDataStore, CalltraceVM, MockBackendService) =
  let mock = newMockBackendService(autoRespond = true)
  let store = createReplayDataStore(mock.toBackendService())
  (store, createCalltraceVM(store), mock)

suite "the Call Trace panel":

  test "the root and its regions carry the page object's ids":
    createRoot proc(dispose: proc()) =
      let (_, vm, _) = setup()
      let panel = renderCalltracePanel[MockRenderer, MockNode](MockRenderer(), vm)
      check "id" notin panel.attributes   # the host carries the pane's id
      check "isonim-calltrace" in panel.attributes["class"]
      check not panel.byId("calltrace-search-input-0").isNil
      check not panel.byId("calltraceScroll-0").isNil
      check panel.allByClass("calltrace-lines").len == 1
      dispose()

  test "the rows are the section the store holds":
    createRoot proc(dispose: proc()) =
      let (store, vm, _) = setup()
      let panel = renderCalltracePanel[MockRenderer, MockNode](MockRenderer(), vm)
      check panel.allByClass("calltrace-call-line").len == 0
      store.updateCalltraceSection(@[line(0, "main", children = true),
                                     line(1, "helper", 1)], 0'i64, 2'u64)
      let rows = panel.allByClass("calltrace-call-line")
      check rows.len == 2
      check rows.len == 2 and "main #0" in rows[0].textContent
      check not panel.byId("local-call-text-1").isNil
      store.updateCalltraceSection(@[line(5, "other")], 5'i64, 9'u64)
      check panel.allByClass("calltrace-call-line").len == 1
      check not panel.byId("local-call-text-5").isNil
      dispose()

  test "a row's arguments follow its call":
    createRoot proc(dispose: proc()) =
      let (store, vm, _) = setup()
      let panel = renderCalltracePanel[MockRenderer, MockNode](MockRenderer(), vm)
      var args = initTable[string, seq[CallArg]]()
      args["0"] = @[CallArg(name: "x", text: "1"), CallArg(name: "y", text: "2")]
      store.updateCalltraceSection(@[line(0, "main")], 0'i64, 1'u64,
                                   args = args)
      let shown = panel.allByClass("call-arg")
      check shown.len == 2
      check not panel.byId("call-arg-text-0-y").isNil
      check panel.byId("call-arg-text-0-y").textContent == "2"
      dispose()

  test "the selected row is marked":
    createRoot proc(dispose: proc()) =
      let (store, vm, _) = setup()
      let panel = renderCalltracePanel[MockRenderer, MockNode](MockRenderer(), vm)
      store.updateCalltraceSection(@[line(0, "main"), line(1, "helper")],
                                   0'i64, 2'u64)
      vm.selectEntry(some(1'i64))
      let rows = panel.allByClass("calltrace-call-line")
      check rows.len == 2
      check rows.len == 2 and "event-selected" in rows[1].attributes["class"]
      check rows.len == 2 and "event-selected" notin rows[0].attributes["class"]
      dispose()

  test "a row carries the identity a press is performed on":
    # What a press on the call or its toggle does is the pointer keymap's
    # row, performed by `input/pane_presses` (`test_plat64_pane_presses`);
    # the row draws what that procedure reads.
    createRoot proc(dispose: proc()) =
      let (store, vm, _) = setup()
      let panel = renderCalltracePanel[MockRenderer, MockNode](MockRenderer(), vm)
      store.updateCalltraceSection(@[line(0, "main", children = true,
                                          key = "k0")], 0'i64, 1'u64)
      let rows = panel.allByClass("calltrace-call-line")
      check rows.len == 1
      check rows.len == 1 and rows[0].attributes.getOrDefault("data-call-index") == "0"
      check rows.len == 1 and rows[0].attributes.getOrDefault("data-call-key") == "k0"
      check panel.allByClass("toggle-call").len == 1
      dispose()

  test "a row's hover text names its call and where it is":
    createRoot proc(dispose: proc()) =
      let (store, vm, _) = setup()
      let panel = renderCalltracePanel[MockRenderer, MockNode](MockRenderer(), vm)
      var a = line(0, "hash")
      a.location = Location(file: "/lib/poseidon2.nr", line: 42)
      var b = line(1, "hash")
      b.location = Location(file: "/lib/sha256.nr", line: 7)
      var c = line(2, "anonymous")
      c.location = Location(file: "", line: 0)
      store.updateCalltraceSection(@[a, b, c], 0'i64, 3'u64)
      let rows = panel.allByClass("calltrace-call-line")
      check rows.len == 3
      if rows.len == 3:
        let ta = rows[0].attributes.getOrDefault("title")
        let tb = rows[1].attributes.getOrDefault("title")
        # D-117 (G11): the file's last two path parts, not the whole path.
        check "lib/poseidon2.nr:42" in ta
        check "lib/sha256.nr:7" in tb
        # Two calls of one name are told apart on hover, not only by script.
        check ta != tb
        check "hash" in ta and "hash" in tb
        # No recorded location: no hover text, rather than an empty one.
        check rows[2].attributes.getOrDefault("title", "") == ""
      # A row element reused for another call follows it.
      var d = line(0, "main")
      d.location = Location(file: "/src/other.py", line: 3)
      store.updateCalltraceSection(@[d], 0'i64, 1'u64)
      let again = panel.allByClass("calltrace-call-line")
      check again.len == 1 and
        "src/other.py:3" in again[0].attributes.getOrDefault("title")
      dispose()

  test "the search results follow the engine's answer":
    createRoot proc(dispose: proc()) =
      let (_, vm, _) = setup()
      let panel = renderCalltracePanel[MockRenderer, MockNode](MockRenderer(), vm)
      var hosts = panel.allByClass("call-search-results")
      check hosts.len == 1 and "hidden" in hosts[0].attributes["class"]
      vm.setBackendSearchResults(@[
        CalltraceSearchResult(name: "helper", key: "3", rrTicks: 7'u64,
          location: Location(file: "/src/main.py", line: 4)),
        CalltraceSearchResult(name: "helper", key: "9", rrTicks: 21'u64,
          location: Location(file: "/src/main.py", line: 4))])
      let rows = panel.allByClass("search-result")
      check rows.len == 2
      check rows.len == 2 and rows[0].textContent.contains("helper")
      check "hidden" notin hosts[0].attributes["class"]
      dispose()

  test "a search result jumps to its own call":
    createRoot proc(dispose: proc()) =
      let (_, vm, mock) = setup()
      let panel = renderCalltracePanel[MockRenderer, MockNode](MockRenderer(), vm)
      vm.setBackendSearchResults(@[
        CalltraceSearchResult(name: "helper", key: "3", rrTicks: 7'u64,
          location: Location(file: "/src/main.py", line: 4)),
        CalltraceSearchResult(name: "helper", key: "9", rrTicks: 21'u64,
          location: Location(file: "/src/main.py", line: 4))])
      mock.clearReceivedCommands()
      let results = panel.allByClass("search-result")
      # CONTROL: the view holds no press handler of its own (a fired press
      # used to jump here).
      results[0].fireEvent("mousedown")
      results[0].fireEvent("click")
      check mock.findCommand("ct/calltrace-jump").isNone
      # The press is routed (Input-Routing-And-Keymaps.md §5.1): with no row
      # of its own it runs the operation the result carries, performed on
      # the result its index names — what the page's pointer listener does.
      let router = initKeymapRouter(bkCua, KeyDelivery(frontEnd: feDesktop,
        platform: pkLinux, keyProtocol: kpNative))
      for (i, ticks) in [(1, 21), (0, 7)]:
        mock.clearReceivedCommands()
        let el = results[i]
        let outcome = resolveElementPress(
          routerResolver(router, SessionFacts(product: pmDebug, replayLoaded: true)),
          @[element(ekWindow, "window"), pane("calltrace")], ButtonElementKind,
          el.attributes.getOrDefault(OperationAttribute, ""), {}, "Click")
        check outcome.operation == "calltrace.jump-to-search-result"
        check el.attributes.getOrDefault("data-ct-press", "") == "down"
        check pressCalltrace(vm, outcome.operation, proc(name: string): string =
          el.attributes.getOrDefault(name, ""))
        let jump = mock.findCommand("ct/calltrace-jump")
        check jump.isSome
        check jump.isSome and jump.get.args["rrTicks"].getInt == ticks
      dispose()

suite "the call trace's search answer":
  # `setSearchQuery` asks `ct/search-calltrace` and the VM applies the answer
  # itself — the replay server's `CallSearchResponseBody`: at most the pane's
  # window of calls, and how many match in the whole trace.

  proc answer(names: openArray[string]; total: int): JsonNode =
    var calls = newJArray()
    for i, n in names:
      calls.add %*{"key": $(i + 1), "depth": 0,
                   "location": {"highLevelFunctionName": n, "rrTicks": 10 * (i + 1)}}
    %*{"type": "response", "command": "ct/search-calltrace", "success": true,
       "body": {"calls": calls, "total": total}}

  test "the answer is applied, and a window shorter than the matches says so":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService()
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createCalltraceVM(store)
      let panel = renderCalltracePanel[MockRenderer, MockNode](MockRenderer(), vm)
      mock.expect("ct/search-calltrace", answer(["parse", "parse_expr"], 7))
      vm.setSearchQuery("parse")
      drainPlatformCallbacks()
      check vm.backendSearchResults.val.len == 2
      check vm.backendSearchResults.val.len == 2 and
            vm.backendSearchResults.val[1].name == "parse_expr" and
            vm.backendSearchResults.val[1].rrTicks == 20
      check vm.backendSearchTotal.val == 7
      check allByClass(panel, "search-result").len == 2
      let summary = allByClass(panel, "call-search-summary")
      check summary.len == 1
      check summary.len == 1 and summary[0].styles.getOrDefault("display") == "block"
      check summary.len == 1 and summary[0].textContent.contains("2 of 7")
      dispose()

  test "an answer for a query the reader has since changed is dropped":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService()
      mock.deferResponses = true
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createCalltraceVM(store)
      vm.setSearchQuery("parse")
      vm.searchQuery.val = "eval"     # typed on before the answer came
      mock.settleDeferred(answer(["parse"], 1))
      check vm.backendSearchResults.val.len == 0
      dispose()

  test "clearing the query clears the results":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService()
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createCalltraceVM(store)
      mock.expect("ct/search-calltrace", answer(["parse"], 1))
      vm.setSearchQuery("parse")
      drainPlatformCallbacks()
      check vm.backendSearchResults.val.len == 1
      vm.setSearchQuery("")
      check vm.backendSearchResults.val.len == 0
      check vm.backendSearchTotal.val == 0
      dispose()

  test "Call Trace header Process Picker hides on single process and switches cleanly on multi-process":
    createRoot proc(disposeRoot: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let session = createSessionVM(mock.toBackendService())
      session.initializePanelViewModels()
      var switchedTo: seq[string] = @[]
      session.onSwitchProcessProc = proc(recId: string) =
        switchedTo.add(recId)

      let panel = renderCalltracePanel[MockRenderer, MockNode](MockRenderer(), session.calltraceVM)

      # Single-process session: Process Picker stays hidden.
      session.setProcessTree([
        ProcessTreeEntry(recordingId: "rec-0", role: "cl_0_nimbus", displayName: "nimbus.ct", threadCount: 1'u32),
      ])
      let pickersSingle = allByClass(panel, "calltrace-process-picker")
      check pickersSingle.len == 1
      check pickersSingle[0].styles.getOrDefault("display") == "none"

      # Multi-process session (6 processes): shows active process name + language pill + (6) badge.
      session.setProcessTree([
        ProcessTreeEntry(recordingId: "rec-0", role: "cl_0_nimbus", displayName: "cl_0_nimbus.ct", threadCount: 1'u32),
        ProcessTreeEntry(recordingId: "rec-1", role: "cl_1_prysm", displayName: "cl_1_prysm.ct", threadCount: 2'u32),
        ProcessTreeEntry(recordingId: "rec-2", role: "cl_2_lighthouse", displayName: "cl_2_lighthouse.ct", threadCount: 1'u32),
        ProcessTreeEntry(recordingId: "rec-3", role: "el_0_geth", displayName: "el_0_geth.ct", threadCount: 1'u32),
        ProcessTreeEntry(recordingId: "rec-4", role: "el_1_reth", displayName: "el_1_reth.ct", threadCount: 1'u32),
        ProcessTreeEntry(recordingId: "rec-5", role: "cl_3_lodestar", displayName: "cl_3_lodestar.ct", threadCount: 1'u32),
      ])
      check pickersSingle[0].styles.getOrDefault("display") == "flex"

      let triggers = allByClass(panel, "calltrace-process-picker-trigger")
      check triggers.len == 1
      let triggerText = triggers[0].textContent
      check "cl_0_nimbus" in triggerText
      check "Nim" in triggerText
      check "(6)" in triggerText

      # Dropdown starts closed, opens on trigger click, and lists all 6 processes.
      let menus = allByClass(panel, "calltrace-process-picker-menu")
      check menus.len == 1
      check menus[0].styles.getOrDefault("display") == "none"

      triggers[0].fireEvent("click")
      check session.calltraceVM.processPickerOpen.val
      check menus[0].styles.getOrDefault("display") == "block"

      let options = allByClass(panel, "calltrace-process-picker-option")
      check options.len == 6
      check options[1].attributes.getOrDefault("data-process-role") == "cl_1_prysm"
      check options[1].attributes.getOrDefault("data-recording-id") == "rec-1"

      # Clicking an option invokes SessionViewModel.onSwitchProcess and closes dropdown.
      options[1].fireEvent("click")
      check switchedTo == @["rec-1"]
      check session.activeProcessRecordingId.val == "rec-1"
      check not session.calltraceVM.processPickerOpen.val
      check "cl_1_prysm" in triggers[0].textContent
      check "Go" in triggers[0].textContent

      session.dispose()
      disposeRoot()

suite "D-117: the Call Trace pane as its spec draws it":
  ## codetracer-specs GUI/Core-Panes/Call-Trace-Pane.md: the row's search,
  ## the right-click menu, Jump to Call Site's last step, the tooltip's path,
  ## and Left on an open call.

  test "a row matches the search by its name, an argument value or its result":
    let r = callRowOf(line(3, "connect", 1),
                      @[CallArg(name: "a", text: "\"Depot\""),
                        CallArg(name: "b", text: "\"Ashford\""),
                        CallArg(name: ReturnArgName, text: "12")])
    check r.callRowMatches("conn")
    check r.callRowMatches("ASHFORD")        # case is ignored
    check r.callRowMatches("12")             # the result
    check not r.callRowMatches("a:")         # argument NAMES are not searched
    check not r.callRowMatches("zzzz")
    check r.callRowMatches("")               # no query: every row

  test "the menu is the spec's, an entry that doesn't apply left out":
    proc labels(es: seq[CallMenuEntry]): seq[string] =
      for e in es: result.add e.label
    var parent = line(4, "pack", 1, children = true)
    parent.isExpanded = true
    let args = @[CallArg(name: "order", text: "1")]
    check parent.callRowMenuOf(args).labels == @["Jump to Definition",
      "Jump to Call Site", "Expand All Children", "Collapse",
      "Add Arguments to Scratchpad", "Copy Function Name"]
    # A folded call: Collapse stays, greyed, and says why.
    parent.isExpanded = false
    let folded = parent.callRowMenuOf(args)
    check folded.len == 6
    for e in folded:
      if e.action == cmCollapse:
        check not e.enabled
        check e.reason == "Its calls are already hidden"
      else:
        check e.enabled
    # A root call with no calls, no arguments and no file: only the copy.
    var root = line(0, "<top-level>", 0)
    root.location = Location(file: "", line: 0)
    check root.callRowMenuOf(@[CallArg(name: ReturnArgName, text: "0")]).labels ==
      @["Copy Function Name"]

  test "a step out that stops on the call's def line is one step short":
    let site = CallSiteJump(stage: cssSteppingOut, file: "/lib/models.rb",
                            line: 35, rrTicks: 239'u64)
    let defLine = DebuggerState(location: Location(file: "/lib/models.rb",
                                                   line: 34), rrTicks: 238'u64)
    check isDefinitionStep(defLine, site)
    # The caller's line, in another file or at another time, is the site.
    check not isDefinitionStep(DebuggerState(location: Location(
      file: "/lib/routing.rb", line: 69), rrTicks: 238'u64), site)
    check not isDefinitionStep(DebuggerState(location: Location(
      file: "/lib/models.rb", line: 34), rrTicks: 200'u64), site)

  test "the tooltip names the file by its last two path parts":
    check shortCallPath("/Users/a/project/lib/pricing.rb") == "lib/pricing.rb"
    check shortCallPath("main.rb") == "main.rb"
    check shortCallPath("") == ""

  test "Left folds an open call before it moves to the caller":
    createRoot proc(dispose: proc()) =
      let (store, vm, mock) = setup()
      var a = line(0, "main", 0, children = true)
      a.isExpanded = true
      let b = line(1, "helper", 1)
      store.updateCalltraceSection(@[a, b], 0'i64, 2'u64)
      vm.selectEntry(some(1'i64))
      vm.selectParent()                         # a leaf: to its caller
      check vm.selectedEntry.val == some(0'i64)
      mock.clearReceivedCommands()
      vm.selectParent()                         # open: fold it, stay
      check mock.findCommand("ct/collapse-calls").isSome
      check vm.selectedEntry.val == some(0'i64)
      dispose()
