## Mounting a declared story through any IsoNim renderer.
##
## A story is a ViewModel state built on the stand-in backend
## (`story_fixtures`) under a production view. StoryBook mounts it through
## `WebRenderer` (`storybook_components.mountCodeTracerStory`); the native
## story hosts mount the same story, through the same procs here, with their
## own renderer, so every renderer draws the same state with the same view
## code. Only the renderer differs.

import std/strutils

import isonim/rxcore
import isonim/viewmodel
import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]

import ../viewmodel/store/[replay_data_store, types]
import ../viewmodel/viewmodels/[agent_activity_vm, build_vm, calltrace_vm,
  command_palette_vm, debug_controls_vm, editor_vm, errors_vm, event_log_vm,
  filesystem_vm, low_level_code_vm, repl_vm, scratchpad_vm, search_results_vm, state_vm,
  terminal_output_vm, trace_log_vm]
import ../viewmodel/views/[isonim_agent_activity_view, isonim_build_view,
  isonim_calltrace_view, isonim_command_palette_view, isonim_editor_view,
  isonim_errors_view,
  isonim_event_log_view, isonim_filesystem_view, isonim_low_level_code_view,
  isonim_repl_view, isonim_scratchpad_view, isonim_search_results_view,
  isonim_state_view, isonim_terminal_output_view, isonim_trace_log_view,
  isonim_menu_shell_view, isonim_debug_controls_view, isonim_debug_shell_view,
  isonim_session_tabs_view, debug_control_marks]
import ../lib/monaco_appearance
import ../view_vocabulary/editor_frame_model
from ../view_vocabulary/editor_replay_classes import executionLineClass
from ../viewmodel/editor/document_version import DocumentVersion
from ../viewmodel/viewmodels/diff_document import editorLanguageForPath
import ./story_fixtures

# A view instantiated through these procs is instantiated where they are
# called, and the `ui` macro's expansion names `createRenderEffect` and the
# control-flow components there, as the views themselves note: exported, as
# the views export them, so a host needs no IsoNim import of its own.
export signals, computation, components, ui

type StoryDispose* = proc()

proc withStore(body: proc(store: ReplayDataStore): StoryDispose): StoryDispose =
  ## Runs `body` in a reactive root over a fresh story store, as
  ## `storybook_components.mountWithStore` does.
  var rootDisposer: proc()
  var store: ReplayDataStore
  var vmDisposer: StoryDispose
  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    store = makeStore()
    vmDisposer = body(store)
  result = proc() =
    if vmDisposer != nil: vmDisposer()
    if store != nil: store.dispose()
    if rootDisposer != nil: rootDisposer()

const nativePanelSurfaces* = ["event-log", "calltrace", "state", "filesystem",
  "scratchpad", "agent-activity", "build",
  "errors", "trace-log", "repl", "search-results", "terminal-output",
  "low-level-code", "command-palette", "editor"]
  ## The panel surfaces `mountPanelStory` mounts, each as
  ## `storybook_components.mountCodeTracerStory` mounts it for the DOM.

template panelStory(r, container, createVm, applyFixture, renderCall: untyped): StoryDispose =
  ## A story store, the pane's ViewModel on it with the fixture applied
  ## (`applyFixture`, which names it `vm`), and its view appended.
  withStore(proc(store: ReplayDataStore): StoryDispose =
    let vm {.inject.} = createVm(store)
    applyFixture
    r.appendChild(container, renderCall)
    result = proc() = vm.dispose())

const MonacoStorySheet* = "/public/third_party/monaco-editor/min/vs/editor/editor.main.css"
  ## Monaco's stylesheet, as the page serves it. StoryBook's editor story
  ## loads it into the page before it makes the editor
  ## (`storybook_components.whenStoryMonacoLoaded`), as the app has it: its
  ## rules lay out the editor's margin (the current line's box, the line
  ## numbers) and draw the folding chevrons with the codicon font it embeds.

