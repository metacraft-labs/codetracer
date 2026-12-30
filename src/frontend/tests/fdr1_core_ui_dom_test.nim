## fdr1_core_ui_dom_test.nim — JS-DOM regression suite for Milestone FDR-1
## (FDR-1.2 VARIABLES/FILES stuck Loading..., FDR-1.3 clean type & origin badge,
## FDR-1.5 Call Trace flex overflow detection & Low Level Code tooltips).
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).
## Without `-d:nodejs` `std/unittest` cannot set the exit status, so this
## suite sets it explicitly.

import std/[jsffi, json, sets, strutils, tables, unittest]

import isonim/core/[owner, signals]
import isonim/web/[web_renderer, dom_api]

import ../viewmodel/backend/mock_backend
import ../viewmodel/store/[replay_data_store, types]
import ../viewmodel/viewmodels/[
  calltrace_vm, filesystem_vm, low_level_code_vm, origin_chain_types, state_vm
]
import ../viewmodel/views/[
  isonim_filesystem_view, isonim_low_level_code_view, isonim_state_view,
  table_overflow_dom
]

proc queryAll(root: Element; selector: cstring): seq[Element]
  {.importjs: "Array.from(#.querySelectorAll(#))".}
proc queryOne(root: Element; selector: cstring): Element
  {.importjs: "#.querySelector(#)".}
proc attrOf(el: Element; name: cstring): cstring
  {.importjs: "(#.getAttribute(#) || '')".}
proc styleDisplay(el: Element): cstring
  {.importjs: "(function(e){ return (e && e.style) ? (e.style.display || '') : ''; })(#)".}
proc textOf(el: Element): cstring
  {.importjs: "(#.textContent || '')".}
proc documentBody(): Node
  {.importjs: "(document.body)@".}
proc clearBody()
  {.importjs: "(document.body.innerHTML = '')".}
proc makeOverflowingCallCell(): JsObject {.importjs: """(function() {
  var root = document.createElement('div');
  root.className = 'calltrace-view isonim-calltrace';
  var row = document.createElement('div');
  row.className = 'calltrace-call-line calltrace-row';
  var cell = document.createElement('div');
  cell.className = 'call-child-box';
  cell.setAttribute('data-ct-cell', 'call-trace|4|call');
  cell.setAttribute('data-ct-full', 'framecodec::decodeBatch \x234 (wire=..., step=1)');
  cell.textContent = 'decodeBatch \x234';
  // Simulate a flex call row whose visual content (toggle icon + margins + text)
  // overflows its box width (`scrollWidth > clientWidth`) even when a character-
  // count estimate over `textContent` alone would say it fits.
  Object.defineProperty(cell, 'clientWidth', { configurable: true, get: function() { return 180; } });
  Object.defineProperty(cell, 'scrollWidth', { configurable: true, get: function() { return 230; } });
  // The fit leaves out a cell that isn't drawn, which it reads from these.
  Object.defineProperty(cell, 'offsetWidth', { configurable: true, get: function() { return 180; } });
  Object.defineProperty(cell, 'offsetHeight', { configurable: true, get: function() { return 22; } });
  cell.getBoundingClientRect = function() {
    return { width: 180, height: 22, left: 0, right: 180, top: 0, bottom: 22 };
  };
  cell.getClientRects = function() { return [{ width: 180, height: 22 }]; };
  row.appendChild(cell);
  root.appendChild(row);
  document.body.appendChild(root);
  return { root: root, cell: cell };
})()""".}
proc flushRaf() {.importjs: """(function() {
  // jsdom-run.mjs schedules rAF via setTimeout; this test triggers fit directly
  // via `refreshTablePanes` / synchronous flush when available.
})()""".}

var failed = 0
var passedTests = 0
template ck(cond: untyped) =
  if not (cond):
    inc failed
  check cond

