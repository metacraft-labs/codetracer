## Storybook-compatible exports for CodeTracer IsoNim surfaces.
##
## `mountCodeTracerStory` mounts one story: the viewmodel its fixture names,
## under the production IsoNim view. Which stories exist is declared once, in
## `stories/codetracer_stories.nim`; StoryBook (its generated story files) and
## the IsoNim Editor instance (`isonim_editor_codetracer.nim`, which compiles
## this module into its bundle) both mount through this proc.
##
## Compiled with:
##   nim js -o:storybook/dist/components.js src/frontend/storybook_components.nim

when not defined(js):
  {.error: "storybook_components.nim requires the JS backend (nim js)".}

import std/[json, jsconsole, jsffi, options, sets, strutils, tables]
from std/dom import Node, document, createElement, createTextNode, setAttribute, appendChild

import isonim/core/async_compat
import isonim/rxcore
import isonim/viewmodel
import isonim/web/dom_api as isonim_dom
import isonim/web/web_renderer

import viewmodel/backend/mock_backend
from view_vocabulary/editor_replay_classes import executionLineClass
import viewmodel/backend/backend_service
import viewmodel/store/[replay_data_store, types]
import viewmodel/viewmodels/[
  agent_activity_vm,
  agent_workspace_vm,
  build_vm,
  calltrace_vm,
  command_palette_vm,
  debug_controls_vm,
  editor_vm,
  errors_vm,
  event_log_vm,
  filesystem_vm,
  flow_vm,
  frame_viewer_vm,
  pixel_history_vm,
  review_entry,
  shader_debug_vm,
  low_level_code_vm,
  no_source_vm,
  point_list_vm,
  repl_vm,
  request_panel_vm,
  scratchpad_vm,
  search_results_vm,
  search_vm,
  shader_trace_adapter,
  shell_vm,
  state_vm,
  step_list_vm,
  terminal_output_vm,
  test_results_vm,
  trace_log_vm,
  visual_replay_client,
  vcs_vm,
  welcome_screen_vm,
]
import viewmodel/views/[
  debug_control_marks,
  isonim_agent_activity_view,
  isonim_agent_workspace_view,
  isonim_auto_hide_bottom_strip_view,
  isonim_auto_hide_collapsed_icons_view,
  isonim_auto_hide_overlay_tabs_view,
  isonim_auto_hide_side_strip_view,
  isonim_build_view,
  isonim_calltrace_view,
  isonim_command_palette_view,
  isonim_debug_controls_view,
  isonim_debug_shell_view,
  isonim_editor_view,
  isonim_errors_view,
  isonim_event_log_view,
  isonim_event_log_messages_view,
  isonim_filesystem_view,
  isonim_flow_view,
  isonim_frame_viewer_view,
  isonim_pixel_history_view,
  isonim_shader_debug_view,
  isonim_low_level_code_view,
  isonim_menu_shell_view,
  isonim_no_source_view,
  isonim_point_list_view,
  isonim_repl_view,
  isonim_request_panel_view,
  isonim_scratchpad_view,
  isonim_search_results_view,
  isonim_search_view,
  isonim_session_tabs_view,
  isonim_shell_view,
  isonim_state_view,
  isonim_status_view,
  isonim_step_list_view,
  isonim_terminal_output_view,
  isonim_test_results_view,
  isonim_trace_log_view,
  isonim_vcs_view,
  isonim_welcome_screen_view,
]
# The design system's Tooltip (D-31) in the story's own window, as the app
# installs it from `ui_js.nim`: without it a story's `title` showed the
# browser's tooltip in StoryBook and in IsoNim's preview.
import viewmodel/views/tooltips
import viewmodel/app/isonim_app_shell
import lib/[monaco_appearance, monaco_lib]
import ui/[editor_surface, flow_loop_slider, shared_editor, shared_editor_facade]
import viewmodel/views/isonim_flow_inline_view
from view_vocabulary/editor_dom_frame import DecoRequest
from ../common/types as ct import nil
import ui/[agent_diff_review, flow_value_change_tracker, review_diff_editor, review_flow_selection]
import viewmodel/viewmodels/[diff_document, context_expansion, review_flow_overlay]
import viewmodel/views/isonim_unified_diff_view
import stories/[noir_design_stories, review_story_data, flow_display_modes_stories]
import viewmodel/viewmodels/flow_layout
import ui/flow_display_modes_editor
import ui/gutter_exploration_stories
import ui/review_omniscience_overlay
import stories/story_fixtures
import stories/visual_replay_story_client
from viewmodel/viewmodels/editor_gutter_lanes import lineDecorationsWidthPx
# Agent Harbor front-end prototypes: the viewmodels and their fixture data
# source come from nim-agents-isonim-viewmodels; only the views are here.
import nim_agents_isonim_viewmodels/agent_harbor/[fixture_source, fleet_vm]
import stories/[agent_harbor_stories, layout_story_data]
import viewmodel/views/isonim_agent_harbor_fleet_view
import viewmodel/views/[isonim_agent_harbor_session_tabs_view,
                        isonim_agent_harbor_initiatives_view,
                        isonim_agent_harbor_initiative_tabs_view,
                        isonim_agent_harbor_playback_view]
import stories/dom_playback_presses
import stories/dom_composer_presses
import stories/dom_changes_inbox_keys
import stories/agent_harbor_composer_stories
import viewmodel/views/isonim_agent_harbor_composer_view
import stories/dom_results_presses
import stories/agent_harbor_results_stories
import stories/dom_suggested_actions_presses
import stories/agent_harbor_suggested_actions_stories
import stories/[dom_control_center_presses, agent_harbor_control_center_stories,
                dom_gaze_presses, agent_harbor_gaze_stories]
import viewmodel/views/[isonim_agent_harbor_control_center_view,
                        isonim_agent_harbor_gaze_mark_view]
import stories/[dom_process_switcher_presses, agent_harbor_process_switcher_stories]
import viewmodel/views/isonim_agent_harbor_process_switcher_view
import viewmodel/views/isonim_agent_harbor_results_view
import viewmodel/views/isonim_agent_harbor_pie_view
import viewmodel/views/isonim_agent_harbor_session_activity_view
import viewmodel/agent_harbor_activity_cards
import stories/dom_activity_presses
import stories/agent_harbor_changes_inbox_stories
import stories/agent_harbor_sessions_bar_stories
import viewmodel/views/isonim_agent_harbor_sessions_bar_view
import stories/agent_harbor_tests_stories
import viewmodel/views/[isonim_agent_harbor_tests_view, agent_harbor_trace_links_view]
from viewmodel/input/dom_pane_presses import installBaseElementRouting
import viewmodel/viewmodels/agent_harbor_sessions_bar_words
import viewmodel/views/[isonim_agent_harbor_changes_view, isonim_agent_harbor_inbox_view]
import ../ct_test/contracts as ct_test_contracts

const storybookFixtureInputsOut {.strdefine.} = ""
  ## When set, the compile writes the fixture set it embedded to this path as
  ## JSON: `root` (`AgentHarborFixtureRoot`), `inputs`
  ## (`AgentHarborFixtureInputs`: every file `staticRead` embedded, the
  ## manifest first) and `absent` (`AgentHarborFixtureAbsentProbes`: the paths
  ## whose absence chose the set). `scripts/build-storybook-components.sh`
  ## sets it and records the result beside the bundle, so
  ## `tools/visual-review/storybook-freshness.mjs` can refuse a bundle built
  ## before a fixture refresh. Nim's own dependency list names modules only,
  ## not `staticRead` files, so only the compile itself can say which files it
  ## embedded. `nim js` re-runs this block on every compile (it keeps no
  ## incremental cache), so the file always describes the compile that wrote it.
when storybookFixtureInputsOut.len > 0:
  static:
    writeFile(storybookFixtureInputsOut, $(%*{
      "root": AgentHarborFixtureRoot,
      "inputs": AgentHarborFixtureInputs,
      "absent": AgentHarborFixtureAbsentProbes,
    }))

type
  DisposeProc = proc()
  MountBody = proc(store: ReplayDataStore): DisposeProc

proc appendRendered(container: isonim_dom.Element; node: isonim_dom.Element) =
  discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(node))

proc createHost(container: isonim_dom.Element; tag, id: string): isonim_dom.Element =
  result = isonim_dom.createElement(isonim_dom.document, cstring(tag))
  isonim_dom.setAttribute(result, cstring"id", cstring(id))
  discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(result))

proc mountWithStore(container: isonim_dom.Element; body: MountBody): DisposeProc =
  var rootDisposer: proc()
  var store: ReplayDataStore
  var vmDisposer: DisposeProc

  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    store = makeStore()
    vmDisposer = body(store)

  return proc() =
    if vmDisposer != nil:
      vmDisposer()
    if store != nil:
      store.dispose()
    if rootDisposer != nil:
      rootDisposer()
    container.innerHTML = ""

