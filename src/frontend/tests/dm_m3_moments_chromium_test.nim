## dm_m3_moments_chromium_test.nim — the DESKTOP's Call Trace "Remember
## Moment" and Scratchpad refocus (`Call-Trace-Pane.md` DM-AREQ4,
## `Scratchpad-Pane.md` DM-AREQ3), in a real page in headless Chromium.
##
## The desktop draws both panes with the IsoNim views
## (`isonim_calltrace_view`, `isonim_scratchpad_view`), mounted by
## `ui/panel_host`, and opens their menus with the items those views build
## (`calltraceRowContextItems`, `scratchpadRowMenuItems`, through
## `dom_pane_presses`). This suite mounts the same views in a page and drives
## them the way a reader does:
##
##   * the call-trace row's "Remember Moment" item pins the row's moment, for
##     an INNER call that shares its entry tick with its caller (frame
##     identity: Click-Navigation.md §2.2);
##   * the Scratchpad draws the pinned entry with its moment label and its
##     refocus control (`button.scratchpad-refocus`);
##   * a TRUSTED click on that control (Chromium's pointer input,
##     `window.ctClick`) sends `ct/calltrace-jump` naming the remembered
##     frame — its tick AND its depth, which is what tells it from its caller;
##   * the entry's menu offers "Jump to Pinned Moment", which sends the same.
##   * a value pinned at a stop refocuses with `ct/history-jump` at its tick,
##     a sample of a merged row with its own tick;
##   * an entry pinned with no moment offers "Jump to Pinned Moment"
##     DISABLED, with the reason, as the terminal and GPUI do (the shared
##     `scratchpadEntryContextMenu`), and choosing it sends nothing;
##   * the desktop editor menu's hints (`ui/editor.createContextMenuItems`
##     reads them through `chord_display.displayedChordOf`): the router's
##     chord beside the documented pointer gesture (`Editor-Pane.md` § "The
##     in-app documentation of these gestures"), drawn into the page — what
##     `plat70g-multiclick.spec.ts` reads from the Electron app's menu.
##
## The backend is `MockBackendService`: the subject is the desktop's wiring
## from a click to the request it sends; whether the ENGINE serves that
## request is `viewmodel/tests/unit/test_scratchpad_moment_refocus_vm.nim`'s
## subject, against a real replay-server.
##
## Run: the `renderer-chromium` lane (`ci/lib/run-nim-test-lane.sh`, backend
## `js-chromium`), or `nim js` this file and `node
## src/frontend/tests/chromium-run.mjs <out.js>`.
##
## ## COUNTED ASSERTIONS (Verification-Harness-Traps §4c)
##
## As `calltrace_guides_chromium_test.nim`: `ck` tallies, each case prints
## `[OK]` / `[FAILED]`, and the tally is compared with a number written from a
## run.

import std/[asyncjs, json, strutils]

import isonim/core/owner
import isonim/web/dom_api
import isonim/web/web_renderer

import ../viewmodel/backend/backend_service
import ../viewmodel/backend/mock_backend
import ../viewmodel/store/types
import ../viewmodel/store/replay_data_store
import ../viewmodel/viewmodels/[calltrace_vm, scratchpad_vm]
import ../viewmodel/views/isonim_calltrace_view
import ../viewmodel/views/isonim_scratchpad_view
import ../context_menu_item
# The desktop editor menu's hints (DM-AREQ5): the shared descriptor, read
# through the desktop's own chord surface, from a real keymap router.
import ../headless_app/[context_menu_model, editor_line_motions]
import ../viewmodel/keymap/[base_keymaps, context_keys, editing_keymap,
                            keymap_router,
                            scope_path]
import ../ui/chord_display

# ---------------------------------------------------------------------------
# The page's side of the runner
# ---------------------------------------------------------------------------

proc ctFinish(code: int) {.importjs: "window.ctFinish(#)".}
proc ctClick(selector: cstring): Future[void] {.importjs: "window.ctClick(#)".}

proc body(): Element {.importjs: "(document.body)".}
proc newDiv(): Element {.importjs: "(document.createElement('div'))".}
proc appendEl(p, c: Element) {.importjs: "#.appendChild(#)".}
proc removeEl(e: Element) {.importjs: "#.remove()".}
proc qsaIn(e: Element; sel: cstring): seq[Element] {.importjs:
  "Array.from(#.querySelectorAll(#))".}
