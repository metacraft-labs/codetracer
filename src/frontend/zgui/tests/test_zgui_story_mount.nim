## test_zgui_story_mount.nim — a declared story's production view, mounted
## through `ZguiRenderer` on zgui's headless platform.
##
## The story-parity harness draws every story with every renderer through
## `stories/story_mount` and `stories/story_frames`; this suite holds that the
## zgui arm of it builds the same document the DOM arm does:
##
##   * the frame a panel story gets (`#root-container … .lm_stack`, one active
##     tab titled with the panel's name, the `.ct-storybook-panel-content`
##     host), element for element as `storybook/stories/lib/surfaces.js`
##     builds it;
##   * the default debugging layout's caption bar, `#menu`, filled by the
##     app's own views as `storybook_components.ctMountDebugCaptionBar` fills
##     the DOM arm's: the menu shell, the debugger toolbar with its marks, the
##     debug shell with the closed command palette, and one session tab. It
##     used to be a hand-built copy of the bar the app had before the bar
##     moved to IsoNim (a `#debug.ct-header` of fourteen buttons and the
##     omnibox);
##   * the Event Log and Calltrace panels' production views
##     (`renderEventLogPanel` / `renderCalltracePanel`) over the story store,
##     instantiated with a renderer that is not `MockRenderer`. The Calltrace
##     view's rows used to bind `insertBefore` to `MockRenderer`'s at the
##     view's definition, so no other native renderer could instantiate the
##     panel at all;
##   * the Editor story: the shared editor's DOM (`view_vocabulary
##     /editor_frame_view`) in the IsoNim editor container, instantiated with
##     `ZguiRenderer` — Monaco's layers, a `.view-line` per drawn line with a
##     span per token, the app's gutter markup with the execution arrow on
##     the stopped line, the stopped line's decoration and current-line box —
##     and drawn again for its laid-out size and its font's measured width,
##     as the desktop's shared editor draws for its host.
##
## The text the views show is read back out of zgui's document, and what the
## views' post-layout passes wrote (the Call Trace's fit, its row advance and
## its scrubber's "now" mark) is read back off zgui's layout.
##
## ## NO MOCKS
##
## zgui is the real runtime on its headless platform (`zrNowhere`: every
## stage but drawing). The story store's backend is `MockBackendService`, the
## stand-in the ViewModel testing architecture names for stories, which the
## StoryBook render of the same stories uses.

import std/[math, options, os, strutils, unittest]
import ../../../common/assertion_tally

import isonim_zgui/[bindings, renderer, testing]

import isonim/[rxcore, viewmodel]

import ../../stories/[story_fixtures, story_frames, story_mount]
import ../../viewmodel/store/replay_data_store
import ../../viewmodel/viewmodels/[calltrace_vm, event_log_vm]
import ../../viewmodel/views/isonim_event_log_view
import ../../view_vocabulary/editor_frame_view
import ../../viewmodel/views/debug_control_marks
import ../zgui_view_support
import ../../viewmodel/views/table_fit_native
import ../../viewmodel/views/table_overflow_native
import ../../viewmodel/input/element_press
import ../../viewmodel/keymap/[context_keys, editing_keymap, keymap_router,
                               scope_path, user_keymap]
import ../../viewmodel/viewmodels/product_mode
from ../../../common/key_names import KeyModifiers, kpNative

proc routeWith(router: KeymapRouter) =
  ## The window's press routing as `zgui/main` installs it: the pointer rows
  ## of `router`, else the operation the pressed element carries.
  nativePressRoute = proc(paneId, kind, carried: string;
                          modifiers: uint32): string =
    let path = @[element(ekWindow, "window"), pane(paneId)]
    resolveElementPress(routerResolver(router,
                          SessionFacts(product: pmDebug, replayLoaded: true)),
                        path, kind, carried, KeyModifiers({}), "Click").operation

var countedAssertions = 0
const ExpectedAssertions = 101

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc firstWithClass(node: ZguiNode; class: string): ZguiNode =
  # `charPxOf`'s hidden probes carry the classes of the cells they measure;
  # they are not the pane's elements.
  if node.getAttribute(CharProbeAttribute).len > 0: return
  if (" " & node.getAttribute("class") & " ").contains(" " & class & " "):
    return node
  for i in 0 ..< node.childCount:
    let found = firstWithClass(node.nthChild(i), class)
    if not found.isNil: return found

proc byId(node: ZguiNode; id: string): ZguiNode =
  if node.getAttribute("id") == id: return node
  for i in 0 ..< node.childCount:
    let found = byId(node.nthChild(i), id)
    if not found.isNil: return found

proc allWithAttribute(node: ZguiNode; name: string; found: var seq[ZguiNode]) =
  if node.getAttribute(name).len > 0: found.add node
  for i in 0 ..< node.childCount:
    allWithAttribute(node.nthChild(i), name, found)