proc storyMountsEditor*(kind, surface: string): bool =
  ## Whether the story draws the editor: its own panel story, or the default
  ## debugging layout, whose editor tab holds it.
  (kind == "panel" and surface == "editor") or
    (kind == "layout" and surface == "default-debug")

proc editorStorySheets*(kind, surface: string): seq[string] =
  ## The stylesheets the DOM arm's page gains when the story makes the
  ## editor, as the page serves them, in the order it gains them (after the
  ## app's own); none for a story without the editor. A native host
  ## installs them after its story sheet and before `editorFrameStylesheet`.
  if storyMountsEditor(kind, surface): @[MonacoStorySheet] else: @[]

var panelStoryRelayout*: proc() = nil
  ## Set by a story whose drawing depends on its laid-out size (the editor:
  ## the browser's shared editor draws for its host's size and its font's
  ## measured width). A host lays the document out, calls it, and lays the
  ## document out again; nil when the mounted stories need no second pass.

const
  EditorStoryColumn* = 9
    ## The stopped column of the editor story (`storybook_components
    ## .mountEditor`).
  EditorStoryFallbackCharWidth = 0.6
    ## The shared editor's cell width, in ems, until it has measured its font.

proc editorStoryFrame*(width, height: int; charWidth: float;
                       dark: bool): EditorFrame =
  ## The frame the desktop's shared editor draws for the editor story
  ## (`storybook_components.mountEditor`): the stopped file at the stopped
  ## line, read-only, with the replay tab's options (`ui/editor
  ## .initMonacoForEditor`), the app's gutter with the execution arrow on the
  ## stopped line, the stopped line's whole-line `on on-<line>` decoration
  ## and the caret on it, revealed in the centre.
  let text = storyProgramSource(StoryStopPath)
  let ix = buildLineIndex(text, DocumentVersion(0))
  var decos = initDecorationTable(DocumentVersion(0))
  let lineStart = ix.lineStart(StoryStopLine - 1)
  discard decos.deltaDecorations([], [DecoRequest(fromOffset: lineStart,
    toOffset: lineStart, options: DecoOptions(isWholeLine: true,
      className: executionLineClass(StoryStopLine)))])
  let lineHeight = defaultLineHeight(DefaultEditorFontSize, mac = defined(macosx))
  # Monaco's `revealLineInCenter` without `scrollBeyondLastLine`.
  let content = ix.lineCount * lineHeight
  let top = (StoryStopLine - 1) * lineHeight
  let scrollTop = if height <= 0: 0
                  else: clamp(top - (height - lineHeight) div 2, 0,
                              max(0, content - height))
  editorFrameOfText(text, decos, TextFrameInputs(
    path: StoryStopPath, languageId: editorLanguageForPath(StoryStopPath, "rust"),
    lineHeight: lineHeight, charWidth: charWidth, width: width, height: height,
    scrollTop: scrollTop,
    lineNumbersMinChars: max(4, len($(text.split('\n').len)) + 2),
    caretOffsets: @[offsetOfPosition(ix, text, StoryStopLine, EditorStoryColumn)],
    highlightCurrentLine: true, darkTheme: dark,
    numberLabel: proc(line1: int): tuple[label: string; markup: bool] =
      # The app's gutter for a replay tab (`editorLineNumber`): no
      # tracepoints or breakpoints in this story, the arrow on the line the
      # replay is stopped on.
      (editorGutterLineMarkup($line1, executionLine = line1 == StoryStopLine), true)))