proc textOf(e: Element): cstring {.importjs: "(#.textContent || '')".}
proc setTextContent(e: Element; t: cstring) {.importjs: "#.textContent = #".}
proc sleepMs(ms: int): Future[void] {.importjs:
  "(new Promise((res) => setTimeout(res, #)))".}

# ---------------------------------------------------------------------------
# Counting
# ---------------------------------------------------------------------------

var checks = 0
var caseFailed = false
var failedCases = 0

template ck(cond: untyped; detail: string = "") =
  inc checks
  if not (cond):
    caseFailed = true
    echo "    Check failed: " & astToStr(cond) &
      (if detail.len > 0: "  -- " & detail else: "")

proc beginCase() = caseFailed = false

proc endCase(name: string) =
  if caseFailed:
    inc failedCases
    echo "  [FAILED] " & name
  else:
    echo "  [OK] " & name

const ExpectedChecks = 23 + 6 + 10
  ## 23 (DM-M3) + 6 (an entry with no moment) + 10 (the desktop editor
  ## menu's hints, DM-M3/M4 rework).
  ## Written from a run. See the end of `main`.

# ---------------------------------------------------------------------------
# Fixture: a caller and the call it makes at the SAME tick
# ---------------------------------------------------------------------------

const SharedTick = 40'u64

proc fixtureLines(): seq[CallLine] =
  @[
    CallLine(index: 0, name: "main", depth: 0, rrTicks: 1,
             location: Location(file: "app.py", line: 1, callstackDepth: 0),
             callKey: "k-main"),
    CallLine(index: 1, name: "outer", depth: 1, rrTicks: SharedTick,
             location: Location(file: "app.py", line: 10, callstackDepth: 1),
             callKey: "k-outer"),
    CallLine(index: 2, name: "inner", depth: 2, rrTicks: SharedTick,
             location: Location(file: "app.py", line: 20, callstackDepth: 2),
             callKey: "k-inner")]

proc jumpsOf(mock: MockBackendService): seq[ReceivedCommand] =
  for rc in mock.receivedCommands:
    if rc.command in ["ct/calltrace-jump", "ct/history-jump"]:
      result.add rc

type Mounted = object
  host: Element
  mock: MockBackendService
  store: ReplayDataStore
  calltrace: CalltraceVM
  scratchpad: ScratchpadVM

