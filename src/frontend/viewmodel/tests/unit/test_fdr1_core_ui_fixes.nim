## test_fdr1_core_ui_fixes.nim — regression suites for Milestone FDR-1
## (Shared Core CodeTracer UI Bugs: FDR-1.1, FDR-1.2, FDR-1.3, FDR-1.5).
##
## Fakes (backend boundary only):
## - `MockBackendService` (`backend/mock_backend.nim`) stands in for the DAP
##   transport so stores, `StopLoader`, and ViewModels can be driven headlessly.
## - `MockRenderer` / `MockNode` (`isonim/testing/mock_dom.nim`) renders the
##   generic IsoNim views (`renderStatePanel`, `renderFilesystemPanel`,
##   `renderLowLevelCodePanel`, `renderCalltracePanel`) without a browser.

import std/[json, options, os, sets, strutils, tables, unittest]

import isonim/core/[owner, signals]
import isonim/testing/mock_dom
import isonim/viewmodel

import backend/[backend_service, mock_backend]
import sdk/stop_loader
import session_vm
import store/[replay_data_store, types]
import viewmodels/[
  calltrace_vm, filesystem_vm, flow_layout, flow_vm, low_level_code_vm,
  origin_chain_types, state_vm
]
import views/[
  isonim_calltrace_view, isonim_filesystem_view, isonim_low_level_code_view,
  isonim_state_view
]

const
  ZkShieldsFixturePath =
    currentSourcePath().parentDir / ".." / "fixtures" / "flow" /
    "zk_shields_flow_window.json"
  ZkShieldsFixtureText = staticRead(ZkShieldsFixturePath)
  RepoRoot = currentSourcePath().parentDir / ".." / ".." / ".." / ".." / ".."

proc findAll(node: MockNode; pred: proc(n: MockNode): bool;
             found: var seq[MockNode]) =
  if node.isNil: return
  if pred(node): found.add node
  for child in node.children:
    findAll(child, pred, found)

proc allByClass(node: MockNode; cls: string): seq[MockNode] =
  findAll(node, proc(n: MockNode): bool =
    cls in n.attributes.getOrDefault("class", "").split(' '), result)

proc textContent(node: MockNode): string =
  if node.isNil: return ""
  result = node.text
  for child in node.children:
    result.add textContent(child)

proc makeVar(name, val, typ: string): Variable =
  Variable(name: name, value: val, typeName: typ)

# ===========================================================================
# FDR-1.1 — Eliminate leaked `return nil` in omniscient inline hints
# ===========================================================================

suite "FDR-1.1: sentinel None return values never leak into inline flow":

  test "Noir zk_shields fixture suppresses kind=30 None sentinel returns":
    let view = parseJson(ZkShieldsFixtureText)["viewUpdate"]
    let window = flowLayoutWindowOf(view)
    # Step 0 (line 1) and last step (step 75, line 18) both carry
    # `"return": {"kind": 30, "typ": {"langType": "None"}}` on the wire.
    let first = window.steps[0]
    let last = window.steps[^1]
    check first.beforeReturn.value.isNil
    check textOf(first.beforeReturn) == ""
    check "return" notin first.exprOrder
    check last.beforeReturn.value.isNil
    check textOf(last.beforeReturn) == ""
    check "return" notin last.exprOrder
    # Flow pane rows must not contain a bogus `return` / `nil` entry either.
    for row in flowStepEntriesOf(window, "shield.nr"):
      check row.expression != "return"

  test "Nim let-binding step with sentinel kind=30 return keeps variable and drops return nil":
    let view = %*{
      "location": {"path": "/proj/src/framecodec.nim", "functionName": "static"},
      "steps": [{
        "stepCount": 0,
        "position": 20,
        "loop": 0,
        "iteration": 0,
        "rrTicks": 9,
        "exprOrder": ["wireVersion", "return"],
        "beforeValues": {
          "wireVersion": {"kind": 7, "i": "1", "typ": {"kind": 7, "langType": "int"}},
          "return": {"kind": 30, "typ": {"kind": 16, "langType": "None", "cType": "None"}}
        },
        "afterValues": {},
        "events": []
      }]
    }
    let window = flowLayoutWindowOf(view)
    check window.steps.len == 1
    let step = window.steps[0]
    check step.beforeValues.len == 1
    check step.beforeValues[0].expression == "wireVersion"
    check textOf(step.beforeValues[0]) == "1"
    check step.beforeReturn.value.isNil
    check textOf(step.beforeReturn) == ""
    check step.exprOrder == @["wireVersion"]

  test "real non-None return value is still preserved in beforeReturn and exprOrder":
    let view = %*{
      "location": {"path": "/proj/src/shield.nr", "functionName": "iterate_asteroids"},
      "steps": [{
        "stepCount": 0,
        "position": 14,
        "loop": 0,
        "iteration": 0,
        "rrTicks": 100,
        "exprOrder": ["result", "return"],
        "beforeValues": {
          "result": {"kind": 12, "b": true, "typ": {"kind": 12, "langType": "bool"}},
          "return": {"kind": 12, "b": true, "typ": {"kind": 12, "langType": "bool"}}
        },
        "afterValues": {},
        "events": []
      }]
    }
    let window = flowLayoutWindowOf(view)
    let step = window.steps[0]
    check not step.beforeReturn.value.isNil
    check step.beforeReturn.expression == "return"
    check textOf(step.beforeReturn) == "true"
    check "return" in step.exprOrder

