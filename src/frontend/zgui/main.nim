## main.nim — the `codetracer-zgui` entry point: CodeTracer's debugger on
## zgui's retained document, through isonim-zgui.
##
## ## THE SHAPE
##
## A proof of concept beside the GPUI front-end, and built from the same
## renderer-free parts:
##
##   * the host: `gpui/host/gpui_host` spawns `replay-server` and completes the
##     DAP handshake (`openGpuiTrace`), and serves the editor's source window
##     (`newGpuiSourceService`); `host/native_host` and
##     `host/session_driver` load the panes and run a debugger control —
##     the producers both native front-ends already call;
##   * the shell: `gpui/app/shell` (`HeadlessApp` plus the window's layout) and
##     its dock projection, the shared default layout;
##   * the panes: `view_vocabulary/pane_views` and `editor_surface`.
##
## What is this front-end's own is the drawing (`app/zgui_leaves`,
## `app/zgui_top_bar`, `view_vocabulary/zgui_binding`) and this module: the
## command line, the keys, and the loop that turns a debugger move into an
## update of the document zgui already holds.
##
## ## WINDOW AND HEADLESS
##
## Without `--headless` the binary opens a desktop window (`runWindow`) and the
## compositor's keys drive it. With `--headless` it runs zgui's headless
## platform: the same document, cascade, layout and paint, the frames read
## back as RGBA (`--capture-dir`), and the operations of `--replay-ops` driven
## through the same key path a window takes.
##
## ## THE MEASUREMENT
##
## `--frame-report` records, per operation, the engine's share (the DAP move
## and the pane loads), this front-end's update of the document, and zgui's
## frames — the time a frame took and the work counters zgui keeps — so a
## step and a one-row change can be compared with the GPUI binary's report
## at the same codetracer commit.

import std/[json, monotimes, options, os, strutils, tables, times]

import isonim_zgui/[bindings, renderer, png, testing]

import isonim/core/signals
import headless_session
import viewmodels/[source_vm, debug_controls_vm, calltrace_vm]
import viewport
import backend/stdio_backend
import headless_app/[headless_app, codetracer_panes]
import headless_app/[layout_gesture_ops, layout_arrange_mode]   # Layout-Gestures §5.2, §5.3
import ct_docking_layout/[layout_model, window_set]
import ../gpui/app/[shell, dock_projection]
import ../gpui/host/gpui_host
import ../gpui/replay_ops
import ../host/[native_host, session_driver]
import ../view_vocabulary/[editor_surface, zgui_binding]
import ../viewmodel/viewmodels/[menu_vm, product_menu, editor_menu]
import ../viewmodel/host/keymap_preference
import ../viewmodel/host/word_wrap_preference
import ../viewmodel/host/editor_settings_preference
import ../viewmodel/host/native_notices   # the About dialog's license notices, read beside bin/
from ../../common/window_policy import findUserConfigFile
from ../../common/ct_home import ctConfigDir
import ../viewmodel/keymap/[keymap_router, editing_keymap, context_keys,
                            scope_path]
from ../viewmodel/keymap/operation_catalogue import ArrangeTable,
  ArrangeResizeTable
import ../../common/key_names
import ./zgui_keys   # the zgui keystroke decoder (one decoder per device)
import ../../common/value_presentation
import ../../common/view_vocabulary
import ./app/[zgui_leaves, zgui_top_bar, zgui_low_level, zgui_sessions,
             zgui_editor_keys, zgui_find, zgui_about]
import viewmodels/about_vm
import ./zgui_view_support   # `nativePressRoute`: the views' presses, routed
from ../viewmodel/input/element_press import resolveElementPress, routerResolver
from ../viewmodel/editing_core import applyResolved, caretLine, caretColumn
from ../view_vocabulary/editor_frame_view import editorFrameStylesheet
import viewmodels/[low_level_code_vm, generated_code_presenter]
from viewmodels/nim_c_producer import NimCTargetId
from viewmodels/source_vm import SourceLineRequest
from store/stop_timeline import stopIdentityOf
from sdk/source_provider import newDapSourceProvider, fetch, SourceFetch
from ../viewmodel/sdk/stop_loader import reload, spLowLevelCode
import ../viewmodel/host/native_nim_tracer
import ../gpui/host/trace_nimcache

const
  ZguiFrontEndVersion* = "0.1.0-poc"
  ExitUsage = 2

  HelpText = """
codetracer-zgui — CodeTracer's debugger on zgui (proof of concept)

Usage: codetracer-zgui [options] <recording-folder>

  --headless           run on zgui's headless platform; no window
  --capture-dir=<dir>  headless: draw with the real renderer offscreen and
                       write open.png, then one PNG per operation
  --replay-ops=<spec>  after opening, perform these debugger operations, as
                       the Debug menu does, e.g. next=3,stepIn=1
  --keys=<k1,k2,...>   headless: press these keys (DOM names, modifiers
                       first: F10, Alt+e, ArrowDown) one by one, as a
                       reader would; a chord sequence is its keys in turn
                       (Ctrl+k,t,m)
  --clicks=<c1,c2,...> headless: click, as a pointer does, a top-bar menu
                       (menu:Debug), an item of the open menu by its action
                       (action:forwardNext), a control (control:next), a
                       pane's row (row:calltrace:<call>, row:eventLog:<row>),
                       an editor line's code (line:<n>), the Low Level Code
                       pane's header (lowlevel:header) or a session tab
                       (session:<index>)
  --steps=<s1;s2;...>  headless: keys and clicks in one order, each
                       `key:<key>` or `click:<target>` as above
  --width=<px> --height=<px>
                       the window's size (default 1600x1000)
  --frame-report=<path>
                       write the timing record: every operation's engine and
                       update time, and every zgui frame's time and work
  --facts-out=<path>   write what the panes show, read back out of zgui
  --keymap=<base>      cua (the default), emacs, vim or kakoune, for this
                       session; otherwise the remembered preference
  --quit-after-ms=<ms> window: close after this long
  --build-root=<dir>   the built tree whose editor stylesheets the editor
                       pane loads (default: $CODETRACER_BUILD_ROOT, else
                       src/build-debug-repro beside this binary's build/bin)
  --version            print the version
  --help               this text
"""

type
  Command = object
    traceFolder: string
    headless: bool
    captureDir: string
    replayOps: seq[ReplayOp]
    keys: seq[string]
    clicks: seq[string]
    steps: seq[string]
    width, height: int
    frameReport: string
    factsOut: string
    quitAfterMs: int
    keymap: string
    buildRoot: string

  Operation = object
    ## One thing the window did, for the frame report.
    name: string
    engineNs: int64
      ## the DAP move and the pane loads (`runDebugControl` + `afterMove`).
    updateNs: int64
      ## this front-end's update of zgui's document.
    framesBefore: int
      ## zgui's frame count when the operation began.
    settleNs: int64
      ## headless: the frames the update asked for, run to idle.
    rowsWritten: int
    paneReplaced, paneWritten: int
    visited, relaid, restyled: uint64
      ## zgui's work counters over the operation's frames.

type
  ZguiSession = ref object
    ## One open recording: its engine, its editor's source window and the
    ## caret the editor had while it was shown.
    id: HeadlessSessionId
    session: HeadlessDebugSession
    source: GpuiSourceService
    caret: EditorCaret
    title: string

var
  gCmd: Command
  gSessions: seq[ZguiSession]
  gCurrent: ZguiSession
  gStrip: ZguiSessionStrip
  gFocusPane = "editor"
    ## The pane with the keyboard: the editor, or the one a press or a
    ## focus command gave it to. A step while the Low Level Code pane has it
    ## goes by instruction.
  gNimTracer: NativeNimTracer
  gNimTraceTimer = 0'u64
  gRelayoutOwed = false
    ## Headless: the arrangement changed inside an input's dispatch.
  gSession: HeadlessDebugSession
  gShell: GpuiShell
  gWindow = WindowId(0)
  gSource: GpuiSourceService
  gLeaves: ZguiLeaves
  gTopBar: ZguiTopBar
  gAbout: ZguiAbout
    ## Help > About CodeTracer's dialog (`zgui_about`).
  gMenu: MenuVM
  gRouter: KeymapRouter
  gOps: seq[Operation]
  gRenderer: ZguiRenderer
  gCaptureIndex = 0
  gInKey = false
    ## Headless: inside a key's dispatch, where the frames run after it.
  gWordWrap: WordWrapState
    ## The window's soft word wrap (codetracer-pm GUI/Editor-Word-Wrap.md):
    ## the configuration's `editor:` block and the files toggled away from
    ## it, loaded at start (`loadWordWrap`).

const ZguiDelivery = KeyDelivery(frontEnd: feGpui, platform: hostPlatform(),
                                 keyProtocol: kpNative)
  ## zgui, like GPUI, receives KEYS from the platform, never terminal bytes,
  ## so every chord can be typed. `feGpui` is the native-window class of the
  ## keymap's front-ends; the router has no other distinction to draw.

proc nowNs(): int64 = getMonoTime().ticks

# ---------------------------------------------------------------------------
# The command line
# ---------------------------------------------------------------------------

proc usage(msg: string) {.noreturn.} =
  stderr.writeLine("codetracer-zgui: " & msg)
  stderr.writeLine("run 'codetracer-zgui --help' for the options")
  quit(ExitUsage)