proc mountBuild(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createBuildVM(store)
    vm.applyBuild(fixture)
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderBuildPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountErrors(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createErrorsVM(store)
    if fixture != "empty": vm.applyErrors()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderErrorsPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountScratchpad(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createScratchpadVM(store)
    if fixture != "empty": vm.applyScratchpad()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderScratchpadPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountSearchResults(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createSearchResultsVM(store)
    if fixture != "empty": vm.applySearchResults()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderSearchResultsPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountEventLog(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createEventLogVM(store)
    if fixture == "loading":
      # Set directly: no event log request marks the log loading while it
      # waits, so a request held unanswered would not show the mark.
      vm.loadingState.val = lsLoading
    else:
      vm.applyEventLog()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderEventLogPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

const accountBalanceMessages = """
{ "markers": [
  { "eventIndex": 0, "markerId": 0, "boundaryId": "js-wasm-realm", "direction": "send",
    "keyText": "call", "keyValue": "1", "showText": "export", "showValue": "wasm export #1",
    "format": "text", "sourcePath": "frontend/app.js", "sourceLine": 43, "stepId": 15 },
  { "eventIndex": 1, "markerId": 1, "boundaryId": "js-wasm-realm", "direction": "recv",
    "keyText": "call", "keyValue": "1", "showText": "export", "showValue": "wasm export #1",
    "format": "text", "sourcePath": "wasm-src/src/lib.rs", "sourceLine": 71, "stepId": 15 },
  { "eventIndex": 2, "markerId": 2, "boundaryId": "account-balance", "direction": "send",
    "keyText": "requestId", "keyValue": "req-0001", "showText": "result", "showValue": "620",
    "format": "text", "sourcePath": "frontend/app.js", "sourceLine": 51, "stepId": 17 }
] }
"""
  ## The browser tier's three boundary messages in the account-balance
  ## recording (src/db-backend/tests/fixtures/cross_process/
  ## account-balance-with-wasm): into WebAssembly and back, then the balance
  ## sent to the Node server.

proc mountEventLogMessages(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## The Event Log panel over the account-balance messages: its Messages
  ## section (`isonim_event_log_messages_view`) open, or folded for `folded`.
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createEventLogVM(store)
    vm.applyEventLog()
    vm.applyMarkerRowsResponse(parseJson(accountBalanceMessages))
    let panel = renderEventLogPanel[WebRenderer, isonim_dom.Element](
      WebRenderer(), vm, messagesOpen = fixture != "folded")
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(panel))
    return proc() = vm.dispose())

proc mountCalltrace(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createCalltraceVM(store)
    if fixture != "empty": vm.applyCalltrace()
    if fixture == "search-status-report":
      vm.setSearchQuery("status_report")
      # Each match carries its frame's location, as `registerSearchRes`
      # gives a real one, so a click in the story jumps the way the app does.
      var matches: seq[CalltraceSearchResult] = @[]
      for (rrTicks, key) in [(43'u64, "5"), (111'u64, "10"), (179'u64, "15"),
                             (247'u64, "20")]:
        matches.add CalltraceSearchResult(
          name: "status_report", key: key, rrTicks: rrTicks,
          location: Location(file: StoryStopPath, line: 53, column: 1,
                             callstackDepth: 2))
      vm.setBackendSearchResults(matches)
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderCalltracePanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountState(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createStateVM(store)
    if fixture == "empty":
      store.applyEmptyState()
    else:
      vm.applyState()
    mountIsoNimStatePanel(container, vm)
    return proc() = vm.dispose())

# The editor's body is the shared editor, as in the app (its default editor):
# the IsoNim view renders only the container the editor attaches to
# (`isonim_editor_view.nim`). The page loads the vendored Monaco
# (`src/public/third_party/monaco-editor/min`, served at `/public` by
# StoryBook and the IsoNim Editor instance alike) on first use, as the app
# has it loaded: its stylesheet draws the gutter's codicons and its theme
# service writes the editor colours the shared editor reads.
proc whenStoryMonacoLoaded(onReady: proc()) {.importjs: """
  (function (onReady) {
    if (window.monaco && window.monaco.editor) { onReady(); return; }
    var base = "/public/third_party/monaco-editor/min/vs";
    if (!document.querySelector("link[data-ct-story-monaco]")) {
      var css = document.createElement("link");
      css.rel = "stylesheet";
      css.href = base + "/editor/editor.main.css";
      css.dataset.ctStoryMonaco = "true";
      document.head.appendChild(css);
    }
    var waiting = window.__ctStoryMonacoWaiting = window.__ctStoryMonacoWaiting || [];
    waiting.push(onReady);
    if (waiting.length > 1) return;
    var start = function () {
      window.require.config({ paths: { vs: base } });
      window.require(["vs/editor/editor.main"], function () {
        var ready = window.__ctStoryMonacoWaiting.splice(0);
        for (var i = 0; i < ready.length; i++) ready[i]();
      });
    };
    var loader = document.createElement("script");
    loader.src = base + "/loader.js";
    loader.onload = start;
    loader.onerror = function () { console.error("the editor story could not load Monaco from " + base); };
    document.head.appendChild(loader);
  })(#)
""".}

proc storyAppTheme(): string =
  ## The CodeTracer theme the story is shown in (StoryBook's `theme` global,
  ## which `storybook/.storybook/appStyles.js` writes onto the document).
  var key: cstring
  {.emit: "`key` = document.documentElement.dataset.codetracerTheme || 'dark';".}
  if key == cstring"light": "default_white" else: "default_dark"

proc storyEditorOptions(source, language, theme, fontFamily: cstring;
                        fontSize, decorationsWidth: int;
                        gutter: proc(line: int): cstring): JsObject {.importjs: """
  (function (source, language, theme, fontFamily, fontSize, decorationsWidth, gutter) {
    // The options `ui/editor.nim` `initMonacoForEditor` gives a replay tab.
    // The app builds them as a Nim object, whose unset fields reach the
    // editor as their zero values: `glyphMargin` and the scroll options are
    // off there, so they are off here. The line numbers are the app's custom
    // gutter (`gutter`), with the execution-pointer arrow on the stopped
    // line.
    return {
      value: source, language: language, readOnly: true, theme: theme,
      automaticLayout: true, folding: true, fontSize: fontSize,
      fontFamily: fontFamily, fontLigatures: true, minimap: { enabled: false },
      renderIndentGuides: true, find: { addExtraSpaceOnTop: false },
      renderLineHighlight: "", glyphMargin: false,
      scrollBeyondLastLine: false, smoothScrolling: false,
      renderOverviewRuler: false,
      lineNumbers: gutter,
      lineNumbersMinChars: Math.max(4, String(source.split("\n").length).length + 2),
      lineDecorationsWidth: decorationsWidth, showFoldingControls: "always",
      scrollBeyondLastColumn: 0, contextmenu: false
    };
  })(#, #, #, #, #, #, #)
""".}

proc whenStoryEditorFontsLoaded(fontSize: int; family: cstring;
                                onReady: proc()) {.importjs: """
  (function (fontSize, family, onReady) {
    // The shared editor measures its font's cell when it is made and asks
    // once whether the codicon font draws the folding chevrons: both are
    // read after the faces are in, or a capture depends on load timing.
    var fonts = document.fonts;
    if (!fonts || !fonts.load) { onReady(); return; }
    var face = fontSize + "px ";
    Promise.all([fonts.load(face + family), fonts.load(face + "codicon")])
      .then(function () { return fonts.ready; })
      .then(function () { onReady(); }, function () { onReady(); });
  })(#, #, #)
""".}

proc afterNextFrame(f: proc()) {.importjs:
  "requestAnimationFrame(() => requestAnimationFrame(#))".}

proc setStoryMonacoTheme(name: cstring) {.importjs:
  "(globalThis.monaco && globalThis.monaco.editor && globalThis.monaco.editor.setTheme && globalThis.monaco.editor.setTheme(#))".}

proc mountEditor(container: isonim_dom.Element; fixture: string;
                 source = storyProgramSource(StoryStopPath)): DisposeProc =
  ## The editor tab of the file the replay is stopped in, at the stopped
  ## line: the IsoNim container (`mountIsoNimEditor`) with the shared editor
  ## in it over the program's real source (`source`: the revision the
  ## replayed recording was made of, the program's own by default), made as
  ## `ui/editor_surface.sharedSurfaceIn` makes the app's.
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createEditorVM(store)
    vm.setCursor(StoryStopLine, 9)
    let host = mountIsoNimEditor(container, vm, 0, StoryStopPath, false, 0)
    var disposed = false
    var editor: SharedEditor = nil
    # Pending until Monaco's page resources and the editor's fonts are in
    # and its first frames are drawn: the render check and the story-parity
    # capture wait for no `[data-story-pending]`.
    isonim_dom.setAttribute(host, cstring"data-story-pending", cstring"monaco")
    whenStoryMonacoLoaded(proc() = whenStoryEditorFontsLoaded(
        DefaultEditorFontSize, cstring(CodeFontFamily), proc() =
      if disposed: return
      try:
        defineCodeTracerMonacoThemes()
      except:
        console.error(cstring("the editor story could not define CodeTracer's Monaco themes: " &
                              getCurrentExceptionMsg()))
      let theme = monacoThemeFor(storyAppTheme())
      let language = editorLanguageForPath(StoryStopPath, "rust")
      let options = storyEditorOptions(cstring(source), cstring(language),
        cstring(theme), cstring(CodeFontFamily), DefaultEditorFontSize,
        lineDecorationsWidthPx(DefaultEditorFontSize),
        proc(line: int): cstring =
          # The app's gutter for a replay tab (`editorLineNumber`): no
          # tracepoints or breakpoints in this story, the arrow on the
          # line the replay is stopped on.
          editorGutterLineHtml(cstring($line), executionLine = line == StoryStopLine))
      # What `monaco.editor.create(host, {theme})` does: the theme is the
      # page's, and Monaco's colour variables follow it.
      installMonacoGlobals()
      setStoryMonacoTheme(cstring(theme))
      editor = newSharedEditor(cast[JsObject](host), source, StoryStopPath,
        language, true, DefaultEditorFontSize, CodeFontFamily,
        theme != CodeTracerWhiteTheme, options)
      editor.observeSize()
      # The stopped line, decorated as the app does (`styleLines`: a
      # whole-line `on on-<line>` decoration), with the cursor on it.
      let lineStart = editor.lineStartOffset(StoryStopLine - 1)
      discard editor.deltaDecorationOffsets(@[], @[DecoRequest(
        fromOffset: lineStart, toOffset: lineStart,
        options: DecoOptions(isWholeLine: true,
                             className: executionLineClass(StoryStopLine)))])
      let caret = editor.offsetAt(StoryStopLine, 9)
      editor.setSelectionOffsets(caret, caret)
      editor.revealLines(StoryStopLine, StoryStopLine, rkCenter)
      editor.flushRender()
      # Ready once the frames its size observer asks for are drawn.
      afterNextFrame(proc() =
        if not disposed:
          isonim_dom.removeAttribute(host, cstring"data-story-pending"))))
    return proc() =
      disposed = true
      if not editor.isNil: editor.dispose()
      vm.dispose())

proc mountFilesystem(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createFilesystemVM(store)
    if fixture != "empty": vm.applyFilesystem()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderFilesystemPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc applyFlow(vm: FlowVM) =
  ## The loop of `iterate_asteroids` at the stopped pass (i = 2 of 8): the
  ## lines it runs and what each changes.
  vm.iterationCount.val = 8
  vm.selectIteration(2)
  vm.hoverStep(some(1))
  vm.setSteps([
    FlowStepEntry(step: 0, location: "shield.nr:5",
                  expression: "mass", beforeValue: "2000",
                  afterValue: "200"),
    FlowStepEntry(step: 1, location: "shield.nr:6",
                  expression: "damage", beforeValue: "2000",
                  afterValue: "2000"),
    FlowStepEntry(step: 2, location: "shield.nr:7",
                  expression: "remaining_shield", beforeValue: "9000",
                  afterValue: "7000"),
    FlowStepEntry(step: 3, location: "shield.nr:12",
                  expression: "remaining_shield", beforeValue: "7000",
                  afterValue: "8000"),
  ])

proc applyPointList(vm: PointListVM) =
  vm.setPoints([
    PointListEntry(kind: "trace", label: "damage after subtraction",
                   path: StoryStopPath, line: StoryStopLine, enabled: true),
    PointListEntry(kind: "break", label: "status report",
                   path: "src/shield.nr", line: 14, enabled: true),
    PointListEntry(kind: "trace", label: "regen calculation",
                   path: "src/shield.nr", line: 42, enabled: false),
  ])
  vm.selectPoint(some(0))

proc mountFlow(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createFlowVM(store)
    vm.applyFlow()
    mountIsoNimFlow(container, vm)
    return proc() = vm.dispose())

proc mountFrameViewer(container: isonim_dom.Element; fixture: string): DisposeProc =
  let client = createStoryFrameViewerClient()
  var rootDisposer: proc()
  var vm: FrameViewerVM
  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    vm = createFrameViewerVM(client)
    vm.setVisualReplayConnection(true, client.playerUrl)
    vm.applyFrameViewer()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderFrameViewerPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    if fixture == "geid":
      vm.loadFrameForGeid(220'u64)
      drainCallbacks()
  return proc() =
    if vm != nil: vm.dispose()
    if rootDisposer != nil: rootDisposer()
    container.innerHTML = ""

proc mountPixelHistory(container: isonim_dom.Element; fixture: string): DisposeProc =
  let client = createStoryFrameViewerClient()
  var rootDisposer: proc()
  var vm: PixelHistoryVM
  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    vm = createPixelHistoryVM(client)
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderPixelHistoryPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    if fixture != "empty":
      vm.loadPixelHistory(160, 90, 0)
      drainCallbacks()
  return proc() =
    if vm != nil: vm.dispose()
    if rootDisposer != nil: rootDisposer()
    container.innerHTML = ""

proc mountTraceLog(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createTraceLogVM(store)
    if fixture != "empty": vm.applyTraceLog()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderTraceLogPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountStepList(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createStepListVM(store)
    if fixture != "empty": vm.applyStepList()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderStepListPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountNoSource(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createNoSourceVM(store)
    vm.applyNoSource()
    mountIsoNimNoSource(container, vm)
    return proc() = vm.dispose())

proc mountLowLevelCode(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createLowLevelCodeVM(store)
    if fixture == "error": vm.setErrorMessage("Unable to load assembly")
    elif fixture == "no-source-ref":
      # Asm generated from a function with no debug info: the row renders,
      # but carries no back-pointer to jump to. Clicking it must report
      # rather than silently do nothing — and that report is DOM-visible,
      # so a real browser click can be asserted on without reaching into
      # the backend.
      vm.setAddress(0x401000)
      vm.setInstructions(@[
        LowLevelInstruction(name: "nop", args: "", other: "no debug info",
                            offset: 0, highLevelPath: "", highLevelLine: 0),
      ])
    else: vm.applyLowLevelCode()
    mountIsoNimLowLevelCode(container, vm)
    return proc() = vm.dispose())

proc mountRepl(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createReplVM(store)
    if fixture == "materialized": vm.setMaterialized(true) else: vm.applyRepl()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderReplPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountRequestPanel(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createRequestPanelVM(store)
    if fixture != "empty": vm.applyRequestPanel()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderRequestPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountAgentActivity(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createAgentActivityVM(store)
    if fixture != "empty": vm.applyAgentActivity()
    if fixture == "reference": vm.setTerminals(@[])
    if fixture == "loading": vm.setLoading(true)
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderAgentActivityPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm, 101,
        "storybook-agent-input")))
    return proc() = vm.dispose())

proc mountAgentWorkspace(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createAgentWorkspaceVM(store)
    if fixture != "empty": vm.applyAgentWorkspace()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderAgentWorkspacePanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm, 103)))
    return proc() = vm.dispose())

proc mountWelcome(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createWelcomeScreenVM(store)
    vm.applyWelcome()
    case fixture
    of "record": vm.setMode(wsmNewRecord)
    of "online": vm.setMode(wsmOnlineTrace)
    else: discard
    mountIsoNimWelcomeScreen(container, vm)
    return proc() = vm.dispose())

proc mountCommandPalette(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createCommandPaletteVM(store)
    if fixture != "empty": vm.applyCommandPalette()
    mountIsoNimCommandPalettePanel(container, vm)
    return proc() = vm.dispose())

proc mountVcs(container: isonim_dom.Element; fixture: string): DisposeProc =
  var rootDisposer: proc()
  var vm: VCSVM
  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    vm = createVCSVM()
    if fixture != "empty": vm.applyVCS()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderVCSPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
  return proc() =
    if vm != nil: vm.dispose()
    if rootDisposer != nil: rootDisposer()
    container.innerHTML = ""

proc debugControlsHost(container: isonim_dom.Element): isonim_dom.Element =
  ## The toolbar's host where the app has it: `#isonim-debug-controls` in
  ## the caption bar (`#menu`, `isonim_menu_shell_view`), which
  ## `ui/debug_toolbar.nim` renders the topbar into. Its styles are scoped to
  ## that bar (`menu_bar.styl`), so a toolbar mounted anywhere else -- in a
  ## panel, as this story once did -- draws its buttons loose in the middle
  ## of an empty pane.
  createHost(createHost(container, "div", "menu"), "div", DebugControlsHostId)

proc storyReviewDataset(shield: ct.DeepReviewFileData): ReviewDataset =
  ## A review of an agent's change to the story program: a hit could take the
  ## shield below zero, and the change clamps it. Two recordings back it, the
  ## program's own run and the test the agent added.
  ReviewDataset(
    title: "Clamp the shield at zero after a hit",
    commit: abbreviatedCommit("4f2c9e1b7a3d5c8e0f1a2b3c4d5e6f708192a3b4"),
    files: @[
      ReviewFile(path: "src/shield.nr", baseName: "shield.nr", status: "M",
                 additions: shield.diff.linesAdded,
                 deletions: shield.diff.linesRemoved,
                 coveredLines: 58, totalLines: 67,
                 hasFlow: true),
      ReviewFile(path: "src/main.nr", baseName: "main.nr", status: "M",
                 additions: 1, deletions: 1, coveredLines: 34, totalLines: 38,
                 hasFlow: true),
      ReviewFile(path: "Prover.toml", baseName: "Prover.toml", status: "M",
                 additions: 2, deletions: 2),
    ],
    traceContexts: @[
      VCSTraceContextRow(id: 0, label: "nargo execute: both asteroid fields"),
      VCSTraceContextRow(id: 1, label: "nargo test: shield_never_negative"),
    ],
    functionsTraced: 6)

proc storyMultiTabPanelStack(parent: isonim_dom.Element; titles: openArray[string];
                             activeIndex: int; flex: string): isonim_dom.Element =
  ## One GoldenLayout stack holding multiple tabs with `activeIndex` active,
  ## sized by `flex` in a row or column of stacks.
  proc el(parent: isonim_dom.Element; tag, class: string): isonim_dom.Element =
    result = isonim_dom.createElement(isonim_dom.document, cstring(tag))
    isonim_dom.setAttribute(result, cstring"class", cstring(class))
    discard isonim_dom.appendChild(isonim_dom.Node(parent), isonim_dom.Node(result))
  let layout = el(parent, "div", "lm_goldenlayout lm_item lm_root ct-storybook-golden-panel")
  isonim_dom.setStyleProperty(layout, cstring"flex", cstring(flex))
  isonim_dom.setStyleProperty(layout, cstring"minWidth", cstring"0")
  let stack = el(layout, "div", "lm_item lm_stack")
  let header = el(stack, "div", "lm_header")
  let tabs = el(header, "section", "lm_tabs")
  for idx, title in titles:
    let tab = el(tabs, "div", if idx == activeIndex: "lm_tab lm_active" else: "lm_tab")
    isonim_dom.setAttribute(tab, cstring"title", cstring(title))
    let tabTitle = el(tab, "span", "lm_title")
    discard isonim_dom.appendChild(isonim_dom.Node(tabTitle),
      isonim_dom.createTextNode(isonim_dom.document, cstring(title)))
    isonim_dom.setAttribute(el(tab, "div", "lm_pin_tab"), cstring"title", cstring"Pin to the sidebar")
    isonim_dom.setAttribute(el(tab, "div", "lm_close_tab"), cstring"title", cstring"Close panel")
  discard el(header, "div", "lm_controls")
  let items = el(stack, "div", "lm_items")
  let content = el(items, "div", "lm_item lm_content")
  result = el(content, "div", "ct-storybook-panel-content")

proc storyPanelStack(parent: isonim_dom.Element; title, flex: string;
                     active = true): isonim_dom.Element =
  ## One GoldenLayout stack holding one tab, as the app draws a panel
  ## (`storybook/stories/lib/surfaces.js` `createGoldenPanelHost`: the
  ## GoldenLayout elements, the tab's pin and close, an empty control bar),
  ## sized by `flex` in a row or column of stacks. Answers the element the
  ## panel mounts into.
  storyMultiTabPanelStack(parent, [title], if active: 0 else: -1, flex)

proc storyStackRow(parent: isonim_dom.Element; column = false): isonim_dom.Element =
  ## A row (or a column) of panel stacks filling `parent`.
  result = isonim_dom.createElement(isonim_dom.document, cstring"div")
  isonim_dom.setAttribute(result, cstring"class",
    cstring(if column: "ct-storybook-stack-column" else: "ct-storybook-stack-row"))
  isonim_dom.setAttribute(result, cstring"style", cstring(
    "display: flex; flex-direction: " & (if column: "column" else: "row") &
    "; flex: 1 1 0; width: 100%; height: 100%; min-width: 0; min-height: 0; gap: 2px"))
  discard isonim_dom.appendChild(isonim_dom.Node(parent), isonim_dom.Node(result))

proc storySetTimeout(callback: proc(); ms: int) {.importjs: "setTimeout(#, #)".}

const DeepReviewDiffHostId = "unifiedDiffEditor-story"
  ## The diff tab's editor host (`ui/unified_diff.editorHostId` names the
  ## app's by the tab's component id).

proc storyReviewDiffEditor(vm: VCSVM; file: ct.DeepReviewFileData;
                           fontSize: int): proc() =
  ## The review's diff editor over `file`, as `ui/unified_diff.initEditor`
  ## creates it, through the same module: the options, the gutter, the diff
  ## decorations, the flow classes and the value bands. Answers its dispose.
  let pair = diffPairFor(vm)
  let doc = pair.modified
  let diffEditor = udCreateDiffEditor(cstring(DeepReviewDiffHostId),
    reviewDiffEditorOptions(cstring(monacoThemeFor(storyAppTheme())),
                            diffContextLineCount(pair), fontSize,
                            cstring(CodeFontFamily)))
  let language = cstring(pair.language)
  let originalModel = udCreateModel(cstring(documentText(pair.original)), language)
  let modifiedModel = udCreateModel(cstring(documentText(pair.modified)), language)
  originalModel.udForceTokenization(DiffTokenizeLineLimit)
  diffEditor.udSetDiffModel(originalModel, modifiedModel)
  let editor = diffEditor.udDiffModifiedEditor()
  let originalEditor = diffEditor.udDiffOriginalEditor()
  let (labels, originalLabels) = reviewDiffLineLabels(pair)
  applyReviewDiffGutterOptions(editor, originalEditor, labels, originalLabels,
                               lineNumberColumnWidth(pair))
  discard editor.udCreateDecorationsCollection(
    monacoDecorations(pair.modified, []).toJs)
  discard originalEditor.udCreateDecorationsCollection(
    monacoDecorations(pair.original, []).toJs)
  discard editor.udCreateDecorationsCollection(monacoFlowDecorations(
    storyShieldFlowDecorations(file, doc)).toJs)
  # The values are placed once the editor has laid itself out using the shared
  # 3-mode Omniscience overlay + right-click context menu (`Default | Inline | Timeline`).
  var widgets: seq[js]
  var zoneIds: seq[int]
  var inlineColl: js = nil
  var omniOpts = getDefaultOmniscienceOptions()
  var disposed = false
  let hostEl = dom.getElementById(cstring(DeepReviewDiffHostId))

  proc paintShieldOmni() =
    if disposed or editor.isNil: return
    for widget in widgets: editor.udRemoveContentWidget(widget)
    widgets = @[]
    for zid in zoneIds: editor.udRemoveViewZone(zid)
    zoneIds = @[]
    placeReviewOmniscience(
      editor, doc, storyShieldValueAnnotations(file, doc), 0, fontSize, omniOpts,
      ReviewOmniscienceSink(
        bandLeft: proc(px: int) = discard,
        widget: proc(widget: js) = widgets.add(widget),
        zone: proc(zoneId: int) = zoneIds.add(zoneId),
        inlineDecos: proc(decs: seq[JsObject]) =
          if inlineColl.isNil:
            inlineColl = editor.udCreateDecorationsCollection(decs.toJs)
          else:
            inlineColl.udCollectionSet(decs.toJs)),
      diffEditor = diffEditor,
      rootEl = hostEl)

  var ctxDispose: proc() = nil
  var scrollDisp: JsObject = nil
  if not hostEl.isNil:
    let cm = attachOmniscienceContextMenu(
      surface = hostEl,
      getOptions = proc(): OmniscienceEditorOptions = omniOpts,
      setOptions = proc(nextOpts: OmniscienceEditorOptions) = omniOpts = nextOpts,
      includeModeSelector = true,
      onChanged = proc() = paintShieldOmni())
    ctxDispose = cm.dispose
    scrollDisp = fdmOnDidScrollChange(editor, proc() =
      if not disposed and omniOpts.displayMode == odmTimeline:
        fdmSyncConnectorEndpoints(hostEl, ConnectorLabelGapPx))

  storySetTimeout(proc() =
    if disposed: return
    installReviewHunkExpansionAffordances(diffEditor, DeepReviewDiffHostId)
    paintShieldOmni(), 0)
  # Nothing once the story is disposed: the retries outlive a quick story
  # switch, and the models are disposed with the editor.
  scheduleReviewDeletedLineTokens(
    proc(): ReviewDiffEditorRefs =
      if not disposed: result = (diffEditor, originalModel),
    cstring(DeepReviewDiffHostId), 0)
  return proc() =
    disposed = true
    if not ctxDispose.isNil: ctxDispose()
    if not scrollDisp.isNil:
      {.emit: "if (`scrollDisp` && typeof `scrollDisp`.dispose === 'function') `scrollDisp`.dispose();".}
    for widget in widgets: editor.udRemoveContentWidget(widget)
    for zid in zoneIds: editor.udRemoveViewZone(zid)
    udDisposeDiffEditor(diffEditor)
    udDisposeModel(originalModel)
    udDisposeModel(modifiedModel)

proc mountDeepReview(container: isonim_dom.Element; fixture: string;
                     vcsFlex = "0 0 26rem"): DisposeProc =
  ## A review as the app shows one, with `src/shield.nr` selected. DeepReview
  ## is a mode of the debugger window, not a pane: the VCS panel switched
  ## into DeepReview mode lists the change (title, commit, stats, trace
  ## contexts, the changed files), populated through the routine every review
  ## launch path calls (`review_entry.applyReviewDataset`), and the selected
  ## file opens as a diff tab in the editor area (`ui/vcs.openUnifiedDiffTab`):
  ## Monaco's inline diff with the values the recording holds beside the
  ## changed lines, drawn by `ui/review_diff_editor` as the app's tab draws
  ## them.
  ##
  ## The diff shows the call of `calculate_damage` and the pass of
  ## `iterate_asteroids`' loop the other stories are stopped in
  ## (`review_story_data`): the in-editor selectors that choose them in the
  ## app (`ui/unified_diff.rebuildInvocationZones`) are drawn by the tab's
  ## Karax code and are not part of this story.
  let file = storyShieldReviewFile()
  clearReviewFlowSelections()
  setReviewInvocationOrdinal(ShieldPath, "calculate_damage", StoryCalculateDamageCall)
  setReviewLoopIteration(ShieldPath, "iterate_asteroids", 1, StoryIterateAsteroidsPass)
  let row = storyStackRow(container)
  # `vcsFlex`: a window that shares its width with other panels gives the
  # change list less, so the diff keeps room for the values beside it.
  let vcsMount = storyPanelStack(row, "VCS", vcsFlex)
  let diffMount = storyPanelStack(row, "Diff: shield.nr", "1 1 0")
  var rootDisposer: proc()
  var vm, diffVm: VCSVM
  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    vm = createVCSVM()
    discard vm.applyReviewDataset(storyReviewDataset(file), 0)
    discard isonim_dom.appendChild(isonim_dom.Node(vcsMount), isonim_dom.Node(
      renderVCSPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    diffVm = createVCSVM()
    diffVm.setUnifiedDiff(true, [reviewDiffFileRow(
      file, 0, sourceTextLines(file.sourceContent))])
    discard isonim_dom.appendChild(isonim_dom.Node(diffMount), isonim_dom.Node(
      renderUnifiedDiffTab[WebRenderer, isonim_dom.Element](
        WebRenderer(), diffVm, DeepReviewDiffHostId)))
  var disposeEditor: proc()
  var disposed = false
  # Pending until Monaco is in: the render check waits for no
  # `[data-story-pending]` before judging what a story shows.
  isonim_dom.setAttribute(diffMount, cstring"data-story-pending", cstring"monaco")
  whenStoryMonacoLoaded(proc() =
    if disposed: return
    try:
      defineCodeTracerMonacoThemes()
      disposeEditor = storyReviewDiffEditor(diffVm, file, DefaultEditorFontSize)
    except:
      console.error(cstring("the LiveDiff story could not create its diff editor: " &
                            getCurrentExceptionMsg()))
    isonim_dom.removeAttribute(diffMount, cstring"data-story-pending"))
  return proc() =
    disposed = true
    if disposeEditor != nil: disposeEditor()
    if vm != nil: vm.dispose()
    if diffVm != nil: diffVm.dispose()
    if rootDisposer != nil: rootDisposer()
    clearReviewFlowSelections()
    container.innerHTML = ""

proc mountDebugControls(container: isonim_dom.Element; fixture: string): DisposeProc =
  if fixture == "live-mcr":
    var rootDisposer: proc()
    var store: ReplayDataStore
    var vm: DebugControlsVM
    var commands: seq[string] = @[]
    let r = WebRenderer()
    let logNode = r.createElement("pre")
    r.setAttribute(logNode, "id", "live-mcr-command-log")
    r.setAttribute(logNode, "hidden", "true")
    r.setTextContent(logNode, "[]")

    let updateLog = proc(command: string; args: JsonNode) =
      var entry = %*{"command": command}
      entry["args"] = args
      commands.add($entry)
      r.setTextContent(logNode, "[" & commands.join(",") & "]")

    let backend = BackendService(
      sendProc: proc(command: string,
                     args: JsonNode): BackendFuture[JsonNode] =
        updateLog(command, args)
        if command == LiveMcrGetRecordingHeadCommand:
          return newPromise proc(resolve: proc(response: JsonNode)) =
            resolve(%*{"rrTicks": 400})
        return newPromise proc(resolve: proc(response: JsonNode)) =
          resolve(%*{}),
      onEventProc: proc(handler: backend_service.EventHandler) = discard,
      disconnectProc: proc() = discard,
    )

    createRoot proc(dispose: proc()) =
      rootDisposer = dispose
      store = createReplayDataStore(backend)
      store.session.val = SessionState(
        connectionStatus: csConnected,
        debugSessionMode: liveMcr,
        recordingHeadRRTicks: 400'u64,
        recordingHeadLoadingState: lsIdle,
      )
      store.timeline.val = TimelineState(
        minRRTicks: 0'u64,
        maxRRTicks: 400'u64,
        currentRRTicks: 180'u64,
      )
      store.debugger.val = DebuggerState(
        location: Location(file: "examples/noir/noir-space-ship/src/main.nr",
                           line: 42, column: 3, callstackDepth: 1),
        rrTicks: 180'u64,
        status: dsIdle,
        threadId: 1'u32,
      )
      vm = createDebugControlsVM(store)
      renderTopbar[WebRenderer, isonim_dom.Element](WebRenderer(),
        debugControlsHost(container), vm)
      discard isonim_dom.appendChild(isonim_dom.Node(container),
                                     isonim_dom.Node(logNode))
      store.requestRecordingHead()

    return proc() =
      if vm != nil: vm.dispose()
      if store != nil: store.dispose()
      if rootDisposer != nil: rootDisposer()
      container.innerHTML = ""

  if fixture == "transport-comparison":
    return mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
      let r = WebRenderer()
      let group = r.createElement("div")
      r.setAttribute(group, "data-ct-review-group", "debug-control-marks")
      r.setAttribute(group, "style",
        "display:flex;flex-direction:column;gap:0.875rem;padding:0.75rem;")
      discard isonim_dom.appendChild(isonim_dom.Node(container),
                                     isonim_dom.Node(group))

      proc mountRow(label, variant: string;
                    marks: openArray[ControlMark]): DebugControlsVM =
        let row = r.createElement("div")
        r.setAttribute(row, "data-ct-mark-variant", variant)
        r.setAttribute(row, "style",
          "display:flex;flex-direction:column;gap:0.375rem;")
        let caption = r.createElement("div")
        r.setAttribute(caption, "style",
          "font-size:0.75rem;opacity:0.8;letter-spacing:0.02em;")
        r.setTextContent(caption, label)
        discard isonim_dom.appendChild(isonim_dom.Node(row),
                                       isonim_dom.Node(caption))
        let menuBar = createHost(row, "div", "menu")
        r.setAttribute(menuBar, "style",
          "position:relative;inset:auto;width:100%;")
        let host = createHost(menuBar, "div", DebugControlsHostId)
        discard isonim_dom.appendChild(isonim_dom.Node(group),
                                       isonim_dom.Node(row))
        result = createDebugControlsVM(store)
        renderTopbar[WebRenderer, isonim_dom.Element](r, host, result)
        discard attachControlMarks(host, marks)

      let prodVm = mountRow("Production (noirstudio.dev / 1b898556)",
                            "production", ProductionControlMarks)
      let expVm = mountRow(
        "Experimental Transport Marks (1.1px stroke — StoryBook & IsoNim Editor)",
        "experimental", ExperimentalTransportControlMarks)
      return proc() =
        expVm.dispose()
        prodVm.dispose())

  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createDebugControlsVM(store)
    renderTopbar[WebRenderer, isonim_dom.Element](WebRenderer(),
      debugControlsHost(container), vm)
    return proc() = vm.dispose())

proc mountPointList(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createPointListVM(store)
    vm.applyPointList()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderPointListPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountSearch(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createSearchVM(store)
    if fixture != "empty":
      vm.applySearch()
      vm.setResults([
        SearchPanelResultEntry(label: "remaining_shield",
                               detail: "src/shield.nr:7",
                               shortcut: "text"),
        SearchPanelResultEntry(label: "calculate_remaining_shield_pct",
                               detail: "src/shield.nr:48",
                               shortcut: "symbol"),
        SearchPanelResultEntry(label: "src/shield.nr",
                               detail: "file result",
                               shortcut: "file"),
      ])
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderSearchPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountShell(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createShellVM(store)
    if fixture != "empty": vm.applyShell()
    mountIsoNimShell(container, vm)
    return proc() = vm.dispose())

proc mountTerminalOutput(container: isonim_dom.Element; fixture: string): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createTerminalOutputVM(store)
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
    mountIsoNimTerminalOutput(container, vm)
    return proc() = vm.dispose())

# ---------------------------------------------------------------------------
# Agent Harbor
# ---------------------------------------------------------------------------

proc storyOption(options, key: string): string =
  ## One `key=value` of a story's options (`;`-separated: what
  ## `storybook/stories/lib/csf.js` passes from the story's StoryBook
  ## globals, e.g. `moment=port-asks`); "" when absent.
  for part in options.split(';'):
    let eq = part.find('=')
    if eq > 0 and part[0 ..< eq].strip == key: return part[eq + 1 .. ^1].strip

proc documentBody(): isonim_dom.Element {.importjs: "(document.body)@".}

proc hostPlayback(surface, fixture: string): AhPlayback =
  ## A playback story's playback, on the browser's real clock; nil for any
  ## other story.
  if isPlaybackStory(surface, fixture): newAhPlayback(surface, fixture, newRealClock())
  else: nil

var shownPlayback: AhPlayback
  ## The playback whose bar is on the page (StoryBook shows one story at a
  ## time); nil when none is. The bar's presses act on it.

proc mountPlaybackChrome(pb: AhPlayback; options: string): DisposeProc =
  ## The story host's chrome under a playback story: the playback bar along
  ## the bottom of the canvas (`isonim_agent_harbor_playback_view.nim`),
  ## after opening the story at the moment its options name (the
  ## `moment` StoryBook global: `?id=<story>&globals=moment:<name>`).
  if pb.isNil: return proc() = discard
  pb.openAtMoment(storyOption(options, "moment"))
  shownPlayback = pb
  # A press on the bar is routed (Input-Routing-And-Keymaps.md §5.1): its
  # buttons carry their controls' operations, performed on the playback on
  # the page (`stories/dom_playback_presses`).
  routePlaybackPresses(proc(): AhPlayback = shownPlayback)
  var rootDisposer: proc()
  var bar: isonim_dom.Element
  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    bar = renderAgentHarborPlaybackBar[WebRenderer, isonim_dom.Element](WebRenderer(), pb)
    discard isonim_dom.appendChild(isonim_dom.Node(documentBody()), isonim_dom.Node(bar))
  return proc() =
    if shownPlayback == pb: shownPlayback = nil
    pb.dispose()
    if rootDisposer != nil: rootDisposer()
    if bar != nil: isonim_dom.remove(isonim_dom.Node(bar))

proc mountAgentHarborVM[T](container: isonim_dom.Element;
                           build: proc(): T;
                           mount: proc(container: isonim_dom.Element; vm: T);
                           pb: AhPlayback = nil; options = ""): DisposeProc =
  ## Builds a story's viewmodel in a reactive root and mounts its view; the
  ## dispose proc tears both down. A playback story (`pb`) also gets the
  ## host's playback chrome, opened at the moment `options` names.
  var rootDisposer: proc()
  var vm: T
  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    vm = build()
    mount(container, vm)
  let chrome = mountPlaybackChrome(pb, options)
  return proc() =
    chrome()
    if vm != nil: vm.dispose()
    if rootDisposer != nil: rootDisposer()
    container.innerHTML = ""

proc mountAgentHarborFleet(container: isonim_dom.Element;
                           fixture: string; options = ""): DisposeProc =
  ## The fleet panel over the viewmodel `createFleetStoryVM` builds for the
  ## story's fixture (`stories/agent_harbor_stories.nim` names them).
  let pb = hostPlayback("agent-harbor-fleet", fixture)
  mountAgentHarborVM(container,
    proc(): FleetSnapshotVM = createFleetStoryVM(fixture, pb),
    proc(host: isonim_dom.Element; vm: FleetSnapshotVM) =
      mountAgentHarborFleetPanel(host, vm), pb, options)

proc addAgentHarborPanelUnder(container: isonim_dom.Element; surface, fixture: string) =
  ## The panel under the caption bar where the story asks for one
  ## (`hasPanelUnderCaption`): the caption is fixed at the window's top, so
  ## the panel fills the window behind it (`.ah-story-panel-under`) and shows
  ## below it, where the bar's popup and menus drop.
  if hasPanelUnderCaption(surface, fixture):
    let panel = isonim_dom.createElement(isonim_dom.document, cstring"div")
    isonim_dom.setAttribute(panel, cstring"class", cstring"ah-story-panel-under")
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(panel))

proc mountAgentHarborSessionTabs(container: isonim_dom.Element;
                                 fixture: string; options = ""): DisposeProc =
  ## The strip as CodeTracer draws it: in the caption bar (`#menu`), above an
  ## empty working area (or a panel, `addAgentHarborPanelUnder`). Several
  ## lines let the bar grow.
  addAgentHarborPanelUnder(container, "agent-harbor-session-tabs", fixture)
  let caption = isonim_dom.createElement(isonim_dom.document, cstring"div")
  isonim_dom.setAttribute(caption, cstring"id", cstring"menu")
  isonim_dom.setAttribute(caption, cstring"class", cstring(
    "ah-tab-caption" & (if fixture.startsWith("multi-line") or fixture == "focused-initiative":
                          " ah-tab-caption-multiline" else: "")))
  discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(caption))
  let pb = hostPlayback("agent-harbor-session-tabs", fixture)
  mountAgentHarborVM(caption,
    proc(): SessionTabStripVM = createSessionTabsStoryVM(fixture, pb),
    proc(host: isonim_dom.Element; vm: SessionTabStripVM) =
      mountAgentHarborTabStrip(host, vm), pb, options)

proc mountAgentHarborInitiativeTabs(container: isonim_dom.Element;
                                    fixture: string; options = ""): DisposeProc =
  ## The tab bar with initiatives as tabs, in the caption bar; with a panel
  ## under the bar where the story asks for one (`addAgentHarborPanelUnder`).
  addAgentHarborPanelUnder(container, "agent-harbor-initiative-tabs", fixture)
  let caption = isonim_dom.createElement(isonim_dom.document, cstring"div")
  isonim_dom.setAttribute(caption, cstring"id", cstring"menu")
  isonim_dom.setAttribute(caption, cstring"class", cstring"ah-tab-caption")
  discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(caption))
  let pb = hostPlayback("agent-harbor-initiative-tabs", fixture)
  mountAgentHarborVM(caption,
    proc(): InitiativeTabStripVM = createInitiativeTabsStoryVM(fixture, pb),
    proc(host: isonim_dom.Element; vm: InitiativeTabStripVM) =
      mountAgentHarborInitiativeTabBar(host, vm), pb, options)

proc mountAgentHarborSessionList(container: isonim_dom.Element;
                                 fixture: string; options = ""): DisposeProc =
  let pb = hostPlayback("agent-harbor-session-list", fixture)
  mountAgentHarborVM(container,
    proc(): SessionTabStripVM = createSessionListStoryVM(fixture, pb),
    proc(host: isonim_dom.Element; vm: SessionTabStripVM) =
      mountAgentHarborSessionList(host, vm), pb, options)

proc mountAgentHarborInitiatives(container: isonim_dom.Element;
                                 fixture: string; options = ""): DisposeProc =
  let pb = hostPlayback("agent-harbor-initiatives", fixture)
  mountAgentHarborVM(container,
    proc(): InitiativesVM = createInitiativesStoryVM(fixture, pb),
    proc(host: isonim_dom.Element; vm: InitiativesVM) =
      mountAgentHarborInitiativesPanel(host, vm), pb, options)

proc mountAgentHarborProgress(container: isonim_dom.Element;
                              fixture: string; options = ""): DisposeProc =
  let pb = hostPlayback("agent-harbor-initiative-progress", fixture)
  mountAgentHarborVM(container,
    proc(): InitiativeProgressVM = createProgressStoryVM(fixture, pb),
    proc(host: isonim_dom.Element; vm: InitiativeProgressVM) =
      mountAgentHarborProgressPanel(host, vm), pb, options)

proc mountAgentHarborComposerStory(container: isonim_dom.Element;
                                   fixture: string): DisposeProc =
  ## The omnibox composer as CodeTracer draws it: in the caption bar
  ## (`#menu > #debug`, where the omnibox lives), its sheet dropping over the
  ## window under it -- the editor stopped at `src/shield.nr:7`, the window
  ## the composer's "In view" chips describe
  ## (`stories/agent_harbor_composer_stories.nim`).
  var disposers: seq[DisposeProc] = @[]
  # The story's whole window, the region the layout records name `surface`
  # (the GPUI view's root spans the window too).
  let story = createHost(container, "div", "ah-composer-story")
  isonim_dom.setAttribute(story, cstring"class", cstring"ah-composer-story")
  let window = createHost(story, "div", "ah-composer-window")
  isonim_dom.setAttribute(window, cstring"class", cstring"ah-composer-window")
  let panels = storyStackRow(window)
  disposers.add mountEditor(storyPanelStack(panels, StoryStopPath, "1 1 0"), "populated")
  let caption = createHost(story, "div", "menu")
  isonim_dom.setAttribute(caption, cstring"class", cstring"menu ah-composer-caption")
  let debug = createHost(caption, "div", "debug")
  isonim_dom.setAttribute(debug, cstring"class", cstring"ct-header")
  let host = createHost(debug, "div", "ah-composer-host")
  isonim_dom.setAttribute(host, cstring"class",
                          cstring"component-container command-container ah-composer-container")
  # Its presses and keys are routed (Input-Routing-And-Keymaps.md §5.1):
  # performed on the composer on the page (`stories/dom_composer_presses`).
  var shown: OmniboxComposerVM
  routeComposerPresses(proc(): OmniboxComposerVM = shown)
  disposers.add mountAgentHarborVM(host,
    proc(): OmniboxComposerVM =
      shown = createComposerStoryVM(fixture)
      shown,
    proc(h: isonim_dom.Element; vm: OmniboxComposerVM) =
      mountAgentHarborComposer(h, vm))
  return proc() =
    shown = nil
    for dispose in disposers: dispose()
    container.innerHTML = ""

proc mountAgentHarborResultsStory(container: isonim_dom.Element;
                                  fixture: string): DisposeProc =
  ## The omnibox's result commands as CodeTracer draws them: in the caption
  ## bar where the composer is, their sheet over the same window -- the
  ## editor stopped at `src/shield.nr:7`, whose program the SYMBOLS and
  ## PROGRAM TEXT rows are read from
  ## (`stories/agent_harbor_results_stories.nim`).
  var disposers: seq[DisposeProc] = @[]
  let story = createHost(container, "div", "ah-composer-story")
  isonim_dom.setAttribute(story, cstring"class", cstring"ah-composer-story ah-results-story")
  let window = createHost(story, "div", "ah-composer-window")
  isonim_dom.setAttribute(window, cstring"class", cstring"ah-composer-window")
  let panels = storyStackRow(window)
  disposers.add mountEditor(storyPanelStack(panels, StoryStopPath, "1 1 0"), "populated")
  let caption = createHost(story, "div", "menu")
  isonim_dom.setAttribute(caption, cstring"class", cstring"menu ah-composer-caption")
  let debug = createHost(caption, "div", "debug")
  isonim_dom.setAttribute(debug, cstring"class", cstring"ct-header")
  let host = createHost(debug, "div", "ah-results-host")
  isonim_dom.setAttribute(host, cstring"class",
                          cstring"component-container command-container ah-composer-container")
  # Its presses and keys are routed (Input-Routing-And-Keymaps.md §5.1):
  # performed on the results on the page (`stories/dom_results_presses`).
  var shown: ResultCommandsVM
  routeResultsPresses(proc(): ResultCommandsVM = shown)
  disposers.add mountAgentHarborVM(host,
    proc(): ResultCommandsVM =
      shown = createResultsStoryVM(fixture)
      shown,
    proc(h: isonim_dom.Element; vm: ResultCommandsVM) =
      mountAgentHarborResults(h, vm))
  return proc() =
    shown = nil
    for dispose in disposers: dispose()
    container.innerHTML = ""

proc mountAgentHarborPie(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## The progress pie's story (`isonim_agent_harbor_pie_view`): static data,
  ## no viewmodel.
  mountAgentHarborPieStory(container, fixture)
  return proc() = container.innerHTML = ""

var shownTimeline: SessionTimelineVM
  ## The session activity timeline on the page (StoryBook shows one story at
  ## a time); nil when none is. Its presses and keys act on it.

var shownSuggestion: SuggestedActionsVM
  ## The suggested-actions block on the page (nil when none is). Its presses
  ## act on it.

proc mountTimelineIn(host: isonim_dom.Element; vm: SessionTimelineVM;
                     tail: SuggestedActionsVM = nil;
                     linkPart: proc(part: LinePart): isonim_dom.Element = nil) =
  ## The timeline's view in `host`, with the suggested-actions block `tail`
  ## gives, if any, and an agent's message with links drawn by `linkPart`,
  ## if given; its presses and keys routed to the timeline and the block on
  ## the page (`stories/dom_activity_presses`,
  ## `stories/dom_suggested_actions_presses`).
  shownTimeline = vm
  routeActivityPresses(proc(): SessionTimelineVM = shownTimeline)
  if tail != nil:
    shownSuggestion = tail
    routeSuggestedActionsPresses(proc(): SuggestedActionsVM = shownSuggestion)
  mountAgentHarborSessionActivityPanel(host, vm, tail, linkPart)
  routeActivityKeys(toJs(host), proc(): SessionTimelineVM = shownTimeline)

proc traceLinkPart(ctx: AgentHarborTraceLinksContext):
    proc(part: LinePart): isonim_dom.Element =
  ## The trace-link view's renderer of a line part with links, over the
  ## pane's opener and host records `ctx`: what the session activity view
  ## draws an agent's message with links through (its `linkPart`).
  let c = ctx
  result = proc(part: LinePart): isonim_dom.Element =
    renderLinkedPart[WebRenderer, isonim_dom.Element](WebRenderer(), part, c)

proc heldEvents(source: AgentHarborDataSource; sessionId: string): int =
  ## How many of `sessionId`'s events `source` holds (-1 when it answers none).
  var held = -1
  source.loadSessionEvents(sessionId, proc(answer: DataResult[SessionEventHistory]) =
    if answer.ok: held = answer.value.rawEvents.len)
  held

proc mountActivityAgainstCards(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## The cardless timeline beside today's Agent Activity cards, over one
  ## session's events (`agent_harbor_activity_cards`): the timeline on the
  ## left, the cards CodeTracer's own Agent Activity panel draws on the
  ## right. The row carries what each half got (`data-ah-timeline-*`,
  ## `data-ah-cards-*`) and where they differ (`data-ah-against-problems`,
  ## `againstCardsProblems`), which the story's play check reads.
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let timeline = syntheticTimeline(fixture)
    let pair = newActivityAgainstCards(store, timeline.sessionId, timeline.events)
    let source = pair.timelineSource
    let vm = newSessionTimelineVM(source, timeline.sessionId)
    vm.load()
    vm.connection.val = connectionOf(fixture)
    let row = isonim_dom.createElement(isonim_dom.document, cstring"div")
    isonim_dom.setAttribute(row, cstring"class", cstring"ah-against-cards")
    let left = isonim_dom.createElement(isonim_dom.document, cstring"div")
    isonim_dom.setAttribute(left, cstring"class", cstring"ah-against-half ah-against-timeline")
    let right = isonim_dom.createElement(isonim_dom.document, cstring"div")
    isonim_dom.setAttribute(right, cstring"class", cstring"ah-against-half ah-against-card-feed")
    discard isonim_dom.appendChild(isonim_dom.Node(row), isonim_dom.Node(left))
    discard isonim_dom.appendChild(isonim_dom.Node(row), isonim_dom.Node(right))
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(row))
    mountTimelineIn(left, vm)
    let caption = isonim_dom.createElement(isonim_dom.document, cstring"div")
    isonim_dom.setAttribute(caption, cstring"class", cstring"ah-against-caption")
    isonim_dom.setAttribute(caption, cstring"data-ah-against-caption", cstring"")
    discard isonim_dom.appendChild(isonim_dom.Node(caption),
      isonim_dom.createTextNode(isonim_dom.document, cstring(AgainstCardsCaption)))
    discard isonim_dom.appendChild(isonim_dom.Node(right), isonim_dom.Node(caption))
    discard isonim_dom.appendChild(isonim_dom.Node(right), isonim_dom.Node(
      renderAgentActivityPanel[WebRenderer, isonim_dom.Element](WebRenderer(), pair.cards, 102,
        "storybook-agent-input-against-cards")))
    let entry = pair.entry
    for (k, v) in [("data-ah-timeline-session", vm.sessionId),
                   ("data-ah-timeline-events", $heldEvents(source, vm.sessionId)),
                   ("data-ah-cards-session", entry.sessionId),
                   ("data-ah-cards-events", $entry.events.len),
                   ("data-ah-against-problems",
                    pair.againstCardsProblems(vm, source).join("; "))]:
      isonim_dom.setAttribute(row, cstring(k), cstring(v))
    return proc() =
      if shownTimeline == vm: shownTimeline = nil
      vm.dispose()
      pair.cards.dispose())

proc mountAgentHarborSessionActivity(container: isonim_dom.Element;
                                     fixture: string; options = ""): DisposeProc =
  ## The session activity timeline over the viewmodel
  ## `createSessionActivityStoryVM` builds for the story's fixture; the
  ## comparison story draws it beside today's cards.
  ## Every story of it draws an agent's message with links through the
  ## trace-link view (`TimelineLink` shows one; CTF-P4), over the pane's
  ## opener: `TimelineLink`'s own, else one over the story's session.
  if fixture == "against-cards": return mountActivityAgainstCards(container, fixture)
  let pb = hostPlayback(SessionActivitySurface, fixture)
  var ctx: AgentHarborTraceLinksContext
  let dispose = mountAgentHarborVM(container,
    proc(): SessionTimelineVM =
      if fixture == TimelineLinkFixture:
        let story = createTraceLinksStory(fixture)
        ctx = story.context
        return story.timeline
      result = createSessionActivityStoryVM(fixture, pb)
      ctx = timelineLinkContext(sessionActivityStorySource(fixture, pb), result.sessionId),
    proc(host: isonim_dom.Element; vm: SessionTimelineVM) =
      mountTimelineIn(host, vm, linkPart = traceLinkPart(ctx)),
    pb, options)
  return proc() =
    shownTimeline = nil
    dispose()

proc mountAgentHarborSuggestedActions(container: isonim_dom.Element;
                                      fixture: string): DisposeProc =
  ## The drained-field session's timeline with the suggested-actions block
  ## at its end (`stories/agent_harbor_suggested_actions_stories.nim`): the
  ## block beneath the list while it waits, its record lines after the
  ## timeline's lines once decided.
  var rootDisposer: proc()
  var story: SuggestedActionsStory
  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    story = createSuggestedActionsStory(fixture)
    mountTimelineIn(container, story.timeline, story.suggestion)
  return proc() =
    if shownTimeline == story.timeline: shownTimeline = nil
    if shownSuggestion == story.suggestion: shownSuggestion = nil
    story.dispose()
    if rootDisposer != nil: rootDisposer()
    container.innerHTML = ""

var shownCenter: ControlCenterVM
  ## The control center on the page (StoryBook shows one story at a time):
  ## its presses and keys act on it (`stories/dom_control_center_presses`).

proc mountControlCenterIn(container: isonim_dom.Element; fixture: string;
                          options = "";
                          initiativesHeaderSlot: isonim_dom.Element = nil): DisposeProc =
  ## The control center over the viewmodel `createControlCenterStoryVM`
  ## builds for `fixture`, filling `container`. Its presses and keys are
  ## routed: the control center's own, and its launch form's (the
  ## composer's, `stories/dom_composer_presses`), on the control center on
  ## the page.
  let pb = hostPlayback(ControlCenterSurfaceName, fixture)
  routeControlCenterPresses(proc(): ControlCenterVM = shownCenter)
  routeComposerPresses(proc(): OmniboxComposerVM =
    if shownCenter.isNil: nil else: shownCenter.composer)
  let dispose = mountAgentHarborVM(container,
    proc(): ControlCenterVM =
      shownCenter = createControlCenterStoryVM(fixture, pb)
      shownCenter,
    proc(host: isonim_dom.Element; vm: ControlCenterVM) =
      mountAgentHarborControlCenter(host, vm, initiativesHeaderSlot), pb, options)
  return proc() =
    shownCenter = nil
    dispose()

proc mountAgentHarborControlCenterStory(container: isonim_dom.Element;
                                        fixture: string; options = ""): DisposeProc =
  ## The control center as a tab that fills the window
  ## (`.ah-control-center-story`): the whole canvas, less the playback bar's
  ## row under a playback story.
  let story = createHost(container, "div", "ah-control-center-story")
  isonim_dom.setAttribute(story, cstring"class", cstring(
    "ah-control-center-story" &
      (if isPlaybackStory(ControlCenterSurfaceName, fixture): " ah-story-above-playback" else: "")))
  let dispose = mountControlCenterIn(story, fixture, options)
  return proc() =
    dispose()
    container.innerHTML = ""

proc mountAgentHarborChanges(container: isonim_dom.Element;
                             fixture: string; options = ""): DisposeProc =
  ## The Changes panel over the viewmodel `createChangesStoryVM` builds for
  ## the story's fixture (`stories/agent_harbor_changes_inbox_stories.nim`).
  # Its keys are routed (`stories/dom_changes_inbox_keys`), on the panel
  # on the page.
  var shown: ChangesVM
  routeChangesKeys(proc(): ChangesVM = shown)
  result = mountAgentHarborVM(container,
    proc(): ChangesVM =
      shown = createChangesStoryVM(fixture)
      shown,
    proc(host: isonim_dom.Element; vm: ChangesVM) =
      mountAgentHarborChangesPanel(host, vm, changesStoryContext(fixture)))
  # The first frame shows what the keyboard is on, as GPUI's and the
  # terminal's do.
  keepInViewWhenLaidOut(cast[JsObject](container))

proc mountAgentHarborTests(container: isonim_dom.Element;
                           fixture: string; options = ""): DisposeProc =
  ## The Tests panel over the viewmodel `createTestsStoryVM` builds for the
  ## story's fixture (`stories/agent_harbor_tests_stories.nim`); its playback
  ## story gets the host's playback chrome. Its controls carry their
  ## operations, performed through the base keymap's pointer rows.
  installBaseElementRouting()
  let pb = hostPlayback("agent-harbor-tests", fixture)
  mountAgentHarborVM(container,
    proc(): TestRunsVM = createTestsStoryVM(fixture, pb),
    proc(host: isonim_dom.Element; vm: TestRunsVM) =
      mountAgentHarborTestsPanel(host, vm, testsStoryContext(fixture)),
    pb, options)

proc mountAgentHarborTraceLinks(container: isonim_dom.Element;
                                fixture: string; options = ""): DisposeProc =
  ## A session's timeline framed as the Agent Activity panel, its links and
  ## its test-run items drawn by the trace-link view, over the viewmodels
  ## `createTraceLinksStory` builds for the story's fixture.
  installBaseElementRouting()
  var ctx: AgentHarborTraceLinksContext
  mountAgentHarborVM(container,
    proc(): SessionTimelineVM =
      let story = createTraceLinksStory(fixture)
      ctx = story.context
      story.timeline,
    proc(host: isonim_dom.Element; vm: SessionTimelineVM) =
      mountAgentHarborTraceLinksPanel(host, vm, ctx))

proc mountAgentHarborInbox(container: isonim_dom.Element;
                           fixture: string; options = ""): DisposeProc =
  ## The Inbox panel; its playback story gets the host's playback chrome.
  let pb = hostPlayback("agent-harbor-inbox", fixture)
  let requests = StoryHostRequests()
  var shown: InboxVM
  routeInboxKeys(proc(): InboxVM = shown, nil)
  result = mountAgentHarborVM(container,
    proc(): InboxVM =
      shown = createInboxStoryVM(fixture, pb)
      shown,
    proc(host: isonim_dom.Element; vm: InboxVM) =
      mountAgentHarborInboxPanel(host, vm, inboxStoryContext(fixture, requests)),
    pb, options)
  # The first frame shows the item on screen, as GPUI's and the terminal's
  # do.
  keepInViewWhenLaidOut(cast[JsObject](container))

proc mountAgentHarborInboxItem(container: isonim_dom.Element;
                               fixture: string; options = ""): DisposeProc =
  ## One inbox item's page, as its session tab shows it.
  let requests = StoryHostRequests()
  var shown: InboxItemVM
  routeInboxKeys(nil, proc(): InboxItemVM = shown)
  mountAgentHarborVM(container,
    proc(): InboxItemVM =
      shown = createInboxItemStoryVM(fixture)
      shown,
    proc(host: isonim_dom.Element; page: InboxItemVM) =
      mountAgentHarborInboxItemPage(host, page, inboxItemStoryContext(fixture, requests)))

proc mountTestResults(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## The Test Results pane over a real `ct test run --events` capture (the
  ## Agent Harbor fixture set's first test run), folded through the pane's
  ## own `ingestEvent`, as the desktop host folds a finished suite run.
  var rootDisposer: proc()
  var vm: TestResultsVM
  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    vm = createTestResultsVM()
    if fixture != "empty":
      var runs: DataResult[seq[TestRunCapture]]
      newFixtureDataSource().loadTestRuns(
        proc(answer: DataResult[seq[TestRunCapture]]) = runs = answer)
      if runs.ok and runs.value.len > 0:
        vm.beginRun()
        for line in runs.value[0].runnerEventsJsonl.splitLines:
          if line.strip.len == 0: continue
          try:
            vm.ingestEvent(ct_test_contracts.eventFromJsonLine(line))
          except CatchableError:
            discard
        vm.endRun()
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderTestResultsPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
  return proc() =
    if vm != nil: vm.dispose()
    if rootDisposer != nil: rootDisposer()
    container.innerHTML = ""

proc renderStoryStatusBar(r: WebRenderer; container: isonim_dom.Element;
                          showNotifications: bool;
                          replayReadyToast = true): isonim_dom.Element =
  ## The status bar as the app has it (`footer > #status`, `renderStatusInto`),
  ## at the story's stopped location; answers `#status`. The bottom strip and
  ## the collapsed-icon zone are hosts inside it.
  let footerHost = isonim_dom.createElement(isonim_dom.document, cstring"footer")
  result = createHost(footerHost, "div", "status")
  discard isonim_dom.appendChild(isonim_dom.Node(container),
                                 isonim_dom.Node(footerHost))
  renderStatusInto(r, result, StatusShellModel(
    activeNotifications: (if replayReadyToast: @[
      StatusNotificationRecord(index: 0, kindClass: "info",
                               variantClass: "default",
                               text: "Replay ready", dismissible: true),
    ] else: @[]),
    base: StatusBaseModel(language: "Noir", encoding: "UTF-8",
                          processClass: "debug-status-ready",
                          processText: "ready",
                          locationText: StoryStopPath & ":" & $StoryStopLine,
                          locationTitle: StoryStopPath & ":" & $StoryStopLine),
  ))
  if showNotifications:
    # The notification history is the right sidebar's Notifications panel
    # (`renderNotificationHistory`), not part of the bar; shown beside it.
    let panelHost = createHost(container, "div", "notificationsComponent-0")
    renderNotificationHistoryInto(r, panelHost, NotificationHistoryModel(
      history: @[
        StatusNotificationRecord(index: 2, kindClass: "error",
                                 variantClass: "default",
                                 text: "Build failed: 2 errors",
                                 timeText: "10:42:07"),
        StatusNotificationRecord(index: 1, kindClass: "warning",
                                 variantClass: "default",
                                 text: "Trace is from an older recorder",
                                 timeText: "10:41:55"),
        StatusNotificationRecord(index: 0, kindClass: "info",
                                 variantClass: "default",
                                 text: "Replay ready", timeText: "10:41:50"),
      ]))

proc statusBarHost(container: isonim_dom.Element; id: string): isonim_dom.Element =
  ## A host the status bar rendered (the bottom strip, the collapsed-icon zone).
  result = isonim_dom.getElementById(isonim_dom.document, cstring(id))
  doAssert not isonim_dom.isNodeNil(isonim_dom.Node(result)),
    "the status bar has no #" & id

proc prependIn(parent: isonim_dom.Element; selector: cstring;
               child: isonim_dom.Element): bool {.importjs: """
  (function (p, s, c) {
    var at = p.querySelector(s);
    if (!at) return false;
    at.insertBefore(c, at.firstChild);
    return true;
  })(#, #, #)""".}

var shownGaze: GazeStatusVM
  ## The gaze mark on the page: its press and the pause key act on it.

proc mountAgentHarborStatusGaze(container: isonim_dom.Element;
                                fixture: string): DisposeProc =
  ## The window's status line (`renderStoryStatusBar`, the production status
  ## view at the story's stopped location, the one L7 draws) with the gaze
  ## mark at the start of its right-hand zone, under the control center as
  ## L7 shows it (`ControlCenter`'s story, its presses routed), so the mark
  ## is seen in the window it belongs to (manager note 167); the mark's
  ## tooltip names the key the base keymap binds to the pause
  ## (`gazePauseChord`).
  let story = createHost(container, "div", "ah-gaze-story")
  isonim_dom.setAttribute(story, cstring"class", cstring"ah-gaze-story")
  let work = createHost(story, "div", "ah-gaze-window")
  isonim_dom.setAttribute(work, cstring"class", cstring"ah-gaze-window")
  let center = mountControlCenterIn(work, "populated")
  let status = renderStoryStatusBar(WebRenderer(), story, false, replayReadyToast = false)
  let host = isonim_dom.createElement(isonim_dom.document, cstring"span")
  isonim_dom.setAttribute(host, cstring"class", cstring"ah-gaze-status-host")
  doAssert prependIn(status, cstring".status-right", host),
    "the status bar has no right-hand zone"
  routeGazePresses(proc(): GazeStatusVM = shownGaze)
  let dispose = mountAgentHarborVM(host,
    proc(): GazeStatusVM =
      shownGaze = createGazeStoryVM(fixture, gazePauseChord())
      shownGaze,
    proc(h: isonim_dom.Element; vm: GazeStatusVM) =
      mountAgentHarborGazeMark(h, vm))
  return proc() =
    shownGaze = nil
    dispose()
    center()
    container.innerHTML = ""

var shownProcesses: ProcessSwitcherVM
  ## The process switcher on the page: its presses and keys act on it.

proc windowInnerWidth(): int {.importjs: "(window.innerWidth | 0)".}

proc mountAgentHarborProcessSwitcherStory(container: isonim_dom.Element;
                                          fixture: string): DisposeProc =
  ## A multi-process recording's session tab with its process switcher, in
  ## the caption bar (`#menu`, where the application draws its session tabs,
  ## as the `session-tabs` story places them), beside a plain tab, over an
  ## empty working area. A narrow window (below 720px, the sidebar size)
  ## draws the first process and the active one before `+N`
  ## (`slotsFor`). The tab's tooltip names the keys the base keymap binds
  ## (`processChord`).
  let story = createHost(container, "div", "ah-ps-story")
  isonim_dom.setAttribute(story, cstring"class", cstring"ah-ps-story")
  let captionHost = createHost(story, "div", "menu")
  let work = createHost(story, "div", "ah-ps-window")
  isonim_dom.setAttribute(work, cstring"class", cstring"ah-ps-window")
  routeProcessSwitcherPresses(proc(): ProcessSwitcherVM = shownProcesses)
  let slots = slotsFor(windowInnerWidth() < 720)
  let dispose = mountAgentHarborVM(captionHost,
    proc(): ProcessSwitcherVM =
      shownProcesses = createProcessSwitcherStoryVM(fixture)
      shownProcesses,
    proc(h: isonim_dom.Element; vm: ProcessSwitcherVM) =
      mountAgentHarborProcessSwitcher(h, vm, OtherTabTitle, slots,
        processChord(ProcessNextOperation), processChord(ProcessPreviousOperation),
        processSwitcherPress()))
  return proc() =
    shownProcesses = nil
    dispose()
    container.innerHTML = ""

proc fillDebugCaptionBar(r: WebRenderer; menuHost: isonim_dom.Element;
                         sessions: seq[SessionTabRecord];
                         mountPalette: proc(host: isonim_dom.Element): DisposeProc = nil):
                           DisposeProc =
  ## The debugger window's caption bar, `#menu`, filled as the app fills it
  ## (`index.html`, `ui/menu.nim`): the menu shell (`renderMenuShellInto`)
  ## with its children in the app's order -- the navigation menu, the debug
  ## toolbar's host, the debug shell `#debug` and the session tabs -- then
  ## the toolbar (`ui/debug_toolbar.ensureDebugToolbar` -> `renderTopbar`),
  ## the debug shell's chrome and, in the omnibox's host, the command
  ## palette, closed (`requestDebugShellRender` -> `renderDebugChromeInto`,
  ## then the palette mounted into the host it made), or what `mountPalette`
  ## mounts there instead; and the session tabs (`renderSessionTabsInto`).
  ## With no `sessions` the session tabs' bar is left empty, for a frame
  ## that draws its sessions bar itself. The omnibox is centred because the
  ## toolbar and the tabs share the bar's free space either side of it
  ## (`menu_bar.styl`), so all three have to be there.
  renderMenuShellInto[WebRenderer, isonim_dom.Element](r, menuHost,
    storyMenuShellModel(active = false))
  result = mountWithStore(menuHost, proc(store: ReplayDataStore): DisposeProc =
    const paletteId = 3
    let toolbarVm = createDebugControlsVM(store)
    renderTopbar[WebRenderer, isonim_dom.Element](r,
      isonim_dom.getElementById(isonim_dom.document, cstring(DebugControlsHostId)),
      toolbarVm)
    renderDebugChromeInto(r,
      isonim_dom.getElementById(isonim_dom.document, cstring(DebugShellId)), paletteId)
    let paletteHost = isonim_dom.getElementById(isonim_dom.document,
      cstring(commandPaletteHostId(paletteId)))
    var disposePalette: DisposeProc
    if mountPalette != nil:
      disposePalette = mountPalette(paletteHost)
    else:
      let paletteVm = createCommandPaletteVM(store)
      mountIsoNimCommandPalettePanel(paletteHost, paletteVm)
      disposePalette = proc() = paletteVm.dispose()
    return proc() =
      disposePalette()
      toolbarVm.dispose())
  if sessions.len > 0:
    renderSessionTabsInto(r,
      isonim_dom.getElementById(isonim_dom.document, cstring"session-tab-bar"),
      sessions, 0)

proc mountCaptionBar(container: isonim_dom.Element; disposers: var seq[DisposeProc];
                     mountPalette: proc(host: isonim_dom.Element): DisposeProc = nil):
                       isonim_dom.Element =
  ## The caption bar `#menu` in `container`, filled by `fillDebugCaptionBar`
  ## with the session tabs' bar left empty, for the story windows that draw
  ## their sessions bar themselves (the layouts and the sessions bar
  ## frames). Its disposal is added to `disposers`.
  result = createHost(container, "div", "menu")
  isonim_dom.setAttribute(result, cstring"class", cstring"menu")
  disposers.add fillDebugCaptionBar(WebRenderer(), result, @[], mountPalette)

proc ctMountDebugCaptionBar*(menuHost: isonim_dom.Element): DisposeProc {.exportc.} =
  ## The debugger window's caption bar, drawn into `menuHost` (`#menu`) by
  ## the app's own views, for a frame some OTHER producer built:
  ## `storybook/stories/lib/surfaces.js`'s default debugging layout, which
  ## is the reference every renderer's story-parity capture is compared to.
  ##
  ## That frame used to transcribe the bar by hand, from the markup the app
  ## had before the bar moved to IsoNim: a `#debug.ct-header` row of
  ## fourteen buttons with a separator every five, holding the omnibox
  ## itself. None of the bar's rules (`menu_bar.styl`, scoped to
  ## `#isonim-debug-controls` and `.isonim-debug-controls`) reached it, so
  ## it drew every control as an outlined square, the logo under the first
  ## one and the omnibox squeezed against the buttons instead of centred.
  ## One session, as a window opened on one recording has.
  fillDebugCaptionBar(WebRenderer(), menuHost,
    @[SessionTabRecord(label: "noir-space-ship")])

proc mountDebugShell(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## The debugger window's shell as the app composes it (`index.html`,
  ## `ui/menu.nim`), around a replay stopped at `src/shield.nr:7`:
  ##
  ## - the caption bar `#menu` (`fillDebugCaptionBar`);
  ## - the panels area `#root-container > #auto-hide-layout-row > #ROOT >
  ##   #session-container-0`, beside its empty `#main`, with the editor on
  ##   the stopped line beside Variables and the call trace;
  ## - the status bar, `footer > #status`, in `#root-container` as the app
  ##   has it.
  let r = WebRenderer()
  var disposers: seq[DisposeProc] = @[]
  let menuHost = createHost(container, "div", "menu")
  isonim_dom.setAttribute(menuHost, cstring"class", cstring"menu")
  disposers.add fillDebugCaptionBar(r, menuHost, @[
    SessionTabRecord(label: "noir-space-ship"),
    SessionTabRecord(label: "sudoku"),
  ])

  let rootContainer = createHost(container, "div", "root-container")
  let layoutRow = createHost(rootContainer, "div", "auto-hide-layout-row")
  discard createHost(layoutRow, "div", "auto-hide-strip-left")
  let root = createHost(layoutRow, "div", "ROOT")
  let session = createHost(root, "div", "session-container-0")
  isonim_dom.setAttribute(session, cstring"class", cstring"session-container")
  # As `index.html` has it: an empty `section#main` in the session container,
  # with GoldenLayout's root its next child (`ui/layout.initLayout`). The
  # panels go beside `#main`, not into it: `#main` sets 1.25rem
  # (`shared_widgets.styl`), which in the app applies to nothing.
  discard createHost(session, "section", "main")
  discard createHost(layoutRow, "div", "auto-hide-strip-right")
  # GoldenLayout sizes these from the window in the app (`ui/layout.nim`);
  # here they fill the panels area with flex boxes instead. The session
  # container stays a block, as in the app, so the empty `#main` takes no
  # room beside the panels.
  isonim_dom.setAttribute(root, cstring"style", cstring(
    "display: flex; flex: 1 1 auto; width: 100%; height: 100%; " &
    "min-width: 0; min-height: 0"))
  isonim_dom.setAttribute(session, cstring"style", cstring(
    "flex: 1 1 auto; width: 100%; height: 100%; min-width: 0; min-height: 0"))
  let panels = storyStackRow(session)
  disposers.add mountEditor(storyPanelStack(panels, StoryStopPath, "1 1 0"), "populated")
  let side = storyStackRow(panels, column = true)
  isonim_dom.setStyleProperty(side, cstring"flex", cstring"0 0 34%")
  disposers.add mountState(storyPanelStack(side, "VARIABLES", "1 1 0"), "populated")
  disposers.add mountCalltrace(storyPanelStack(side, "CALLTRACE", "1 1 0"), "populated")
  # Without the "Replay ready" toast the status bar shows when a replay
  # opens: the window is past that moment.
  discard renderStoryStatusBar(r, rootContainer, false, replayReadyToast = false)
  return proc() =
    for dispose in disposers: dispose()
    container.innerHTML = ""

proc mountStructure(container: isonim_dom.Element; name, fixture: string): DisposeProc =
  let r = WebRenderer()
  case name
  of "session-tabs":
    # In the caption bar (`#menu`), where the application draws it: the
    # "+" takes its filled-disc treatment only there (session_tabs.styl
    # `#menu .session-tab-add`), and outside it drew as an outlined square.
    let captionHost = createHost(container, "div", "menu")
    appendRendered(captionHost, renderSessionTabsPanel[WebRenderer, isonim_dom.Element](r, @[
      SessionTabRecord(label: "noir-space-ship"),
      SessionTabRecord(label: "sudoku"),
    ], 0))
  of "menu-shell":
    let menuHost = createHost(container, "div", "menu")
    renderMenuShellInto[WebRenderer, isonim_dom.Element](r, menuHost,
      storyMenuShellModel(active = true))
  of "status-shell":
    discard renderStoryStatusBar(r, container, fixture == "history")
  of "auto-hide-bottom-strip":
    # The fixture renders the *live* bottom-strip view. It used to render
    # `isonim_auto_hide_bottom_tabs_view`, a second bottom-tabs renderer that
    # nothing but storybook imported — so storybook was showing a component
    # the app had stopped emitting, which is how ~48 spec locators against
    # its wrapper class stayed plausible while matching nothing. That module
    # has been retired (Value-Origin-Tracking milestone M47).
    #
    # Mounted through `renderAutoHideBottomStripInto` on a host carrying the
    # real `#auto-hide-bottom-strip` id, exactly as `ui/auto_hide.nim` does
    # it in the app — NOT by appending the bare panel. Every bottom-specific
    # rule in `styles/components/auto_hide.styl` is id-scoped
    # (`#auto-hide-bottom-strip .auto-hide-strip-tab`, `… -label`,
    # `… .active:first-child::before`), so a panel rendered without the id
    # inherits only the vertical side-strip styles and the story would show
    # something users never see — the same class of drift that made this
    # fixture worth fixing in the first place.
    #
    # And in the status bar, where the host lives in the app (`isonim_status_view`
    # renders it inside `#status-base`): the strip is centred across the bar,
    # positioned against it, so outside one it stood alone mid-frame.
    discard renderStoryStatusBar(r, container, false)
    renderAutoHideBottomStripInto(r, statusBarHost(container, BottomStripHostId), @[
      AutoHideBottomStripRecord(title: "Terminal Output", active: true),
      AutoHideBottomStripRecord(title: "Build", active: false),
    ])
  of "auto-hide-collapsed-icons":
    # In the status bar's collapsed-icon zone, as `ui/auto_hide.nim`
    # `requestCollapsedIconZoneRender` fills it.
    discard renderStoryStatusBar(r, container, false)
    renderAutoHideCollapsedIconsInto(r, statusBarHost(container, CollapsedIconZoneHostId), @[
      AutoHideCollapsedIconRecord(title: "Calltrace", icon: "C"),
      AutoHideCollapsedIconRecord(title: "Variables", icon: "V"),
    ])
  of "auto-hide-overlay-tabs":
    # Inside the overlay's body (`index.html` `#auto-hide-overlay-body`), between
    # the screen edge and the overlay's content, as `ui/auto_hide.nim`
    # `requestOverlaySideEdgeTabsRender` draws them; the content is the active
    # tab's panel.
    let body = createHost(container, "div", "auto-hide-overlay-body")
    isonim_dom.setAttribute(body, cstring"style",
      cstring"display:flex; flex:1; min-height:0; overflow:hidden; height:100%")
    let tabsHost = createHost(body, "div", "auto-hide-overlay-side-tabs")
    let contentHost = createHost(body, "div", "auto-hide-overlay-content")
    renderAutoHideOverlayTabsInto(r, tabsHost, @[
      AutoHideOverlayTabRecord(title: "Calltrace", active: true),
      AutoHideOverlayTabRecord(title: "Variables", active: false),
    ], true, " side-tabs-left")
    return mountCalltrace(contentHost, "populated")
  of "auto-hide-side-strip":
    # The left strip in the layout row beside `#ROOT`, as `ui/auto_hide.nim`
    # `requestAutoHideSideStripRender` fills `#auto-hide-strip-left`: its
    # rules (and the room `#ROOT` gives it) are written against that row.
    # The window's column: the row over the status bar. Collapsed, the strip
    # is a line and its panels are the status bar's collapsed icons, which is
    # how the app shows a collapsed edge (`requestCollapsedIconZoneRender`).
    let window = createHost(container, "div", "ct-story-window")
    isonim_dom.setAttribute(window, cstring"style",
      cstring"display:flex; flex-direction:column; height:100vh")
    let row = createHost(window, "div", "auto-hide-layout-row")
    let stripHost = createHost(row, "div", "auto-hide-strip-left")
    discard createHost(row, "div", "ROOT")
    let collapsed = fixture == "collapsed"
    renderAutoHideSideStripInto(r, stripHost, @[
      AutoHideSideStripRecord(title: "Calltrace", key: "calltrace", active: not collapsed),
      AutoHideSideStripRecord(title: "Variables", key: "state"),
    ], collapsed)
    discard renderStoryStatusBar(r, window, false)
    if collapsed:
      renderAutoHideCollapsedIconsInto(r, statusBarHost(window, CollapsedIconZoneHostId), @[
        AutoHideCollapsedIconRecord(title: "Calltrace", icon: "C"),
        AutoHideCollapsedIconRecord(title: "Variables", icon: "V"),
      ])
  else:
    let node = r.createElement("div")
    r.setAttribute(node, "class", "ct-storybook-missing")
    r.setTextContent(node, "No structure story registered for " & name)
    appendRendered(container, node)
  return proc() = container.innerHTML = ""

# ---------------------------------------------------------------------------
# Full-window layouts: the agentic surfaces in a whole CodeTracer window
# ---------------------------------------------------------------------------
#
# A story of the `agentic-window` surface is one moment of one invented
# project (`stories/layout_story_data.nim`, its fixture names the moment):
# the window as the app composes it (`index.html`: the caption bar `#menu`,
# `#root-container > #auto-hide-layout-row > #ROOT > #session-container-0`
# with its empty `#main`, the status bar `footer > #status`), with the
# moment's sessions where the story's `sessionsBar:` setting puts them
# (`layout_moments.layoutSessionsBarOf`): the Agent Harbor sessions bar in
# the status line or the top bar, or, for a moment whose sessions are a
# pane, no tabs in either bar; and the panels of the moment in GoldenLayout
# stacks beside `#main`. Every panel is a production IsoNim view over its
# viewmodel, fed by the moment's data, so the panels of one window tell the
# same story.

type
  LayoutBarKind = enum
    ## What a layout window's bars show of its sessions.
    lbNone = "none"
      ## Nothing: the sessions are a pane of the window (the Initiatives
      ## panel docked on the left, a sidebar list).
    lbPlain = "plain"
      ## CodeTracer's own session tabs, where the app has them in the caption
      ## bar (the control center's window, a tab of its own).
    lbInitiatives = "initiatives"
      ## The initiative tab bar, as the sessions bar.
    lbSessions = "sessions"
      ## The Agent Harbor session tabs, as the sessions bar.

  LayoutBar = object
    ## A layout window's sessions: what its bars show, and the setting that
    ## places the sessions bar (`layout_moments.layoutSessionsBarOf`).
    kind: LayoutBarKind
    setting: SessionsBarSetting

  StoryWindow = object
    session: isonim_dom.Element   ## `#session-container-0`, where panels go
    menu: isonim_dom.Element

var cachedStoryFixtureSource: FixtureDataSource
var cachedLayoutNowMsVal: int64 = -1

proc sharedFixtureDataSource(): FixtureDataSource =
  ## Cached read-only fixture data source so stories do not re-parse embedded
  ## JSON manifests on every layout mount.
  if cachedStoryFixtureSource.isNil:
    cachedStoryFixtureSource = newFixtureDataSource()
  cachedStoryFixtureSource

proc layoutNowMs(): int64 =
  ## The fixture set's clock, so the project ages like the other stories.
  if cachedLayoutNowMsVal < 0:
    let fixtures = sharedFixtureDataSource()
    cachedLayoutNowMsVal =
      if fixtures.capturedAtMs > 0: fixtures.capturedAtMs
      else: 1_762_300_000_000'i64
  cachedLayoutNowMsVal

proc layoutSource(moment: string): AgentHarborDataSource =
  let (snapshot, plans) = projectWorkingSet(moment, layoutNowMs())
  newSnapshotDataSource(snapshot, "invented project " & ProjectRepository, plans)

proc elementWidth(el: isonim_dom.Element): int {.importjs: "(#.getBoundingClientRect().width | 0)".}
proc elementHeight(el: isonim_dom.Element): int {.importjs: "(#.getBoundingClientRect().height | 0)".}
proc setCssVariable(el: isonim_dom.Element; name, value: cstring) {.importjs: "#.style.setProperty(#, #)".}
proc onWindowResize(cb: proc()) {.importjs: "window.addEventListener('resize', #)".}
proc offWindowResize(cb: proc()) {.importjs: "window.removeEventListener('resize', #)".}

proc firstChildElement(el: isonim_dom.Element): isonim_dom.Element {.importjs: "#.firstElementChild".}

proc parentElement(el: isonim_dom.Element): isonim_dom.Element {.importjs: "#.parentElement".}
proc querySelectorIn(el: isonim_dom.Element; selector: cstring): isonim_dom.Element {.importjs: "#.querySelector(#)".}
proc elementTop(el: isonim_dom.Element): int {.importjs: "(#.getBoundingClientRect().top | 0)".}
proc elementBottom(el: isonim_dom.Element): int {.importjs: "(#.getBoundingClientRect().bottom | 0)".}
proc windowInnerHeight(): int {.importjs: "(window.innerHeight | 0)".}
proc observeResize(el: isonim_dom.Element; cb: proc()): JsObject {.importjs: """
  (function (el, cb) { var o = new ResizeObserver(function () { cb(); }); o.observe(el); return o; })(#, #)""".}
proc disconnectObserver(o: JsObject) {.importjs: "#.disconnect()".}

type
  SessionsBarHost = object
    ## Where a window draws the Agent Harbor sessions bar.
    extents: isonim_dom.Element
      ## The element the bars' extents are set on, as the CSS variables its
      ## stylesheet lays the window out from (`followSessionsBar`).
    top: isonim_dom.Element
      ## The caption bar's parent: the top rows band goes in it, before the
      ## caption bar.
    menu: isonim_dom.Element
      ## The caption bar `#menu`.
    status: isonim_dom.Element
      ## The status bar `#status`: the bottom rows band goes after it.

proc barInboxGroupRecordOf(inbox: InboxVM): InboxGroupRecord =
  ## Tracked: the inbox group's record for a story window, from every
  ## front-end's state and words of it (`agent_harbor_sessions_bar_words`),
  ## as the desktop app's caption bar builds its own
  ## (`headless_app/agent_harbor_tab_records.inboxGroupRecord`, which the
  ## StoryBook bundle cannot import: its module reaches the app's embedded
  ## shell). A window receives keys, so the chords are named.
  if inbox.isNil or inbox.state.val != asReady: return
  let s = inboxGroupStateOf(inbox)
  InboxGroupRecord(shown: s.bellShown, muted: s.muted, badge: s.badge,
    badgeRole: s.badgeRole, prevEnabled: s.prevEnabled,
    nextEnabled: s.nextEnabled, autoOn: s.autoSwitchOn,
    bellTitle: bellTitle(inbox, chordsAvailable = true),
    prevTitle: prevTitle(InboxPreviousChord, available = true),
    nextTitle: nextTitle(InboxNextChord, available = true))

proc mountBarInboxGroup(r: WebRenderer; inbox: InboxVM;
                        onOpen: proc(sessionId: string) = nil): isonim_dom.Element =
  ## The window's inbox group as the caption bar draws it (`renderInboxGroup`
  ## over `barInboxGroupRecordOf`): the bell with the count, Previous, Next and
  ## the auto-switch mark, in a holder (`.ah-sb-group`) the sessions bar
  ## places on its line, or a pane puts in its head. Drawn again whenever
  ## the inbox moves. Previous and Next step the inbox; when a step asks for
  ## an item's session (`InboxVM.requests`), `onOpen` is given it, as the
  ## Inbox panel's host shows the session asked for. Call inside a reactive
  ## root.
  result = isonim_dom.createElement(isonim_dom.document, cstring"div")
  isonim_dom.setAttribute(result, cstring"class", cstring"ah-sb-group")
  let holder = result
  let target = inbox
  # A session is opened for the requests a press made: a story's own
  # Nexts, taken before it is shown, and their answers arriving after it is
  # drawn, open nothing.
  var pressed = false
  let callbacks = SessionTabsCallbacks(
    onInboxNext: proc() =
      pressed = true
      discard target.next(),
    onInboxPrevious: proc() =
      pressed = true
      discard target.prev())
  createRenderEffect proc() =
    let record = barInboxGroupRecordOf(target)
    r.clearChildren(holder)
    if record.shown:
      discard isonim_dom.appendChild(isonim_dom.Node(holder), isonim_dom.Node(
        renderInboxGroup[WebRenderer, isonim_dom.Element](r, record, callbacks)))
    isonim_dom.setAttribute(holder, cstring"data-ah-sb-group",
                            cstring(if record.shown: "shown" else: "pending"))
  if onOpen != nil:
    let before = untrack(proc(): int = target.requests.val)
    createRenderEffect proc() =
      if target.requests.val > before and pressed:
        onOpen(untrack(proc(): string = target.requestedSession.val))

proc placeSessionsBar(host: SessionsBarHost; setting: SessionsBarSetting;
                      line, rows: isonim_dom.Element) =
  ## Puts the sessions bar's line and its rows band where `setting` says:
  ##
  ## - `top`: the line where the caption bar has its session tabs, sharing
  ##   the bar's free space with the toolbar as they do, so the omnibox
  ##   stays centred; the rows above the caption bar's controls;
  ## - `bottom`: the line after the status line's own words, which keep
  ##   their width (the line takes what they leave), before its right-hand
  ##   zone; the rows below the status line.
  if setting.placement == sbpTop:
    let placeholder = isonim_dom.getElementById(isonim_dom.document,
                                                cstring(MenuShellSessionTabBarId))
    doAssert not isonim_dom.isNodeNil(isonim_dom.Node(placeholder)),
      "the caption bar has no session tab bar"
    discard isonim_dom.insertBefore(isonim_dom.Node(host.menu), isonim_dom.Node(line),
                                    isonim_dom.Node(placeholder))
    discard isonim_dom.removeChild(isonim_dom.Node(host.menu), isonim_dom.Node(placeholder))
    discard isonim_dom.insertBefore(isonim_dom.Node(host.top), isonim_dom.Node(rows),
                                    isonim_dom.Node(host.menu))
  else:
    let base = statusBarHost(host.status, StatusBaseId)
    let right = querySelectorIn(base, cstring":scope > .status-right")
    doAssert not isonim_dom.isNodeNil(isonim_dom.Node(right)),
      "the status bar has no right-hand zone"
    discard isonim_dom.insertBefore(isonim_dom.Node(base), isonim_dom.Node(line),
                                    isonim_dom.Node(right))
    discard isonim_dom.appendChild(isonim_dom.Node(parentElement(host.status)),
                                   isonim_dom.Node(rows))

proc measureSessionsBar(line, rows: isonim_dom.Element;
                        area, rowWidth: Signal[int];
                        group: isonim_dom.Element = nil;
                        groupWidth: Signal[int] = nil): proc() =
  ## Tells the bar the room it has where it was put: its line's width, and
  ## an extra row's (the band's width less the row's inset at either end);
  ## and, with a `group`, the inbox group's drawn width
  ## (`inboxGroupWidthPx`), which the fit takes off the line's room.
  result = proc() =
    if not group.isNil and not groupWidth.isNil:
      # Its width as drawn; while a line too narrow for it hides it, the
      # width it was last drawn at.
      let gw = inboxGroupWidthPx(group)
      if gw > 0 and gw != groupWidth.val: groupWidth.val = gw
    let w = elementWidth(line)
    if w != area.val: area.val = w
    let rw = max(0, elementWidth(rows) - 2 * SessionsBarRowInsetPx)
    if rw != rowWidth.val: rowWidth.val = rw

proc followSessionsBar(host: SessionsBarHost; setting: SessionsBarSetting;
                       rowsBand: isonim_dom.Element; measureBar: proc()): DisposeProc =
  ## Keeps the bar laid out for its room (`measureBar`) and the window laid
  ## out around the bars, once the bar is laid out and again when the
  ## window's size or its fonts move it: the rows band's height moves the
  ## caption bar down (`--ah-sb-top-rows`) or the status line up
  ## (`--ah-sb-bottom-rows`), and what lies between the bars starts under
  ## the caption bar's bottom (`--ah-sb-top-height`) and ends above the
  ## status line's top (`--status-bar-height`), set on `host.extents`. The
  ## rows change height when the fit moves a tab between them (a tab
  ## activated, the window resized); the bars follow.
  let base = statusBarHost(host.status, StatusBaseId)
  let followBars = proc() =
    let rowsHeight = if isonim_dom.isNodeNil(isonim_dom.Node(rowsBand)): 0
                     else: elementHeight(rowsBand)
    let topRows = if setting.placement == sbpTop: rowsHeight else: 0
    let bottomRows = if setting.placement == sbpBottom: rowsHeight else: 0
    setCssVariable(host.extents, cstring"--ah-sb-top-rows", cstring($topRows & "px"))
    setCssVariable(host.extents, cstring"--ah-sb-bottom-rows", cstring($bottomRows & "px"))
    setCssVariable(host.extents, cstring"--ah-sb-top-height",
                   cstring($elementBottom(host.menu) & "px"))
    setCssVariable(host.extents, cstring"--status-bar-height",
                   cstring($(windowInnerHeight() - elementTop(base)) & "px"))
  var live = true
  let measure = proc() =
    # A timer or a font arriving after the story was taken down measures
    # nothing.
    if not live: return
    if measureBar != nil: measureBar()
    followBars()
  measure()
  storySetTimeout(measure, 0)
  onWindowResize(measure)
  onFontsLoaded(measure)
  var observer: JsObject
  if not isonim_dom.isNodeNil(isonim_dom.Node(rowsBand)):
    observer = observeResize(rowsBand, followBars)
  return proc() =
    live = false
    if not observer.isNil: disconnectObserver(observer)
    offWindowResize(measure)

proc mountAgentHarborSessionsBar(container: isonim_dom.Element;
                                 fixture: string): DisposeProc =
  ## A sessions bar frame story (`stories/agent_harbor_sessions_bar_stories`):
  ## a whole window with an empty body -- the caption bar as the app has it
  ## (`mountCaptionBar`) and the status line (`renderStoryStatusBar`) -- with
  ## the Agent Harbor sessions bar where the story's setting puts it:
  ##
  ## - `top`: the bar's line in the caption bar where the app has its session
  ##   tabs, between the omnibox and the window buttons, and its rows band
  ##   above the caption bar's controls;
  ## - `bottom`: the line in the status line after its own words (before its
  ##   right-hand zone), and the rows band below the status line;
  ## - `panel`: no tabs in either bar; the sessions are the docked list on
  ##   the window's left.
  ##
  ## The bar's inbox group (`mountBarInboxGroup`, over the story's inbox) is
  ## last on the bar's line, right-aligned, and stays there when the tabs
  ## wrap; under `panel` it is in the docked list's head.
  ##
  ## As in the app, the caption bar is fixed at the window's top and the
  ## status line at its bottom; the rows band lies beyond each, so top rows
  ## move the caption bar down and bottom rows move the status line up, and
  ## the body keeps the room between the bars (`agent_harbor_sessions_bar.styl`,
  ## from the extents measured here). The bar's line and rows are measured
  ## where they are, and the view lays the tabs out for that room
  ## (`renderAgentHarborSessionsBar`), again when the window's size or its
  ## fonts move it. The frame carries the story's setting
  ## (`data-ah-sb-placement`, `data-ah-sb-overflow`), which the story's play
  ## check reads.
  let story = sessionsBarStoryOf(fixture)
  let setting = story.setting
  let r = WebRenderer()
  var disposers: seq[DisposeProc] = @[]
  let frame = createHost(container, "div", "ah-sb-frame")
  isonim_dom.setAttribute(frame, cstring"class", cstring"ah-sb-frame")
  for (k, v) in [("data-ah-sb-fixture", fixture),
                 ("data-ah-sb-placement", $setting.placement),
                 ("data-ah-sb-overflow", $setting.overflow)]:
    isonim_dom.setAttribute(frame, cstring(k), cstring(v))
  let top = createHost(frame, "div", "ah-sb-top")
  isonim_dom.setAttribute(top, cstring"class", cstring"ah-sb-top")
  let menu = mountCaptionBar(top, disposers)
  let body = createHost(frame, "div", "ah-sb-body")
  isonim_dom.setAttribute(body, cstring"class", cstring"ah-sb-body")
  let status = renderStoryStatusBar(r, frame, false, replayReadyToast = false)
  let host = SessionsBarHost(extents: frame, top: top, menu: menu, status: status)
  var rootDisposer: proc()
  var vms: SessionsBarStoryVMs
  var measureBar: proc()
  var rowsBand: isonim_dom.Element
  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    vms = createSessionsBarStoryVMs(fixture)
    let sessions = vms.sessions
    let group = mountBarInboxGroup(r, vms.inbox,
                                   proc(id: string) = discard sessions.activate(id))
    if setting.placement == sbpPanel:
      let dock = createHost(body, "div", "ah-sb-dock")
      isonim_dom.setAttribute(dock, cstring"class", cstring"ah-sb-dock")
      mountAgentHarborSessionList(dock, vms.sessions, headerSlot = group)
      return
    let area = createSignal(0)
    let rowWidth = createSignal(0)
    let groupWidth = createSignal(0)
    let nodes = renderAgentHarborSessionsBar[WebRenderer, isonim_dom.Element](
      r, vms.sessions, setting, area, rowWidth, group = group, groupWidth = groupWidth)
    placeSessionsBar(host, setting, nodes.line, nodes.rows)
    rowsBand = nodes.rows
    measureBar = measureSessionsBar(nodes.line, nodes.rows, area, rowWidth,
                                    group, groupWidth)
  let follow = followSessionsBar(host, setting, rowsBand, measureBar)
  return proc() =
    follow()
    if vms.sessions != nil: vms.sessions.dispose()
    if rootDisposer != nil: rootDisposer()
    for dispose in disposers: dispose()
    container.innerHTML = ""

proc mountLayoutSessionsBar(container: isonim_dom.Element; window: StoryWindow;
                            status: isonim_dom.Element; moment: string;
                            bar: LayoutBar; inbox: InboxVM;
                            prepare: proc(vm: InitiativeTabStripVM) = nil): DisposeProc =
  ## A layout window's sessions, as `bar` says: CodeTracer's own tabs in the
  ## caption bar, nothing in either bar, or the Agent Harbor sessions bar --
  ## the moment's session tabs (`renderAgentHarborSessionsBar`) or its
  ## initiative tab bar (`renderAgentHarborInitiativeSessionsBar`) -- placed
  ## as the frame stories place it (`placeSessionsBar`), over the moment's
  ## sessions, the session in view active. The window carries what it shows
  ## and its setting (`data-ah-sb-window`, `data-ah-sb-placement`,
  ## `data-ah-sb-overflow`), which the layouts' play check reads, and the
  ## bars' extents, which its stylesheet lays the window out from
  ## (`agent_harbor_sessions_bar.styl`). The sessions bar carries the
  ## window's inbox group (`mountBarInboxGroup` over `inbox`), last on its
  ## line; the initiative tab bar is drawn without its own Previous / Next
  ## controls, so the window has one pair, the group's.
  for (k, v) in [("data-ah-sb-window", $bar.kind),
                 ("data-ah-sb-placement", $bar.setting.placement),
                 ("data-ah-sb-overflow", $bar.setting.overflow)]:
    isonim_dom.setAttribute(container, cstring(k), cstring(v))
  let r = WebRenderer()
  case bar.kind
  of lbNone:
    return proc() = discard
  of lbPlain:
    renderSessionTabsInto(r,
      isonim_dom.getElementById(isonim_dom.document, cstring(MenuShellSessionTabBarId)), @[
        SessionTabRecord(label: "Control Center"),
        SessionTabRecord(label: ProjectRepository),
      ], 0)
    return proc() = discard
  of lbInitiatives, lbSessions:
    discard
  let setting = bar.setting
  let host = SessionsBarHost(extents: container, top: container, menu: window.menu,
                             status: status)
  var rootDisposer: proc()
  var disposeVm: proc()
  var nodes: SessionsBarNodes[isonim_dom.Element]
  var measureBar: proc()
  var strip: isonim_dom.Element
  var setStripWidth: proc(w: int)
  var group: isonim_dom.Element
  var groupWidth: Signal[int]
  createRoot proc(disposeRoot: proc()) =
    rootDisposer = disposeRoot
    let area = createSignal(0)
    let rowWidth = createSignal(0)
    groupWidth = createSignal(0)
    var openSession: proc(id: string)
    group = mountBarInboxGroup(r, inbox, proc(id: string) =
      if openSession != nil: openSession(id))
    if bar.kind == lbSessions:
      let vm = newSessionTabStripVM(layoutSource(moment), tsmSingleLine,
                                    tabStripSessionPolicy())
      vm.load()
      # The session in view is the moment's (the conversation it shows).
      discard vm.activate(projectConversation(moment).sessionId)
      if moment == "top-bar-one-row": vm.overflowOpen.val = true
      openSession = proc(id: string) = discard vm.activate(id)
      nodes = renderAgentHarborSessionsBar[WebRenderer, isonim_dom.Element](
        r, vm, setting, area, rowWidth, group = group, groupWidth = groupWidth)
      disposeVm = proc() = vm.dispose()
    else:
      let vm = newInitiativeTabStripVM(layoutSource(moment))
      vm.load()
      for initiativeId in [ShieldInitiative, RunnersInitiative]:
        let recordings = projectRecordings(initiativeId, moment)
        vm.setRecordings(initiativeId, recordings, recordings[0].id)
      if prepare != nil: prepare(vm)
      openSession = proc(id: string) = discard vm.showSession(id)
      let tabBar = renderAgentHarborInitiativeTabBar[WebRenderer, isonim_dom.Element](
        r, vm, inboxToolbar = false)
      nodes = renderAgentHarborInitiativeSessionsBar[WebRenderer, isonim_dom.Element](
        r, vm, setting, area, rowWidth, tabBar, group = group, groupWidth = groupWidth)
      # The initiative bar has the caption's session tab bar's id; at the
      # bottom the caption keeps its own empty bar (so the omnibox stays
      # centred), without the id.
      if setting.placement == sbpBottom:
        isonim_dom.removeAttribute(isonim_dom.getElementById(isonim_dom.document,
                                     cstring(MenuShellSessionTabBarId)), cstring"id")
      strip = firstChildElement(tabBar)
      setStripWidth = proc(w: int) =
        if w != vm.stripWidth.val: vm.stripWidth.val = w
      disposeVm = proc() = vm.dispose()
    placeSessionsBar(host, setting, nodes.line, nodes.rows)
    measureBar = measureSessionsBar(nodes.line, nodes.rows, area, rowWidth,
                                    group, groupWidth)
  # The initiative bar decides which of its tabs fit from its own width,
  # wherever the fit put it: told again whenever its box changes.
  var stripObserver: JsObject
  if not isonim_dom.isNodeNil(isonim_dom.Node(strip)):
    let measureStrip = proc() =
      let w = elementWidth(strip)
      if w > 0: setStripWidth(w)
    stripObserver = observeResize(strip, measureStrip)
  let follow = followSessionsBar(host, setting, nodes.rows, measureBar)
  return proc() =
    follow()
    if not stripObserver.isNil: disconnectObserver(stripObserver)
    if disposeVm != nil: disposeVm()
    if rootDisposer != nil: rootDisposer()

proc mountStoryWindow(container: isonim_dom.Element; moment: string;
                      bar: LayoutBar; inbox: InboxVM; disposers: var seq[DisposeProc];
                      prepare: proc(vm: InitiativeTabStripVM) = nil): StoryWindow =
  ## The window around the moment's panels: the caption bar (navigation
  ## menu, debug toolbar, omnibox), the panels area (answered:
  ## `#session-container-0`) and the status bar, stopped where every story's
  ## replay is, with the moment's sessions where `bar` puts them
  ## (`mountLayoutSessionsBar`).
  let r = WebRenderer()
  # L12: the omnibox open as the composer, the composer of
  # `ComposerTyping`: the instruction routed to the session in view, citing
  # the file and the replay position. Every other moment: the omnibox closed.
  var composer: proc(paletteHost: isonim_dom.Element): DisposeProc = nil
  if moment == "omnibox-routing":
    composer = proc(paletteHost: isonim_dom.Element): DisposeProc =
      isonim_dom.setAttribute(paletteHost, cstring"class",
        cstring(DebugCommandPaletteHostClass & " ah-composer-container"))
      var composerRoot: proc()
      var composerVm: OmniboxComposerVM
      createRoot proc(dispose: proc()) =
        composerRoot = dispose
        composerVm = createComposerStoryVM("typing")
        mountAgentHarborComposer(paletteHost, composerVm)
      return proc() =
        if composerVm != nil: composerVm.dispose()
        if composerRoot != nil: composerRoot()
  result.menu = mountCaptionBar(container, disposers, composer)

  let rootContainer = createHost(container, "div", "root-container")
  let layoutRow = createHost(rootContainer, "div", "auto-hide-layout-row")
  discard createHost(layoutRow, "div", "auto-hide-strip-left")
  let root = createHost(layoutRow, "div", "ROOT")
  result.session = createHost(root, "div", "session-container-0")
  isonim_dom.setAttribute(result.session, cstring"class", cstring"session-container")
  # `#main` empty, the panels beside it, as `mountDebugShell` explains.
  discard createHost(result.session, "section", "main")
  discard createHost(layoutRow, "div", "auto-hide-strip-right")
  isonim_dom.setAttribute(root, cstring"style", cstring(
    "display: flex; flex: 1 1 auto; width: 100%; height: 100%; " &
    "min-width: 0; min-height: 0"))
  isonim_dom.setAttribute(result.session, cstring"style", cstring(
    "flex: 1 1 auto; width: 100%; height: 100%; min-width: 0; min-height: 0"))
  let status = renderStoryStatusBar(r, rootContainer, false, replayReadyToast = false)
  disposers.add mountLayoutSessionsBar(container, result, status, moment, bar, inbox,
                                       prepare)

proc mountLayoutActivity(container: isonim_dom.Element; moment: string): DisposeProc =
  ## The Agent Activity pane on the session the moment has in view.
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createAgentActivityVM(store)
    let conversation = projectConversation(moment)
    vm.setSessionKey(conversation.sessionId)
    vm.setMessages(conversation.messages)
    vm.setBranchState(conversation.branch, ["main", conversation.branch])
    vm.setSelectedModel(conversation.model)
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderAgentActivityPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm, 101,
        "storybook-agent-input")))
    return proc() = vm.dispose())

proc mountLayoutSuggestedActions(container: isonim_dom.Element): DisposeProc =
  ## L3's Agent Activity: the drained-field session's timeline with the
  ## agent's suggested UI action in the block at its end, the story of
  ## `SuggestedActionsOne` (`stories/agent_harbor_suggested_actions_stories`).
  mountAgentHarborSuggestedActions(container, "one")

proc mountLayoutTests(container: isonim_dom.Element; moment: string): DisposeProc =
  ## Test Results over the moment's run, folded through the pane's own
  ## `ingestEvent`; a remote run still streaming stays in flight.
  var rootDisposer: proc()
  var vm: TestResultsVM
  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    vm = createTestResultsVM()
    vm.setCatalog(projectTestCatalog())
    let run = projectTestEvents(moment)
    vm.beginRun()
    for event in run.events: vm.ingestEvent(event)
    if run.finished: vm.endRun()
    if moment == "remote-test-triage":
      for event in run.events:
        if event.kind == tekFailure: vm.selectTest(event.testId)
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderTestResultsPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
  return proc() =
    if vm != nil: vm.dispose()
    if rootDisposer != nil: rootDisposer()
    container.innerHTML = ""

proc mountLayoutBuild(container: isonim_dom.Element): DisposeProc =
  ## The Build pane on the operator's failing `nargo test` run.
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createBuildVM(store)
    vm.setCommand("nargo test")
    for line in projectFailingTestRun():
      vm.appendLine(storyLine(line.raw, line.isStdout,
        if line.error: blsError elif line.warning: blsWarning
        elif line.isStdout and line.raw.startsWith("$"): blsInfo else: blsNone,
        line.path, line.line))
    vm.appendProblem(BuildProblemLine(severity: blsError, path: "src/tests.nr",
      line: 9, col: 5, message: "Failed assertion: \"the shield never goes below zero\""))
    vm.setCode(1)
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderBuildPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountLayoutSessionList(container: isonim_dom.Element; moment: string;
                            mode = tsmSidebar;
                            headerSlot: isonim_dom.Element = nil): DisposeProc =
  ## The sessions as a sidebar list, grouped by initiative (the initiatives
  ## tree: each initiative a node over its sessions), the moment's session in
  ## view.
  mountAgentHarborVM(container,
    proc(): SessionTabStripVM =
      var policy = tabStripSessionPolicy()
      policy.order = soAttention
      result = newSessionTabStripVM(layoutSource(moment), mode, policy)
      result.load()
      discard result.activate(projectConversation(moment).sessionId),
    proc(host: isonim_dom.Element; vm: SessionTabStripVM) =
      mountAgentHarborSessionList(host, vm, headerSlot = headerSlot))

proc mountLayoutInitiatives(container: isonim_dom.Element; moment: string;
                            headerSlot: isonim_dom.Element = nil): DisposeProc =
  mountAgentHarborVM(container,
    proc(): InitiativesVM =
      result = newInitiativesVM(layoutSource(moment))
      result.load()
      result.select(ShieldInitiative),
    proc(host: isonim_dom.Element; vm: InitiativesVM) =
      mountAgentHarborInitiativesPanel(host, vm, headerSlot = headerSlot))

proc mountLayoutProgress(container: isonim_dom.Element; moment, initiativeId: string): DisposeProc =
  mountAgentHarborVM(container,
    proc(): InitiativeProgressVM =
      result = newInitiativeProgressVM(layoutSource(moment), initiativeId)
      result.load(),
    proc(host: isonim_dom.Element; vm: InitiativeProgressVM) =
      mountAgentHarborProgressPanel(host, vm))

proc stack(parent: isonim_dom.Element; title, flex: string): isonim_dom.Element =
  storyPanelStack(parent, title, flex)

proc column(parent: isonim_dom.Element; flex: string): isonim_dom.Element =
  result = storyStackRow(parent, column = true)
  isonim_dom.setStyleProperty(result, cstring"flex", cstring(flex))

const VariablesSideFlex = "0 0 max(24%, 22.5rem)"
  ## The column Variables and the call trace share beside a layout's editor:
  ## a quarter of the window, and never less than the Variables pane's
  ## widest row needs. A variable's name is never cut (only its value gives
  ## up width), so `shield_regen_percentage:10 Field` and its history toggle
  ## need about 22rem; at 1440px a quarter is 344px and the row ran 10px past
  ## the pane, its toggle cut at the edge. Wider windows keep their quarter.

proc mountReplayEditor(container: isonim_dom.Element): DisposeProc =
  ## A layout's editor: the replay of a recording made before the clamp (the
  ## failing `shield_never_negative`, the drained field, the macOS run of the
  ## negative field), so it shows `src/shield.nr` as that recording has it,
  ## `calculate_damage` returning the bare `damage` at line 34 -- the line the
  ## clamp session says it is replacing while it works. The clamp itself is
  ## seen only where it is reviewed (the Deep Review's diff); no moment has
  ## it landed in the checkout the recordings came from. The stopped values
  ## (pass 2: `mass` 200, `damage` 2000) are the same in both revisions, as
  ## the hit does not reach the clamp.
  mountEditor(container, "populated", storyShieldSourceBefore())

proc mountDebugPanels(row: isonim_dom.Element; disposers: var seq[DisposeProc];
                      sideFlex = "0 0 28%") =
  ## The debugging core every debugging moment shares: the editor on the
  ## stopped line, Variables and the call trace beside it.
  disposers.add mountReplayEditor(stack(row, StoryStopPath, "1 1 0"))
  let side = column(row, sideFlex)
  disposers.add mountState(stack(side, "VARIABLES", "1 1 0"), "populated")
  disposers.add mountCalltrace(stack(side, "CALLTRACE", "1 1 0"), "populated")

proc mountAgenticWindow(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## One moment of the project in a whole window, its sessions bar at the
  ## default placement or, for a top-bar variant (`<moment>+top`), in the
  ## top bar; see the section comment.
  let moment = layoutMomentOf(fixture).moment
  var disposers: seq[DisposeProc] = @[]
  # The moments that review or route one session's work show the sessions
  # as tabs (L2, L8, L10 and L12 on one line with the rest behind `+N`,
  # L10 with that menu open; L11 on rows); the
  # control center's window has CodeTracer's own tabs; the Initiatives
  # panel and the sidebar list are panes; the rest show their sessions by
  # initiative.
  let bar = LayoutBar(setting: layoutSessionsBarOf(fixture), kind: case moment
    of "review-agent-change", "agent-delivers-review", "top-bar-one-row",
       "top-bar-rows", "omnibox-routing": lbSessions
    of "control-center": lbPlain
    of "harbor-arrangement", "session-sidebar": lbNone
    else: lbInitiatives)
  let prepare = proc(vm: InitiativeTabStripVM) =
    case moment
    of "initiatives-popup":
      vm.popupId.val = ShieldInitiative
      vm.elsewhereOpen.val = true
    of "needs-input":
      # Next taken: the first waiting session, the drained-field test's
      # question, came into view inside its initiative's tab.
      discard vm.showSession(DrainedTestSession)
    of "inbox-next":
      discard vm.showSession(MacTimeoutSession)
    of "remote-test-runs", "remote-test-triage":
      discard vm.showSession(RemoteRunSession)
      if moment == "remote-test-triage":
        discard vm.selectRecording(RunnersInitiative, "rec-negative-macos")
    else:
      discard vm.showSession(ClampSession)
  # The window's inbox, which its inbox group reads: in the sessions bar,
  # or in the head of the pane its sessions are (L4's and L7's Initiatives
  # panel, L9's session list). L13 has auto-switch on, so its group shows
  # the mark.
  var inboxRoot: proc()
  var inbox: InboxVM
  createRoot proc(dispose: proc()) =
    inboxRoot = dispose
    inbox = sessionsBarInboxOf(autoSwitch = moment == "inbox-next")
  disposers.add proc() = inboxRoot()
  var paneGroup: isonim_dom.Element
  if bar.kind in {lbNone, lbPlain}:
    createRoot proc(dispose: proc()) =
      disposers.add dispose
      paneGroup = mountBarInboxGroup(WebRenderer(), inbox)
  let window = mountStoryWindow(container, moment, bar, inbox, disposers, prepare)
  let row = storyStackRow(window.session)
  case moment
  of "debug-failing-test":
    let left = column(row, "1 1 0")
    disposers.add mountReplayEditor(stack(left, StoryStopPath, "1 1 0"))
    disposers.add mountLayoutBuild(stack(left, "BUILD", "0 0 34%"))
    let side = column(row, VariablesSideFlex)
    disposers.add mountState(stack(side, "VARIABLES", "1 1 0"), "populated")
    disposers.add mountCalltrace(stack(side, "CALLTRACE", "1 1 0"), "populated")
    disposers.add mountLayoutActivity(stack(row, "Agent Activity", "0 0 28%"), moment)
  of "review-agent-change":
    disposers.add mountDeepReview(row, "populated")
    let side = column(row, "0 0 30%")
    disposers.add mountLayoutTests(stack(side, "Test Results", "1 1 0"), moment)
    disposers.add mountCalltrace(stack(side, "CALLTRACE", "1 1 0"), "populated")
  of "needs-input":
    # The drained-field session as its timeline, the agent's suggested UI
    # action waiting in the block at its end (CTF-P2c step 3), where the
    # Agent Activity pane's permission card stood in for it.
    mountDebugPanels(row, disposers, VariablesSideFlex)
    disposers.add mountLayoutSuggestedActions(stack(row, "Agent Activity", "0 0 30%"))
  of "inbox-next":
    mountDebugPanels(row, disposers, VariablesSideFlex)
    disposers.add mountLayoutActivity(stack(row, "Agent Activity", "0 0 30%"), moment)
  of "harbor-arrangement":
    disposers.add mountLayoutInitiatives(stack(row, "Initiatives", "0 0 22rem"), moment,
                                         headerSlot = paneGroup)
    disposers.add mountLayoutActivity(stack(row, "Agent Activity", "0 0 24%"), moment)
    disposers.add mountDeepReview(column(row, "1 1 0"), "populated", vcsFlex = "0 0 18rem")
  of "remote-test-runs":
    # The progress panel shows its milestones' counts whole (the views'
    # cut rule leaves `.ah-milestone-meta` to CSS on the understanding that
    # the panel is wide enough for it): 28% holds the current milestone's
    # "CURRENT 1/3 deliverables · Tests: 1 passing, 2 pending" at a laptop's
    # 1440px.
    disposers.add mountLayoutTests(stack(row, "Test Results", "1 1 0"), moment)
    disposers.add mountLayoutActivity(stack(row, "Agent Activity", "0 0 31%"), moment)
    disposers.add mountLayoutProgress(stack(row, "Initiative Progress", "0 0 28%"),
                                      moment, RunnersInitiative)
  of "remote-test-triage":
    let left = column(row, "1 1 0")
    disposers.add mountReplayEditor(stack(left, StoryStopPath, "1 1 0"))
    disposers.add mountLayoutTests(stack(left, "Test Results", "0 0 38%"), moment)
    let side = column(row, VariablesSideFlex)
    disposers.add mountState(stack(side, "VARIABLES", "1 1 0"), "populated")
    disposers.add mountCalltrace(stack(side, "CALLTRACE", "1 1 0"), "populated")
    disposers.add mountLayoutActivity(stack(row, "Agent Activity", "0 0 28%"), moment)
  of "initiatives-popup":
    mountDebugPanels(row, disposers)
  of "control-center":
    # The control center itself (CTF-P2c step 4), the tab the caption bar
    # shows active, filling the session area: the story `ControlCenter`,
    # over the same moment of the project.
    let tab = createHost(row, "div", "ah-control-center-tab")
    isonim_dom.setAttribute(tab, cstring"class", cstring"ah-control-center-tab")
    disposers.add mountControlCenterIn(tab, "populated",
                                       initiativesHeaderSlot = paneGroup)
  of "agent-delivers-review":
    disposers.add mountLayoutActivity(stack(row, "Agent Activity", "0 0 30%"), moment)
    let review = column(row, "1 1 0")
    disposers.add mountDeepReview(review, "populated", vcsFlex = "0 0 22rem")
    disposers.add mountLayoutTests(stack(review, "Test Results", "0 0 30%"), moment)
  of "session-sidebar":
    disposers.add mountLayoutSessionList(stack(row, "Sessions", "0 0 19rem"), moment,
                                         headerSlot = paneGroup)
    mountDebugPanels(row, disposers)
  of "top-bar-one-row", "top-bar-rows", "omnibox-routing":
    mountDebugPanels(row, disposers, VariablesSideFlex)
    disposers.add mountLayoutActivity(stack(row, "Agent Activity", "0 0 28%"), moment)
  else:
    # A moment added to `LayoutScenarios` without an arrangement here would
    # draw a window with no panels; refuse it instead.
    raise newException(ValueError, "no panels arranged for layout moment " & moment)
  return proc() =
    for i in countdown(disposers.high, 0): disposers[i]()
    container.innerHTML = ""

# ---------------------------------------------------------------------------
# Noir design-iteration stories: Flow If Expressions, LiveDiff, Agent Activity,
# and full-screen Noir workbench layouts.
# ---------------------------------------------------------------------------

var noirStoryMountSeq = 0

proc nextNoirStoryScope(): int =
  inc noirStoryMountSeq
  noirStoryMountSeq

proc noirCreateMonacoEditor(host: isonim_dom.Element; options: JsObject): MonacoEditor
  {.importjs: "monaco.editor.create(#, #)".}

proc noirDisposeMonacoEditor(editor: MonacoEditor)
  {.importjs: "(function(e){ if (e && typeof e.dispose === 'function') e.dispose(); })(#)".}

proc noirBindStepMouseDown(btn: dom.Node; onStep: proc()) {.importjs: """
  (function(el, cb) {
    if (!el) return;
    el.addEventListener('mousedown', function(e) {
      e.preventDefault();
      e.stopPropagation();
      cb();
    });
  })(#, #)
""".}

proc noirCreateStepButton(label, klass: string; enabled: bool; onStep: proc()): dom.Node =
  result = dom.document.createElement(cstring"button")
  result.setAttribute(cstring"type", cstring"button")
  result.setAttribute(cstring"class", cstring("review-flow-step " & klass))
  result.appendChild(dom.document.createTextNode(cstring(label)))
  if not enabled:
    result.setAttribute(cstring"disabled", cstring"disabled")
  else:
    let handler = onStep
    noirBindStepMouseDown(result, handler)

proc noirInvocationZoneDom(scope: int; zone: ReviewInvocationZone;
                           onStep: proc(functionKey: string; delta: int)): dom.Node =
  result = dom.document.createElement(cstring"div")
  result.setAttribute(cstring"class",
    cstring"flow-view-zone review-flow-selector review-invocation-selector")
  result.setAttribute(cstring"id",
    cstring("review-invocation-selector-" & $scope & "-" & zone.functionKey))
  result.setAttribute(cstring"data-function", cstring(zone.functionKey))
  result.setAttribute(cstring"data-ordinal", cstring($zone.ordinal))
  result.setAttribute(cstring"data-total", cstring($zone.total))
  let fnKey = zone.functionKey
  let stepCb = onStep
  result.appendChild(noirCreateStepButton("‹", "review-invocation-prev", zone.canStepBack(),
    proc() = stepCb(fnKey, -1)))
  let lbl = dom.document.createElement(cstring"span")
  lbl.setAttribute(cstring"class", cstring"review-flow-label review-invocation-label")
  lbl.appendChild(dom.document.createTextNode(cstring(invocationSelectorLabel(zone))))
  result.appendChild(lbl)
  result.appendChild(noirCreateStepButton("›", "review-invocation-next", zone.canStepForward(),
    proc() = stepCb(fnKey, 1)))

proc noirLoopZoneDom(scope: int; zone: ReviewLoopZone;
                     onStep: proc(functionKey: string; loopIndex, delta: int)): dom.Node =
  result = dom.document.createElement(cstring"div")
  result.setAttribute(cstring"class",
    cstring"flow-view-zone review-flow-selector review-loop-selector")
  result.setAttribute(cstring"id",
    cstring("review-loop-selector-" & $scope & "-" & zone.functionKey & "-" & $zone.loopIndex))
  result.setAttribute(cstring"data-function", cstring(zone.functionKey))
  result.setAttribute(cstring"data-loop", cstring($zone.loopIndex))
  result.setAttribute(cstring"data-iteration", cstring($zone.iteration))
  result.setAttribute(cstring"data-total", cstring($zone.total))
  let fnKey = zone.functionKey
  let lpIdx = zone.loopIndex
  let stepCb = onStep
  result.appendChild(noirCreateStepButton("‹", "review-loop-prev", zone.canStepBack(),
    proc() = stepCb(fnKey, lpIdx, -1)))
  let lbl = dom.document.createElement(cstring"span")
  lbl.setAttribute(cstring"class", cstring"review-flow-label review-loop-label")
  lbl.appendChild(dom.document.createTextNode(cstring(loopSelectorLabel(zone))))
  result.appendChild(lbl)
  result.appendChild(noirCreateStepButton("›", "review-loop-next", zone.canStepForward(),
    proc() = stepCb(fnKey, lpIdx, 1)))

proc noirPlanDecorationsFor(file: ct.DeepReviewFileData; doc: DiffDocument;
                            branchesByKey: Table[string, seq[AdaptedBranchInfo]]):
    seq[ReviewFlowDecoration] =
  result = @[]
  for plan in reviewDisplayedPlansOf(file, 0, doc):
    let brKey = file.path & ":" & plan.functionKey & ":" & $plan.executionIndex
    let branches = branchesByKey.getOrDefault(brKey, @[])
    let iters = reviewLoopIterationsOf(plan)
    result.add(planLiveDiffFlowDecorations(doc, 0, plan, iters, branches))

proc buildIfLoopControlDom(
    afterLn, stepCount, curIt, maxIt: int;
    scenePath, fnKey: string; lpIdx: int;
    getCur: proc(fk: string; li: int): int;
    onUpdate: proc(flash, fromSlider: bool)): dom.Node =
  ## Closure-safe helper reading live `getCur` so repeated `<` / `>` clicks work
  ## cleanly IN PLACE without rebuilding the ViewZone or destroying `noUiSlider`.
  let p = scenePath
  let fk = fnKey
  let li = lpIdx
  let ci = curIt
  let mi = maxIt
  let cb = onUpdate
  let gc = getCur
  cast[dom.Node](renderFlowLoopControl[WebRenderer, isonim_dom.Element](
    WebRenderer(),
    FlowLoopControl(
      position: afterLn + 1,
      stepCount: stepCount,
      live: true,
      iteration: ci,
      allIterations: mi,
      canBack: ci > 0,
      canForward: ci < mi),
    @[],
    FlowLoopControlHandlers(
      onBack: proc(inp: FlowInput) =
        inp.prevent = true; inp.stop = true
        setReviewLoopIteration(p, fk, li, max(0, gc(fk, li) - 1))
        cb(true, false),
      onForward: proc(inp: FlowInput) =
        inp.prevent = true; inp.stop = true
        setReviewLoopIteration(p, fk, li, min(mi, gc(fk, li) + 1))
        cb(true, false),
      onCommit: proc(it: int; viaBlur: bool) =
        setReviewLoopIteration(p, fk, li, clamp(it, 0, mi))
        cb(true, false))))

proc attachIfLoopSlider(
    sliderTrackNode: dom.Node; maxIt, curIt: int;
    scenePath, fnKey: string; lpIdx: int;
    onUpdate: proc(flash, fromSlider: bool)) =
  let p = scenePath
  let fk = fnKey
  let li = lpIdx
  let mi = maxIt
  let cb = onUpdate
  discard ensureFlowLoopSliderWhenLaidOut(sliderTrackNode, mi, curIt, proc(it: int) =
    setReviewLoopIteration(p, fk, li, clamp(it, 0, mi))
    cb(true, true))

proc mountNoirFlowIfExpressions(container: isonim_dom.Element; fixture: string;
                                folding: bool = true): DisposeProc =
  ## Production Omniscience editor view rendering per-condition inline highlights
  ## (`.flow-cond-true`, `.flow-cond-false`, `.flow-cond-skipped`, `.line-flow-skip`)
  ## and shipped inline `.ct-omni-value` chips on the SAME line beside the code
  ## (never separate lines and never LiveDiff's invocation selector row), over
  ## EITHER Monaco (`*-monaco`) OR `SharedEditor` (`*-shared`).
  let isShared = fixture.endsWith("-shared")
  let baseFixture =
    if isShared: fixture[0 ..< fixture.len - "-shared".len]
    elif fixture.endsWith("-monaco"): fixture[0 ..< fixture.len - "-monaco".len]
    else: fixture
  let scene = noirFlowIfScene(baseFixture)
  let scope = nextNoirStoryScope()
  const IfEditorFontSize = DefaultEditorFontSize
  const IfEditorLineHeight = 24
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createEditorVM(store)
    vm.setCursor(scene.stopLine, 5)
    let surfaceWrap = dom.document.createElement(cstring"div")
    surfaceWrap.setAttribute(cstring"class",
      cstring"ct-flow-editor-surface ct-omni-if-surface")
    surfaceWrap.setAttribute(cstring"style", cstring"width:100%;height:100%")
    discard isonim_dom.appendChild(isonim_dom.Node(container), cast[isonim_dom.Node](surfaceWrap))
    let host = mountIsoNimEditor(cast[isonim_dom.Element](surfaceWrap), vm, scope, scene.path, false, 0)
    isonim_dom.setAttribute(host, cstring"data-story-pending",
      cstring(if isShared: "shared-editor" else: "monaco"))
    isonim_dom.setAttribute(host, cstring"data-editor-backend",
      cstring(if isShared: "shared-editor" else: "monaco"))
    var disposed = false
    var editor: MonacoEditor = nil
    var sharedEd: SharedEditor = nil
    var model: js = nil
    var flowCollection: js = nil
    var widgets: seq[js] = @[]
    var selectorZoneIds: seq[int] = @[]
    var activeSliders: seq[dom.Node] = @[]
    var liveIfLoops: seq[tuple[fnKey: string, lpIdx, maxIt: int, ctrlNode, sliderNode: dom.Node]] = @[]
    var tracker = initFlowValueChangeTracker("noir-omni-" & $scope)
    let sourceLines = scene.source.splitLines()
    var localOpts = getDefaultOmniscienceOptions()
    localOpts.valueFilter = fvdfBeforeAndAfter
    localOpts.labelAlignment = olaAfterCode
    surfaceWrap.setAttribute(cstring"data-label-alignment", cstring"after-code")
    surfaceWrap.setAttribute(cstring"data-flow-filter", cstring"both")

    proc clearBands() =
      if editor.isNil: return
      for w in widgets: editor.udRemoveContentWidget(w)
      widgets = @[]

    proc clearSelectors() =
      for sNode in activeSliders:
        destroyFlowLoopSlider(sNode)
      activeSliders = @[]
      liveIfLoops = @[]
      if editor.isNil: return
      for z in selectorZoneIds: editor.udRemoveViewZone(z)
      selectorZoneIds = @[]

    proc currentIfLoopIter(fk: string; li: int): int =
      for z in reviewLoopZonesOf(scene.file, 0, scene.doc):
        if z.functionKey == fk and z.loopIndex == li:
          return clamp(z.iteration, 0, max(0, z.total - 1))
      0

    proc repaintFlow(flashChanges: bool; fromSlider: bool = false) =
      if disposed or editor.isNil: return
      surfaceWrap.setAttribute(cstring"data-label-alignment",
        cstring(if localOpts.labelAlignment == olaAlignedColumn: "aligned-column" else: "after-code"))
      surfaceWrap.setAttribute(cstring"data-flow-filter",
        cstring(case localOpts.valueFilter
                of fvdfBefore: "before"
                of fvdfAfter: "after"
                of fvdfBeforeAndAfter: "both"))
      let decs = noirPlanDecorationsFor(scene.file, scene.doc, scene.branchesByKey)
      var monacoDecs = monacoFlowDecorations(decs)
      monacoDecs.add(js{
        range: js{
          startLineNumber: scene.stopLine, startColumn: 1,
          endLineNumber: scene.stopLine, endColumn: 1,
        },
        options: js{
          isWholeLine: true,
          className: cstring(executionLineClass(scene.stopLine)),
          marginClassName: cstring"ct-gutter-exec-row",
        },
      })
      let jsDecs = monacoDecs.toJs
      if flowCollection.isNil:
        flowCollection = editor.udCreateDecorationsCollection(jsDecs)
      else:
        flowCollection.udCollectionSet(jsDecs)

      clearBands()
      let anns = reviewValueAnnotationsOf(scene.file, 0, scene.doc, high(int16).int)
      let changed =
        if flashChanges:
          collectLiveDiffChangedChips(tracker, scene.path, anns)
        else:
          discard collectLiveDiffChangedChips(tracker, scene.path, anns)
          initHashSet[tuple[sourceLine: int, name: string]]()

      let contentW = max(520, int(editor.udContentWidth()))
      let cw = editor.reviewCharWidthPx(IfEditorFontSize)
      # Compute a gentle soft rail from normal body lines so aligned-column mode
      # never pushes every other line's chips off the right edge!
      var softMaxPx = 0
      let softLimitPx = int(float(contentW) * 0.56)
      for a in anns:
        if a.modelLine > 0:
          let px = int(editor.udMaxLineOffset(@[a.modelLine]))
          if px <= softLimitPx and px > softMaxPx:
            softMaxPx = px
      let softRailPx = min(max(220, softMaxPx + 14), softLimitPx)

      for ann in anns:
        if ann.modelLine <= 0 or ann.values.len == 0: continue
        let lineEndPx = int(editor.udMaxLineOffset(@[ann.modelLine]))
        var estChipsW = 0
        for ch in ann.values:
          estChipsW += int(float(ch.name.len + ch.text.len + 2) * (cw * 0.86)) + 24
        let availRight = contentW - 18
        var rowLeftPx =
          if localOpts.labelAlignment == olaAlignedColumn:
            max(lineEndPx + 14, softRailPx)
          else:
            lineEndPx + 14
        if rowLeftPx + estChipsW > availRight:
          rowLeftPx = max(lineEndPx + 14, availRight - estChipsW)
        # Skip chips only if even right after code they literally cannot fit
        if rowLeftPx >= availRight - 36: continue

        let hostDiv = dom.document.createElement(cstring"div")
        hostDiv.setAttribute(cstring"class", cstring"ct-omni-default-widget-host")
        let rowDiv = dom.document.createElement(cstring"div")
        rowDiv.setAttribute(cstring"class", cstring"ct-omni-default-row")
        rowDiv.setAttribute(cstring"style",
          cstring("margin-left:" & $rowLeftPx & "px"))
        rowDiv.setAttribute(cstring"data-label-left-px", cstring($rowLeftPx))

        for cIdx, ch in ann.values:
          let isChanged = (ann.sourceLine, ch.name) in changed
          let arrowPos = ch.text.find(" => ")
          let isMutation = arrowPos >= 0
          let rawBefore = if isMutation: ch.text[0 ..< arrowPos] else: ch.text
          let rawAfter = if isMutation: ch.text[arrowPos + 4 .. ^1] else: ch.text
          let (chipMode, bTxt, aTxt) =
            case localOpts.valueFilter
            of fvdfBefore: (fvmBefore, rawBefore, "")
            of fvdfAfter: (fvmAfter, "", rawAfter)
            of fvdfBeforeAndAfter:
              if isMutation: (fvmBeforeAndAfter, rawBefore, rawAfter)
              else: (fvmBefore, rawBefore, "")
          let boxes = planFlowValueChip(
            flowMode = "parallel",
            mode = chipMode,
            index = cIdx,
            stepCount = scope * 1000 + ann.modelLine,
            name = ch.name,
            beforeText = bTxt,
            afterText = aTxt)
          let chipNode = renderFlowVariableChip[WebRenderer, isonim_dom.Element](
            WebRenderer(),
            flowMode = "parallel",
            name = ch.name,
            boxes = boxes,
            iteration = 0,
            showName = true,
            viewMore = ch.truncated,
            style = @[],
            handlers = FlowChipHandlers())
          let chipEl = cast[dom.Element](chipNode)
          var cls = "ct-omni-value ct-flow-ed-chip"
          if isChanged: cls &= " ct-omni-value-changed"
          chipEl.setAttribute(cstring"class", cstring(cls))
          rowDiv.appendChild(chipEl)

        hostDiv.appendChild(rowDiv)
        let wid = udContentWidget(
          cstring("ct-omni-if-" & $scope & "-" & $ann.modelLine),
          hostDiv, ann.modelLine)
        editor.udAddContentWidget(wid)
        widgets.add(wid)

      let curLoopZones = reviewLoopZonesOf(scene.file, 0, scene.doc)
      if liveIfLoops.len == curLoopZones.len and liveIfLoops.len > 0:
        # Update mounted loop controls & sliders IN PLACE — zero ViewZone
        # tear-down and zero `noUiSlider` flickering while dragging!
        for entry in liveIfLoops:
          let curIt = currentIfLoopIter(entry.fnKey, entry.lpIdx)
          fdmSyncLoopControlInPlace(entry.ctrlNode, entry.sliderNode, curIt,
                                    entry.maxIt, updateSlider = not fromSlider)
      else:
        clearSelectors()
        let zoneHeight = 30
        for lpZone in curLoopZones:
          let afterLn = lpZone.afterLineNumber
          let fnKey = lpZone.functionKey
          let lpIdx = lpZone.loopIndex
          let maxIt = max(0, lpZone.total - 1)
          let curIt = clamp(lpZone.iteration, 0, maxIt)
          let zoneEl = dom.document.createElement(cstring"div")
          zoneEl.setAttribute(cstring"class", cstring"flow-view-zone ct-flow-loop-hdr-zone")
          appendIndentGuidesToZone(editor, zoneEl, afterLn, sourceLines,
                                   tabSize = 4, fontSize = IfEditorFontSize)

          # Align the loop control & slider directly with the `for` loop line's
          # indentation, matching `Omniscience` (`flow_display_modes_editor.nim`).
          let loopLn = min(sourceLines.len, max(1, afterLn + 1))
          var leadingSpaces = 0
          if loopLn >= 1 and loopLn <= sourceLines.len:
            for ch in sourceLines[loopLn - 1]:
              if ch == ' ': inc leadingSpaces
              elif ch == '\t': leadingSpaces += 4
              else: break
          let indentPx = max(14, int(float(leadingSpaces) * cw))

          let ctrlWrap = dom.document.createElement(cstring"div")
          ctrlWrap.setAttribute(cstring"class", cstring"ct-flow-loop-hdr-controls")
          ctrlWrap.setAttribute(cstring"style", cstring("left:" & $indentPx & "px"))
          let ctrlNode = buildIfLoopControlDom(
            afterLn, scope * 100 + lpIdx, curIt, maxIt, scene.path, fnKey, lpIdx,
            currentIfLoopIter, repaintFlow)
          ctrlWrap.appendChild(ctrlNode)

          let sliderW = min(220, max(120, contentW - indentPx - 260))
          let sliderHost = dom.document.createElement(cstring"div")
          sliderHost.setAttribute(cstring"class", cstring"ct-flow-loop-hdr-slider-host is-inline-slider")
          sliderHost.setAttribute(cstring"style", cstring("width:" & $sliderW & "px"))
          let sliderContainer = flowLoopSliderContainerDom(
            cstring("ct-omni-if-slider-" & $scope & "-" & $lpIdx), "")
          let sliderTrackNode = sliderContainer.firstChild
          sliderHost.appendChild(sliderContainer)
          ctrlWrap.appendChild(sliderHost)
          zoneEl.appendChild(ctrlWrap)

          selectorZoneIds.add(editor.udAddViewZone(js{
            afterLineNumber: afterLn,
            heightInPx: zoneHeight,
            domNode: zoneEl,
          }))
          activeSliders.add(sliderTrackNode)
          liveIfLoops.add((fnKey, lpIdx, maxIt, ctrlNode, sliderTrackNode))
          attachIfLoopSlider(sliderTrackNode, maxIt, curIt, scene.path, fnKey, lpIdx, repaintFlow)

      if not sharedEd.isNil:
        sharedEd.render()

    let ctxMenu = attachOmniscienceContextMenu(
      surface = surfaceWrap,
      getOptions = proc(): OmniscienceEditorOptions = localOpts,
      setOptions = proc(nextOpts: OmniscienceEditorOptions) =
        localOpts = nextOpts,
      includeModeSelector = false,
      onChanged = proc() = repaintFlow(flashChanges = false))

    proc bootIfEditor() =
      if disposed: return
      clearReviewFlowSelections()
      if baseFixture != "compound":
        setReviewLoopIteration(scene.path, "settle_batch", 1, 1)
      let theme = monacoThemeFor(storyAppTheme())
      let language = editorLanguageForPath(scene.path, "rust")
      let stopLn = scene.stopLine
      var effectiveFolding = folding
      {.emit: ["""
        (function () {
          if (typeof document !== 'undefined' && document.documentElement) {
            var f = document.documentElement.getAttribute('data-ct-folding');
            if (f === 'off') """, effectiveFolding, """ = false;
            else if (f === 'on') """, effectiveFolding, """ = true;
          }
        })();
      """].}
      let foldCtrl = cstring(if effectiveFolding: "always" else: "never")
      if isShared:
        let isDark = theme != CodeTracerWhiteTheme
        let options = js{
          value: cstring(scene.source),
          language: cstring(language),
          readOnly: true,
          theme: cstring(theme),
          tabSize: 4,
          fontSize: IfEditorFontSize,
          lineHeight: IfEditorLineHeight,
          fontFamily: cstring(CodeFontFamily),
          renderLineHighlight: cstring"none",
          folding: effectiveFolding,
          showFoldingControls: foldCtrl,
          glyphMargin: false,
          guides: js{ indentation: true },
          lineNumbersMinChars: 4,
          lineDecorationsWidth: lineDecorationsWidthPx(IfEditorFontSize),
          lineNumbers: (proc(line: int): cstring =
            editorGutterLineHtml(cstring($line), executionLine = line == stopLn)),
        }
        sharedEd = sharedSurfaceIn(
          cast[JsObject](host), options, scene.path,
          IfEditorFontSize, CodeFontFamily, isDark)
        let stopOff = sharedEd.lineStartOffset(max(0, stopLn - 1))
        sharedEd.setSelectionOffsets(stopOff, stopOff)
        editor = cast[MonacoEditor](facadeOf(sharedEd))
        sharedEd.render()
      else:
        try:
          defineCodeTracerMonacoThemes()
        except:
          console.error(cstring("Noir Omniscience story could not define Monaco themes: " &
                                getCurrentExceptionMsg()))
        setStoryMonacoTheme(cstring(theme))
        model = udCreateModel(cstring(scene.source), cstring(language))
        let options = js{
          model: model,
          readOnly: true,
          domReadOnly: true,
          theme: cstring(theme),
          automaticLayout: true,
          folding: effectiveFolding,
          showFoldingControls: foldCtrl,
          fontSize: IfEditorFontSize,
          lineHeight: IfEditorLineHeight,
          fontFamily: cstring(CodeFontFamily),
          fontLigatures: true,
          minimap: js{ enabled: false },
          renderLineHighlight: cstring"none",
          glyphMargin: false,
          scrollBeyondLastLine: false,
          smoothScrolling: false,
          renderOverviewRuler: false,
          contextmenu: false,
          padding: js{ top: 8, bottom: 20 },
          lineNumbersMinChars: 4,
          lineDecorationsWidth: lineDecorationsWidthPx(IfEditorFontSize),
          lineNumbers: (proc(line: int): cstring =
            editorGutterLineHtml(cstring($line), executionLine = line == stopLn)),
        }
        editor = noirCreateMonacoEditor(host, options)
        installMonacoGutterSeparator(cast[JsObject](editor))
      storySetTimeout(proc() =
        if disposed: return
        repaintFlow(flashChanges = false)
        afterNextFrame(proc() =
          if not disposed:
            isonim_dom.removeAttribute(host, cstring"data-story-pending")), 0)

    if isShared:
      whenStoryEditorFontsLoaded(IfEditorFontSize, cstring(CodeFontFamily), bootIfEditor)
    else:
      whenStoryMonacoLoaded(proc() = whenStoryEditorFontsLoaded(
          IfEditorFontSize, cstring(CodeFontFamily), bootIfEditor))

    return proc() =
      disposed = true
      ctxMenu.dispose()
      clearBands()
      clearSelectors()
      if not editor.isNil: noirDisposeMonacoEditor(editor)
      if not model.isNil: udDisposeModel(model)
      clearReviewFlowSelections()
      vm.dispose())

proc mountNoirLiveDiff(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## Production `LiveDiff` (`renderUnifiedDiffTab` + Monaco inline diff editor)
  ## over Noir `src/settlement.nr` using the shared 3-mode Omniscience renderer
  ## (`Default` | `Inline` | `Timeline`), right-click Omniscience context menu,
  ## harmonious forest-tinted surfaces over green added lines, live
  ## `‹ check_solvency: call 1 / 2 ›` <-> `call 2 / 2` switching, shipped loop
  ## sliders, per-condition highlights, untaken arm dimming, and calm pulse.
  let dataset =
    if fixture == "video-values-below": noirVideoLiveDiffDataset()
    else: noirLiveDiffDataset()
  let scope = nextNoirStoryScope()
  let hostId = "unifiedDiffEditor-noir-" & $scope
  let initialOrdinal = if fixture in ["call-2", "inline", "timeline"]: 1 else: 0
  var omniOpts = getDefaultOmniscienceOptions()
  if fixture == "inline":
    omniOpts.displayMode = odmInline
  elif fixture == "timeline":
    omniOpts.displayMode = odmTimeline
  var rootDisposer: proc()
  var diffVm: VCSVM
  createRoot proc(dispose: proc()) =
    rootDisposer = dispose
    diffVm = createVCSVM()
    diffVm.setDeepReviewMode(true)
    diffVm.setUnifiedDiff(true, [dataset.row])
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderUnifiedDiffTab[WebRenderer, isonim_dom.Element](
        WebRenderer(), diffVm, hostId)))

  var disposed = false
  var diffEditor: js = nil
  var originalModel: js = nil
  var modifiedModel: js = nil
  var flowCollection: js = nil
  var inlineFlowCollection: js = nil
  var widgets: seq[js] = @[]
  var valueZoneIds: seq[int] = @[]
  var selectorZoneIds: seq[int] = @[]
  var ctxDispose: proc() = nil
  var scrollDisp: JsObject = nil
  var tracker = initFlowValueChangeTracker("noir-livediff-" & $scope)

  isonim_dom.setAttribute(container, cstring"data-story-pending", cstring"monaco")
  whenStoryMonacoLoaded(proc() = whenStoryEditorFontsLoaded(
      DefaultEditorFontSize, cstring(CodeFontFamily), proc() =
    if disposed: return
    try:
      defineCodeTracerMonacoThemes()
    except:
      console.error(cstring("Noir LiveDiff story could not define Monaco themes: " &
                            getCurrentExceptionMsg()))
    clearReviewFlowSelections()
    let pair = diffPairFor(diffVm)
    let doc = pair.modified
    let theme = monacoThemeFor(storyAppTheme())
    setStoryMonacoTheme(cstring(theme))
    diffEditor = udCreateDiffEditor(cstring(hostId),
      reviewDiffEditorOptions(cstring(theme),
                              diffContextLineCount(pair), DefaultEditorFontSize,
                              cstring(CodeFontFamily)))
    let language = cstring(pair.language)
    originalModel = udCreateModel(cstring(documentText(pair.original)), language)
    modifiedModel = udCreateModel(cstring(documentText(pair.modified)), language)
    originalModel.udForceTokenization(DiffTokenizeLineLimit)
    diffEditor.udSetDiffModel(originalModel, modifiedModel)
    let editor = diffEditor.udDiffModifiedEditor()
    let originalEditor = diffEditor.udDiffOriginalEditor()
    let (labels, originalLabels) = reviewDiffLineLabels(pair)
    applyReviewDiffGutterOptions(editor, originalEditor, labels, originalLabels,
                                 lineNumberColumnWidth(pair))
    discard editor.udCreateDecorationsCollection(
      monacoDecorations(pair.modified, []).toJs)
    discard originalEditor.udCreateDecorationsCollection(
      monacoDecorations(pair.original, []).toJs)

    let hostEl = dom.getElementById(cstring(hostId))
    if not hostEl.isNil:
      udSetHostOpacity(hostEl, cstring"0")

    proc clearBands() =
      if editor.isNil: return
      for w in widgets: editor.udRemoveContentWidget(w)
      widgets = @[]
      for z in valueZoneIds: editor.udRemoveViewZone(z)
      valueZoneIds = @[]

    var lastHiddenKey = ""
    var selectorEntries = initTable[string, tuple[sig: string, zoneId: int]]()
    var initialDiffSettled = false

    proc repaintLiveDiff(flashChanges: bool) =
      if disposed or editor.isNil: return
      let hiddenLines = editor.udHiddenLineSet(diffEditor)
      lastHiddenKey = $udHiddenLineKey(hiddenLines)
      let decs = noirPlanDecorationsFor(dataset.file, doc, dataset.branchesByKey)
      let jsDecs = monacoFlowDecorations(decs).toJs
      if flowCollection.isNil:
        flowCollection = editor.udCreateDecorationsCollection(jsDecs)
      else:
        flowCollection.udCollectionSet(jsDecs)

      clearBands()
      let anns = reviewValueAnnotationsOf(dataset.file, 0, doc, high(int16).int)
      let changed =
        if flashChanges:
          collectLiveDiffChangedChips(tracker, dataset.file.path, anns)
        else:
          discard collectLiveDiffChangedChips(tracker, dataset.file.path, anns)
          initHashSet[tuple[sourceLine: int, name: string]]()
      if not hostEl.isNil:
        hostEl.setAttribute(cstring"data-omni-mode", cstring($omniOpts.displayMode))
      placeReviewOmniscience(
        editor, doc, anns, scope, DefaultEditorFontSize, omniOpts,
        ReviewOmniscienceSink(
          bandLeft: proc(px: int) = discard,
          widget: proc(w: js) = widgets.add(w),
          zone: proc(z: int) = valueZoneIds.add(z),
          inlineDecos: proc(inDecs: seq[JsObject]) =
            let jsIn = inDecs.toJs
            if inlineFlowCollection.isNil:
              inlineFlowCollection = editor.udCreateDecorationsCollection(jsIn)
            else:
              inlineFlowCollection.udCollectionSet(jsIn)),
        changedChips = changed,
        diffEditor = diffEditor,
        rootEl = hostEl,
        onSelectLoopIter = proc(loopId, iter: int) =
          for cz in reviewLoopZonesOf(dataset.file, 0, doc):
            if cz.loopIndex == loopId:
              setReviewLoopIteration(dataset.file.path, cz.functionKey, loopId, iter)
              repaintLiveDiff(flashChanges = true)
              break)

      # Per-key ViewZone reconciliation: selectors whose key & signature did
      # not change stay mounted in place (zero DOM remove/recreate flicker even
      # when unrelated hunks expand or collapse).
      let zoneHeight = 30
      let invZones = reviewInvocationZonesOf(dataset.file, 0, doc)
      let lpZones = reviewLoopZonesOf(dataset.file, 0, doc)
      var desiredSigs = initTable[string, string]()
      var toAddKeys: seq[string] = @[]
      var toAddSpecs: seq[JsObject] = @[]
      for invZone in invZones:
        if udIsLineHidden(hiddenLines, invZone.firstModelLine):
          continue
        let k = "I:" & invZone.functionKey
        let sig = $invZone.ordinal & ":" & $invZone.total & ":" & $invZone.afterLineNumber
        desiredSigs[k] = sig
        if not selectorEntries.hasKey(k) or selectorEntries[k].sig != sig:
          let afterLn = invZone.afterLineNumber
          let (domNode, _) = buildReviewInvocationControlZoneDom(editor, doc, scope, invZone,
            proc(fnKey: string; nextOrd: int) =
              setReviewInvocationOrdinal(dataset.file.path, fnKey, nextOrd)
              repaintLiveDiff(flashChanges = true))
          toAddKeys.add(k)
          toAddSpecs.add(js{
            afterLineNumber: afterLn,
            heightInPx: zoneHeight,
            domNode: domNode,
          })
      for lpZone in lpZones:
        if udIsLineHidden(hiddenLines, lpZone.firstModelLine):
          continue
        let k = "L:" & lpZone.functionKey & ":" & $lpZone.loopIndex
        let sig = $lpZone.iteration & ":" & $lpZone.total & ":" & $lpZone.afterLineNumber
        desiredSigs[k] = sig
        if not selectorEntries.hasKey(k) or selectorEntries[k].sig != sig:
          let afterLn = lpZone.afterLineNumber
          let (domNode, _) = buildReviewLoopControlZoneDom(editor, doc, scope, lpZone,
            proc(fnKey: string; lpIdx, nextIter: int) =
              setReviewLoopIteration(dataset.file.path, fnKey, lpIdx, nextIter)
              repaintLiveDiff(flashChanges = true))
          toAddKeys.add(k)
          toAddSpecs.add(js{
            afterLineNumber: afterLn,
            heightInPx: zoneHeight,
            domNode: domNode,
          })

      var removeIds: seq[int] = @[]
      var removeKeys: seq[string] = @[]
      for k, entry in selectorEntries.pairs:
        if not desiredSigs.hasKey(k) or desiredSigs[k] != entry.sig:
          removeIds.add(entry.zoneId)
          removeKeys.add(k)
      if removeIds.len > 0 or toAddSpecs.len > 0:
        for k in removeKeys:
          selectorEntries.del(k)
        let addedIds = editor.udReplaceViewZones(removeIds, toAddSpecs)
        for i, k in toAddKeys:
          if i < addedIds.len:
            selectorEntries[k] = (sig: desiredSigs[k], zoneId: addedIds[i])
        selectorZoneIds = @[]
        for _, entry in selectorEntries.pairs:
          selectorZoneIds.add(entry.zoneId)

    if not hostEl.isNil:
      let cm = attachOmniscienceContextMenu(
        surface = hostEl,
        getOptions = proc(): OmniscienceEditorOptions = omniOpts,
        setOptions = proc(nextOpts: OmniscienceEditorOptions) = omniOpts = nextOpts,
        includeModeSelector = true,
        onChanged = proc() = repaintLiveDiff(flashChanges = false))
      ctxDispose = cm.dispose
      scrollDisp = fdmOnDidScrollChange(editor, proc() =
        if not disposed and omniOpts.displayMode == odmTimeline:
          fdmSyncConnectorEndpoints(hostEl, ConnectorLabelGapPx))

    var hiddenRefreshQueued = false
    editor.udOnDidChangeHiddenAreas(diffEditor, proc() =
      if disposed or not initialDiffSettled or hiddenRefreshQueued: return
      hiddenRefreshQueued = true
      afterNextFrame(proc() =
        hiddenRefreshQueued = false
        if disposed or editor.isNil: return
        let curKey = $udHiddenLineKey(editor.udHiddenLineSet(diffEditor))
        if curKey != lastHiddenKey:
          repaintLiveDiff(flashChanges = false)))

    if initialOrdinal == 1:
      # Prime tracker with Call 1 values first so Call 2 flashes ONLY changed `total_debit`.
      setReviewInvocationOrdinal(dataset.file.path, "check_solvency", 0)
      let baselineAnns = reviewValueAnnotationsOf(dataset.file, 0, doc, high(int16).int)
      discard collectLiveDiffChangedChips(tracker, dataset.file.path, baselineAnns)
      setReviewInvocationOrdinal(dataset.file.path, "check_solvency", 1)
    else:
      setReviewInvocationOrdinal(dataset.file.path, "check_solvency", 0)

    # Wait for Monaco's async diff worker to collapse unchanged regions & place
    # deleted lines BEFORE mounting `call m/n` selectors and revealing the host
    # — eliminates the initial multi-jump / flicker sequence completely.
    udOnFirstDiffReady(diffEditor, 1200, proc() =
      if disposed: return
      initialDiffSettled = true
      installReviewHunkExpansionAffordances(diffEditor, hostId)
      repaintLiveDiff(flashChanges = initialOrdinal == 1)
      scheduleReviewDeletedLineTokens(
        proc(): ReviewDiffEditorRefs =
          if not disposed: result = (diffEditor, originalModel),
        cstring(hostId), 0)
      afterNextFrame(proc() =
        if disposed: return
        installReviewHunkExpansionAffordances(diffEditor, hostId)
        afterNextFrame(proc() =
          if not disposed:
            installReviewHunkExpansionAffordances(diffEditor, hostId)
            if not hostEl.isNil:
              udSetHostOpacity(hostEl, cstring"1")
            isonim_dom.removeAttribute(container, cstring"data-story-pending"))))))

  return proc() =
    disposed = true
    if not ctxDispose.isNil: ctxDispose()
    if not scrollDisp.isNil:
      {.emit: "if (`scrollDisp` && typeof `scrollDisp`.dispose === 'function') `scrollDisp`.dispose();".}
    if not diffEditor.isNil:
      let ed = diffEditor.udDiffModifiedEditor()
      if not ed.isNil:
        for w in widgets: ed.udRemoveContentWidget(w)
        for z in valueZoneIds: ed.udRemoveViewZone(z)
        for z in selectorZoneIds: ed.udRemoveViewZone(z)
      udDisposeDiffEditor(diffEditor)
    if not originalModel.isNil: udDisposeModel(originalModel)
    if not modifiedModel.isNil: udDisposeModel(modifiedModel)
    if diffVm != nil: diffVm.dispose()
    if rootDisposer != nil: rootDisposer()
    clearReviewFlowSelections()
    container.innerHTML = ""

proc noirConfigureAgentCardsDom(root: isonim_dom.Element; fixture: cstring;
                                openDrawers: bool) {.importjs: """
  (function(root, fixture, openDrawers) {
    if (!root) return;
    function byId(id) {
      return root.querySelector('[id="' + id + '"]');
    }
    function openThought(msgId) {
      var content = byId('msg-content-' + msgId);
      var chevron = byId('chevron-' + msgId);
      if (content) content.classList.remove('agent-thought-collapsed');
      if (chevron) chevron.classList.remove('agent-chevron-collapsed');
    }
    function setHistoryExpanded(histId, expanded) {
      var hist = byId(histId);
      if (!hist) return;
      if (expanded) hist.classList.add('agent-tc-history-expanded');
      else hist.classList.remove('agent-tc-history-expanded');
    }
    function expandRow(rowId) {
      var row = byId(rowId);
      if (!row) return;
      row.classList.add('agent-tc-row-expanded');
      var hdr = row.querySelector(':scope > .agent-tc-row-header');
      if (hdr) hdr.setAttribute('aria-expanded', 'true');
    }
    if (fixture === 'collapsed') {
      // Turn 1 stays collapsed (`Thought for 14s` collapsed + Root cause + diff actions);
      // its inner tool history starts collapsed when expanded.
      setHistoryExpanded('tool-history-noir-agent-1-1', false);
      // Turn 2 shows the collapsed `5 tools used` summary row + 1 compact tool pill.
      openThought('noir-agent-2');
      setHistoryExpanded('tool-history-noir-agent-2-0', false);
    } else if (fixture === 'expanded' || fixture === 'expanded-pending' || fixture === 'narrow') {
      openThought('noir-agent-1');
      setHistoryExpanded('tool-history-noir-agent-1-1', true);
      if (openDrawers) {
        expandRow('tc-noir-tc-value-origin');
        expandRow('tc-noir-tc-tracepoint');
      }
    }
  })(#, #, #)
""".}

proc noirBindAgentDiffActions(root: isonim_dom.Element;
                              onAction: proc(op, msgId: cstring)) {.importjs: """
  (function(root, cb) {
    if (!root) return;
    root.addEventListener('click', function(e) {
      var target = e.target && e.target.closest ? e.target.closest('[data-ct-operation]') : null;
      if (!target || !root.contains(target)) return;
      var op = target.getAttribute('data-ct-operation') || '';
      var msgId = target.getAttribute('data-message-id') || '';
      if (op && msgId) {
        e.preventDefault();
        e.stopPropagation();
        cb(op, msgId);
      }
    });
  })(#, #)
""".}

proc mountNoirAgentActivity(container: isonim_dom.Element; fixture: string;
                            openDrawers = true; accepted = false): DisposeProc =
  ## Production `isonim_agent_activity_view` over the Noir settlement
  ## investigation in collapsed, expanded, or narrow container-query width.
  let scope = nextNoirStoryScope()
  resetToolHistoryToggleState()
  resetExpandedToolRows()
  resetThoughtCollapsedOverrides()
  if fixture == "collapsed":
    discard toggleThoughtBlockOverride("noir-agent-2", true)
  elif fixture in ["expanded", "expanded-pending", "narrow"]:
    discard toggleThoughtBlockOverride("noir-agent-1", true)
  let hostTarget =
    if fixture == "narrow":
      let wrap = isonim_dom.createElement(isonim_dom.document, cstring"div")
      isonim_dom.setAttribute(wrap, cstring"class", cstring"ct-noir-narrow-agent-host")
      isonim_dom.setAttribute(wrap, cstring"style",
        cstring"width:320px;max-width:100%;height:100%;margin:0 auto;display:flex;flex-direction:column;min-height:0;")
      discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(wrap))
      wrap
    else:
      container
  let dispose = mountWithStore(hostTarget, proc(store: ReplayDataStore): DisposeProc =
    let vm = createAgentActivityVM(store)
    let msgs = noirAgentConversation(
      if fixture == "expanded-pending": "expanded" else: fixture)
    vm.setMessages(msgs)
    for detail in noirAgentToolDetails():
      vm.setToolCallDetail(detail)
      var v2Detail = detail
      v2Detail.toolCallId = "v2-" & detail.toolCallId
      vm.setToolCallDetail(v2Detail)
    vm.setBranchState("fix/solvency-guard", ["main", "fix/solvency-guard"])
    vm.setSelectedModel("Claude Opus 4.6")
    if accepted or fixture == "expanded":
      vm.acceptMessageDiffs("noir-agent-1")
    let callbacks = AgentActivityCallbacks()
    let panel = renderAgentActivityPanel[WebRenderer, isonim_dom.Element](
      WebRenderer(), vm, 200 + scope, "noir-agent-input-" & $scope, callbacks)
    discard isonim_dom.appendChild(isonim_dom.Node(hostTarget), isonim_dom.Node(panel))
    noirBindAgentDiffActions(panel, proc(op, msgId: cstring) =
      let opStr = $op
      let idStr = $msgId
      if opStr == AgentAcceptChangesOperation:
        acceptChanges(vm, callbacks, idStr)
      elif opStr == AgentDiscardChangesOperation:
        discardChanges(vm, callbacks, idStr))
    let shouldOpenDrawers = openDrawers and fixture != "narrow" and fixture != "collapsed"
    noirConfigureAgentCardsDom(panel, cstring(fixture), shouldOpenDrawers)
    return proc() =
      resetToolHistoryToggleState()
      resetExpandedToolRows()
      resetThoughtCollapsedOverrides()
      vm.dispose())
  return proc() =
    dispose()
    container.innerHTML = ""

proc mountNoirVariables(container: isonim_dom.Element): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    store.debugger.val = DebuggerState(
      location: Location(file: NoirSettlementPath, line: 15, column: 5, callstackDepth: 2),
      rrTicks: 42'u64, status: dsIdle, threadId: 1'u32)
    store.locals.codeStateLine.val = "15 | if vault_u64 >= total_debit {"
    store.locals.locals.val = noirSettlementLocals()
    store.locals.globals.val = @[]
    let vm = createStateVM(store)
    vm.selectPath("total_debit")
    drainPlatformCallbacks()
    mountIsoNimStatePanel(container, vm)
    return proc() = vm.dispose())