proc mount(): Mounted =
  ## Both panes over one store, as `ui/panel_host` mounts them, and Call
  ## Trace's "Remember Moment" pointed at this Scratchpad (the desktop's
  ## `rememberMomentHook`, installed by the panel host).
  result.host = newDiv()
  body().appendEl(result.host)
  result.mock = newMockBackendService(autoRespond = true)
  result.store = createReplayDataStore(result.mock.toBackendService())
  var m = result
  createRoot proc(dispose: proc()) =
    m.calltrace = createCalltraceVM(m.store)
    m.scratchpad = createScratchpadVM(m.store)
    m.store.updateCalltraceSection(fixtureLines(), startIndex = 0'i64,
                                   totalCount = 3'u64)
    discard appendChild(Node(m.host), Node(
      renderCalltracePanel[WebRenderer, Element](WebRenderer(), m.calltrace)))
    discard appendChild(Node(m.host), Node(
      renderScratchpadPanel[WebRenderer, Element](WebRenderer(), m.scratchpad)))
  result = m
  let scratchpad = result.scratchpad
  rememberMomentHook = proc(moment: ScratchpadMoment): bool =
    scratchpad.rememberMoment(moment)

proc itemNamed(items: seq[ContextMenuItem]; name: string): ContextMenuItem =
  for it in items:
    if $it.name == name:
      return it

# ---------------------------------------------------------------------------
# Cases
# ---------------------------------------------------------------------------

proc caseRememberAndRefocusTheInnerFrame() {.async.} =
  beginCase()
  let m = mount()
  # The inner call's row menu, as `dom_pane_presses` opens it.
  let line = fixtureLines()[2]
  let items = calltraceRowContextItems(m.calltrace, proc(): CallLine = line)
  let remember = items.itemNamed("Remember Moment")
  ck not remember.isNil, "the call-trace row offers Remember Moment"
  if remember.isNil:
    m.host.removeEl(); endCase("remember + refocus the inner frame"); return
  remember.handler(nil)
  await sleepMs(30)
  let entries = m.scratchpad.entries.val
  ck entries.len == 1
  if entries.len == 1:
    ck entries[0].isMoment
    ck entries[0].moment.callKey == "k-inner"
    ck entries[0].moment.rrTicks == SharedTick
  # The page draws the entry: its moment label and its refocus control.
  let labels = m.host.qsaIn(cstring("." & MomentEntryClass))
  ck labels.len == 1, "one bare-moment row is drawn"
  var drawn = ""
  for e in m.host.qsaIn(cstring"[data-scratchpad-index]"):
    drawn.add $e.textOf
  echo "    MEASURED drawn entry: ", drawn.strip
  ck "inner" in drawn and "tick " & $SharedTick in drawn
  let buttons = m.host.qsaIn(cstring".scratchpad-refocus")
  ck buttons.len == 1, "the entry has its refocus control"
  # A trusted click on it.
  await ctClick(cstring".scratchpad-refocus")
  await sleepMs(30)
  let jumps = m.mock.jumpsOf()
  ck jumps.len == 1, "one jump sent, got " & $jumps.len
  if jumps.len == 1:
    echo "    MEASURED click sent: ", jumps[0].command, " ", $jumps[0].args
    ck jumps[0].command == "ct/calltrace-jump"
    ck jumps[0].args["rrTicks"].getBiggestInt == int64(SharedTick)
    # The depth is what tells the inner frame from its caller at that tick.
    ck jumps[0].args["callstackDepth"].getInt == 2
    ck jumps[0].args["line"].getInt == 20
  # The entry's menu: "Jump to Pinned Moment" sends the same request.
  let menu = scratchpadRowMenuItems(m.scratchpad, 0)
  let jump = menu.itemNamed(JumpToPinnedMomentLabel)
  ck not jump.isNil, "the entry's menu offers Jump to Pinned Moment"
  ck not menu.itemNamed("Remove").isNil
  if not jump.isNil:
    jump.handler(nil)
    await sleepMs(30)
    let again = m.mock.jumpsOf()
    ck again.len == 2
    if again.len == 2:
      ck again[1].command == "ct/calltrace-jump" and
         again[1].args["callstackDepth"].getInt == 2
  m.host.removeEl()
  endCase("Remember Moment on an inner call, refocused by a click and the menu")

proc caseValueAndSampleRefocus() {.async.} =
  beginCase()
  let m = mount()
  # Two samples of one expression, pinned at two stops.
  m.store.debugger.val = DebuggerState(location: Location(file: "app.py",
                                                          line: 5), rrTicks: 11)
  m.store.stop.val = StopLocation(path: "app.py", line: 5, functionName: "main",
                                  key: "k-main", frameOffset: -1)
  m.scratchpad.addValue(ScratchpadValueEntry(expression: "i", valueText: "0"))
  m.store.debugger.val = DebuggerState(location: Location(file: "app.py",
                                                          line: 5), rrTicks: 22)
  m.scratchpad.addValue(ScratchpadValueEntry(expression: "i", valueText: "1"))
  m.store.debugger.val = DebuggerState(location: Location(file: "app.py",
                                                          line: 9), rrTicks: 99)
  await sleepMs(30)
  ck m.scratchpad.entries.val.len == 1
  let samples = m.host.qsaIn(cstring("." & SampleClass))
  ck samples.len == 2, "each sample is drawn on its own, got " & $samples.len
  await ctClick(cstring".scratchpad-refocus")
  await sleepMs(30)
  var jumps = m.mock.jumpsOf()
  ck jumps.len == 1
  if jumps.len == 1:
    echo "    MEASURED value refocus: ", jumps[0].command, " ", $jumps[0].args
    ck jumps[0].command == "ct/history-jump" and
       jumps[0].args["rrTicks"].getBiggestInt == 11
  # The second sample: its own tick.
  if samples.len == 2:
    await ctClick(cstring"[data-scratchpad-index] .scratchpad-sample:nth-of-type(2)")
    await sleepMs(30)
    jumps = m.mock.jumpsOf()
    echo "    MEASURED sample refocus: ",
         (if jumps.len >= 2: $jumps[^1].args else: "none")
    ck jumps.len == 2 and jumps[^1].args["rrTicks"].getBiggestInt == 22
  else:
    ck false, "no second sample to click"
  m.host.removeEl()
  endCase("a value refocuses to its stop, a sample to its own tick")

proc caseUnpinnedEntryMenu() {.async.} =
  beginCase()
  let m = mount()
  m.scratchpad.entries.val = @[ScratchpadValueEntry(expression: "x",
    valueText: "1", moment: ScratchpadMoment(captured: false),
    sampleMoments: @[ScratchpadMoment(captured: false)])]
  await sleepMs(30)
  let menu = scratchpadRowMenuItems(m.scratchpad, 0)
  echo "    MEASURED menu: ", menu.len, " item(s)"
  let jump = menu.itemNamed(JumpToPinnedMomentLabel)
  ck not jump.isNil, "the entry with no moment still names the entry"
  if not jump.isNil:
    echo "    MEASURED Jump to Pinned Moment: disabled=", jump.disabled,
         " reason='", jump.disabledReason, "'"
    ck jump.disabled
    ck ($jump.disabledReason).len > 0
  let remove = menu.itemNamed("Remove")
  ck not remove.isNil and not remove.disabled
  ck m.host.qsaIn(cstring".scratchpad-refocus").len == 0,
     "no refocus control on an entry with no moment"
  ck m.mock.jumpsOf().len == 0
  m.host.removeEl()
  endCase("an entry with no moment: Jump to Pinned Moment disabled, with why")

proc caseDesktopEditorMenuHints() {.async.} =
  beginCase()
  # The desktop's router installs `chordOfOperation` at load
  # (`ui/key_router`); here the same shared router, CUA, the read-only
  # replay editor focused.
  var router = initKeymapRouter(bkCua, KeyDelivery(frontEnd: feDesktop))
  let facts = SessionFacts(product: pmDebug, replayLoaded: true,
                           editor: EditorFacts(readOnly: true))
  let scope = @[element(ekWindow, "window"), pane("editor"),
                element(ekEditor, "editor")]
  chord_display.chordOfOperation = proc(operation: string): cstring =
    cstring(router.chordFor(operation, facts, scope, nmNormal, ""))
  # `ui/editor.editorChordOf`, verbatim.
  let editorChordOf: ChordOf = proc(operation: string): string =
    $displayedChordOf(operation)
  var hints: seq[(string, string)] = @[]
  for e in editorLineMotionEntries("left", editorChordOf):
    hints.add (e.label, e.hint)
  hints.add ("Add breakpoint", editorMenuHint(caAddBreakpoint, editorChordOf))
  hints.add ("Delete breakpoint",
             editorMenuHint(caDeleteBreakpoint, editorChordOf))
  hints.add ("Add Inline Breakpoint",
             editorMenuHint(caToggleInlineBreakpoint, editorChordOf))
  hints.add ("Add tracepoint", editorMenuHint(caAddTracepoint, editorChordOf))
  # Drawn into the page as the menu's label and hint columns.
  let host = newDiv()
  body().appendEl(host)
  for (label, hint) in hints:
    let row = newDiv()
    row.setTextContent(cstring(label & "  " & hint))
    host.appendEl(row)
  let drawn = $host.textOf
  echo "    MEASURED desktop menu hints: ", hints
  proc hintOf(label: string): string =
    for (l, h) in hints:
      if l == label: return h
  ck hintOf("Add breakpoint") == "F9 · <click left of the line number>"
  ck hintOf("Delete breakpoint") == "F9 · <click on the red dot>"
  ck hintOf("Add Inline Breakpoint") == "Shift+F9"
  ck hintOf(RunToCursorLabel) == "Ctrl+F10"
  ck hintOf(ReverseRunToCursorLabel) == "Ctrl+Shift+F10"
  ck hintOf(JumpToLineLabel).endsWith(
       "<Middle click on line>, CTRL+<click on line>")
  ck hintOf(JumpToCallLabel).endsWith("CTRL+ALT+<click function name>")
  ck hintOf("Add tracepoint").endsWith("Enter<on line>")
  ck "Shift+F9" in drawn and "<click left of the line number>" in drawn
  # No router: no chord, the gestures still documented.
  chord_display.chordOfOperation = nil
  ck editorMenuHint(caAddBreakpoint, editorChordOf) ==
     "<click left of the line number>"
  host.removeEl()
  endCase("the desktop editor menu: the router's chord beside each gesture")

proc main() {.async.} =
  echo ""
  echo "[Suite] DM-M3 on the desktop's views: Remember Moment and refocus, in Chromium"
  await caseRememberAndRefocusTheInnerFrame()
  await caseValueAndSampleRefocus()
  await caseUnpinnedEntryMenu()
  await caseDesktopEditorMenuHints()
  beginCase()
  inc checks
  echo "CHECKS: " & $checks
  if checks != ExpectedChecks:
    caseFailed = true
    echo "    assertion count is " & $checks & ", expected " & $ExpectedChecks
  endCase("every assertion above ran")
  ctFinish(if failedCases > 0: 1 else: 0)

discard main()