proc parseCommand(args: seq[string]): Command =
  result = Command(width: 1600, height: 1000)
  for a in args:
    if a == "--help" or a == "-h":
      echo HelpText
      quit(0)
    elif a == "--version":
      echo "codetracer-zgui " & ZguiFrontEndVersion
      quit(0)
    elif a == "--headless": result.headless = true
    elif a.startsWith("--capture-dir="): result.captureDir = a.split('=', 1)[1]
    elif a.startsWith("--replay-ops="):
      try: result.replayOps = parseReplayOps(a.split('=', 1)[1])
      except ReplayOpError as e: usage("--replay-ops: " & e.msg)
    elif a.startsWith("--keys="):
      for k in a.split('=', 1)[1].split(','):
        if k.len > 0: result.keys.add(if k == "comma": "," else: k)
    elif a.startsWith("--clicks="):
      for k in a.split('=', 1)[1].split(','):
        if k.len > 0: result.clicks.add k
    elif a.startsWith("--steps="):
      for k in a.split('=', 1)[1].split(';'):
        if k.len > 0: result.steps.add k
    elif a.startsWith("--width="): result.width = parseInt(a.split('=', 1)[1])
    elif a.startsWith("--height="): result.height = parseInt(a.split('=', 1)[1])
    elif a.startsWith("--frame-report="): result.frameReport = a.split('=', 1)[1]
    elif a.startsWith("--facts-out="): result.factsOut = a.split('=', 1)[1]
    elif a.startsWith("--keymap="): result.keymap = a.split('=', 1)[1]
    elif a.startsWith("--build-root="): result.buildRoot = a.split('=', 1)[1]
    elif a.startsWith("--quit-after-ms="):
      result.quitAfterMs = parseInt(a.split('=', 1)[1])
    elif a.startsWith("-"): usage("unknown option '" & a & "'")
    elif result.traceFolder.len == 0: result.traceFolder = a
    else: usage("one recording folder, not two ('" & a & "')")
  if result.traceFolder.len == 0: usage("name a recording folder")
  if result.captureDir.len > 0 and not result.headless:
    usage("--capture-dir draws offscreen, so it needs --headless")

# ---------------------------------------------------------------------------
# What the window shows, from the session
# ---------------------------------------------------------------------------

const ZguiGutterCols = 8
const SourceWindowRowPx = 20
  ## The row height the editor's source window is sized by (`reportViewports`).
  ## The gutter's width in code columns (pointer, mark, number, padding).

proc paneWidth(paneId: string): int

var gEditorPrefs = defaultEditorSettings()
  ## The window's editor settings, from the configuration file
  ## (`loadWordWrap`), changed by the menu's editor items.
var gEditorConfigFile = ""

proc loadWordWrap() =
  ## The configuration file the desktop reads, and in a persistent session
  ## the toggles remembered in the native state root.
  let file = findUserConfigFile(ctConfigDir())
  gEditorPrefs = editorSettingsOfConfigFile(file).settings
  gEditorConfigFile = editorConfigFileToWrite(file, ctConfigDir())
  let (setting, problems) = wordWrapSettingOfConfigFile(file)
  for p in problems: stderr.writeLine("codetracer-zgui: " & file & ": " & p)
  let load = loadWordWrapState(setting)
  gWordWrap = load.state
  if load.message.len > 0: stderr.writeLine("codetracer-zgui: " & load.message)

proc wrapKey(path: string): string =
  ## The remembered `word-wrap` document's key for `path`: its absolute,
  ## normalized path, as the desktop, the terminal and GPUI write it.
  if path.len == 0: ""
  elif path.isAbsolute: normalizedPath(path)
  else: normalizedPath(absolutePath(path))

proc syncWordWrap(path: string) =
  ## The editor's wrap columns for `path` at the pane's width, and View >
  ## Word Wrap's checkmark.
  let path = wrapKey(path)
  if gLeaves.isNil: return
  let px = if gLeaves.charPx > 0: gLeaves.charPx else: DefaultCharPx
  let cols = max(1, int(float(paneWidth($paneEditor)) / px) - ZguiGutterCols)
  gLeaves.wrapColumns = if path.len == 0: 0
                        else: gWordWrap.wrapColumnsFor(path, cols)
  if not gMenu.isNil:
    gMenu.setChecked(ToggleWordWrapAction, gLeaves.wrapColumns > 0)

proc currentSurfaceRaw(): EditorSurface

proc currentSurface(): EditorSurface =
  result = currentSurfaceRaw()
  syncWordWrap(result.path)
  # The editor settings the frame draws with (`editor.lineNumbers`,
  # `editor.renderWhitespace`).
  if not gLeaves.isNil: gLeaves.display = gEditorPrefs

proc currentSurfaceRaw(): EditorSurface =
  editorSurfaceFor(
    source = gSource.vm, editor = gSession.session.editorVM,
    state = gSession.session.stateVM, flow = gSession.session.flowVM,
    availability = gSource.availability(), budget = gpuiRowBudget(),
    medium = ZguiMedium,
    points = editorPointsOf(gSession.session.store.pointList.rows.val),
    display = gEditorPrefs)

proc bodyRows(paneId: string; rowPx: int; fallback: int): int =
  ## How many rows a pane's body holds, read off the box zgui laid it out in.
  if gLeaves.isNil: return fallback
  let host = gLeaves.panes.getOrDefault(paneId)
  if host.isNil: return fallback
  let box = host.body.borderBox()
  if not box.ok or box.h <= 0: return fallback
  max(1, int(box.h) div rowPx)

proc paneWidth(paneId: string): int =
  let host = if gLeaves.isNil: nil else: gLeaves.panes.getOrDefault(paneId)
  if host.isNil: return 600
  let box = host.body.borderBox()
  if box.ok and box.w > 0: int(box.w) else: 600

proc reportViewports() =
  ## The call trace and the event log ask for the rows their panes show — the
  ## sizes zgui laid the panes out at (Viewport-Driven-Loading V2).
  discard gSession.pageCalltrace(bodyRows($paneCalltrace, 18, 30), 0,
                                 paneWidth($paneCalltrace), 16)
  discard gSession.pageEventLog(
    gSession.session.store.eventLog.loadedStart.val,
    bodyRows($paneEventLog, 18, 30) - 1)
  # The source window carries the replay facts the editor's frame draws over
  # the whole file; it is sized as before, at 20 px a row.
  let rows = bodyRows($paneEditor, SourceWindowRowPx, 40)
  if rows != gSource.visibleRows:
    gSource.visibleRows = rows
    gSource.vm.setViewport(gSource.vm.viewport.withRows(rows))

proc refreshWindow() =
  ## After the debugger moved: the source window, the list windows, then the
  ## document — each pane updated in place and the editor's changed rows.
  gSource.serveWindow()
  reportViewports()
  gLeaves.updateEditor(currentSurface())
  gLeaves.refreshPanes()
  if not gLeaves.lowLevel.isNil:
    gLeaves.lowLevel.setFocused(gFocusPane == $paneLowLevelCode)
  if not gTopBar.isNil:
    var controls: seq[TopBarControl]
    let vm = gSession.session.debugControlsVM
    for c in gTopBar.controlEls:
      controls.add TopBarControl(id: c.id,
        enabled: not vm.isNil and vm.transportAvailable(c.id))
    gTopBar.setControls(controls)

proc capture(name: string) =
  if gCmd.captureDir.len == 0: return
  let c = testing.capture()
  if c.width == 0: return
  inc gCaptureIndex
  let path = gCmd.captureDir / ($gCaptureIndex).align(3, '0') & "-" & name & ".png"
  writePng(path, c.width, c.height, c.pixels)

# ---------------------------------------------------------------------------
# The Low Level Code pane
# ---------------------------------------------------------------------------

proc note(what: string) =
  ## What the window has to say about an operation that did not do what was
  ## asked (or what it did, where that is not drawn), on stderr.
  if what.len > 0: stderr.writeLine("codetracer-zgui: " & what)

proc setFocusPane(id: string) =
  gFocusPane = id
  if not gLeaves.isNil: gLeaves.setFocusedPane(id)
  if not gLeaves.isNil and not gLeaves.lowLevel.isNil:
    gLeaves.lowLevel.setFocused(id == $paneLowLevelCode)

proc relayout() =
  ## The arrangement changed: let zgui lay it out, then size the panes'
  ## windows to the boxes they got. Headless at once; in a window on the
  ## next turn of its loop, after the layout pass.
  if gCmd.headless and gInKey:
    # Inside a key's or a press's dispatch, which runs in a frame: the
    # input's own settle lays the window out, and the panes are sized after
    # it (`settleOwedLayout`).
    refreshWindow()
    gRelayoutOwed = true
  elif gCmd.headless:
    discard settle()
    refreshWindow()
    discard settle()
  else:
    refreshWindow()
    setTimer(30, proc() = refreshWindow())

proc settleOwedLayout() =
  ## Headless, after an input: the panes sized to the boxes an arrangement
  ## the input changed laid them out in.
  if gRelayoutOwed:
    gRelayoutOwed = false
    discard settle()
    refreshWindow()
    discard settle()

proc windowLayout(): Layout =
  let idx = gShell.windows.indexOf(gWindow)
  if idx >= 0: gShell.windows.windows[idx].layout else: Layout()