proc allWithClass(node: ZguiNode; class: string; found: var seq[ZguiNode]) =
  if node.getAttribute(CharProbeAttribute).len > 0: return
  if (" " & node.getAttribute("class") & " ").contains(" " & class & " "):
    found.add node
  for i in 0 ..< node.childCount:
    allWithClass(node.nthChild(i), class, found)

const CallRowsDoNotWrap = ".calltrace-call-line{white-space:nowrap}"
  ## The one rule of the app's stylesheet (`calltrace.styl`) the row-advance
  ## case needs beside the surface sheet: the app's call rows never wrap. Under
  ## the surface sheet alone a row wraps at the pane's edge, so its height
  ## depends on the widths the fit has just written, and the advance moves
  ## with every pass.

const EventLogIndexCentred = ".eventLog .eventLog-index{text-align:center}"
  ## The app's stylesheet's rule (`event_log.styl`) that centres the Event
  ## Log's numbers. `charPxOf`'s probe carries the `#` cell's classes, so the
  ## rule centres it too, and zgui laid a centred shrink-to-fit box out as wide
  ## as its centring offset and its text together: 844 px for ten `0`s.

proc withClass(node: ZguiNode; class: string): seq[ZguiNode] =
  allWithClass(node, class, result)

proc measured(node: ZguiNode): tuple[w, h: float] =
  let b = borderBox(node)
  (float(b.w), float(b.h))