proc mountNoirCalltrace(container: isonim_dom.Element): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let lines = noirSettlementCalltraceLines()
    store.calltrace.lines.val = lines
    store.calltrace.args.val = noirSettlementCalltraceArgs()
    store.calltrace.totalCallsCount.val = uint64(lines.len)
    store.calltrace.finished.val = true
    let vm = createCalltraceVM(store)
    vm.setViewport(Viewport(rows: 24))
    vm.selectEntry(some(3'i64))
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderCalltracePanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountNoirFilesystem(container: isonim_dom.Element): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createFilesystemVM(store)
    vm.setRoot(noirSettlementFilesystem())
    vm.expandPath("/workspace/zk_settlement")
    vm.expandPath("/workspace/zk_settlement/src")
    vm.setDiffEntries(@[])
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderFilesystemPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc renderNoirStatusBar(r: WebRenderer; container: isonim_dom.Element;
                         locationText: string; language: string = "Noir") =
  let footerHost = isonim_dom.createElement(isonim_dom.document, cstring"footer")
  let status = createHost(footerHost, "div", "status")
  discard isonim_dom.appendChild(isonim_dom.Node(container),
                                 isonim_dom.Node(footerHost))
  renderStatusInto(r, status, StatusShellModel(
    activeNotifications: @[],
    base: StatusBaseModel(language: language, encoding: "UTF-8",
                          processClass: "debug-status-ready",
                          processText: "ready",
                          locationText: locationText,
                          locationTitle: locationText),
  ))

proc mountNoirWorkbench(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## Full-screen CodeTracer workbench Pages for iterating on Noir designs:
  ##   * `flow-if-expressions`: Flow `if`-expressions + loop scrubber + Variables/Calltrace
  ##   * `livediff-review`: Multi-invocation LiveDiff (`Call 1/2` <-> `Call 2/2`) + Agent Activity
  ##   * `agent-activity-collapsed`: Calm collapsed Agent Activity + green patched Flow editor
  ##   * `agent-activity-expanded`: Expanded Agent Activity tool cards + LiveDiff Call 2/2
  let r = WebRenderer()
  var disposers: seq[DisposeProc] = @[]
  let menuHost = createHost(container, "div", "menu")
  isonim_dom.setAttribute(menuHost, cstring"class", cstring"menu")
  disposers.add fillDebugCaptionBar(r, menuHost, @[
    SessionTabRecord(label: "noir-zk-settlement"),
    SessionTabRecord(label: "noir-space-ship"),
  ])

  let rootContainer = createHost(container, "div", "root-container")
  let layoutRow = createHost(rootContainer, "div", "auto-hide-layout-row")
  discard createHost(layoutRow, "div", "auto-hide-strip-left")
  let root = createHost(layoutRow, "div", "ROOT")
  let session = createHost(root, "div", "session-container-0")
  isonim_dom.setAttribute(session, cstring"class", cstring"session-container")
  discard createHost(session, "section", "main")
  discard createHost(layoutRow, "div", "auto-hide-strip-right")
  isonim_dom.setAttribute(root, cstring"style", cstring(
    "display: flex; flex: 1 1 auto; width: 100%; height: 100%; " &
    "min-width: 0; min-height: 0"))
  isonim_dom.setAttribute(session, cstring"style", cstring(
    "flex: 1 1 auto; width: 100%; height: 100%; min-width: 0; min-height: 0"))

  let row = storyStackRow(session)
  case fixture
  of "flow-if-expressions":
    disposers.add mountNoirFilesystem(stack(row, "FILES", "0 0 16%"))
    disposers.add mountNoirFlowIfExpressions(stack(row, "src/settlement.nr", "1 1 0"), "settlement")
    let side = column(row, "0 0 28%")
    disposers.add mountNoirVariables(stack(side, "VARIABLES", "1 1 0"))
    disposers.add mountNoirCalltrace(stack(side, "CALLTRACE", "1 1 0"))
    renderNoirStatusBar(r, rootContainer, "src/settlement.nr:15")
  of "livediff-review":
    disposers.add mountNoirLiveDiff(stack(row, "LiveDiff: src/settlement.nr", "1 1 0"), "call-1")
    disposers.add mountNoirAgentActivity(
      stack(row, "Agent Activity", "0 0 34%"), "expanded-pending",
      openDrawers = false, accepted = false)
    renderNoirStatusBar(r, rootContainer, "src/settlement.nr:15 (call 1 / 2)")
  of "livediff-video-repro":
    # Noir v6 video screen layout: left-center multi-tab stack (`src/main.nr` /
    # `src/settlement.nr` / active `LiveDiff`) alongside the right sidebar
    # (`CALLTRACE` / active `AGENT ACTIVITY` on top, `VARIABLES` / `SCRATCHPAD`
    # below). The values of lines 4, 5, 6, 8, 9, 10, 11 are drawn by
    # `review_omniscience_overlay.placeReviewOmniscience` in Default mode, as
    # chips beside their lines whatever the pane's width. Nothing is drawn
    # below a line in this mode; that is Timeline mode's placement.
    let liveDiffHost = storyMultiTabPanelStack(
      row, ["src/main.nr", "src/settlement.nr", "LiveDiff"], 2, "1 1 0")
    disposers.add mountNoirLiveDiff(liveDiffHost, "video-values-below")
    let side = column(row, "0 0 45%")
    let agentHost = storyMultiTabPanelStack(
      side, ["CALLTRACE", "AGENT ACTIVITY"], 1, "1.65 1 0")
    disposers.add mountNoirAgentActivity(
      agentHost, "expanded-pending", openDrawers = false, accepted = false)
    let varsHost = storyMultiTabPanelStack(
      side, ["VARIABLES", "SCRATCHPAD"], 0, "1 1 0")
    disposers.add mountNoirVariables(varsHost)
    renderNoirStatusBar(r, rootContainer, "src/settlement.nr:10 (call 1 / 2)")
  of "agent-activity-collapsed":
    let left = column(row, "0 0 22%")
    disposers.add mountNoirVariables(stack(left, "VARIABLES", "1 1 0"))
    disposers.add mountNoirCalltrace(stack(left, "CALLTRACE", "1 1 0"))
    disposers.add mountNoirFlowIfExpressions(stack(row, "src/settlement.nr", "1 1 0"), "settlement")
    disposers.add mountNoirAgentActivity(
      stack(row, "Agent Activity", "0 0 34%"), "collapsed",
      openDrawers = false, accepted = false)
    renderNoirStatusBar(r, rootContainer, "src/settlement.nr:15 (patched)")
  of "agent-activity-expanded":
    disposers.add mountNoirLiveDiff(stack(row, "LiveDiff: src/settlement.nr", "1 1 0"), "call-2")
    disposers.add mountNoirAgentActivity(
      stack(row, "Agent Activity", "0 0 38%"), "expanded",
      openDrawers = true, accepted = true)
    renderNoirStatusBar(r, rootContainer, "src/settlement.nr:15 (call 2 / 2)")
  else:
    raise newException(ValueError, "unknown noir-workbench fixture: " & fixture)

  return proc() =
    for i in countdown(disposers.high, 0): disposers[i]()
    container.innerHTML = ""

proc storyFlowMonacoHooks(): FlowMonacoHooks =
  FlowMonacoHooks(
    whenMonacoLoaded: proc(onReady: proc()) = whenStoryMonacoLoaded(onReady),
    whenFontsLoaded: proc(fontSize: int; family: cstring; onReady: proc()) =
      whenStoryEditorFontsLoaded(fontSize, family, onReady),
    storyAppTheme: proc(): string = storyAppTheme(),
    setMonacoTheme: proc(name: cstring) = setStoryMonacoTheme(name),
    afterNextFrame: proc(f: proc()) = afterNextFrame(f),
    nextScope: proc(): int = nextNoirStoryScope())

proc mountFlowDisplayModes(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## Mounts all Omniscience display modes stories and the interactive mode
  ## switcher inside EITHER Monaco (`*-monaco`) OR `SharedEditor` (`*-shared`)
  ## using ONLY production Omniscience components.
  let backend =
    if fixture.endsWith("-shared"): ebkSharedEditor
    else: ebkMonaco
  let base =
    if fixture.endsWith("-shared"): fixture[0 ..< fixture.len - "-shared".len]
    elif fixture.endsWith("-monaco"): fixture[0 ..< fixture.len - "-monaco".len]
    else: fixture
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let hooks = storyFlowMonacoHooks()
    case base
    of "default":
      mountOmniscienceInEditor(container, store, hooks,
        initialMode = odmDefault, backend = backend, showModeTabs = false,
        initialAlignment = olaAfterCode)
    of "aligned":
      mountOmniscienceInEditor(container, store, hooks,
        initialMode = odmDefault, backend = backend, showModeTabs = false,
        initialAlignment = olaAlignedColumn)
    of "context-menu":
      mountOmniscienceInEditor(container, store, hooks,
        initialMode = odmDefault, backend = backend, showModeTabs = false,
        initialAlignment = olaAfterCode, initialContextMenuOpen = true)
    of "inline":
      mountOmniscienceInEditor(container, store, hooks,
        initialMode = odmInline, backend = backend, showModeTabs = false)
    of "timeline-outer", "multiline":
      mountOmniscienceInEditor(container, store, hooks,
        initialMode = odmTimeline, backend = backend, showModeTabs = false,
        timelineFocusedLoopId = 1, timelineZoomScale = 1.0)
    of "timeline-inner":
      mountOmniscienceInEditor(container, store, hooks,
        initialMode = odmTimeline, backend = backend, showModeTabs = false,
        timelineFocusedLoopId = 2, timelineZoomScale = 1.0)
    of "interactive":
      mountOmniscienceInEditor(container, store, hooks,
        initialMode = odmDefault, backend = backend, showModeTabs = true)
    else:
      mountOmniscienceInEditor(container, store, hooks,
        initialMode = odmDefault, backend = backend, showModeTabs = true))

proc mountFlowModesVariables(container: isonim_dom.Element): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    store.debugger.val = DebuggerState(
      location: Location(file: FlowModesSettlementPath, line: 11, column: 5, callstackDepth: 2),
      rrTicks: 112'u64, status: dsIdle, threadId: 1'u32)
    store.locals.codeStateLine.val = "11 | let headroom = vault_u64 - total_debit - min_reserve;"
    store.locals.locals.val = flowModesLocals()
    store.locals.globals.val = @[]
    let vm = createStateVM(store)
    vm.selectPath("total_debit")
    drainPlatformCallbacks()
    mountIsoNimStatePanel(container, vm)
    return proc() = vm.dispose())

proc mountFlowModesCalltrace(container: isonim_dom.Element): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let lines = flowModesCalltraceLines()
    store.calltrace.lines.val = lines
    store.calltrace.args.val = flowModesCalltraceArgs()
    store.calltrace.totalCallsCount.val = uint64(lines.len)
    store.calltrace.finished.val = true
    let vm = createCalltraceVM(store)
    vm.setViewport(Viewport(rows: 24))
    vm.selectEntry(some(2'i64))
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderCalltracePanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountFlowModesFilesystem(container: isonim_dom.Element): DisposeProc =
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let vm = createFilesystemVM(store)
    vm.setRoot(flowModesFilesystem())
    vm.expandPath("/workspace/zk_settlement")
    vm.expandPath("/workspace/zk_settlement/src")
    vm.setDiffEntries(@[])
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderFilesystemPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountFlowModesWorkbench(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## Full-screen 1920x1080 CodeTracer workbenches demonstrating all Flow
  ## display modes (`modes`) and the full-screen Zoomable Loop-Iteration
  ## Timeline (`timeline`).
  let r = WebRenderer()
  var disposers: seq[DisposeProc] = @[]
  let menuHost = createHost(container, "div", "menu")
  isonim_dom.setAttribute(menuHost, cstring"class", cstring"menu")
  let tabs =
    if fixture == "timeline":
      @[
        SessionTabRecord(label: "batch-verifier-64x48"),
        SessionTabRecord(label: "noir-zk-settlement"),
      ]
    else:
      @[
        SessionTabRecord(label: "noir-zk-settlement"),
        SessionTabRecord(label: "batch-verifier-64x48"),
      ]
  disposers.add fillDebugCaptionBar(r, menuHost, tabs)

  let rootContainer = createHost(container, "div", "root-container")
  let layoutRow = createHost(rootContainer, "div", "auto-hide-layout-row")
  discard createHost(layoutRow, "div", "auto-hide-strip-left")
  let root = createHost(layoutRow, "div", "ROOT")
  let session = createHost(root, "div", "session-container-0")
  isonim_dom.setAttribute(session, cstring"class", cstring"session-container")
  discard createHost(session, "section", "main")
  discard createHost(layoutRow, "div", "auto-hide-strip-right")
  isonim_dom.setAttribute(root, cstring"style", cstring(
    "display: flex; flex: 1 1 auto; width: 100%; height: 100%; " &
    "min-width: 0; min-height: 0"))
  isonim_dom.setAttribute(session, cstring"style", cstring(
    "flex: 1 1 auto; width: 100%; height: 100%; min-width: 0; min-height: 0"))

  let row = storyStackRow(session)
  disposers.add mountFlowModesFilesystem(stack(row, "FILES", "0 0 15%"))
  if fixture == "timeline":
    disposers.add mountFlowDisplayModes(
      stack(row, "src/batch_verifier.nr", "1 1 0"),
      "timeline-outer")
    let side = column(row, "0 0 24%")
    disposers.add mountFlowModesVariables(stack(side, "VARIABLES", "1 1 0"))
    disposers.add mountFlowModesCalltrace(stack(side, "CALLTRACE", "1 1 0"))
    renderNoirStatusBar(r, rootContainer, "src/batch_verifier.nr:11 (4×16 + 48 loop table)")
  else:
    disposers.add mountFlowDisplayModes(
      stack(row, "src/settlement_engine.nr", "1 1 0"),
      "interactive")
    let side = column(row, "0 0 24%")
    disposers.add mountFlowModesVariables(stack(side, "VARIABLES", "1 1 0"))
    disposers.add mountFlowModesCalltrace(stack(side, "CALLTRACE", "1 1 0"))
    renderNoirStatusBar(r, rootContainer, "src/settlement_engine.nr:14 (pass 2 / 4)")

  return proc() =
    for i in countdown(disposers.high, 0): disposers[i]()
    container.innerHTML = ""

proc mountShaderOmniscience(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## Mounts the standard CodeTracer editor (Monaco or SharedEditor) over
  ## `shaders/pbr_lighting.frag` with full 3-mode Omniscience (`Default`,
  ## `Inline`, `Timeline`), loop slider over the 3-light `for` loop, dimmed
  ## untaken `else` branch, and integrated right-click Omniscience menu.
  let backend =
    if fixture.endsWith("-shared"): ebkSharedEditor
    else: ebkMonaco
  let base =
    if fixture.endsWith("-shared"): fixture[0 ..< fixture.len - "-shared".len]
    elif fixture.endsWith("-monaco"): fixture[0 ..< fixture.len - "-monaco".len]
    else: fixture
  let mode =
    if base == "timeline": odmTimeline
    elif base == "inline": odmInline
    else: odmDefault
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let hooks = storyFlowMonacoHooks()
    mountOmniscienceInEditor(
      container, store, hooks,
      initialMode = mode,
      backend = backend,
      showModeTabs = false,
      timelineFocusedLoopId = 1,
      timelineZoomScale = 1.0,
      customDispScenario = some(pbrShaderDisplayScenario()),
      customTlScenario = some(pbrShaderTimelineScenario())))

proc mountShaderVariablesPanel(container: isonim_dom.Element;
                               stepIndex: int = 6): DisposeProc =
  ## Standard Variables panel (`StateVM` + `mountIsoNimStatePanel`) populated
  ## from `shader_trace_adapter.nim` with expandable `vec2`/`vec3`/`vec4` trees.
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let info = pbrFragmentShaderDebugInfo()
    let req = pbrFragmentShaderRequest()
    applyShaderStepToStore(store, nil, info, req, stepIndex = stepIndex)
    let vm = createStateVM(store)
    vm.toggleExpand("lo")
    vm.selectPath("lo")
    drainPlatformCallbacks()
    mountIsoNimStatePanel(container, vm)
    return proc() = vm.dispose())

proc mountShaderCalltracePanel(container: isonim_dom.Element;
                               stepIndex: int = 6): DisposeProc =
  ## Standard Call Trace panel (`CalltraceVM` + `renderCalltracePanel`) showing
  ## shader entry point & helper calls (`sample_albedo`, `eval_point_light`,
  ## `tonemap_aces`).
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let info = pbrFragmentShaderDebugInfo()
    let req = pbrFragmentShaderRequest()
    applyShaderStepToStore(store, nil, info, req, stepIndex = stepIndex)
    let vm = createCalltraceVM(store)
    vm.setViewport(Viewport(rows: 20))
    vm.selectEntry(some(2'i64))
    discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
      renderCalltracePanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() = vm.dispose())

proc mountShaderSpirvLowLevelPanel(container: isonim_dom.Element;
                                   stepIndex: int = 6): DisposeProc =
  ## Standard Low-Level Code panel (`LowLevelCodeVM` + `mountIsoNimLowLevelCode`)
  ## showing SPIR-V instructions & SSA register values grouped under GLSL lines.
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let lowVm = createLowLevelCodeVM(store)
    let info = pbrFragmentShaderDebugInfo()
    let req = pbrFragmentShaderRequest()
    applyShaderStepToStore(store, lowVm, info, req, stepIndex = stepIndex)
    mountIsoNimLowLevelCode(container, lowVm)
    return proc() = lowVm.dispose())

proc mountShaderWorkbench(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## Full-screen 1920x1080 First-Class GPU Shader Execution Context workbench:
  ## standard caption bar + Debug Controls + CPU/GPU context switcher tabs,
  ## Pixel History + Call Trace on left, standard Source Editor with 3-mode
  ## Omniscience + Low-Level Code (SPIR-V) in center, and standard Variables
  ## panel (expandable vec2/vec3/vec4) on right.
  let r = WebRenderer()
  var disposers: seq[DisposeProc] = @[]
  let info = pbrFragmentShaderDebugInfo()
  let req = pbrFragmentShaderRequest()
  let gpuLabel = shaderContextLabel(info, req)

  let menuHost = createHost(container, "div", "menu")
  isonim_dom.setAttribute(menuHost, cstring"class", cstring"menu")
  let tabs = @[
    SessionTabRecord(label: gpuLabel),
    SessionTabRecord(label: "render_demo (CPU · pid 4120)"),
  ]
  disposers.add fillDebugCaptionBar(r, menuHost, tabs)

  let rootContainer = createHost(container, "div", "root-container")
  let layoutRow = createHost(rootContainer, "div", "auto-hide-layout-row")
  discard createHost(layoutRow, "div", "auto-hide-strip-left")
  let root = createHost(layoutRow, "div", "ROOT")
  let session = createHost(root, "div", "session-container-0")
  isonim_dom.setAttribute(session, cstring"class", cstring"session-container")
  discard createHost(session, "section", "main")
  discard createHost(layoutRow, "div", "auto-hide-strip-right")
  isonim_dom.setAttribute(root, cstring"style", cstring(
    "display: flex; flex: 1 1 auto; width: 100%; height: 100%; " &
    "min-width: 0; min-height: 0"))
  isonim_dom.setAttribute(session, cstring"style", cstring(
    "flex: 1 1 auto; width: 100%; height: 100%; min-width: 0; min-height: 0"))

  let row = storyStackRow(session)
  let leftCol = column(row, "0 0 22%")
  disposers.add mountPixelHistory(stack(leftCol, "PIXEL HISTORY", "0 0 46%"), "populated")
  disposers.add mountShaderCalltracePanel(stack(leftCol, "CALLTRACE", "1 1 0"), stepIndex = 6)

  let centerCol = column(row, "1 1 0")
  let editorFixture =
    if fixture == "timeline": "timeline-monaco"
    else: "default-monaco"
  disposers.add mountShaderOmniscience(
    stack(centerCol, "shaders/pbr_lighting.frag", "1 1 0"),
    editorFixture)
  disposers.add mountShaderSpirvLowLevelPanel(
    stack(centerCol, "LOW-LEVEL CODE (SPIR-V)", "0 0 31%"),
    stepIndex = 6)

  let rightCol = column(row, "0 0 25%")
  disposers.add mountShaderVariablesPanel(stack(rightCol, "VARIABLES", "1 1 0"), stepIndex = 6)

  renderNoirStatusBar(r, rootContainer,
    "shaders/pbr_lighting.frag:33 · " & gpuLabel & " · step 7 / 9",
    language = "GLSL")

  return proc() =
    for i in countdown(disposers.high, 0): disposers[i]()
    container.innerHTML = ""

proc mountShaderDebug(container: isonim_dom.Element; fixture: string): DisposeProc =
  ## Unified Shader Debugging view composed strictly from CodeTracer's standard
  ## components (Standard Editor + 3-mode Omniscience, Standard Variables tree,
  ## and Standard Call Trace) rather than a bespoke mini-debugger.
  if fixture == "empty":
    let client = createStoryFrameViewerClient()
    var rootDisposer: proc()
    var vm: ShaderDebugVM
    createRoot proc(dispose: proc()) =
      rootDisposer = dispose
      vm = createShaderDebugVM(client)
      discard isonim_dom.appendChild(isonim_dom.Node(container), isonim_dom.Node(
        renderShaderDebugPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
    return proc() =
      if vm != nil: vm.dispose()
      if rootDisposer != nil: rootDisposer()
      container.innerHTML = ""

  var disposers: seq[DisposeProc] = @[]
  let row = storyStackRow(container)
  disposers.add mountShaderOmniscience(
    stack(row, "shaders/pbr_lighting.frag", "1 1 0"),
    "default-monaco")
  let side = column(row, "0 0 36%")
  disposers.add mountShaderVariablesPanel(stack(side, "VARIABLES", "1 1 0"), stepIndex = 6)
  disposers.add mountShaderCalltracePanel(stack(side, "CALLTRACE", "0 0 38%"), stepIndex = 6)
  return proc() =
    for i in countdown(disposers.high, 0): disposers[i]()
    container.innerHTML = ""

proc mountLayout(container: isonim_dom.Element; name, fixture: string): DisposeProc =
  if name == "agentic-window":
    # A whole window, caption bar and status bar included.
    return mountAgenticWindow(container, fixture)
  if name == "noir-workbench":
    # Full-screen Noir design-iteration workbenches.
    return mountNoirWorkbench(container, fixture)
  if name == "flow-modes-workbench":
    # Full-screen Omniscience / Flow display modes & zoomable loop timeline workbenches.
    return mountFlowModesWorkbench(container, fixture)
  if name == "shader-workbench":
    # Full-screen First-Class GPU Shader Execution Context workbench.
    return mountShaderWorkbench(container, fixture)
  if name == "deepreview":
    # The VCS panel and the diff tab side by side, as a review opens them.
    return mountDeepReview(container, fixture)
  mountWithStore(container, proc(store: ReplayDataStore): DisposeProc =
    let r = WebRenderer()
    let shell = renderIsoNimAppShell(r)
    appendRendered(container, shell.root)
    var disposers: seq[DisposeProc] = @[]
    for section in shell.sections:
      case section.panelId
      of "state":
        let vm = createStateVM(store); vm.applyState()
        mountIsoNimStatePanel(section.content, vm)
        disposers.add(proc() = vm.dispose())
      of "calltrace":
        let vm = createCalltraceVM(store); vm.applyCalltrace()
        discard isonim_dom.appendChild(isonim_dom.Node(section.content), isonim_dom.Node(
          renderCalltracePanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
        disposers.add(proc() = vm.dispose())
      of "event-log":
        let vm = createEventLogVM(store); vm.applyEventLog()
        discard isonim_dom.appendChild(isonim_dom.Node(section.content), isonim_dom.Node(
          renderEventLogPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
        disposers.add(proc() = vm.dispose())
      of "flow":
        let vm = createFlowVM(store); vm.applyFlow()
        mountIsoNimFlow(section.content, vm)
        disposers.add(proc() = vm.dispose())
      of "search":
        let vm = createSearchVM(store); vm.applySearch()
        discard isonim_dom.appendChild(isonim_dom.Node(section.content), isonim_dom.Node(
          renderSearchPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
        disposers.add(proc() = vm.dispose())
      of "point-list":
        let vm = createPointListVM(store); vm.applyPointList()
        discard isonim_dom.appendChild(isonim_dom.Node(section.content), isonim_dom.Node(
          renderPointListPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
        disposers.add(proc() = vm.dispose())
      of "scratchpad":
        let vm = createScratchpadVM(store); vm.applyScratchpad()
        discard isonim_dom.appendChild(isonim_dom.Node(section.content), isonim_dom.Node(
          renderScratchpadPanel[WebRenderer, isonim_dom.Element](WebRenderer(), vm)))
        disposers.add(proc() = vm.dispose())
      of "shell":
        let vm = createShellVM(store); vm.applyShell()
        mountIsoNimShell(section.content, vm)
        disposers.add(proc() = vm.dispose())
      else:
        discard
    return proc() =
      for dispose in disposers:
        dispose())

proc storyBackendCommands*(): cstring {.exportc.} =
  ## The commands the mounted story's backend received, as a JSON array of
  ## ``{"command": ..., "args": ...}``.
  ##
  ## Exists so a browser check can assert what a REAL click asked for, on
  ## the real-DOM render arm. Returns ``[]`` before any story is mounted.
  if lastStoryMock.isNil:
    return cstring"[]"
  var arr = newJArray()
  for rc in lastStoryMock.receivedCommands:
    arr.add(%*{"command": rc.command, "args": rc.args})
  cstring($arr)

proc gutterStoryHooks(): GutterStoryHooks =
  GutterStoryHooks(
    whenMonacoLoaded: proc(onReady: proc()) = whenStoryMonacoLoaded(onReady),
    whenFontsLoaded: proc(fontSize: int; family: cstring; onReady: proc()) =
      whenStoryEditorFontsLoaded(fontSize, family, onReady),
    storyAppTheme: proc(): string = storyAppTheme(),
    setMonacoTheme: proc(name: cstring) = setStoryMonacoTheme(name),
    afterNextFrame: proc(f: proc()) = afterNextFrame(f))

proc mountGutterExploration(container: isonim_dom.Element;
                            fixture: string): DisposeProc =
  let hooks = gutterStoryHooks()
  case fixture
  of "monaco": mountGutterExplorationMonaco(container, hooks)
  of "gallery": mountGutterAllStatesGallery(container, hooks)
  else: mountGutterExplorationShared(container, hooks)

proc mountCodeTracerStory*(container: isonim_dom.Element;
                           kind: cstring;
                           name: cstring;
                           fixture: cstring;
                           options: cstring = cstring""): DisposeProc {.exportc.} =
  ## Mounts one declared story. `options` (`key=value;…`, optional) carries
  ## the story host's settings for the story: `moment=<name>` opens a
  ## playback story at that named moment.
  let k = $kind
  let n = $name
  let f = $fixture
  let o = if options.isNil: "" else: $options
  case k
  of "layout":
    mountLayout(container, n, f)
  of "view", "component":
    case n
    of "agent-harbor-session-tabs": mountAgentHarborSessionTabs(container, f, o)
    of "agent-harbor-initiative-tabs": mountAgentHarborInitiativeTabs(container, f, o)
    of "agent-harbor-session-list": mountAgentHarborSessionList(container, f, o)
    of "agent-harbor-composer": mountAgentHarborComposerStory(container, f)
    of "agent-harbor-results": mountAgentHarborResultsStory(container, f)
    of "agent-harbor-control-center": mountAgentHarborControlCenterStory(container, f, o)
    of "agent-harbor-status-gaze": mountAgentHarborStatusGaze(container, f)
    of "agent-harbor-process-switcher": mountAgentHarborProcessSwitcherStory(container, f)
    of "agent-harbor-pie": mountAgentHarborPie(container, f)
    of SessionsBarSurface: mountAgentHarborSessionsBar(container, f)
    of "debug-shell": mountDebugShell(container, f)
    of "debug-controls": mountDebugControls(container, f)
    else: mountStructure(container, n, f)
  else:
    case n
    of "agent-activity": mountAgentActivity(container, f)
    of "agent-activity-noir": mountNoirAgentActivity(container, f, openDrawers = false)
    of "agent-workspace": mountAgentWorkspace(container, f)
    of "agent-harbor-fleet": mountAgentHarborFleet(container, f, o)
    of "agent-harbor-session-list": mountAgentHarborSessionList(container, f, o)
    of "agent-harbor-initiatives": mountAgentHarborInitiatives(container, f, o)
    of "agent-harbor-initiative-progress": mountAgentHarborProgress(container, f, o)
    of "agent-harbor-session-activity": mountAgentHarborSessionActivity(container, f, o)
    of "agent-harbor-suggested-actions": mountAgentHarborSuggestedActions(container, f)
    of "agent-harbor-changes": mountAgentHarborChanges(container, f, o)
    of "agent-harbor-inbox": mountAgentHarborInbox(container, f, o)
    of "agent-harbor-tests": mountAgentHarborTests(container, f, o)
    of "agent-harbor-trace-links": mountAgentHarborTraceLinks(container, f, o)
    of "agent-harbor-inbox-item": mountAgentHarborInboxItem(container, f, o)
    of "test-results": mountTestResults(container, f)
    of "build": mountBuild(container, f)
    of "calltrace": mountCalltrace(container, f)
    of "command-palette": mountCommandPalette(container, f)
    of "debug-controls": mountDebugControls(container, f)
    of "editor": mountEditor(container, f)
    of "gutter-exploration": mountGutterExploration(container, f)
    of "errors": mountErrors(container, f)
    of "event-log": mountEventLog(container, f)
    of "event-log-messages": mountEventLogMessages(container, f)
    of "filesystem": mountFilesystem(container, f)
    of "flow": mountFlow(container, f)
    of "flow-display-modes": mountFlowDisplayModes(container, f)
    of "flow-if-expressions": mountNoirFlowIfExpressions(container, f)
    of "livediff-noir": mountNoirLiveDiff(container, f)
    of "frame-viewer": mountFrameViewer(container, f)
    of "pixel-history": mountPixelHistory(container, f)
    of "shader-debug": mountShaderDebug(container, f)
    of "shader-omniscience": mountShaderOmniscience(container, f)
    of "low-level-code": mountLowLevelCode(container, f)
    of "no-source": mountNoSource(container, f)
    of "point-list": mountPointList(container, f)
    of "repl": mountRepl(container, f)
    of "request-panel": mountRequestPanel(container, f)
    of "scratchpad": mountScratchpad(container, f)
    of "search": mountSearch(container, f)
    of "search-results": mountSearchResults(container, f)
    of "shell": mountShell(container, f)
    of "state": mountState(container, f)
    of "step-list": mountStepList(container, f)
    of "terminal-output": mountTerminalOutput(container, f)
    of "trace-log": mountTraceLog(container, f)
    of "vcs": mountVcs(container, f)
    of "welcome-screen": mountWelcome(container, f)
    else: mountStructure(container, n, f)

proc mountTerminalOutputPanel*(container: isonim_dom.Element;
                               fixture: cstring): DisposeProc {.exportc.} =
  ## Backward-compatible export used by the original terminal story.
  mountTerminalOutput(container, $fixture)