proc widenLowLevel() =
  ## The listing just split off the editor's region: its rows are an offset
  ## and an instruction, and its header names a 64-bit load address, so half
  ## of the editor's column cut them off. It takes two thirds of the region
  ## from the editor beside it, and the region takes half of its neighbour
  ## after it — each a divider moved, as a drag would.
  let tree = windowLayout().tree
  if tree.isNil: return
  var node = tree.find(paneLowLevelCode)
  if node.isNil: return
  var level = 0
  var region = tree.parentOf(node)
  if not region.isNil and region.kind == lnStack:
    # the listing's own tab stack, when the split made one
    node = region
    level = 1
    region = tree.parentOf(region)
  if region.isNil: return
  let at = region.children.find(node)
  if at > 0:
    let pair = node.weight + region.children[at - 1].weight
    discard gShell.applyIn(gWindow, cmdSetDivider(paneLowLevelCode, pair * 2 / 3,
                                                  ssBefore, level))
  let outer = tree.parentOf(region)
  if outer.isNil: return
  let r = outer.children.find(region)
  if r >= 0 and r + 1 < outer.children.len:
    discard gShell.applyIn(gWindow, cmdSetDivider(paneLowLevelCode,
      region.weight + outer.children[r + 1].weight / 2, ssAfter, level + 1))

proc showLowLevelPane() =
  ## The Low Level Code pane on screen and its listing asked for: brought
  ## to the front where the arrangement places it, else opened BESIDE THE
  ## SOURCE — the editor's region split, the listing after it, as the
  ## desktop, the terminal and the GPUI window open it.
  let layout = windowLayout()
  if not layout.tree.isNil and layout.tree.contains(paneLowLevelCode):
    discard gShell.applyIn(gWindow, cmdActivateTab(paneLowLevelCode))
  elif not layout.tree.isNil and layout.tree.contains(paneEditor):
    discard gShell.applyIn(gWindow, cmdSplit(paneEditor, paneLowLevelCode,
                                             saRow, ssAfter))
    widenLowLevel()
  else:
    discard gShell.applyIn(gWindow, cmdAddPane(paneLowLevelCode))
  gLeaves.rebuildArrangement(gShell.leavesFor(gWindow, shown = true),
                             gShell.projectionFor(gWindow, shown = true))
  let vm = gSession.session.lowLevelCodeVM
  if not vm.isNil: vm.setShown(true)

proc readFromDisk(path: string; done: proc(r: RecordedText)) =
  ## A file read whole from disk, as the presenter's fetch answers.
  var got: RecordedText
  try:
    got = (ok: true, text: readFile(path), message: "")
  except CatchableError as e:
    got = (ok: false, text: "", message: "could not read " & path & ": " & e.msg)
  done(got)

proc markStopCRow(vm: LowLevelCodeVM; cLine: int) =
  ## A listing of the stop's own C file marks the stop's C line, which the
  ## engine names (`StopLocation.cLine`): a Nim line compiles to several C
  ## rows and the first of them is often not where the program stopped.
  if vm.isNil or cLine <= 0: return
  for row in vm.instructions.val:
    if row.offset == int64(cLine):
      vm.setActiveOffset(int64(cLine))
      return

proc showGeneratedC(path: string; line: int; stopCLine = 0): string =
  ## View › View Generated C Source: the shared presenter's listing of the C
  ## the Nim line compiled to, read from the shown recording — its source
  ## provider, then the `nimcache/` a `ct record` recording keeps beside it
  ## (`trace_nimcache`) — in the Low Level Code pane. "" when it is there;
  ## else why not.
  let core = gSession.session
  var recorded: seq[string] = @[]
  if not core.fileTreeVM.isNil:
    recordedPathsOf(core.fileTreeVM.rootEntry.val, recorded)
  let traceDir = absolutePath(gSession.tracePath)
  let files = nimcacheCandidates(traceDir, recorded)
  let provider = newDapSourceProvider(core.store.backend)
  var settled = false
  var failure = ""
  let vm = core.lowLevelCodeVM
  let refused = showGeneratedCode(core.generatedCodeVM, vm,
    NimCTargetId, path, line, core.store.stop.val, files,
    proc(p: string; done: proc(r: RecordedText)) =
      provider.fetch(SourceLineRequest(path: p, sourceGeneration: 0,
                                       sourceDigest: "", firstLine: 1,
                                       lastLine: high(int32)),
        proc(f: SourceFetch) =
          let lines = if f.fileLines.len > 0: f.fileLines else: f.lines
          if lines.len > 0:
            done((ok: true, text: lines.join("\n") & "\n", message: ""))
            return
          let local = nimcacheFileFor(traceDir, p)
          if local.len > 0:
            readFromDisk(local, done)
          else:
            done((ok: false, text: "",
                  message: "could not read " & p & ": " & f.detail))),
    proc(why: string) =
      settled = true
      failure = why)
  if refused.len > 0: return refused
  # The engine answers the source requests over the session's channel; its
  # answers are applied as the callbacks are drained.
  let deadline = epochTime() + 60.0
  while not settled and epochTime() < deadline:
    pumpCallbacks()
    if not settled: sleep(5)
  if not settled: return "the generated C was not read within 60 s"
  if failure.len == 0: markStopCRow(vm, stopCLine)
  failure

proc followGeneratedC() =
  ## A generated C listing follows the stop: at each new stop in a Nim
  ## source it is shown again for the stop's line, the stop's own C row
  ## marked — as the desktop's listing follows it. View Disassembly clears
  ## the listing, and with it the reason to follow.
  if gSession.isNil: return
  let core = gSession.session
  let vm = core.lowLevelCodeVM
  if vm.isNil or vm.generatedAtStop.val.len == 0: return
  if vm.generatedAtStop.val == stopIdentityOf(core.store.debugger.val): return
  let stop = core.store.stop.val
  if not generated_code_presenter.isNimSource(stop.path) or stop.line <= 0: return
  note(showGeneratedC(stop.path, stop.line,
                      if stop.cPath.len > 0: stop.cLine else: 0))

proc viewGeneratedC() =
  let path = if gLeaves.editor.isNil: "" else: gLeaves.editor.path
  if not path.endsWith(".nim"):
    note("View Generated C Source: " &
         (if path.len == 0: "there is no file in the editor"
          else: path.extractFilename & " is not a Nim source"))
    return
  let line = if gLeaves.caret.line > 0: gLeaves.caret.line
             else: max(1, gSession.getCurrentLine())
  showLowLevelPane()
  let stop = gSession.session.store.stop.val
  let why = showGeneratedC(path, line,
    if stop.cPath.len > 0 and stop.line == line: stop.cLine else: 0)
  note(if why.len > 0: "View Generated C Source: " & why else: "")
  relayout()

proc viewDisassembly() =
  ## View › View Disassembly: the stop's machine code in the same pane —
  ## not the generated C a View Generated C Source left there.
  showLowLevelPane()
  let vm = gSession.session.lowLevelCodeVM
  if not vm.isNil and vm.generatedAtStop.val.len > 0:
    vm.clearInstructions()
  # The loader had loaded this stop's machine code before the C listing
  # replaced it: told to load it again.
  gSession.sdk.stops.reload(spLowLevelCode)
  discard gSession.loadStopPanes()
  relayout()

proc viewLowLevelCode() =
  showLowLevelPane()
  discard gSession.loadStopPanes()
  relayout()

proc runControl(id: string; label = "") =
  ## A debugger control — from a key, a menu item, a top-bar button or
  ## `--replay-ops` — then the window brought up to date. Timed in parts.
  var op = Operation(name: if label.len > 0: label else: id,
                     framesBefore: int(zg_frame_count()))
  gLeaves.resetCounters()
  let t0 = nowNs()
  let moved = gSession.runDebugControl(id)
  if moved:
    gSession.afterMove()
    followGeneratedC()
  let t1 = nowNs()
  refreshWindow()
  let t2 = nowNs()
  op.engineNs = t1 - t0
  op.updateNs = t2 - t1
  op.rowsWritten = gLeaves.rowsWritten
  (op.paneReplaced, op.paneWritten) = gLeaves.paneWork()
  if gCmd.headless and not gInKey:
    let c0 = (zg_counter("nodes_visited"), zg_counter("nodes_relaid_out"),
              zg_counter("restyled"))
    let t3 = nowNs()
    discard settle()
    op.settleNs = nowNs() - t3
    op.visited = zg_counter("nodes_visited") - c0[0]
    op.relaid = zg_counter("nodes_relaid_out") - c0[1]
    op.restyled = zg_counter("restyled") - c0[2]
  gOps.add op
  if not moved:
    stderr.writeLine("codetracer-zgui: '" & id & "' did not move the debugger")