proc mountEditorStory[R, N](r: R; container: N; store: ReplayDataStore;
                            measure: proc(node: N): tuple[w, h: float];
                            dark: bool): StoryDispose =
  ## The editor story: the IsoNim editor container with the shared editor's
  ## DOM in it (`editor_frame_view`), as the desktop's shared editor builds
  ## it in the same container.
  mixin setTextContent, appendChild
  let vm = createEditorVM(store)
  vm.setCursor(StoryStopLine, EditorStoryColumn)
  let host = renderEditorPanel[R, N](r, vm, 0, StoryStopPath, false, 0)
  r.appendChild(container, host)
  let fontSize = DefaultEditorFontSize
  let layers = buildEditorSkeleton[R, N](r, EditorSkeletonSpec(
    languageId: editorLanguageForPath(StoryStopPath, "rust"), path: StoryStopPath,
    darkTheme: dark, fontSize: fontSize,
    lineHeight: defaultLineHeight(fontSize, mac = defined(macosx)),
    fontFamily: massagedFontFamily(CodeFontFamily)))
  r.appendChild(host, layers.root)
  discard renderEditorFrame[R, N](r, layers, editorStoryFrame(0, 0,
    EditorStoryFallbackCharWidth * float(fontSize), dark))
  if not measure.isNil:
    # The shared editor measures its font in its own element (100 cells of
    # `x`) and draws for its host's size; a host that can lay the document
    # out draws the story the same way.
    r.setTextContent(layers.measureSpan, repeat('x', 100))
    panelStoryRelayout = proc() =
      let font = measure(layers.measureSpan)
      r.setTextContent(layers.measureSpan, "")
      let box = measure(host)
      let cw = if font.w > 0: font.w / 100.0
               else: EditorStoryFallbackCharWidth * float(fontSize)
      let frame = editorStoryFrame(int(box.w), int(box.h), cw, dark)
      discard renderEditorFrame[R, N](r, layers, frame)
      # The second write, with the text's x from the cell width rather than
      # the browser's measurement: the caret (hidden while the editor is
      # unfocused) and the scrollbar.
      let g = frame.geometry
      renderEditorCarets[R, N](r, layers, [EditorCaret(line1: StoryStopLine,
        x: float(EditorStoryColumn - 1) * cw,
        top: (StoryStopLine - 1) * g.lineHeight, primary: true)], g.lineHeight)
      renderEditorScroll[R, N](r, layers, g.contentHeight, int(box.h), g.scrollTop)
  result = proc() =
    panelStoryRelayout = nil
    vm.dispose()

