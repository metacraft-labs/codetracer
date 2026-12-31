## ci_log_follow_cursor_dom_test.nim
##
## The desktop's CI log tab scrolls its lines where the toolbar's presses
## and Follow output say, in a real DOM.
##
## `views/isonim_ci_log_tab_view.renderCiLogTab` draws a log's rows from its
## `VirtualFileTab`. Until 2026-12-31 it never scrolled them, so Next error
## and Follow output moved nothing on screen. This suite mounts the view under
## `WebRenderer` into jsdom's document, over a real `EditorVM` holding a real
## CI run log, and reads what the view wrote to the lines' `scrollTop`:
##
##   * a live log is drawn at its end once mounted, and a final one is not
##     scrolled; Next error then scrolls the final log's error row into view;
##   * a live log reopened with its lines unchanged (no refill to correct
##     it) is at its end once the panel host has attached it: the view draws
##     before the host appends it, and the scroll waits for the attach;
##   * over a log with ONE error line, Next error pressed again after the
##     reader scrolled away brings that row back, though the cursor line does
##     not change (`VirtualFileTab.revealSerial`);
##   * a search step over a log with ONE match does the same;
##   * with Follow output on, a refill scrolls to the end;
##   * with Follow output off, a refill keeps the reader's position;
##   * a write to `EditorVM.cursorLine` alone (an agent's or a collaborator's
##     cursor) scrolls nothing.
##
## jsdom lays nothing out. A stand-in gives each log row an `offsetTop` of
## `RowPx` per line number and an `offsetHeight` of `RowPx`, the lines a
## `clientHeight` of `ViewPx` and a `scrollHeight` of `RowPx` per row, and
## records every `scrollTop` written to the lines. The view scrolls the lines
## alone (never `scrollIntoView`, which scrolls every ancestor too), so the
## writes are the whole of what it scrolled. As in a browser, an element out
## of the document measures 0 and keeps no `scrollTop`: a write to detached
## lines is dropped, not recorded. The frame clock is the suite's own queue,
## run by `runFrames`, so a scroll that waits for a frame is seen made.
##
## The backend is a `MockBackendService`; nothing here reads what it answers.
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).
## Without `-d:nodejs` `std/unittest` cannot set the exit status, so this
## suite sets it.

import std/[options, unittest]

import isonim/core/owner
import isonim/core/async_compat
import isonim/web/[web_renderer, dom_api]

import ../viewmodel/backend/mock_backend
import ../viewmodel/store/replay_data_store
import ../viewmodel/viewmodels/[editor_vm, virtual_file_model]
import ../viewmodel/views/isonim_ci_log_tab_view

const
  RunId = "0193a6f2-5b1c-7d4e-9a10-3c2b1d4e5f60"
  ErrorLine = 3
  RowPx = 20
  ViewPx = 100
  AwayPx = 400
    ## Where the reader scrolls the lines to: below the error row.

proc documentBody(): Node {.importjs: "(document.body)@".}
proc query(root: Element; selector: cstring): Element
  {.importjs: "(#.querySelector(#) || null)".}
proc writes(): cstring
  {.importjs: "(window.__ciLogWrites.join(','))".}
proc forgetWrites() {.importjs: "(window.__ciLogWrites = [])".}
proc scrollTopOf(el: Element): float {.importjs: "(#.scrollTop)".}
proc pendingFrames(): int {.importjs: "(window.__ciLogFrames.length)".}
proc runFrame() {.importjs: "(window.__ciLogFrames.shift())()".}
proc closeTab(lines: Element)
  {.importjs: "#.closest('.ci-virtual-log-tab').remove()".}
  ## The tab the lines are in taken out of the document, as closing it does.
proc readerScrolls(el: Element; v: float)
  {.importjs: "((e, v) => { e.__ciLogTop = v; })(#, #)".}
  ## The reader's own scroll (a wheel): the position, not a write the view
  ## made.