proc pressRow(paneId: string; press: RowPress) =
  ## A pointer press on a pane's row, as the desktop's press does: a call
  ## trace row goes to the call (`calltrace.go-to-call`), an event log row to
  ## the event (`event-log.jump`); then the window brought up to date. A press
  ## on another pane's row is that pane's view's business, not a move.
  var op = Operation(name: "press:" & paneId & ":" & press.key,
                     framesBefore: int(zg_frame_count()))
  gLeaves.resetCounters()
  let t0 = nowNs()
  var moved = false
  if paneId == $paneCalltrace and press.kind == rpOption:
    var index = -1'i64
    try: index = parseBiggestInt(press.key)
    except ValueError: discard
    if index >= 0:
      gSession.session.calltraceVM.selectEntry(some(index))
      let why = gSession.jumpToCall(index)
      if why.len > 0: stderr.writeLine("codetracer-zgui: " & why)
      else: moved = true
  elif paneId == $paneEventLog and press.kind == rpRow:
    let rows = gSession.session.eventLogVM.eventRows.val
    var row = -1
    try: row = parseInt(press.key)
    except ValueError: discard
    if row >= 0 and row < rows.len:
      try:
        gSession.eventJump(toEventLogEntry(rows[row]))
        moved = true
      except CatchableError as e:
        stderr.writeLine("codetracer-zgui: could not go to the event: " & e.msg)
  if not moved: return
  gSession.afterMove()
  followGeneratedC()
  let t1 = nowNs()
  refreshWindow()
  op.engineNs = t1 - t0
  op.updateNs = nowNs() - t1
  op.rowsWritten = gLeaves.rowsWritten
  (op.paneReplaced, op.paneWritten) = gLeaves.paneWork()
  gOps.add op

# ---------------------------------------------------------------------------
# Keys
# ---------------------------------------------------------------------------

proc windowFacts(): SessionFacts =
  SessionFacts(product: pmDebug, replayLoaded: not gSession.isNil)

proc routeNativePress(paneId, kind, carried: string; modifiers: uint32): string =
  ## A press a native view reports (`zgui_view_support.onNativePress`),
  ## resolved as the desktop's router resolves a press (§5.1): the pointer
  ## rows for the gesture in the pane's scope, else the operation the
  ## element carries.
  var mods: KeyModifiers
  if (modifiers and ModCtrl) != 0: mods.incl kmodCtrl
  if (modifiers and ModAlt) != 0: mods.incl kmodAlt
  if (modifiers and ModMeta) != 0: mods.incl kmodMeta
  if (modifiers and ModShift) != 0: mods.incl kmodShift
  let path = @[element(ekWindow, "window"), pane(paneId)]
  resolveElementPress(routerResolver(gRouter, windowFacts()), path, kind,
                      carried, mods, "Click").operation

proc focusPane(kind: PaneKind) =
  ## Bring a pane to the front and give its view the keyboard.
  var op = Operation(name: "focus:" & $kind, framesBefore: int(zg_frame_count()))
  let t0 = nowNs()
  defer:
    op.updateNs = nowNs() - t0
    gOps.add op
  setFocusPane($kind)
  discard gShell.applyIn(gWindow, LayoutCommand(kind: lcActivateTab,
                                                activateTarget: kind))
  let host = gLeaves.panes.getOrDefault($kind)
  if host.isNil:
    gLeaves.rebuildArrangement(gShell.leavesFor(gWindow, shown = true),
                               gShell.projectionFor(gWindow, shown = true))
    refreshWindow()
  let fresh = gLeaves.panes.getOrDefault($kind)
  if not fresh.isNil and not fresh.binding.isNil:
    fresh.binding.root.focus()

proc showArrangement() =
  ## The window's arrangement redrawn from the layout as it now is: what it
  ## draws (`shownLayout`, the zoomed region alone while zoomed).
  gLeaves.rebuildArrangement(gShell.leavesFor(gWindow, shown = true),
                             gShell.projectionFor(gWindow, shown = true))
  refreshWindow()

proc performGesture(operation: string; edgeFallback: bool) =
  ## Layout-Gestures §5.2: the core's answer for `operation` with the focus
  ## on the focused pane (`gestureFor`), applied through the shell. A command
  ## the core would refuse is never proposed: it comes back as a note.
  var ctx = initGestureContext(paneId(gFocusPane))
  ctx.edgeFallback = edgeFallback
  let layout = windowLayout()
  let answer = gestureFor(operation, layout, ctx)
  case answer.kind
  of gaCommand:
    discard gShell.applyIn(gWindow, answer.command.get)
    showArrangement()
  of gaZoom:
    let off = layout.zoom.mode == answer.zoomMode
    discard gShell.applyIn(gWindow, cmdSetZoom(paneId(gFocusPane),
                                               if off: zmOff else: answer.zoomMode))
    showArrangement()
  of gaFocus:
    let p = $answer.focus.get
    for k in PaneKind:
      if $k == p: focusPane(k)
  of gaNote:
    stderr.writeLine("codetracer-zgui: " & answer.note)
  of gaNotGesture:
    discard

var gArrange = initArrangeMode()
  ## Layout-Gestures §5.3: the arrange mode (`layout_arrange_mode`).
var gArrangeSession: JsonNode
  ## The arrangement when the resize sub-mode opened: `Escape` puts it back.

proc syncArrangeLayers() =
  ## The arrange mode's layer, and its resize sub-mode's above it, are on
  ## the stack exactly while the mode is in that state.
  proc want(table, label: string; open: bool) =
    let at = gRouter.stack.indexOfLayer(table, "window")
    if open and at < 0:
      discard gRouter.pushLayer(table, "window", label)
    elif not open and at >= 0:
      discard gRouter.popLayer(gRouter.stack.layers[at].token)
  if gArrange.state != asResizing: want(ArrangeResizeTable, "RESIZE", false)
  if not gArrange.isOpen: want(ArrangeTable, "ARRANGE", false)
  want(ArrangeTable, "ARRANGE", gArrange.isOpen)
  want(ArrangeResizeTable, "RESIZE", gArrange.state == asResizing)

proc arrangeEvent(ev: ArrangeEvent) =
  ## One arrange-mode event: its layers follow the state, and the resize
  ## session is kept or put back.
  let wasResizing = gArrange.state == asResizing
  let s = gArrange.step(ev, 0)
  for e in s.effects:
    case e
    of efPushResize:
      if not wasResizing:
        gArrangeSession = gShell.saveWindowLayout(gWindow)
    of efSquashSession:
      gArrangeSession = nil
    of efRevertSession:
      if not gArrangeSession.isNil:
        discard gShell.restoreWindowLayout(gWindow, gArrangeSession)
        gArrangeSession = nil
        showArrangement()
    of efPushArrange, efPopArrange, efPopResize:
      discard
  syncArrangeLayers()

proc isArrangeLayer(layer: string): bool =
  layer.endsWith(":" & ArrangeTable) or layer.endsWith(":" & ArrangeResizeTable)

proc lowLevelStep(operation: string): bool =
  ## A step pressed while the Low Level Code listing has the keyboard goes
  ## by instruction when the engine offers it (DAP `granularity`); otherwise
  ## the ordinary step runs, by line, as the pane's header says.
  if gFocusPane != $paneLowLevelCode or gSession.isNil: return false
  let vm = gSession.session.lowLevelCodeVM
  if vm.isNil: return false
  let request = vm.instructionStepRequest(operation)
  if not request.offered:
    note(request.note)
    return false
  var op = Operation(name: "instruction:" & operation,
                     framesBefore: int(zg_frame_count()))
  gLeaves.resetCounters()
  let t0 = nowNs()
  try:
    gSession.stepByInstruction(request.command, request.args)
  except CatchableError as e:
    note("the step by instruction failed: " & e.msg)
    return true
  gSession.afterMove()
  let t1 = nowNs()
  refreshWindow()
  op.engineNs = t1 - t0
  op.updateNs = nowNs() - t1
  op.rowsWritten = gLeaves.rowsWritten
  gOps.add op
  true

# ---------------------------------------------------------------------------
# Sessions
# ---------------------------------------------------------------------------

proc windowTitle(): string

proc sessionTabs(): seq[SessionTab] =
  for s in gSessions:
    result.add SessionTab(id: int(s.id), title: s.title, active: s == gCurrent)

proc showSession(s: ZguiSession) =
  ## The window shows session `s` from now on — its engine, its source
  ## window, its ViewModels in every pane — in the window's arrangement.
  if s.isNil or s == gCurrent: return
  if not gShell.showSessionIn(gWindow, s.id): return
  discard gShell.app.activate(s.id)
  if not gCurrent.isNil: gCurrent.caret = gLeaves.caret
  gCurrent = s
  gSession = s.session
  gSource = s.source
  gLeaves.caret = s.caret
  gLeaves.rebuildArrangement(gShell.leavesFor(gWindow, shown = true),
                             gShell.projectionFor(gWindow, shown = true))
  setFocusPane($paneEditor)
  if not gStrip.isNil: gStrip.setSessions(sessionTabs())
  if not gTopBar.isNil: gTopBar.setTitle(windowTitle())
  relayout()
  gLeaves.root.focus()

proc addSession(opened: HeadlessDebugSession): ZguiSession =
  ## A session the window holds, adopted into the shell beside the others.
  let title = extractFilename(opened.tracePath.strip(chars = {'/'}))
  let slot = gShell.app.openSession(opened.backend.toBackendService(),
    title = title, layout = windowLayout(), adopt = opened.sdk)
  result = ZguiSession(id: slot.id, session: opened, title: title,
                       source: newGpuiSourceService(opened, opened.tracePath, 40))
  result.source.visibleRows = 40
  gSessions.add result

proc openRecordingInTab(path: string) =
  ## `path` opened in a new session tab — spawned, its panes loaded as the
  ## first one's were — and shown. A folder that does not open is refused,
  ## and said so.
  var opened: HeadlessDebugSession = nil
  try:
    opened = openTabSession(path, FlowOverlayShownByDefault)
  except CatchableError as e:
    note("could not open " & path & ": " & e.msg.splitLines()[0])
    return
  if not gCmd.headless: liftOpenBound(opened)
  discard opened.loadStopPanes()
  opened.selectCurrentCall()
  let s = addSession(opened)
  s.source.serveWindow()
  showSession(s)