proc mountPanelStory*[R, N](r: R; container: N; surface, fixture: string;
                            measure: proc(node: N): tuple[w, h: float] = nil;
                            dark = true): StoryDispose =
  ## Mounts the panel story `surface` / `fixture` into `container`, with the
  ## fixture applied as the StoryBook mount applies it. `measure` answers a
  ## laid-out node's border box, for a story that draws for its size (see
  ## `panelStoryRelayout`); `dark`: the story's theme.
  case surface
  of "event-log":
    panelStory(r, container, createEventLogVM):
      # Set directly: no event log request marks the log loading while it
      # waits, so a request held unanswered would not show the mark.
      if fixture == "loading": vm.loadingState.val = lsLoading
      else: vm.applyEventLog()
    do: renderEventLogPanel[R, N](r, vm)
  of "calltrace":
    panelStory(r, container, createCalltraceVM):
      if fixture != "empty": vm.applyCalltrace()
    do: renderCalltracePanel[R, N](r, vm)
  of "state":
    withStore(proc(store: ReplayDataStore): StoryDispose =
      let vm = createStateVM(store)
      if fixture == "empty": store.applyEmptyState()
      else: vm.applyState()
      r.appendChild(container, renderStatePanel[R, N](r, vm))
      result = proc() = vm.dispose())
  of "filesystem":
    panelStory(r, container, createFilesystemVM):
      if fixture != "empty": vm.applyFilesystem()
    do: renderFilesystemPanel[R, N](r, vm)
  of "scratchpad":
    panelStory(r, container, createScratchpadVM):
      if fixture != "empty": vm.applyScratchpad()
    do: renderScratchpadPanel[R, N](r, vm)
  of "agent-activity":
    panelStory(r, container, createAgentActivityVM):
      if fixture != "empty": vm.applyAgentActivity()
      if fixture == "reference": vm.setTerminals(@[])
      if fixture == "loading": vm.setLoading(true)
    do: renderAgentActivityPanel[R, N](r, vm, 101, "storybook-agent-input")
  of "build":
    panelStory(r, container, createBuildVM):
      vm.applyBuild(fixture)
    do: renderBuildPanel[R, N](r, vm)
  of "errors":
    panelStory(r, container, createErrorsVM):
      if fixture != "empty": vm.applyErrors()
    do: renderErrorsPanel[R, N](r, vm)
  of "trace-log":
    panelStory(r, container, createTraceLogVM):
      if fixture != "empty": vm.applyTraceLog()
    do: renderTraceLogPanel[R, N](r, vm)
  of "repl":
    panelStory(r, container, createReplVM):
      if fixture == "materialized": vm.setMaterialized(true) else: vm.applyRepl()
    do: renderReplPanel[R, N](r, vm)
  of "search-results":
    panelStory(r, container, createSearchResultsVM):
      if fixture != "empty": vm.applySearchResults()
    do: renderSearchResultsPanel[R, N](r, vm)
  of "terminal-output":
    panelStory(r, container, createTerminalOutputVM):
      case fixture
      of "loading":
        vm.clearLines()
        vm.setCurrentRRTicks(0'u64)
      of "empty":
        vm.setLines(@[])
        vm.setCurrentRRTicks(0'u64)
      of "demo":
        vm.setEvents(demoTerminalEvents())
        vm.setCurrentRRTicks(180'u64)
      else:
        vm.setLines(storyLines())
        vm.setCurrentRRTicks(0'u64)
    do: renderTerminalOutputPanel[R, N](r, vm)
  of "low-level-code":
    panelStory(r, container, createLowLevelCodeVM):
      if fixture == "error": vm.setErrorMessage("Unable to load assembly")
      else: vm.applyLowLevelCode()
    do: renderLowLevelCodePanel[R, N](r, vm)
  of "command-palette":
    panelStory(r, container, createCommandPaletteVM):
      if fixture != "empty": vm.applyCommandPalette()
    do: renderCommandPalettePanel[R, N](r, vm)
  of "editor":
    withStore(proc(store: ReplayDataStore): StoryDispose =
      mountEditorStory[R, N](r, container, store, measure, dark))
  else:
    raise newException(ValueError, "no native mount for the panel story " & surface)

# ---------------------------------------------------------------------------
# The debugger window's caption bar
# ---------------------------------------------------------------------------

proc mountDebugCaptionBar*[R, N](r: R; menu: N;
                                 sessions: seq[SessionTabRecord]): StoryDispose =
  ## The debugger window's caption bar, `#menu`, filled by the app's views
  ## in the app's order, as `storybook_components.fillDebugCaptionBar` fills
  ## the DOM arm's: the menu shell (`renderMenuShellInto`, closed), then, on
  ## one story store, the debugger toolbar in the shell's toolbar host
  ## (`renderTopbar`), the debug shell's chrome in `#debug`
  ## (`renderDebugChromeInto`) and the command palette, closed, in the host
  ## that made; then the session tabs (`renderSessionTabsInto`).
  const paletteId = 3
    ## The DOM arm's palette component id, so the host's id matches.
  renderMenuShellInto[R, N](r, menu, storyMenuShellModel(active = false))
  result = withStore(proc(store: ReplayDataStore): StoryDispose =
    let toolbarVm = createDebugControlsVM(store)
    renderTopbar[R, N](r, findDescendantById(r, menu, DebugControlsHostId), toolbarVm)
    renderDebugChromeInto[R, N](r, findDescendantById(r, menu, DebugShellId), paletteId)
    let paletteVm = createCommandPaletteVM(store)
    mountIsoNimCommandPalettePanel[R, N](r,
      findDescendantById(r, menu, commandPaletteHostId(paletteId)), paletteVm)
    result = proc() =
      paletteVm.dispose()
      toolbarVm.dispose())
  renderSessionTabsInto[R, N](r, findDescendantById(r, menu, SessionTabBarId), sessions, 0)