{.emit: """
// jsdom lays nothing out: rows and lines measured from the log's numbers,
// and every scrollTop the view writes to the lines recorded. Out of the
// document an element measures 0 and drops a scrollTop write, as a browser's
// does. Frames run when the suite runs them.
window.__ciLogWrites = [];
window.__ciLogFrames = [];
globalThis.requestAnimationFrame = (f) => window.__ciLogFrames.push(f);
(function () {
  const P = window.HTMLElement.prototype;
  const lines = (el) => el.classList && el.classList.contains('ci-virtual-log-lines');
  Object.defineProperty(P, 'offsetTop', { configurable: true, get() {
    const l = this.isConnected && this.getAttribute('data-ct-line');
    return l ? (Number(l) - 1) * 20 : 0; } });
  Object.defineProperty(P, 'offsetHeight', { configurable: true, get() {
    return this.isConnected && this.getAttribute('data-ct-line') ? 20 : 0; } });
  Object.defineProperty(P, 'clientHeight', { configurable: true, get() {
    return this.isConnected && lines(this) ? 100 : 0; } });
  Object.defineProperty(P, 'scrollHeight', { configurable: true, get() {
    return this.isConnected && lines(this)
      ? this.querySelectorAll('.ci-log-line').length * 20 : 0; } });
  Object.defineProperty(P, 'scrollTop', { configurable: true,
    get() { return this.isConnected ? (this.__ciLogTop || 0) : 0; },
    set(v) {
      if (!this.isConnected) return;
      if (lines(this)) window.__ciLogWrites.push(String(v));
      this.__ciLogTop = v; } });
})();
""".}

var failed = 0
template ck(cond: untyped) =
  if not (cond):
    inc failed
  check cond

proc logLines(count: int): seq[VirtualLogLine] =
  ## `count` lines, the third the one error line.
  for i in 1 .. count:
    if i == ErrorLine:
      result.add parseAnsiLogLine(i, "AssertionError: 100.01 != 100.00",
                                  stream = "stderr")
    else:
      result.add parseAnsiLogLine(i, "line " & $i)

proc runFrames() =
  ## Every frame booked, and the frames those book, up to a bound.
  var n = 0
  while pendingFrames() > 0 and n < 1000:
    runFrame()
    inc n

proc mountTab(editor: EditorVM; uri: string): Element =
  ## The log tab for `uri` drawn and then appended to the document, in the
  ## panel host's order (`ui/ci_panel`'s `Content.CiLog` renderer returns the
  ## node, the host appends it), and the frames after it run; the tab.
  let view = renderCiLogTab[WebRenderer, Element](WebRenderer(), editor, uri)
  discard appendChild(documentBody(), Node(view))
  drainPlatformCallbacks()
  runFrames()
  view

proc mountLog(editor: EditorVM; live: bool; count = 12): Element =
  ## A run log of `count` lines opened in `editor` and its tab mounted into
  ## the document; its lines' element. A live log follows its output, as
  ## `CiPanelVM.openRunLog` opens one.
  let tab = initCiVirtualLogTab(RunId, "Run log", "", logLines(count),
                                isLiveStreaming = live, autoTail = live)
  editor.openVirtualFile(tab)
  mountTab(editor, tab.uri).query(cstring".ci-virtual-log-lines")

proc makeEditor(): EditorVM =
  let mock = newMockBackendService(autoRespond = true)
  createEditorVM(createReplayDataStore(mock.toBackendService()))

const ErrorRowTop = $((ErrorLine - 1) * RowPx)
  ## The scrollTop that brings the error row into view from below it.