# ---------------------------------------------------------------------------
# Nim's compile-time tracing
# ---------------------------------------------------------------------------

proc nimTraceSettled() =
  ## The trace in flight settled: its recording opens where the shared rule
  ## places it (`nimTracePlacement`, a new session tab), or the window says
  ## why there is none.
  let vm = gNimTracer.vm
  if vm.phase != ntpDone:
    note("nim trace: " & vm.message)
    return
  let request = traceOpenRequestOf(vm.tracePath)
  note("nim trace: " & vm.message & " — opening it in a new session tab")
  openRecordingInTab(request.tracePath)

proc pollNimTrace(): bool =
  ## Whether the trace in flight settled on this poll.
  if gNimTracer.isNil or not gNimTracer.pollNimTrace(): return false
  nimTraceSettled()
  true

proc waitNimTrace() =
  ## Headless: the trace in flight, run to its end.
  while not gNimTracer.isNil and gNimTracer.vm.running:
    if pollNimTrace(): break
    sleep(50)

proc runNimTrace(action: NimTraceAction) =
  ## An `editor.trace-*` operation: the caret's line and column — the
  ## execution line's start with no caret — traced by nimsuggest or `nim e`
  ## (`host/native_nim_tracer`), polled while the window keeps running.
  let path = if gLeaves.editor.isNil: "" else: gLeaves.editor.path
  if path.len == 0:
    note(nimTraceLabelOf(action) & ": there is no file in the editor")
    return
  let line = if gLeaves.caret.line > 0: gLeaves.caret.line
             else: max(1, gSession.getCurrentLine())
  let column = if gLeaves.caret.line > 0: max(1, gLeaves.caret.column) else: 1
  let lines = if gSource.fileLines.hasKey(path): gSource.fileLines[path]
              elif fileExists(path): readFile(path).splitLines()
              else: @[]
  if gNimTracer.isNil: gNimTracer = newNativeNimTracer()
  discard gNimTracer.startNimTrace(
    NimTraceRequest(action: action, path: absolutePath(path), line: line,
                    column: column), lines)
  note("nim trace: " & gNimTracer.vm.message)
  if not gCmd.headless and gNimTracer.vm.running and gNimTraceTimer == 0:
    gNimTraceTimer = setTimer(100, proc() =
      if pollNimTrace() or gNimTracer.isNil or not gNimTracer.vm.running:
        if gNimTraceTimer != 0:
          clearTimer(gNimTraceTimer)
          gNimTraceTimer = 0, repeat = true)

proc toggleWordWrap() =
  ## `editor.toggle-word-wrap` (`Alt+Z` under CUA, View > Word Wrap): the
  ## shown file's soft wrap flipped, remembered when the configuration says
  ## so, the editor's rows drawn again.
  let path = if gLeaves.isNil or gLeaves.editor.isNil: "" else: gLeaves.editor.path
  if path.len == 0:
    note("word wrap: there is no file in the editor")
    return
  let mode = gWordWrap.toggle(wrapKey(path))
  let saved = saveWordWrapState(gWordWrap)
  note("word wrap " & $mode & " " & wrapKey(path) &
       (if saved.len > 0: " (" & saved & ")" else: ""))
  gLeaves.updateEditor(currentSurface())

proc onAction(action: string)
  ## A menu item chosen (defined with the menu below).

proc runOperation(operation, argument: string) =
  if operation == ToggleWordWrapOperation:
    toggleWordWrap()
    return
  if operation in LayoutGestureOperations:
    performGesture(operation, edgeFallback = argument == "edge")
    return
  let (arrangeOp, ev) = operationEvent(operation)
  if arrangeOp:
    arrangeEvent(ev)
    return
  if operation == ToggleRenderWhitespaceOperation:
    onAction($emaToggleRenderWhitespace)
    return
  let control = controlForOperation(operation)
  if control.len > 0:
    if lowLevelStep(operation): return
    runControl(control, operation)
    return
  let trace = nimTraceActionOfOperation(operation)
  if trace.found:
    runNimTrace(trace.action)
    return
  case operation
  of "view.generated-c-source":
    viewGeneratedC()
    return
  of "view.disassembly":
    viewDisassembly()
    return
  of "view.low-level-code":
    viewLowLevelCode()
    return
  of "session-tabs.next", "session-tabs.previous":
    let at = gSessions.find(gCurrent)
    if at >= 0 and gSessions.len > 1:
      let step = if operation.endsWith("next"): 1 else: -1
      showSession(gSessions[(at + step + gSessions.len) mod gSessions.len])
    return
  else: discard
  if operation == "layout.focus-pane":
    # The keymap's pane names (`call-trace`, `variables`, `event-log`, …)
    # or the pane's own.
    for k in PaneKind:
      if $k == argument or argument == "variables" and k == paneState or
         argument == "call-trace" and k == paneCalltrace or
         argument == "event-log" and k == paneEventLog or
         argument == "editor" and k == paneEditor:
        focusPane(k)
        return

proc onWindowKey(ev: ZguiEvent): uint32 =
  ## A key no view consumed, at the window: an open menu first, then the
  ## keymap router.
  if existsEnv("CODETRACER_ZGUI_TRACE_KEYS"):
    stderr.writeLine("codetracer-zgui: key '" & ev.key & "' mods " &
                     $ev.modifiers & " -> '" &
                     canonicalKeyOfZgui(ev.key, ev.modifiers) & "'")
  # The About dialog is modal: every key is its while it is open.
  if gAbout.isOpen and gAbout.aboutKey(ev.key):
    return 3
  if not gTopBar.isNil and gTopBar.menuKey(ev.key):
    return 3
  let name = canonicalKeyOfZgui(ev.key, ev.modifiers)
  if name.len == 0: return 0
  # The scope the keys are read in: the window, the pane with the keyboard,
  # and in the editor the editor itself, whose table holds the editor's
  # chords (`Ctrl+K T M`, …).
  var path = if gFocusPane == $paneEditor:
               @[element(ekWindow, "window"), pane($paneEditor),
                 element(ekEditor, "editor", $paneEditor)]
             else: @[element(ekWindow, "window"), pane(gFocusPane)]
  # A feature layered over the editor (the in-document find) adds its layer,
  # its scope and its navigation mode here (`zgui_editor_keys`).
  var navMode = nmNormal
  var facts = windowFacts()
  let frame = editorFrame()
  if not frame.isNil and gFocusPane == $paneEditor:
    # The editor's own facts, from its document (`editorFactsOf`), as the
    # desktop's and GPUI's editors give the router theirs.
    facts.editor = editorFactsOf(frame.model.doc.state, false)
  hookBeforeRoute(gRouter, path, navMode, facts)
  let nowMs = int64(epochTime() * 1000)
  let res = gRouter.route(facts, path, navMode, name, nowMs)
  if existsEnv("CODETRACER_ZGUI_TRACE_KEYS"):
    stderr.writeLine("codetracer-zgui:   -> " & $res.kind & " '" &
                     res.operation & "'")
  if res.kind == erPending: return 3
  # Layout-Gestures §5.3: a key the arrange mode's layers do not bind ends
  # the mode, and is the resolution it already is.
  if gArrange.isOpen and not isArrangeLayer(res.layer):
    arrangeEvent(aeUnboundKey)
  if hookResolved(res, nowMs): return 3
  if not frame.isNil and gFocusPane == $paneEditor and
     (res.kind == erCharacter or (res.kind == erOperation and '.' notin res.operation)):
    # The editing vocabulary (a name with no product namespace) and typed
    # characters go to the editor's document, as on the desktop and in GPUI;
    # the replay's document is read-only, so an edit is refused there.
    discard frame.model.doc.applyResolved(res, nowMs)
    gLeaves.caret = zgui_leaves.EditorCaret(line: frame.model.doc.caretLine(),
                                column: frame.model.doc.caretColumn() + 1)
    gLeaves.updateEditor(currentSurface())
    return 3
  if res.kind != erOperation: return 0
  runOperation(res.operation, res.argument)
  3

proc onAction(action: string) =
  ## A menu item or a top-bar control.
  if action.startsWith("control:"):
    runControl(action["control:".len .. ^1])
    return
  let control = controlForMenuAction(action)
  if control.len > 0:
    runControl(control, action)
    return
  if isEditorMenuAction(action):
    # An editor setting's item (`editor_menu`): the setting changed, the menu
    # re-ticked, the key persisted, the editor drawn again.
    let (_, which) = parseEditorMenuAction(action)
    let o = gEditorPrefs.applyEditorMenuAction(which)
    for a in EditorMenuAction:
      gMenu.setChecked($a, gEditorPrefs.isChecked(a))
    if o.ok:
      # A failed save is reported, as the terminal and GPUI report it; the
      # setting still holds for this session.
      let failure = saveEditorSetting(gEditorConfigFile, o.key, o.value)
      if failure.len > 0:
        stderr.writeLine("codetracer-zgui: editor." & o.key & ": " & failure)
    gLeaves.updateEditor(currentSurface())
    return
  case action
  of ToggleWordWrapAction: toggleWordWrap()
  of "aViewGeneratedCSource": viewGeneratedC()
  of "aViewDisassembly": viewDisassembly()
  of "aLowLevel1": viewLowLevelCode()
  of AboutAction:
    # Help > About CodeTracer (About-Dialog.md): the shared model, drawn by
    # `zgui_about` over the window.
    if not gAbout.isNil: gAbout.openAbout(gTopBar.el, aboutModel(afZgui, loadNotices()))
  else: discard