# ===========================================================================
# FDR-1.2 — Stuck "Loading..." indicators in VARIABLES and FILES
# ===========================================================================

suite "FDR-1.2: VARIABLES and FILES Loading... clears once data is rendered":

  test "VARIABLES hides Loading... when variables are already populated":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = false)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createStateVM(store)
      store.updateLocals(@[
        makeVar("initial_shield", "0x2710", "Field"),
        makeVar("wireVersion", "1", "int")
      ])
      # Simulate a background reload or stale in-flight request setting lsLoading
      # while variables are already populated and interactive.
      store.locals.loadingState.val = lsLoading

      let r = MockRenderer()
      let panel = renderStatePanel[MockRenderer, MockNode](r, vm)
      let marks = panel.allByClass("loading-indicator")
      check marks.len == 1
      check marks[0].styles.getOrDefault("display", "") == "none"

      # When there are NO variables yet and lsLoading is active, Loading... IS
      # shown and the empty-overlay is hidden so the two never overlap.
      store.locals.locals.val = @[]
      check marks[0].styles.getOrDefault("display", "") == "block"
      let empties = panel.allByClass("empty-overlay")
      check empties.len == 1
      check empties[0].styles.getOrDefault("display", "") == "none"
      dispose()

  test "StopLoader clears locals loadingState when closed or settled":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      mock.deferResponses = true
      let session = createSessionVM(mock.toBackendService())
      session.store.claimLocalsLoading()
      session.initializePanelViewModels()
      let loader = createStopLoader(session, {spLocals})
      session.store.updateDebuggerPosition(10, "/src/main.nr", 1)
      loader.loadStop()
      check session.store.locals.loadingState.val == lsLoading
      # Closing the pane while a load is in flight must not strand lsLoading.
      loader.setPaneOpen(spLocals, false)
      check session.store.locals.loadingState.val == lsIdle
      dispose()

  test "FILES strips stale Loading... placeholder when folder has real files":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createFilesystemVM(store)
      let root = FilesystemEntryNode(
        id: "0", text: "project", path: "/proj", isFolder: true,
        children: @[
          FilesystemEntryNode(
            id: "1", text: "src", path: "/proj/src", isFolder: true,
            children: @[
              FilesystemEntryNode(
                id: "2", text: "framecodec.nim",
                path: "/proj/src/framecodec.nim", isFolder: false),
              FilesystemEntryNode(
                id: "3", text: "Loading...", path: "", isFolder: false)
            ]
          )
        ]
      )
      vm.setRoot(root)
      vm.expandPath("/proj")
      vm.expandPath("/proj/src")

      let r = MockRenderer()
      let panel = renderFilesystemPanel[MockRenderer, MockNode](r, vm)
      let allText = textContent(panel)
      check "framecodec.nim" in allText
      # The root loading overlay is hidden (`hidden` class), and no treeitem
      # child under `src` may show a stale `Loading...` row.
      let anchors = panel.allByClass("jstree-anchor")
      var sawFile = false
      for anchor in anchors:
        let t = anchor.textContent.strip()
        if t == "framecodec.nim": sawFile = true
        check t != "Loading..."
      check sawFile
      dispose()

  test "FILES triggers lazy load for an already-expanded Loading... stub":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createFilesystemVM(store)
      var requested: seq[string] = @[]
      vm.onFolderExpanded = proc(path: string) =
        requested.add(path)

      # Pre-mark `/proj/src` as expanded (e.g. via openedPaths or prior state)
      # before setting a tree where `/proj/src` is still a "Loading..." stub.
      vm.setExpandedPaths(toHashSet(["/proj", "/proj/src"]))
      let stubRoot = FilesystemEntryNode(
        id: "0", text: "project", path: "/proj", isFolder: true,
        children: @[
          FilesystemEntryNode(
            id: "1", text: "src", path: "/proj/src", isFolder: true,
            children: @[
              FilesystemEntryNode(
                id: "2", text: "Loading...", path: "", isFolder: false)
            ]
          )
        ]
      )
      vm.setRoot(stubRoot)
      check "/proj/src" in requested

      # Calling expandPath again on an already-expanded stub also triggers load.
      requested.setLen(0)
      vm.expandPath("/proj/src")
      check "/proj/src" in requested
      dispose()