suite "FDR-1 JS-DOM regressions":

  test "FDR-1.2: VARIABLES hides .loading-indicator in DOM while rows are populated":
    clearBody()
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = false)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createStateVM(store)
      store.updateLocals(@[
        Variable(name: "initial_shield", value: "0x2710", typeName: "Field")
      ])
      store.locals.loadingState.val = lsLoading

      let panel = renderStatePanel[WebRenderer, Element](WebRenderer(), vm)
      discard appendChild(documentBody(), Node(panel))
      let indicator = panel.queryOne(cstring".loading-indicator")
      ck not indicator.isNil
      if not indicator.isNil:
        ck $indicator.styleDisplay == "none"
      dispose()

  test "FDR-1.2: FILES DOM renders real files without stale Loading... child":
    clearBody()
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createFilesystemVM(store)
      vm.setRoot(FilesystemEntryNode(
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
      ))
      vm.expandPath("/proj")
      vm.expandPath("/proj/src")

      let panel = renderFilesystemPanel[WebRenderer, Element](WebRenderer(), vm)
      discard appendChild(documentBody(), Node(panel))
      let anchors = panel.queryAll(cstring"a.jstree-anchor")
      var sawFile = false
      var sawLoading = false
      for a in anchors:
        let t = ($a.textOf).strip()
        if t == "framecodec.nim": sawFile = true
        if t == "Loading...": sawLoading = true
      ck sawFile
      ck not sawLoading
      dispose()

  test "FDR-1.3: VARIABLES origin badge carries clean non-dangling tooltip in DOM":
    clearBody()
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = false)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createStateVM(store)
      store.updateLocals(@[
        Variable(name: "initial_shield", value: "0x2710", typeName: "Field")
      ])
      vm.updateOriginSummaries(@[
        ("initial_shield", OriginSummary(
          terminatorKind: tkwRecordingStart,
          terminatorExpr: "",
          isPlaceholder: false
        ))
      ])

      let panel = renderStatePanel[WebRenderer, Element](WebRenderer(), vm)
      discard appendChild(documentBody(), Node(panel))
      let badge = panel.queryOne(cstring"button.ct-origin-badge")
      ck not badge.isNil
      if not badge.isNil:
        let tip = $badge.attrOf(cstring"title")
        ck tip.len > 0
        ck not tip.endsWith(": ")
        ck not tip.endsWith(":")
      dispose()

  test "FDR-1.5: Low Level Code frame label carries full title tooltip in DOM":
    clearBody()
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createLowLevelCodeVM(store)
      vm.setInstructions(@[
        LowLevelInstruction(
          offset: 98240198104738'i64,
          name: "callq",
          args: "0x5959541c5481",
          other: "nimFrame at 0x5959541c5481",
          highLevelPath: "/proj/src/framecodec.nim",
          highLevelLine: 42
        )
      ])
      let panel = renderLowLevelCodePanel[WebRenderer, Element](WebRenderer(), vm)
      discard appendChild(documentBody(), Node(panel))
      let otherEl = panel.queryOne(cstring".low-level-code-instruction-other")
      ck not otherEl.isNil
      if not otherEl.isNil:
        ck $otherEl.attrOf(cstring"title") == "nimFrame at 0x5959541c5481"
      dispose()

  test "FDR-1.5: Call Trace cell with pixel flex overflow is marked data-ct-cut":
    clearBody()
    let pair = makeOverflowingCallCell()
    let pane = attachTableOverflow(pair.root, CallTraceTablePane,
                                   cstring".calltrace-call-line")
    pane.fitPassNow()
    let cutAttr = $cast[Element](pair.cell).attrOf(cstring"data-ct-cut")
    ck cutAttr == "call"
    inc passedTests

  test "FDR-5.4a: 64-bit hex disassembly address renders cleanly and highlights active movzwl":
    clearBody()
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createLowLevelCodeVM(store)
      vm.applyAsmAnswer(parseJson("""{"address":100325353090459,"error":"","instructions":[
        {"name":"pushq","args":"%rbp","other":"","offset":100325353090459,"highLevelPath":"/tmp/run-a/nimcache/@pcodec_runtime.nim.c","highLevelLine":439},
        {"name":"movzwl","args":"-0xa(%rbp), %eax","other":"","offset":100325353090640,"highLevelPath":"/tmp/run-a/nimcache/@pcodec_runtime.nim.c","highLevelLine":456}]}"""),
        AsmFunctionLocation(path: "/tmp/run-b/nimcache/@pcodec_runtime.nim.c", name: "zigzagDecode", line: 456))
      let panel = renderLowLevelCodePanel[WebRenderer, Element](WebRenderer(), vm)
      discard appendChild(documentBody(), Node(panel))
      let execRow = panel.queryOne(cstring".low-level-code-instruction.execution-pointer")
      ck not execRow.isNil
      if not execRow.isNil:
        let offsetEl = execRow.queryOne(cstring".low-level-code-instruction-offset")
        let nameEl = execRow.queryOne(cstring".low-level-code-instruction-name")
        ck not offsetEl.isNil and not nameEl.isNil
        if not offsetEl.isNil and not nameEl.isNil:
          ck $textOf(offsetEl) == "0x5b3ed1086e50"
          ck $textOf(nameEl) == "movzwl"
      dispose()

let exitCode = if failed > 0 or passedTests < 1: 1 else: 0
{.emit: """
if (typeof process !== 'undefined' && process && `exitCode` !== 0) {
  process.exitCode = 1;
}
if (typeof window !== 'undefined' && typeof window.ctFinish === 'function') {
  window.ctFinish(`exitCode`);
}
""".}