# ---------------------------------------------------------------------------
# Building the window
# ---------------------------------------------------------------------------

const TopBarControls = [
  ("reverse-continue", "⏮"), ("reverse-next", "↶"), ("reverse-step-in", "↓◂"),
  ("reverse-step-out", "↑◂"), ("next", "↷"), ("step-in", "↓"),
  ("step-out", "↑"), ("continue", "⏭")]

proc windowTitle(): string =
  extractFilename(gSession.tracePath.strip(chars = {'/'})) & " — CodeTracer"

proc writeFacts(path: string)
  ## What the window shows, read back out of zgui's document; below.

proc buildRootOf(cmd: Command): string
  ## The built tree the editor pane's sheets come from; below.

proc installEditorSheets(buildRoot: string)
  ## The editor pane's sheets; below.

proc titleNudge(moved: bool): proc() =
  ## A frame asked for by the title's ink (`buildWindow` says why); made
  ## outside the loop that installs it, so each timer keeps its own colour.
  result = proc() =
    if not gTopBar.isNil:
      gRenderer.setStyle(gTopBar.titleEl, "color",
                         if moved: "#9e9d9d" else: "#9d9d9d")

proc buildWindow(root: ZguiNode) =
  let r = gRenderer
  var controls: seq[TopBarControl]
  let vm = gSession.session.debugControlsVM
  for (id, label) in TopBarControls:
    controls.add TopBarControl(id: id, label: label,
      enabled: not vm.isNil and vm.transportAvailable(id))
  gTopBar = renderTopBar(r, gMenu, windowTitle(), controls, onAction)
  gAbout = ZguiAbout(renderer: r)
  gLeaves = renderLeaves(r, gShell.leavesFor(gWindow, shown = true),
                         gShell.projectionFor(gWindow, shown = true), gTopBar.el)
  gLeaves.onViewKey = proc(paneId: string; binding: ZguiBinding) =
    gOps.add Operation(name: "view-key:" & paneId,
                       framesBefore: int(zg_frame_count()),
                       updateNs: binding.lastKeyUpdateNs,
                       paneReplaced: binding.replaced,
                       paneWritten: binding.written)
  gLeaves.onRowPress = pressRow
  gLeaves.onTab = proc(paneId: string) =
    for k in PaneKind:
      if $k == paneId: focusPane(k)
  gLeaves.onEditorPress = proc(line, column: int) =
    # A press on the code: the caret goes there, the editor takes the
    # keyboard, and the Low Level Code listing marks the line's rows.
    gOps.add Operation(name: "caret:" & $line & ":" & $column,
                       framesBefore: int(zg_frame_count()))
    gLeaves.setCaret(line, column)
    setFocusPane($paneEditor)
    let vm = gSession.session.lowLevelCodeVM
    if not vm.isNil and not gLeaves.editor.isNil:
      vm.setSourceCursor(gLeaves.editor.path, line)
      gLeaves.refreshLowLevel()
    gLeaves.root.focus()
  gLeaves.onLowLevelPress = proc() =
    # A press in the listing gives it the keyboard and moves nothing.
    gOps.add Operation(name: "focus:" & $paneLowLevelCode,
                       framesBefore: int(zg_frame_count()))
    setFocusPane($paneLowLevelCode)
    gLeaves.root.focus()
  # The whole text of the shown file, as the source service fetched it: the
  # editor shows the whole document, as the desktop's editor does
  # (Viewport-Driven-Loading VDL-AREQ2); the other panes keep their windows.
  gLeaves.fileText = proc(path: string): tuple[ok: bool; text: string] =
    if gSource.isNil or not gSource.fileLines.hasKey(path): return (false, "")
    var text = gSource.fileLines[path].join("\n")
    if gSource.trailingNewline.getOrDefault(path, true): text.add "\n"
    (true, text)
  r.setAttribute(gLeaves.root, "tabindex", "0")
  addListener(gLeaves.root, "keydown", onWindowKey)
  # What the window lends the features layered over the editor. The editor's
  # frame is nil until the editor draws through `zgui_editor_frame`.
  gEditorHost = ZguiEditorHost(
    frame: proc(): ZguiEditorFrame =
      if gLeaves.editor.isNil or not gLeaves.editor.frameActive: nil
      else: gLeaves.editor.frame,
    hasFocus: proc(): bool = gFocusPane == $paneEditor,
    redraw: proc() = gLeaves.updateEditor(currentSurface()),
    tick: proc() =
      discard setTimer(16, proc() = hookFrame(int64(epochTime() * 1000))))
  # The in-document find, on the editor's key hooks (`zgui_find`).
  installZguiFind()
  gStrip = renderSessionStrip(r, sessionTabs())
  gStrip.onSelect = proc(id: int) =
    for s in gSessions:
      if int(s.id) == id: showSession(s)
  if not gLeaves.body.isNil:
    r.insertBefore(gLeaves.root, gStrip.el, gLeaves.body)
  r.appendChild(root, gLeaves.root)
  installEditorSheets(buildRootOf(gCmd))
  gLeaves.updateEditor(currentSurface())
  gLeaves.root.focus()
  if not gCmd.headless:
    # The window's clock exists once the window does.
    if gCmd.quitAfterMs > 0:
      setTimer(gCmd.quitAfterMs, proc() =
        if gCmd.factsOut.len > 0: writeFacts(gCmd.factsOut)
        quitApp())
    # A first layout pass decides how many rows the panes hold.
    setTimer(50, proc() =
      refreshWindow()
      gLeaves.root.focus())
    # The window's first frames can be presented before the window server
    # has mapped it, and zgui draws again only when something changed: a
    # window that settled before it was shown stayed black (measured on
    # Xvfb, about one start in two on the Nim scenario recordings). A few
    # frames are asked for while the window comes up — the title's ink moved
    # by one level and back, which no reader sees.
    for i, ms in [300, 1000, 2500, 5000]:
      setTimer(ms, titleNudge(i mod 2 == 0))

proc stylesheet(): string =
  ZguiVocabularyCss & ZguiLeavesCss & ZguiTopBarCss & ZguiLowLevelCss &
    ZguiSessionsCss & ZguiAboutCss

const
  MonacoSheet = "public/third_party/monaco-editor/min/vs/editor/editor.main.css"
    ## Monaco's sheet, which the desktop's page loads before its editor.
  EditorPaneSheet = "frontend/styles/editor_pane_dark_theme.css"
    ## The desktop's editor-pane rules alone (`editor_pane.styl`), built by
    ## the same styles pipeline as `codetracer.styl`'s, from the same sources.

proc buildRootOf(cmd: Command): string =
  if cmd.buildRoot.len > 0: cmd.buildRoot
  elif existsEnv("CODETRACER_BUILD_ROOT"): getEnv("CODETRACER_BUILD_ROOT")
  else: getAppDir() / ".." / ".." / "src" / "build-debug-repro"

const
  SheetReport* = "codetracer-zgui: the editor's stylesheet "
    ## The start of every report about the editor's sheets: one missing, or
    ## one naming an unresolved style variable. `test_zgui_real_recording`
    ## fails on it.
  StyleVariablePrefixes = ["editor-theme-", "colors-"]
    ## The design system's variables (`styles/generated`): a compiled sheet
    ## that names one by name was compiled without it in scope.

proc unresolvedStyleVariable(css: string): string =
  ## The first design-system variable a compiled sheet names in a value, or "".
  for line in css.splitLines:
    let colon = line.find(':')
    if colon < 0 or not line.strip.endsWith(";"): continue
    let value = line[colon + 1 .. ^1]
    for prefix in StyleVariablePrefixes:
      var at = value.find(prefix)
      while at >= 0:
        if at == 0 or value[at - 1] notin {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '#', '.'}:
          var e = at
          while e < value.len and value[e] in {'a'..'z', '0'..'9', '-'}: inc e
          return value[at ..< e]
        at = value.find(prefix, at + 1)
  ""

proc installEditorSheets(buildRoot: string) =
  ## The editor pane's sheets, in the order the desktop's page has them:
  ## Monaco's, the editor pane's component rules, then the shared editor's
  ## own (`ui/shared_editor` installs it when the editor is first made). A
  ## sheet's `url()`s resolve from where its tree really is, as the story
  ## host reads them, so the design system's fonts load.
  var readRoot = ""
  if dirExists(buildRoot / "frontend"):
    readRoot = expandFilename(buildRoot / "frontend").parentDir.parentDir.parentDir
  for (name, rel) in [("monaco", MonacoSheet), ("editor-pane", EditorPaneSheet)]:
    let path = buildRoot / rel
    if not fileExists(path):
      stderr.writeLine(SheetReport & rel & " is not in " & buildRoot &
                       " (build it with `just zgui-sheets`)")
      continue
    let css = readFile(path)
    let unresolved = unresolvedStyleVariable(css)
    if unresolved.len > 0:
      # Compiled from a source that did not resolve it (a build root older
      # than the source's fix): the declaration is dropped, as a browser drops
      # it, and what it draws is missing.
      stderr.writeLine(SheetReport & rel & " in " & buildRoot &
                       " names the unresolved style variable `" & unresolved &
                       "` (rebuild it with `just zgui-sheets`)")
    let dir = expandFilename(path).parentDir
    installStylesheet(name, css, dir = dir,
                      root = if readRoot.len > 0 and dir.startsWith(readRoot): readRoot else: "")
  installStylesheet("shared-editor", editorFrameStylesheet())