# ===========================================================================
# FDR-1.3 — Clean variable type display & origin badge icons/tooltips
# ===========================================================================

suite "FDR-1.3: VARIABLES rows show clean types and valid origin badge assets/tooltips":

  test "ariaLabelForSummary never ends with a dangling colon when terminatorExpr is empty":
    let prefs = defaultOriginPreferences()
    let recStart = OriginSummary(
      terminatorKind: tkwRecordingStart,
      terminatorExpr: "",
      isPlaceholder: false
    )
    let label = ariaLabelForSummary(recStart, prefs)
    check label.len > 0
    check not label.endsWith(": ")
    check not label.endsWith(":")

    let unknownSrc = OriginSummary(
      terminatorKind: tkwUnknownSource,
      terminatorExpr: "",
      isPlaceholder: false
    )
    let unkLabel = ariaLabelForSummary(unknownSrc, prefs)
    check unkLabel.len > 0
    check not unkLabel.endsWith(": ")
    check not unkLabel.endsWith(":")

  test "no per-kind origin-icon masks (D-68); external mask URLs resolve inside the build directory (../../public)":
    let buttonStyl = readFile(RepoRoot / "src/frontend/styles/components/button.styl")
    # D-68: the value-origin button has one icon, the design system's
    # ICON_ORIGIN; no stylesheet paints a file from resources/origin-icons/.
    check "../../../public/resources/origin-icons/" notin buttonStyl
    check "resources/origin-icons/" notin buttonStyl
    check "mask-image: ICON_ORIGIN" in buttonStyl
    # The masks still loaded at run time through an external `url(...)` (not
    # inlined with `embedurl`) are read relative to the built stylesheet, so
    # they climb two levels, not three, to reach public/.
    # Any quoting counts (`url('…')`, `url("…")`, `url(…)`); comment lines
    # don't. Exactly the trace button's two, so a new external mask is seen.
    var externalMaskUrls = 0
    for line in buttonStyl.splitLines:
      if line.strip.startsWith("//"):
        continue
      if "url(" in line and "embedurl(" notin line:
        inc externalMaskUrls
        check "../../../public/" notin line
    check externalMaskUrls == 2
    check "--trace-button-icon: url('../../public/resources/shared/build_play.svg')" in buttonStyl
    check "--trace-button-icon: url('../../public/resources/shared/build_chevron_down.svg')" in buttonStyl

# ===========================================================================
# FDR-1.5 — Event Log header sizing, Call Trace & Low Level Code overflow/tooltips
# ===========================================================================

suite "FDR-1.5: Event Log header sizing and Low Level Code / Call Trace tooltips":

  test "Event Log kind column stylesheet is wide enough for KIND header without !important 2.3ch cap":
    let styl = readFile(RepoRoot / "src/frontend/styles/components/event_log.styl")
    let startIdx = styl.find(".eventLog-event")
    check startIdx >= 0
    let blockSlice = styl[startIdx ..< min(styl.len, startIdx + 350)]
    check "max-width: 2.3ch" notin blockSlice
    check "min-width: 2.3ch" notin blockSlice

  test "Low Level Code instruction rows expose hover tooltips and expandable other column":
    let styl = readFile(RepoRoot / "src/frontend/styles/components/low_level_editor.styl")
    check "grid-template-columns: minmax(5em, max-content) 6em 18em 14em" notin styl

    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createLowLevelCodeVM(store)
      vm.setInstructions(@[
        LowLevelInstruction(
          offset: 98240198104738'i64,
          name: "callq",
          args: "0x5959541c5481",
          other: "nimFrame at 0x5959541c5481 (framecodec.nim:42)",
          highLevelPath: "/proj/src/framecodec.nim",
          highLevelLine: 42
        )
      ])
      let r = MockRenderer()
      let panel = renderLowLevelCodePanel[MockRenderer, MockNode](r, vm)
      let others = panel.allByClass("low-level-code-instruction-other")
      check others.len == 1
      check others[0].attributes.getOrDefault("title", "") ==
        "nimFrame at 0x5959541c5481 (framecodec.nim:42)"
      let args = panel.allByClass("low-level-code-instruction-args")
      check args.len == 1
      check args[0].attributes.getOrDefault("title", "") == "0x5959541c5481"
      dispose()

  test "inline macro expansion container uses height: 100% instead of fixed 12.5em":
    let styl = readFile(RepoRoot / "src/frontend/styles/components/text_editor.styl")
    let startIdx = styl.find(".expansion\n")
    check startIdx >= 0
    let blockSlice = styl[startIdx ..< min(styl.len, startIdx + 200)]
    check "height: 100%" in blockSlice
    check "height: 12.5em" notin blockSlice