proc mountStory(surface, title: string; css = storySurfaceCss;
                width = 1600.0'f32):
    tuple[host: ZguiNode, dispose: StoryDispose] =
  var host: ZguiNode
  var dispose: StoryDispose
  openHeadless(width, 1000, css, zrNowhere, proc(root: ZguiNode) =
    let r = ZguiRenderer()
    let surfaceEl = createSurface(r, root, "panel", surface)
    host = createAppShell(r, surfaceEl, "panel", surface, title)
    dispose = mountPanelStory(r, host, surface, "populated"))
  discard settle()
  (host, dispose)

const LongEventNumber = 1234567890123'u64
  ## An event number no narrowed `#` cell holds, whatever the font: 13 digits
  ## in a column `MinColumnCells` wide.

proc mountNarrowedEventLog(width: float32):
    tuple[host: ZguiNode, dispose: StoryDispose] =
  ## The Event Log story as `mountPanelStory` mounts it, its `#` column
  ## narrowed to `MinColumnCells` as a drag on its separator would (the
  ## view draws that width in pixels), and its first event renumbered
  ## `LongEventNumber`.
  ##
  ## Left to the story's own widths, the surface stylesheet sizes each `#`
  ## cell to its text. Whether one of the story's numbers (at most 3 digits)
  ## was cut then depended on the character advance read off those
  ## text-sized cells, which follows the font's hinting and so the host's
  ## fontconfig: on a runner with no /etc/fonts, none was.
  var host: ZguiNode
  var unmount: StoryDispose
  openHeadless(width, 1000, storySurfaceCss, zrNowhere, proc(root: ZguiNode) =
    let r = ZguiRenderer()
    let surfaceEl = createSurface(r, root, "panel", "event-log")
    host = createAppShell(r, surfaceEl, "panel", "event-log", "Event Log")
    var rootDisposer: proc()
    var store: ReplayDataStore
    var vm: EventLogVM
    createRoot proc(d: proc()) =
      rootDisposer = d
      store = makeStore()
      vm = createEventLogVM(store)
      vm.applyEventLog()
      var rows = vm.eventRows.val
      rows[0].eventId = LongEventNumber
      vm.eventRows.val = rows
      discard vm.setColumnWidth(elcIndex, MinColumnCells)
      r.appendChild(host, renderEventLogPanel[ZguiRenderer, ZguiNode](r, vm))
    unmount = proc() =
      vm.dispose()
      store.dispose()
      rootDisposer())
  discard settle()
  (host, unmount)

suite "a panel story mounted through ZguiRenderer":

  test "the Event Log story: the frame, the tab and the story's events":
    let (host, dispose) = mountStory("event-log", "Event Log")
    try:
      ck not host.isNil
      ck host.getAttribute("class") == "ct-storybook-panel-content"
      let panel = firstWithClass(host, "eventLog")
      ck not panel.isNil
      ck "stdout: Positive Test Case" in panel.textContent
      ck "stdout: Damage: 100" in panel.textContent
    finally:
      dispose()
      closeHeadless()

  test "the Event Log footer's row field shows the first row on screen":
    # As the browser's effect writes it (`decorateEventLogPanel`,
    # `footerStart`): the view draws the field with a fixed "0", and the
    # story's list starts at its first row.
    let (host, dispose) = mountStory("event-log", "Event Log")
    try:
      let field = firstWithClass(host, "data-tables-footer-input")
      checkpoint "field " & (if field.isNil: "missing" else: ZguiRenderer().fieldValueOf(field))
      ck not field.isNil and ZguiRenderer().fieldValueOf(field) == "1"
    finally:
      dispose()
      closeHeadless()

  test "the Calltrace story instantiates with a renderer that is not MockRenderer":
    let (host, dispose) = mountStory("calltrace", "Calltrace")
    try:
      let panel = firstWithClass(host, "calltrace-view")
      ck not panel.isNil
      ck "iterate_asteroids" in panel.textContent
      ck "calculate_damage" in panel.textContent
    finally:
      dispose()
      closeHeadless()

  test "the Calltrace story draws the browser's guide layer over its rows":
    # `decorateCalltracePanel` gives the browser an `svg#svg-content-0` of
    # `<line>`s in `.calltrace-lines`; a native renderer that draws inline SVG
    # gets the same layer from the same geometry (`attachNativeCallGuides`).
    let (host, dispose) = mountStory("calltrace", "Calltrace")
    try:
      let lines = firstWithClass(host, "calltrace-lines")
      let guides = firstWithClass(host, "calltrace-svg-line")
      ck not guides.isNil and guides.getAttribute("id") == "svg-content-0"
      ck not lines.isNil and ZguiRenderer().parentNode(guides) == lines
      ck guides.childCount > 1
      ck guides.nthChild(0).getAttribute("stroke-width") == "0.5"
    finally:
      dispose()
      closeHeadless()

  test "every panel story the harness mounts instantiates with ZguiRenderer":
    # The REPL, Terminal Output, Low Level Code, Trace Log and Errors views
    # read MockRenderer's nodes or bound its operations natively, and could
    # not be drawn by any other native renderer.
    for surface in ["repl", "terminal-output", "low-level-code", "trace-log",
                    "errors", "search-results", "state", "filesystem"]:
      let (host, dispose) = mountStory(surface, titleize(surface))
      try:
        ck host.childCount > 0
      finally:
        dispose()
        closeHeadless()

  test "the Event Log's list carries the browser's scrubber, placed once laid out":
    # The browser hides the scroll body's own bar (`.ct-scrubbed`) and draws
    # a track over its right edge (`list_scrubber_dom`); a native renderer
    # draws the same elements (`list_scrubber_native`, `zgui_view_support`).
    let (host, dispose) = mountStory("event-log", "Event Log")
    try:
      let body = firstWithClass(host, "eventLog-scroll-body")
      ck "ct-scrubbed" in body.getAttribute("class")
      let track = firstWithClass(host, "ct-list-scrubber")
      ck not track.isNil
      refreshScrubbers(1.0)
      discard settle()
      ck track.getAttribute("data-ct-scrub-total") == "70"
      let thumb = firstWithClass(track, "ct-list-scrubber-thumb")
      ck parseInt(thumb.getAttribute("data-ct-thumb-px")) > 0
    finally:
      dispose()
      closeHeadless()

  test "the Calltrace's rows are fitted to the pane once laid out":
    # The browser fits the rows after layout (`table_fit_dom.fitCallTrace`):
    # each call box ends at the pane less its scrubber, the scroller carries
    # the mode. A native host runs the same pass after its layout
    # (`table_fit_native`, `runLayoutPasses`); without it a call box was as
    # wide as its row, past the scrubber, and a deep row past the pane.
    let (host, dispose) = mountStory("calltrace", "Calltrace")
    try:
      runLayoutPasses(1.0)
      discard settle()
      let scroller = firstWithClass(host, "local-calltrace-view")
      ck scroller.getAttribute("data-ct-fit") in ["fit", "shrink"]
      let edge = borderBox(scroller).x + borderBox(scroller).w - 8.0
      var boxes: seq[ZguiNode]
      allWithClass(host, "call-child-box", boxes)
      ck boxes.len == storyCalltraceLines().len
      var withinPane = true
      for box in boxes:
        let b = borderBox(box)
        if not b.ok or b.x + b.w > edge + 0.5: withinPane = false
      ck withinPane
    finally:
      dispose()
      closeHeadless()

  test "the Calltrace's list is as tall as its rows advance, once laid out":
    # The browser measures the rows' advance (`remeasureCallRows`) and the
    # list is `total × advance` tall; a native view kept the 24 px default.
    let (host, dispose) = mountStory("calltrace", "Calltrace",
                                     storySurfaceCss & CallRowsDoNotWrap)
    try:
      for _ in 0 ..< 2:
        runLayoutPasses(1.0)
        discard settle()
      refreshScrubbers(1.0)
      discard settle()
      var rows: seq[ZguiNode]
      allWithClass(host, "calltrace-call-line", rows)
      let advance = (borderBox(rows[^1]).y - borderBox(rows[0]).y) /
                    float32(rows.len - 1)
      let total = parseInt(firstWithClass(host, "ct-list-scrubber")
                             .getAttribute("data-ct-scrub-total"))
      let list = borderBox(firstWithClass(host, "local-calltrace"))
      ck total > 0
      checkpoint "list " & $list.h & ", " & $total & " rows advancing " & $advance
      ck abs(list.h - float32(total) * advance) < 1.0
    finally:
      dispose()
      closeHeadless()

  test "the Calltrace's scrubber marks the call the debugger is in":
    # The story is stopped at tick 180, in `calculate_shield_regeneration` of
    # the second pass; the browser's mark is at that row of the trace
    # (`currentCallTracker`). A native view drew no mark.
    let (host, dispose) = mountStory("calltrace", "Calltrace")
    try:
      refreshScrubbers(1.0)
      discard settle()
      let track = firstWithClass(host, "ct-list-scrubber")
      let current = currentCallOf(storyCalltraceLines(), 180'u64, @[])
      ck current.isSome
      ck track.getAttribute("data-ct-scrub-current") == $current.get
      let mark = borderBox(firstWithClass(track, "ct-list-scrubber-mark"))
      ck mark.ok and mark.h > 0.0
    finally:
      dispose()
      closeHeadless()

  test "a Calltrace call box cut at the pane is marked for its `…`":
    # The browser marks a call box whose text does not fit `data-ct-cut`
    # (`table_overflow_dom`), and the stylesheet draws its `…`; a native host
    # marks it from its layout (`table_fit_native.markNativeCutCells`). A
    # narrow pane cuts more rows than a wide one.
    proc cutBoxes(width: float32): int =
      let (host, dispose) = mountStory("calltrace", "Calltrace", width = width)
      try:
        for _ in 0 ..< 2:
          runLayoutPasses(1.0)
          discard settle()
        var boxes: seq[ZguiNode]
        allWithClass(host, "call-child-box", boxes)
        for box in boxes:
          if box.getAttribute("data-ct-cut") == "call": inc result
      finally:
        dispose()
        closeHeadless()
    let narrow = cutBoxes(420)
    let wide = cutBoxes(1600)
    ck narrow > 0
    ck wide < narrow

  test "the State pane's rows fit a wide pane":
    let (host, dispose) = mountStory("state", "State")
    try:
      for _ in 0 ..< 2:
        runLayoutPasses(1.0)
        discard settle()
      let container = firstWithClass(host, "value-components-container")
      let rows = container.nthChild(container.childCount - 1)
      ck container.getAttribute("data-ct-fit") in ["fit", "shrink"]
      ck borderBox(rows).w <= borderBox(container).w
    finally:
      dispose()
      closeHeadless()

  test "the State pane's rows SCROLL when a row's floor does not fit":
    # §5.5.3: a row keeps its fixed parts and its value's first cells; a pane
    # narrower than that scrolls sideways, its rows as wide as the floor.
    let (host, dispose) = mountStory("state", "State", width = 60)
    try:
      for _ in 0 ..< 2:
        runLayoutPasses(1.0)
        discard settle()
      let container = firstWithClass(host, "value-components-container")
      let rows = container.nthChild(container.childCount - 1)
      ck container.getAttribute("data-ct-fit") == "scroll"
      checkpoint "rows " & $borderBox(rows).w & " in " & $borderBox(container).w
      ck borderBox(rows).w > borderBox(container).w
    finally:
      dispose()
      closeHeadless()

  test "a cut call box's full text shows after the pointer rests on it":
    # §5.3 (`table_overflow_dom` in the browser, `table_overflow_native`
    # here): a truncated cell's whole text, in a tooltip, once the pointer
    # has rested `HoverDelayMs` on it; not before.
    let (host, dispose) = mountStory("calltrace", "Calltrace", width = 420)
    try:
      for _ in 0 ..< 2:
        runLayoutPasses(1.0)
        discard settle()
      var boxes, cut: seq[ZguiNode]
      allWithClass(host, "call-child-box", boxes)
      for box in boxes:
        if box.getAttribute("data-ct-cut") == "call": cut.add box
      ck cut.len > 0
      let box = cut[0]
      let (x, y) = box.center()
      discard zg_headless_pointer(0, x, y)
      let layer = overlayRoot(host, olPopover)
      advance(HoverDelayMs div 2)
      discard settle()
      ck firstWithClass(layer, "ct-table-tooltip").isNil
      advance(HoverDelayMs)
      discard settle()
      let tip = firstWithClass(layer, "ct-table-tooltip")
      ck not tip.isNil
      let key = box.getAttribute("data-ct-cell").split('|')[1]
      ck not tip.isNil and tip.getAttribute("data-ct-cell-tooltip") == key & "|call"
      ck not tip.isNil and
        tip.textContent.startsWith(box.getAttribute("data-ct-full")[0 .. 9])
    finally:
      dispose()
      closeHeadless()

  test "a press on a cut call box's `…` opens its row's full text under it":
    # §5.3: the `…` press toggles the row's detail, the next row after it;
    # pressed again it closes.
    let (host, dispose) = mountStory("calltrace", "Calltrace", width = 420)
    try:
      for _ in 0 ..< 2:
        runLayoutPasses(1.0)
        discard settle()
      var boxes: seq[ZguiNode]
      allWithClass(host, "call-child-box", boxes)
      var box: ZguiNode
      for b in boxes:
        if b.getAttribute("data-ct-cut") == "call":
          box = b
          break
      let b = borderBox(box)
      let key = box.getAttribute("data-ct-cell").split('|')[1]
      # CONTROL: the view holds no press handler of its own. With no press
      # routing installed, the `…` press opens nothing.
      nativePressRoute = nil
      discard zg_headless_pointer(3, b.x + b.w - 2, b.y + b.h / 2)
      discard settle()
      ck firstWithClass(host, "ct-table-detail").isNil
      # A user's row that takes the press over (a Click on a value in the
      # Calltrace runs another operation): the detail stays shut.
      var ranInstead: seq[string]
      nativePressFallback = proc(operation: string) = ranInstead.add operation
      routeWith(initKeymapRouter(bkCua, KeyDelivery(frontEnd: feGpui,
          platform: pkLinux, keyProtocol: kpNative),
        user = parseUserKeymap("""[{ "key": "click",
          "command": "debugger.step-over",
          "when": "paneKind == calltrace && elementKind == value" }]""")))
      discard zg_headless_pointer(3, b.x + b.w - 2, b.y + b.h / 2)
      discard settle()
      ck firstWithClass(host, "ct-table-detail").isNil
      ck ranInstead == @["debugger.step-over"]
      # The window's router, over the shipped CUA base keymap: the press runs
      # the operation the `…` carries.
      routeWith(initKeymapRouter(bkCua, KeyDelivery(frontEnd: feGpui,
          platform: pkLinux, keyProtocol: kpNative)))
      discard zg_headless_pointer(3, b.x + b.w - 2, b.y + b.h / 2)
      discard settle()
      let detail = firstWithClass(host, "ct-table-detail")
      ck not detail.isNil and detail.getAttribute("data-ct-detail") == key
      let r = ZguiRenderer()
      var row = box
      while not row.isNil and "calltrace-call-line" notin row.getAttribute("class"):
        row = r.parentNode(row)
      ck not detail.isNil and r.nextSibling(row) == detail
      discard zg_headless_pointer(3, b.x + b.w - 2, b.y + b.h / 2)
      discard settle()
      ck firstWithClass(host, "ct-table-detail").isNil
    finally:
      dispose()
      closeHeadless()

  test "the Event Log's cells are cut in a narrow pane, a number never silently":
    # The desktop's Event Log host makes its cells table cells
    # (`ui/event_log`); the view does it for a native host. A number is
    # never cut silently (`fitCellAs`, ckNumber): it is drawn in scientific
    # form or as `…` alone, and the number it stands for is kept beside it
    # as the cell's whole text.
    # The `#` column is narrowed and one number is longer than it holds, so
    # the case does not depend on the host's font metrics
    # (`mountNarrowedEventLog`).
    let (host, dispose) = mountNarrowedEventLog(width = 300)
    try:
      for _ in 0 ..< 2:
        runLayoutPasses(1.0)
        discard settle()
      var cells: seq[ZguiNode]
      allWithAttribute(ZguiRenderer(), host, "data-ct-cell", cells)
      var cut, numbers = 0
      var numbersKept = true
      var longCut = false
      for cell in cells:
        if cell.getAttribute("data-ct-cut").len > 0: inc cut
        let whole = cell.getAttribute("data-ct-mid-of")
        let column = cell.getAttribute("data-ct-cell").split('|')[^1]
        if whole.len > 0 and column == "#":
          inc numbers
          let shown = cell.textContent
          checkpoint "number " & whole & " drawn " & shown
          if shown == whole or cell.getAttribute("data-ct-full") != whole or
              cell.getAttribute("data-ct-cut") != "#":
            numbersKept = false
          if whole == $LongEventNumber: longCut = true
      # The first pass fits with the browser's 8 px fallback, before the
      # advance is measured (`charPxOf`); the next corrects it. Once settled,
      # every number cell's mark is the measured advance's verdict, and no
      # unmarked cell is left drawing a cut.
      var marksAgree = true
      let r = ZguiRenderer()
      for cell in cells:
        if cell.getAttribute("data-ct-cell").split('|')[^1] != "#": continue
        var whole = cell.getAttribute("data-ct-mid-of")
        if whole.len == 0: whole = cell.textContent
        let fits = not fitCellAs(whole, r.cellsOf(cell), ckNumber).truncated
        let marked = cell.getAttribute("data-ct-cut") == "#"
        checkpoint "number " & whole & " marked " & $marked & " fits " & $fits
        if marked == fits or (not marked and cell.textContent != whole):
          marksAgree = false
      ck cut > 0
      ck numbers > 0
      ck longCut
      ck numbersKept
      ck marksAgree
    finally:
      dispose()
      closeHeadless()

  test "the Editor story's sheets lay its margin out as the DOM arm's page does":
    # The DOM arm's page has Monaco's stylesheet when the editor story mounts
    # (`editorStorySheets`). Without it the gutter's current-line box had no
    # height, so zgui drew its 2 px borders as one line across the margin
    # where Electron draws a box a line tall (story-parity, the default
    # layout's editor pane at 1600x1000 and 1920x1080).
    var css = storySurfaceCss
    for served in editorStorySheets("panel", "editor"):
      css.add "\n" & readFile(currentSourcePath().parentDir / "../../../public" /
                              served["/public/".len .. ^1])
    css.add "\n" & editorFrameStylesheet()
    var host: ZguiNode
    var dispose: StoryDispose
    openHeadless(1600, 1000, css, zrNowhere, proc(root: ZguiNode) =
      let r = ZguiRenderer()
      let surfaceEl = createSurface(r, root, "panel", "editor")
      host = createAppShell(r, surfaceEl, "panel", "editor", "shield.nr")
      dispose = mountPanelStory(r, host, "editor", "populated", measured))
    try:
      discard settle()
      panelStoryRelayout()
      discard settle()
      let lineH = float(defaultLineHeight(16, mac = defined(macosx)))
      let box = withClass(host, "current-line-margin-both")
      ck box.len == 1
      checkpoint "the gutter's current-line box is " & $measured(box[0]).h & " px tall"
      ck abs(measured(box[0]).h - lineH) < 0.5
    finally:
      dispose()
      closeHeadless()

  test "the Editor story draws the shared editor's DOM through ZguiRenderer":
    var host: ZguiNode
    var dispose: StoryDispose
    openHeadless(1600, 1000, storySurfaceCss & "\n" & editorFrameStylesheet(),
                 zrNowhere, proc(root: ZguiNode) =
      let r = ZguiRenderer()
      let surfaceEl = createSurface(r, root, "panel", "editor")
      host = createAppShell(r, surfaceEl, "panel", "editor", "shield.nr")
      dispose = mountPanelStory(r, host, "editor", "populated", measured))
    try:
      discard settle()
      ck not panelStoryRelayout.isNil
      let editor = firstWithClass(host, "monaco-editor")
      ck not editor.isNil
      ck editor.getAttribute(SharedEditorAttribute) == "1"
      let firstLines = withClass(editor, "view-line")
      # Before the layout pass the editor draws every line of the file.
      ck firstLines.len == storyProgramSource(StoryStopPath).split('\n').len
      panelStoryRelayout()
      discard settle()
      let lines = withClass(editor, "view-line")
      # Drawn again for the container's laid-out height: the lines whose
      # top is inside it (every line when the container is as tall as the
      # text, as it is under this suite's sheet alone).
      let boxH = measured(firstWithClass(host, "code-editor")).h
      let lineH = defaultLineHeight(16, mac = defined(macosx))
      let inView = if boxH <= 0: firstLines.len
                   else: min(firstLines.len, int(ceil(boxH / float(lineH))))
      ck lines.len == inView and lines.len > StoryStopLine
      var stopped: ZguiNode
      for l in lines:
        if l.getAttribute("data-line") == $StoryStopLine: stopped = l
      ck not stopped.isNil
      ck stopped.textContent == "        remaining_shield -= damage;"
      # A span per token, coloured by Monaco's token classes.
      let spans = withClass(stopped, "mtk1")
      ck spans.len >= 1
      let outer = stopped.nthChild(0)
      ck outer.childCount > 1 and
         outer.nthChild(0).getAttribute("data-kind") == "skText"
      # The app's gutter, from its markup: the arrow on the stopped line only.
      let arrows = withClass(editor, "gutter-highlight-active")
      ck arrows.len == 1
      ck ZguiRenderer().parentNode(arrows[0]).getAttribute("data-line") == $StoryStopLine
      ck withClass(editor, "gutter-line").len == lines.len
      # The stopped line's whole-line decoration and the caret line's box.
      let on = withClass(editor, "on-" & $StoryStopLine)
      ck on.len == 1 and "cdr" in on[0].getAttribute("class")
      ck withClass(editor, "current-line").len == 2
    finally:
      dispose()
      closeHeadless()


  test "a cell's character advance is measured in its font, not read off its neighbours":
    # Two text cells of one class whose widths say nothing of their font
    # (10 px for one character, 40 px for two): an advance inferred from
    # them is 30 px. The browser measures ten `0`s in the cell's font
    # (`table_overflow_dom.jsCharPx`), as `charPxOf` now does with a hidden
    # probe beside the cell, one per table and class.
    const css = ".pane{font-family:monospace;font-size:16px}" &
      ".probe-cell{display:inline-block;overflow:hidden;white-space:nowrap}"
    var cells: seq[ZguiNode]
    var pane: ZguiNode
    openHeadless(400, 200, css, zrNowhere, proc(root: ZguiNode) =
      let r = ZguiRenderer()
      pane = r.createElement("div")
      r.setAttribute(pane, "class", "pane")
      for (text, width) in [("1", "10px"), ("22", "40px")]:
        let cell = r.createElement("span")
        r.setAttribute(cell, "class", "probe-cell")
        r.setAttribute(cell, "style", "width: " & width)
        r.setAttribute(cell, "data-ct-cell", "probe-table|" & text & "|c")
        r.appendChild(cell, r.createTextNode(text))
        r.appendChild(pane, cell)
        cells.add cell
      r.appendChild(root, pane))
    try:
      let r = ZguiRenderer()
      discard settle()
      let before = (r.layoutBoxOf(cells[0]), r.layoutBoxOf(cells[1]))
      var px: float
      for _ in 0 ..< 2:
        runLayoutPasses(1.0)
        px = r.charPxOf(cells[0])
        discard r.charPxOf(cells[1])
        discard settle()
      checkpoint "advance " & $px
      ck px > 4.0 and px < 16.0
      var probes: seq[ZguiNode]
      allWithAttribute(r, pane, CharProbeAttribute, probes)
      ck probes.len == 1
      # Hidden from assistive technology, and out of the flow: the cells it
      # was made beside are where they were.
      ck probes.len == 1 and probes[0].getAttribute("aria-hidden") == "true" and
        (r.layoutBoxOf(cells[0]), r.layoutBoxOf(cells[1])) == before
      # Undrawn and never hit, as its inline style says. zgui reads a style
      # attribute back as written since c791e569 (isonim-zgui 3bb5ac5); before
      # it, the attribute read back empty and this could not be asked.
      let style = if probes.len == 1: probes[0].getAttribute("style") else: ""
      checkpoint "probe style: " & style
      ck "position: absolute" in style and "visibility: hidden" in style and
        "pointer-events: none" in style
    finally:
      closeHeadless()

  test "an Event Log row cell's character advance is one character of its font":
    # The Event Log centres its numbers, and `charPxOf`'s probe for a `#` cell
    # carries the cell's classes, so it was centred too. zgui laid that
    # centred probe out as wide as its centring offset and its ten `0`s
    # together (844 px), so a `#` cell read 84.4 px a character, held no
    # character at all, and drew its number as nothing. Ten `0`s laid out in
    # the cell itself are the reference, whatever the host's fonts.
    let (host, dispose) = mountStory("event-log", "Event Log",
                                     storySurfaceCss & EventLogIndexCentred)
    try:
      let r = ZguiRenderer()
      for _ in 0 ..< 2:
        runLayoutPasses(1.0)
        discard settle()
      var cell: ZguiNode
      for c in withClass(host, "eventLog-index"):
        if elementName(c) == "td":
          cell = c
          break
      ck not cell.isNil
      if not cell.isNil:
        runLayoutPasses(1.0)
        let px = r.charPxOf(cell)
        let reference = r.createElement("span")
        r.setAttribute(reference, "style",
          "display: inline-block; width: max-content; white-space: nowrap; " &
          "padding: 0; margin: 0; border: 0; text-align: left")
        r.appendChild(reference, r.createTextNode("0000000000"))
        r.appendChild(cell, reference)
        discard settle()
        let zero = float(borderBox(reference).w) / 10.0
        checkpoint "advance " & $px & " reference " & $zero
        ck zero > 4.0 and zero < 20.0
        ck abs(px - zero) < 0.5
    finally:
      dispose()
      closeHeadless()

  test "the frame's one tab is active and names the panel":
    var root: ZguiNode
    openHeadless(800, 600, storySurfaceCss, zrNowhere, proc(r0: ZguiNode) =
      root = r0
      let r = ZguiRenderer()
      discard createAppShell(r, root, "panel", "event-log", ""))
    try:
      discard settle()
      let tab = firstWithClass(root, "lm_tab")
      ck "lm_active" in tab.getAttribute("class")
      ck firstWithClass(tab, "lm_title").textContent == "Event Log"
    finally:
      closeHeadless()

  test "the default layout's caption bar is drawn by the app's views":
    var surface: ZguiNode
    var frame: DefaultDebugFrame[ZguiNode]
    openHeadless(1600, 1000, storySurfaceCss, zrNowhere, proc(root: ZguiNode) =
      let r = ZguiRenderer()
      let body = r.createElement("body")
      r.appendChild(root, body)
      surface = createSurface(r, body, "layout", "default-debug")
      frame = buildDefaultDebugFrame(r, surface, body, "populated"))
    try:
      discard settle()
      let menu = byId(surface, "menu")
      ck not menu.isNil and menu.getAttribute("class") == "menu"
      # The menu shell's children, in the app's order.
      var order: seq[string]
      if not menu.isNil:
        for i in 0 ..< menu.childCount:
          let child = menu.nthChild(i)
          order.add(if child.getAttribute("id").len > 0: "#" & child.getAttribute("id")
                    else: "." & child.getAttribute("class"))
      checkpoint "#menu: " & $order
      ck order == @["#navigation-menu", "#isonim-debug-controls", "#debug",
                    "#session-tab-bar", ".window-menu"]
      ck not byId(surface, "menu-root").isNil
      # The debugger toolbar, in its host, as `renderTopbar` draws it.
      let controls = byId(surface, "isonim-debug-controls")
      let toolbar = if controls.isNil: controls else: controls.nthChild(0)
      ck not toolbar.isNil and
        "isonim-debug-controls" in toolbar.getAttribute("class").splitWhitespace
      ck not toolbar.isNil and toolbar.getAttribute("data-session-mode") == "completedReplay"
      ck not toolbar.isNil and toolbar.getAttribute("data-recording-head") == "0"
      for id in ["next-image", "continue-image", "stop-image", "run-tests-image"]:
        ck not controls.isNil and not byId(controls, id).isNil
      # Its marks: one per control, each its button's first child, drawn
      # once (the frame no longer adds its own).
      var marks: seq[ZguiNode]
      allWithAttribute(surface, "data-mark", marks)
      ck marks.len == ControlMarkCount
      var first = 0
      for m in ControlMarks:
        let button = if controls.isNil: controls else: byId(controls, m.buttonId)
        if not button.isNil and button.childCount > 0 and
            button.nthChild(0).getAttribute("data-mark") == m.action:
          inc first
      ck first == ControlMarkCount
      # The debug shell, holding the command palette's host, the palette
      # closed: the omnibox field.
      let debug = byId(surface, "debug")
      ck not debug.isNil and debug.getAttribute("class") == "ct-header"
      let paletteHost = byId(surface, "commandPaletteComponent-3")
      ck not paletteHost.isNil and not debug.isNil and
        ZguiRenderer().parentNode(paletteHost) == debug
      let palette = if paletteHost.isNil: paletteHost else: paletteHost.nthChild(0)
      ck not palette.isNil and
        "hidden" in palette.getAttribute("class").splitWhitespace
      ck not byId(surface, "command-query-text").isNil and
        not byId(surface, "command-view").isNil and
        not palette.isNil and not byId(palette, "command-query-text").isNil
      # One session: one tab, no close, the single-session bar.
      let tabs = byId(surface, "session-tab-bar")
      ck not tabs.isNil and tabs.getAttribute("class") == "session-tab-bar single-session"
      var sessionTabs: seq[ZguiNode]
      allWithClass(surface, "session-tab", sessionTabs)
      if not tabs.isNil:
        var kids: seq[string]
        for i in 0 ..< tabs.childCount:
          kids.add elementName(tabs.nthChild(i)) & "." & tabs.nthChild(i).getAttribute("class")
        checkpoint "#session-tab-bar: " & $kids
      ck sessionTabs.len == 1
      ck sessionTabs.len == 1 and sessionTabs[0].textContent == "noir-space-ship"
      ck firstWithClass(surface, "session-tab-close").isNil
      # Nothing of the old transcription: no stray toolbar buttons outside
      # the toolbar's host. The menu's own button (`#menu-root`) and the
      # status bar's copy button are the app's.
      var buttons: seq[ZguiNode]
      allWithClass(surface, "ct-button-image-md-secondary", buttons)
      var stray: seq[string]
      for b in buttons:
        var p = b
        var owned = false
        while not p.isNil:
          if p == controls or p.getAttribute("id") in ["menu-root", "location-status"]:
            owned = true
          p = ZguiRenderer().parentNode(p)
        if not owned: stray.add "#" & b.getAttribute("id")
      checkpoint "stray buttons: " & $stray
      ck stray.len == 0
    finally:
      if frame.dispose != nil: frame.dispose()
      closeHeadless()

  whenEveryTestRan "the suite ran every assertion":
    check countedAssertions == ExpectedAssertions