proc settleLayout() =
  ## Headless: let zgui lay the window out, then ask for the rows the panes
  ## turned out to hold.
  discard settle()
  refreshWindow()
  discard settle()

proc writeFrameReport(path: string; loadStart: string) =
  var frames = newJArray()
  for i in 0'u64 ..< zg_frame_count():
    let f = zg_frame(i)
    frames.add %*{"elapsedNs": f.elapsedNs, "paintNs": f.paintNs,
                  "restyled": f.restyled}
  var ops = newJArray()
  for op in gOps:
    ops.add %*{"name": op.name, "engineNs": op.engineNs,
               "updateNs": op.updateNs, "settleNs": op.settleNs,
               "framesBefore": op.framesBefore,
               "rowsWritten": op.rowsWritten,
               "paneElementsReplaced": op.paneReplaced,
               "paneElementsWritten": op.paneWritten,
               "nodesVisited": op.visited, "nodesRelaidOut": op.relaid,
               "restyled": op.restyled}
  var counters = newJObject()
  for i in 0'u64 ..< zg_counter_total():
    let name = $zg_counter_name(i)
    counters[name] = %zg_counter(name.cstring)
  let load = try: readFile("/proc/loadavg").splitWhitespace()[0 .. 2].join(" ")
             except CatchableError: ""
  let doc = %*{"record": "codetracer-zgui-frames", "headless": gCmd.headless,
               "operations": ops, "frames": frames, "counters": counters,
               "loadAverageStart": loadStart, "loadAverageEnd": load}
  writeFile(path, doc.pretty & "\n")

proc writeFacts(path: string) =
  ## What the window shows, read back out of zgui's document.
  var panes = newJObject()
  for id, host in gLeaves.panes:
    var facts = newJArray()
    if not host.binding.isNil:
      for f in host.binding.readZguiFacts():
        facts.add %*{"id": f.id, "field": f.field, "value": f.value}
    panes[id] = %*{"state": getAttribute(host.el, StateAttribute),
                   "text": textContent(host.body), "facts": facts}
  var rows = newJArray()
  let fr = editorFrame()
  if not fr.isNil:
    # The editor drawn through the shared frame: each drawn line's facts,
    # from the surface's row for that line, and the text the frame drew.
    for line1 in fr.drawnLines:
      var row = EditorRow(line: line1)
      for r0 in gLeaves.editor.rows:
        if r0.line == line1: row = r0
      var text = ""
      for el in fr.lineElementsOf(line1): text.add textContent(el)
      rows.add %*{"line": $line1, "pointer": $row.pointer, "flow": $row.flow,
                  "values": structuredValues(row.values), "text": text}
  var doc = %*{"panes": panes, "editorRows": rows}
  var sessions = newJArray()
  for t in sessionTabs():
    sessions.add %*{"title": t.title, "active": t.active}
  doc["sessions"] = sessions
  if not gStrip.isNil:
    var drawn = newJArray()
    for el in gStrip.tabEls:
      drawn.add %*{"title": textContent(el),
                   "active": getAttribute(el, "data-ct-active")}
    doc["sessionTabsDrawn"] = drawn
  doc["focusPane"] = %gFocusPane
  doc["find"] = findFacts()
  var marked = newJArray()
  for id, tab in gLeaves.frontTabs:
    if "ct-tab-focused" in getAttribute(tab, "class"): marked.add %id
  doc["focusMarkedTabs"] = marked
  doc["caret"] = %*{"line": gLeaves.caret.line, "column": gLeaves.caret.column}
  var caretRows = newJArray()
  if not fr.isNil:
    # The frame draws one caret, at the document's caret.
    if gLeaves.caret.line > 0 and gLeaves.caret.line in fr.drawnLines:
      caretRows.add %*{"line": $gLeaves.caret.line, "column": $gLeaves.caret.column}
  doc["caretsDrawn"] = caretRows
  if not gLeaves.lowLevel.isNil:
    let ll = gLeaves.lowLevel
    var notes = newJArray()
    var c = gRenderer.firstChild(ll.header)
    while not c.isNil:
      notes.add %textContent(c)
      c = gRenderer.nextSibling(c)
    var llRows = newJArray()
    for el in ll.rowEls:
      llRows.add %*{"kind": getAttribute(el, LowLevelRowKindAttribute),
                    "index": getAttribute(el, LowLevelRowIndexAttribute),
                    "active": getAttribute(el, LowLevelActiveAttribute) == "true",
                    "executing": getAttribute(el, LowLevelExecutingAttribute) == "true",
                    "text": textContent(el)}
    let vm = gLeaves.lowLevelVM
    doc["lowLevel"] = %*{"notes": notes,
      "focused": getAttribute(ll.el, "data-ct-focused") == "true",
      "rows": llRows, "executingIndex": ll.executingIndex,
      "instructions": (if vm.isNil: 0 else: vm.instructions.val.len),
      "generated": (not vm.isNil and vm.generatedAtStop.val.len > 0)}
  if not gNimTracer.isNil:
    doc["nimTrace"] = %*{"phase": $gNimTracer.vm.phase,
                         "message": gNimTracer.vm.message}
  doc["stop"] = %*{"path": gSession.getCurrentFile(),
                   "line": gSession.getCurrentLine()}
  if not gLeaves.editorTab.isNil:
    doc["editorTab"] = %textContent(gLeaves.editorTab)
  if gAbout.isOpen:
    # The About dialog as drawn: its title, its fields and the license lines
    # in view, read back out of zgui's document.
    var fields = newJObject()
    var shown: seq[string]
    for el in gAbout.lineEls: shown.add textContent(el)
    var c = gRenderer.firstChild(gAbout.el)
    while not c.isNil:
      let label = getAttribute(c, "data-about-field")
      if label.len > 0:
        let labelEl = gRenderer.firstChild(c)
        let value = if labelEl.isNil: noNode else: gRenderer.nextSibling(labelEl)
        fields[label] = %(if value.isNil: "" else: textContent(value))
      c = gRenderer.nextSibling(c)
    let layer = gRenderer.parentNode(gAbout.el)
    doc["about"] = %*{"title": getAttribute(gAbout.el, "aria-label"),
                      "fields": fields, "licenseLines": gAbout.lines.len,
                      "top": gAbout.top, "shown": shown,
                      "inModalLayer": not layer.isNil and
                        layer == overlayRoot(gTopBar.el, olModal)}
  if not gTopBar.popup.isNil:
    doc["openMenu"] = %getAttribute(gTopBar.popup, "data-ct-menu")
    doc["openMenuText"] = %textContent(gTopBar.popup)
    let layer = gRenderer.parentNode(gTopBar.popup)
    doc["openMenuInOverlay"] = %(not layer.isNil and
      layer == overlayRoot(gTopBar.el, olPopover))
  # With a capture, the pixel 3px into the execution row's code column, read
  # off the frame the real renderer drew: the band a reader sees.
  if gCmd.captureDir.len > 0 and not fr.isNil and fr.executionLine > 0:
    let c = testing.capture()
    let els = fr.lineElementsOf(fr.executionLine)
    if els.len > 0 and c.width > 0:
      let box = els[0].borderBox()
      if box.ok:
        let p = c.pixel(int(box.x) + 3, int(box.y + box.h / 2))
        doc["executionRowPixel"] = %("#" & toHex(p.r, 2) & toHex(p.g, 2) &
                                      toHex(p.b, 2)).toLowerAscii
        doc["executionRowLine"] = %($fr.executionLine)
  writeFile(path, pretty(doc) & "\n")

proc pressKey(key: string) =
  ## Headless: one key, delivered by zgui to the focused element, then the
  ## frames it asked for run to idle. A key that ran an operation (a step) is
  ## timed as that operation; a key a view kept (a table's cursor) as itself.
  let before = gOps.len
  var op = Operation(name: "key:" & key, framesBefore: int(zg_frame_count()))
  gLeaves.resetCounters()
  let c0 = (zg_counter("nodes_visited"), zg_counter("nodes_relaid_out"),
            zg_counter("restyled"))
  gInKey = true
  let t0 = nowNs()
  try:
    var mods = 0'u32
    var name = key
    # `Alt+e`, `Ctrl+Shift+F5`: the modifiers before the key, by name.
    while true:
      let plus = name.find('+')
      if plus <= 0 or plus == name.high: break
      case name[0 ..< plus].toLowerAscii
      of "shift": mods = mods or ModShift
      of "ctrl", "control": mods = mods or ModCtrl
      of "alt": mods = mods or ModAlt
      of "meta", "cmd", "super": mods = mods or ModMeta
      else: break
      name = name[plus + 1 .. ^1]
    zgCheck(zg_headless_key(name.cstring, "".cstring, mods), "key " & key)
    # The platform queues the key and zgui dispatches it in the next frame,
    # so the listener — and a step it runs — runs inside this settle.
    discard settle()
  finally:
    gInKey = false
  # A Nim trace the key started runs to its end, and its session opens,
  # before the next input, as a reader waits for the new tab.
  waitNimTrace()
  settleOwedLayout()
  let t1 = nowNs()
  discard settle()
  let t2 = nowNs()
  if gOps.len > before:
    op = gOps[^1]
    gOps.setLen(before)
    op.name = "key:" & key & " -> " & op.name
    op.settleNs = (t1 - t0) - op.engineNs - op.updateNs
  else:
    # The view's own handler ran inside the frame that delivered the key.
    op.settleNs = t1 - t0
    op.rowsWritten = gLeaves.rowsWritten
    (op.paneReplaced, op.paneWritten) = gLeaves.paneWork()
  op.settleNs += t2 - t1
  op.visited = zg_counter("nodes_visited") - c0[0]
  op.relaid = zg_counter("nodes_relaid_out") - c0[1]
  op.restyled = zg_counter("restyled") - c0[2]
  gOps.add op