suite "the desktop's CI log tab scrolls where its presses say":
  test "Next error scrolls the error row into view":
    createRoot proc(dispose: proc()) =
      # CONTROL: a live log IS scrolled on mount, so the final log's empty
      # record below is the view declining, not the writes going unseen.
      let liveLines = mountLog(makeEditor(), live = true)
      ck $writes() == $(12 * RowPx)
      closeTab(liveLines)
      forgetWrites()
      let editor = makeEditor()
      let lines = mountLog(editor, live = false)
      let uri = ciRunLogUri(RunId)
      ck not isNodeNil(Node(lines))
      ck $writes() == ""                  # a final log, not scrolled
      lines.readerScrolls(AwayPx.float)
      ck editor.jumpToNextVirtualError(uri) == ErrorLine
      drainPlatformCallbacks()
      ck $writes() == ErrorRowTop         # one write: the error row's top
      dispose()

  test "Next error again, the cursor already there: the error row comes back":
    createRoot proc(dispose: proc()) =
      let editor = makeEditor()
      let lines = mountLog(editor, live = false)
      let uri = ciRunLogUri(RunId)
      ck editor.jumpToNextVirtualError(uri) == ErrorLine
      drainPlatformCallbacks()
      lines.readerScrolls(AwayPx.float)   # the reader scrolls away
      forgetWrites()
      ck editor.jumpToNextVirtualError(uri) == ErrorLine
      drainPlatformCallbacks()
      ck editor.cursorLine.val == ErrorLine      # CONTROL: unchanged
      ck $writes() == ErrorRowTop
      dispose()

  test "a search step over one match brings its row back":
    createRoot proc(dispose: proc()) =
      let editor = makeEditor()
      let lines = mountLog(editor, live = false)
      let uri = ciRunLogUri(RunId)
      editor.setVirtualSearch(uri, "AssertionError")   # one match: line 3
      drainPlatformCallbacks()
      lines.readerScrolls(AwayPx.float)
      forgetWrites()
      ck editor.nextVirtualSearchMatch(uri) == ErrorLine
      drainPlatformCallbacks()
      ck editor.cursorLine.val == ErrorLine      # CONTROL: unchanged
      ck $writes() == ErrorRowTop
      dispose()

  test "a reopened live log, its lines unchanged, is at its end once attached":
    createRoot proc(dispose: proc()) =
      let editor = makeEditor()
      let first = mountLog(editor, live = true)
      let uri = ciRunLogUri(RunId)
      ck scrollTopOf(first) == float(12 * RowPx)
      # The tab is closed and the log opened again: a new tab over the same
      # file, drawn before the host appends it, and no refill to follow.
      closeTab(first)
      forgetWrites()
      let view = renderCiLogTab[WebRenderer, Element](WebRenderer(), editor,
                                                      uri)
      let lines = view.query(cstring".ci-virtual-log-lines")
      drainPlatformCallbacks()
      ck $writes() == ""                  # CONTROL: detached, nothing kept
      discard appendChild(documentBody(), Node(view))
      ck scrollTopOf(lines) == 0.0        # CONTROL: attached, not yet scrolled
      runFrames()
      ck scrollTopOf(lines) == float(12 * RowPx)
      ck $writes() == $(12 * RowPx)
      dispose()

  test "with Follow output on, a refill scrolls to the end":
    createRoot proc(dispose: proc()) =
      let editor = makeEditor()
      let lines = mountLog(editor, live = true)
      let uri = ciRunLogUri(RunId)
      ck scrollTopOf(lines) == float(12 * RowPx) # drawn at its end
      forgetWrites()
      ck editor.replaceVirtualLogContent(uri, logLines(20), none(string), "",
                                         2, isFinal = false)
      drainPlatformCallbacks()
      ck $writes() == $(20 * RowPx)
      dispose()

  test "with Follow output off, a refill keeps the reader's position":
    createRoot proc(dispose: proc()) =
      let editor = makeEditor()
      let lines = mountLog(editor, live = true)
      let uri = ciRunLogUri(RunId)
      editor.setVirtualAutoTail(uri, false)
      drainPlatformCallbacks()
      lines.readerScrolls(60.0)
      forgetWrites()
      ck editor.replaceVirtualLogContent(uri, logLines(20), none(string), "",
                                         2, isFinal = false)
      drainPlatformCallbacks()
      ck $writes() == ""
      ck scrollTopOf(lines) == 60.0
      dispose()

  test "a cursor written by someone else scrolls nothing":
    createRoot proc(dispose: proc()) =
      let editor = makeEditor()
      let lines = mountLog(editor, live = false)
      lines.readerScrolls(AwayPx.float)
      forgetWrites()
      # The agentic session's cursor, a collaborator's: the one cursor.
      editor.cursorLine.val = 1
      editor.cursorLine.val = 7
      drainPlatformCallbacks()
      ck $writes() == ""
      ck scrollTopOf(lines) == AwayPx.float
      dispose()

if failed > 0:
  {.emit: "process.exitCode = 1;".}