proc findTagged(node: ZguiNode; attr, value: string): ZguiNode =
  if getAttribute(node, attr) == value: return node
  var c = gRenderer.firstChild(node)
  while not c.isNil:
    let found = findTagged(c, attr, value)
    if not found.isNil: return found
    c = gRenderer.nextSibling(c)
  noNode

proc clickOn(spec: string) =
  ## Headless: a pointer press and release at the centre of a top-bar part,
  ## or of a pane's row (`row:<pane>:<option id or row index>`).
  var target = noNode
  var at = (x: -1.0'f32, y: -1.0'f32)
  if spec.startsWith("line:"):
    # The line's code, at its first character.
    let fr = editorFrame()
    var line1 = 0
    try: line1 = parseInt(spec[5 .. ^1])
    except ValueError: discard
    if not fr.isNil:
      let els = fr.lineElementsOf(line1)
      if els.len > 0:
        let box = els[0].borderBox()
        if box.ok:
          at = (x: box.x + 2, y: box.y + box.h / 2)
          target = els[0]
  elif spec == "lowlevel:header":
    if not gLeaves.lowLevel.isNil: target = gLeaves.lowLevel.header
  elif spec.startsWith("session:"):
    var i = -1
    try: i = parseInt(spec[8 .. ^1])
    except ValueError: discard
    if not gStrip.isNil and i >= 0 and i < gStrip.tabEls.len:
      target = gStrip.tabEls[i]
  elif spec.startsWith("row:"):
    let parts = spec.split(':', 2)
    let host = if parts.len == 3: gLeaves.panes.getOrDefault(parts[1]) else: nil
    if not host.isNil:
      target = findTagged(host.body, "data-option-id", parts[2])
      if target.isNil: target = findTagged(host.body, "data-row-index", parts[2])
  else:
    let (attr, value) =
      if spec.startsWith("menu:"): ("data-ct-menu-button", spec[5 .. ^1])
      elif spec.startsWith("action:"): ("data-ct-action", spec[7 .. ^1])
      elif spec.startsWith("control:"): ("data-ct-control", spec[8 .. ^1])
      else: raise newException(ValueError, "--clicks: '" & spec & "' is not " &
                               "menu:<name>, action:<action>, control:<id> " &
                               "or row:<pane>:<row>")
    target = findTagged(gTopBar.el, attr, value)
    if target.isNil and not gTopBar.popup.isNil:
      target = findTagged(gTopBar.popup, attr, value)
    if target.isNil and gAbout.isOpen:
      target = findTagged(gAbout.el, attr, value)
  if target.isNil:
    raise newException(ValueError, "--clicks: nothing to click for '" & spec & "'")
  let before = gOps.len
  var op = Operation(name: "click:" & spec, framesBefore: int(zg_frame_count()))
  let (x, y) = if at.x >= 0: at else: target.center()
  gInKey = true
  let t0 = nowNs()
  try:
    zgCheck(zg_headless_pointer(3, x, y), "click " & spec)
    discard settle()
  finally:
    gInKey = false
  settleOwedLayout()
  let t1 = nowNs()
  discard settle()
  let t2 = nowNs()
  if gOps.len > before:
    op = gOps[^1]
    gOps.setLen(before)
    op.name = "click:" & spec & " -> " & op.name
    op.settleNs = (t1 - t0) - op.engineNs - op.updateNs
  else:
    op.settleNs = t1 - t0
  op.settleNs += t2 - t1
  gOps.add op

proc run(cmd: Command): int =
  gCmd = cmd
  ensureDispatchers()
  gSession = openGpuiTrace(cmd.traceFolder)
  defer:
    for s in gSessions:
      if s.session != gSession: s.session.backend.close()
    gSession.backend.close()
  if not gSession.session.editorVM.isNil:
    gSession.session.editorVM.showFlowOverlay.val = FlowOverlayShownByDefault

  gShell = newGpuiShell(DockViewport(width: cmd.width, height: cmd.height))
  let layout = initLayout(sharedDefaultLayout().tree,
                          sharedDefaultLayout().docked)
  let slot = gShell.app.openSession(gSession.backend.toBackendService(),
    title = extractFilename(gSession.tracePath.strip(chars = {'/'})),
    layout = layout, adopt = gSession.sdk)
  let opened = gShell.openWindowForSession(gWindow, slot.id)
  if opened.kind == wsRefused:
    stderr.writeLine("codetracer-zgui: could not open a window: " &
                     $opened.problem.kind)
    return 1
  discard slot.activatePane(paneCalltrace)

  gSource = newGpuiSourceService(gSession, cmd.traceFolder, 40)
  gSource.visibleRows = 40
  gCurrent = ZguiSession(id: slot.id, session: gSession, source: gSource,
                         title: extractFilename(gSession.tracePath.strip(chars = {'/'})))
  gSessions = @[gCurrent]
  gSource.serveWindow()
  discard gSession.loadRecordingPanes(raiseOnStall = true)
  discard gSession.loadStopPanes()
  discard gSession.pageCalltrace(30, 0, 600, 16)
  gSession.selectCurrentCall()

  gMenu = newMenuVM(nativeFrontEndMenu("CodeTracer"))
  loadWordWrap()
  # The editor settings' menu ticks, from the configuration's `editor:` block.
  for a in EditorMenuAction:
    gMenu.setChecked($a, gEditorPrefs.isChecked(a))
  # The base every native host starts under: the flag, else the remembered
  # preference, else CUA (`keymap_preference.sessionKeymap`).
  let preference = sessionKeymap(cmd.keymap)
  gRouter = initKeymapRouter(preference.model, ZguiDelivery,
                             case preference.reason
                             of "flag": ksFlag
                             of "stored": ksStored
                             else: ksDefault)
  # A press a native view reports is the window's router's (§5.3).
  nativePressRoute = routeNativePress
  nativePressFallback = proc(operation: string) = runOperation(operation, "")
  let loadStart = try: readFile("/proc/loadavg").splitWhitespace()[0 .. 2].join(" ")
                  except CatchableError: ""

  if cmd.headless:
    if cmd.captureDir.len > 0: createDir(cmd.captureDir)
    openHeadless(float32(cmd.width), float32(cmd.height), stylesheet(),
                 (if cmd.captureDir.len > 0: zrOffscreen else: zrNowhere),
                 buildWindow)
    try:
      zg_frames_reset()
      let t = nowNs()
      settleLayout()
      # The window takes the keyboard once it is in the document.
      gLeaves.root.focus()
      discard settle()
      gOps.add Operation(name: "open", settleNs: nowNs() - t)
      capture("open")
      for op in cmd.replayOps:
        let id = case op.kind
                 of "next": "next"
                 of "stepIn": "step-in"
                 of "stepOut": "step-out"
                 of "continueForward": "continue"
                 else: ""
        if id.len == 0: continue
        for _ in 0 ..< op.times:
          runControl(id, op.kind)
          capture(op.kind)
      for k in cmd.keys:
        pressKey(k)
        capture("key")
      for c in cmd.clicks:
        clickOn(c)
        capture("click")
      for st in cmd.steps:
        if st.startsWith("key:"):
          pressKey(st[4 .. ^1])
          capture("key")
        elif st.startsWith("click:"):
          clickOn(st[6 .. ^1])
          capture("click")
        else:
          usage("--steps: '" & st & "' is not key:<key> or click:<target>")
      if cmd.factsOut.len > 0: writeFacts(cmd.factsOut)
      if cmd.frameReport.len > 0: writeFrameReport(cmd.frameReport, loadStart)
    finally:
      closeHeadless()
    return 0

  liftOpenBound(gSession)
  zg_frames_reset()
  runWindow(windowTitle(), float32(cmd.width), float32(cmd.height),
            stylesheet(), buildWindow)
  if cmd.frameReport.len > 0: writeFrameReport(cmd.frameReport, loadStart)
  0

proc main() =
  let cmd = parseCommand(commandLineParams())
  try:
    quit(run(cmd))
  except DapLaunchRefusedError as e:
    stderr.writeLine("codetracer-zgui: " & e.msg)
    quit(GpuiExitUnreadableRecording)
  except DapStalledError as e:
    stderr.writeLine("codetracer-zgui: " & cmd.traceFolder &
                     ": the replay engine stopped answering (" & e.msg & ")")
    quit(GpuiExitEngineStalled)
  except CatchableError as e:
    stderr.writeLine("codetracer-zgui: " & e.msg.splitLines()[0])
    quit(1)

when isMainModule:
  main()
