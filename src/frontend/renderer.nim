# Praise Lord Jesus!

import
  std / [
    jsffi, strformat, strutils, sequtils, sugar,
    async, jsconsole, os
  ],
  # third party
  kdom, results,
  # internal
  types, utils, lang,
  file_conflicts, recording_runs,
  # `ui/stop_command` is a LEAF (`../types` + `../lib/logging`), so this does
  # not drag the `ui/` tree in — `ui/` modules import THIS one, not the other
  # way round, and that direction is preserved.
  ui / stop_command,
  communication, dap,
  event_helpers,
  .. / common / ct_event,
  services / [
    event_log_service, debugger_service, editor_service,
    flow_service, search_service, shell_service
  ],
  # `electron_lib` is NOT here, and its absence is what makes this module
  # web-buildable. It was imported for exactly one symbol — `inElectron`, read
  # by the two `if inElectron:` blocks below — and pulling Electron's whole
  # `fs` / `child_process` / `path` binding layer in to read one bool is what
  # made `-d:ctWeb` builds of the renderer impossible: `electron_lib` is
  # `{.error.}` on that arm by design. `lib/electron_presence` answers the same
  # question by probing the runtime, and imports nothing.
  lib/[ logging, monaco_lib, monaco_appearance, jslib, misc_lib, electron_presence ],
  ui/file_conflict_dialog,
  # Pure, DOM-free decision for the context menu's non-interactive hint row.
  viewmodel/views/context_menu_hint,
  platform_host,
  lsp_client, lsp_controller

# (alexander): if i remember correctly: to prevent clashes with other dom-related modules
from std / dom import Element, getAttribute, Node, preventDefault, document, window,
                Document, getElementById, querySelectorAll, querySelector,
                getElementsByClassName, contains, add


var configureUiIPC*: js # app-global
var ipc*: js # app-global
var socketdebug*: js # app-global

var start* = now() # app-global

var electron* {.importc.}: JsObject # app-global
var Chart* {.importc.}: JsObject # app-global
var vex* {.importc.}: JsObject # app-global
var tippy* {.importc.}: JsObject # app-global
var monaco* {.importc.}: Monaco # app-global
var fuzzysort* {.importc.}: Fuzzysort # app-global
var noUiSlider* {.importc.}: js # app-global
var sharedDirectRedraw*: proc()
proc wNumb*(options: js): js {.importc.}
proc readFileUtf8*(path: cstring): Future[cstring] {.async.} =
  ## A source file's text, through the platform facade — NS1's call-site
  ## migration.
  ##
  ## This was `require('fs').promises.readFile`, which is a node call: on the
  ## web it is a `ReferenceError`, not a refusal. Through the facade the same
  ## five call sites read the project store in a tab and the disk on a desktop,
  ## with no branch here.
  ##
  ## **The signature and the ERROR CONTRACT are both preserved, and the second
  ## one is the part that is easy to lose.** `readFile` REJECTS when a file
  ## cannot be read, and all five callers wrap this in `except:` and log a
  ## warning naming the file. Returning `""` on failure would type-check and
  ## satisfy four of them — the fifth guards only on `isNil`, so an unreadable
  ## file would be cached as that file's contents and the editor would show it
  ## blank, with the warning no longer printed because nothing raised. Hence
  ## `ctOrRaise`, whose own doc comment carries this case and whose test pins
  ## it (`tests/platform_bootstrap_test.nim`).
  let outcome = await ctPlatform().fs.readText($path)
  return ctOrRaise(outcome).cstring

proc duration*(name: string) =
  echo &"TIME {name} {now() - start}"

if inElectron:
  ipc = electron.ipcRenderer
  data.ipc = ipc
  initLspClient(ipc)
  initLspController()
else:
  ipc = undefined

var escapeHandler*: proc: void # app-global
escapeHandler = nil
var contextMenuHandlers*: seq[proc(ev: Event)] # app-global

template componentContainerClass*(class: string = ""): cstring =
  cstring("component-container " & class)

proc renderContextMenu*(self: ContextMenu): dom.Node =
  let root = kdom.document.createElement("div")
  root.class = cstring"context-menu"
  root.setAttribute(cstring"tabindex", cstring"0")
  root.addEventListener(cstring"blur", proc(e: Event) =
    self.dom.toJs.classList.remove("visible"))

  for key, option in self.options:
    closureScope:
      let action = self.actions[key]
      let optionDom = kdom.document.createElement("div")
      optionDom.class = cstring"context-menu-option ct-menu-item"
      optionDom.addEventListener(cstring"click", proc(e: Event) =
        action()
        self.dom.toJs.classList.remove("visible"))

      let textDom = kdom.document.createElement("div")
      textDom.class = cstring"context-menu-option-text"
      textDom.appendChild(kdom.document.createTextNode(option))
      optionDom.appendChild(textDom)
      root.appendChild(optionDom)

  return cast[dom.Node](root)


proc loadTheme*(name: cstring; onApplied: proc() = nil)

proc loadShellTheme*(data: Data, name: cstring) =
  let shellComponent = data.shellComponent(0)
  shellComponent.shell.options.theme = shellComponent.themes[name]

# ---------------------------------------------------------------------------
# CodeTracer's Monaco colour themes
# ---------------------------------------------------------------------------
#
# `monaco.editor.create({theme: "codetracerDark"})` names a theme; it does not
# define one.  Monaco resolves an UNKNOWN theme name to its built-in `vs`
# light theme silently — no exception, no console warning — so a surface that
# creates an editor before anything has registered `codetracerDark` comes up
# light-themed inside a dark application.  Nothing in the DOM says so except
# the class Monaco stamps on the editor root (`vs` instead of `vs-dark`) and
# the canvases it paints from the theme rather than from CSS: the minimap and
# the overview ruler, which render as a white slab down the side of the
# editor.
#
# That is exactly what a `ct review` window used to look like.  The
# definitions lived inside `ui/editor.nim`'s source-editor bootstrap, so they
# ran only once a *source* tab had been created; a review whose visible tab is
# the unified diff (`ui/unified_diff.nim`) never created one, and its Monaco
# instance therefore rendered under `vs`.
#
# The registration lives here, next to `loadMonacoTheme`, because
# `ui/ui_imports` re-exports this module — so every Monaco host in the
# frontend can reach it — and because `monacoThemeName` below makes it
# impossible to *pick* one of these theme names without also registering it.
#
# `monaco.editor.setTheme` has the same silent fallback, and it is worse:
# switching an already-correct `vs-dark` editor to an unregistered name
# downgrades it to `vs` in place. `loadMonacoTheme` below therefore registers
# too, so neither of the two ways to name a theme can outrun its definition.

var monacoThemesDefined = false
  ## Registration is idempotent and cheap after the first call; Monaco keeps
  ## the definitions in a process-global registry, so redefining them on every
  ## editor creation would be wasted work rather than a correctness problem.

proc ensureMonacoThemesDefined*() =
  ## Register `codetracerWhite` and `codetracerDark` with Monaco, once.
  ##
  ## Must be called before any `monaco.editor.create` /
  ## `monaco.editor.createDiffEditor` that names one of them —
  ## `monacoThemeName` does it for every caller that asks for a theme by
  ## configuration, which is all of them.
  ##
  ## The definitions are `lib/monaco_appearance`'s, which the StoryBook bundle
  ## registers too.
  if monacoThemesDefined:
    return
  try:
    defineCodeTracerMonacoThemes()
    monacoThemesDefined = true
  except:
    # Leave the flag down so a later caller (one running after Monaco has
    # finished loading) retries rather than inheriting a half-registered
    # registry.
    cerror "renderer: defining monaco themes: " & getCurrentExceptionMsg()

proc monacoThemeName*(configTheme: cstring): cstring =
  ## The Monaco theme that matches CodeTracer's configured theme, with the
  ## definitions guaranteed to be registered by the time it returns.
  ##
  ## Every Monaco host picks its theme through this one proc so that naming a
  ## theme and defining it cannot come apart again — the failure mode is
  ## invisible (see the note above), so the two steps are deliberately not
  ## separable.
  ##
  ## `default_white` is the only light theme CodeTracer ships; `default_dark`,
  ## `default_black` and `mac_classic` all map to `codetracerDark`, matching
  ## `monacoThemeNames` below.
  ensureMonacoThemesDefined()
  # A nil theme (a config not loaded yet) is the dark default: `$` of a nil
  # cstring would raise on the JS backend.
  cstring(monacoThemeFor(if configTheme.isNil: "" else: $configTheme))

proc loadMonacoTheme*(themeName: cstring) =
  ## Switch every live Monaco instance to `themeName`.
  ##
  ## The definitions are registered first: `setTheme` with a name Monaco does
  ## not know silently resolves to the built-in light `vs`, so a theme switch
  ## in a window that had never registered them would turn a correctly dark
  ## editor light.
  ensureMonacoThemesDefined()
  monaco.editor.toJs.setTheme(themeName)

proc gotoLine*(line: int, highlight: bool = false, change: bool = false) {.exportc.}
proc lowAsm*(data: Data): bool
proc highlightLine*(path: cstring, line: int)
proc saveFiles*(data: Data, path: cstring = cstring"", saveAs: bool = false): int {.discardable.}
proc step*(data: Data, action: CtEventKind, repeat: int = 1, fromShortcutArg: bool = false, taskId: TaskId = NO_TASK_ID)
proc openLocation*(data: Data, path: cstring, line: int, col: int = utils.NO_COLUMN) {.async.}

# UTILS

# TODO: templates


proc viewerPanel*(data: Data): GoldenContentItem =
  ## The GoldenLayout panel the most recent editor tab lives in, or nil.
  ##
  ## THE ID REGISTER AND THE COMPONENT TABLE ROUTINELY DISAGREE, and this used
  ## to read straight through the disagreement:
  ## `componentMapping[EditorView][openComponentIds[EditorView][^1]].layoutItem`.
  ## `openComponentIds` is appended to by GoldenLayout's own `tab` callback for
  ## every tab it creates, while `componentMapping` is populated by
  ## `createUIComponents`, which walks `resolvedConfig` ONCE at startup. A
  ## layout loaded later therefore names tabs with no Nim component behind
  ## them — on the web that is the ordinary case, not an edge one — and the
  ## lookup then answers `undefined`, whose `.layoutItem` THROWS.
  ##
  ## Measured on the assembled bundle, pressing Stop after a Run: the editor
  ## registration's `tab` handler calls this proc, it threw
  ## `Cannot read properties of undefined (reading 'layoutItem')` from inside
  ## GoldenLayout's `loadLayout`, and `restoreSavedLayout` reported
  ## `layout: GoldenLayout rejected the edit layout`. The restore had already
  ## torn the debug layout down, so the return left the workspace EMPTY — no
  ## editor, no Files, no VCS, no tabs at all.
  ##
  ## So this walks BACK from the most recent id to the first one that has a
  ## component with a layout item, and answers nil when none does. Nil is a
  ## state every caller already handles (`if not editorPanel.isNil`), and it is
  ## the truth: there is no editor panel to hand back.
  if data.ui.layout.isNil:
    return nil
  let openIds = data.ui.openComponentIds[Content.EditorView]
  let mapping = data.ui.componentMapping[Content.EditorView]
  if openIds.len == 0 or mapping.isNil:
    return nil
  for index in countdown(openIds.high, 0):
    let id = openIds[index]
    if not mapping.hasKey(id):
      continue
    let component = mapping[id]
    if component.isNil or component.layoutItem.isNil:
      continue
    return cast[GoldenContentItem](component.layoutItem.parent)
  nil


proc editorPanel*(data: Data, editorView: EditorView): GoldenContentItem =
  data.ui.editorPanels[editorView]


proc currentLine*(data: Data): int =
  data.services.debugger.location.line


func isReviewDatasetSession*(data: Data): bool =
  ## Is this window a review opened from an exported dataset?
  ##
  ## True for `ct review <PATH>` and for the agent handoff — the launches that
  ## carry `StartOptions.withDeepReview`, where the index process was handed
  ## the dataset and serves every review file's text out of
  ## `DeepReviewFileData.sourceContent` (`index/config.reviewSourceLookup`).
  ##
  ## Deliberately NARROWER than `deepReviewActive`, which is also set by
  ## `ui/vcs.startReviewForTraceDiff` — DeepReview-GUI.md §1's launch method 2,
  ## where a *recorded trace* carries its diff.  That window has the real
  ## working tree in front of it and its tabs are read from disk as usual, so
  ## nothing about it should change.
  not data.isNil and data.startOptions.withDeepReview

proc saveConfig*(data: Data, layoutConfig: GoldenLayoutConfig) =
  # kout layoutConfig.toJs
  # A review runs on a layout that is not the debugging one: since RV-2 the
  # dataset launch opens the EDITOR layout, which deliberately omits EVENT
  # LOG, CALLTRACE, TIMELINE, TERMINAL OUTPUT, STATE and SCRATCHPAD
  # (DeepReview-GUI.md §1.1).  This proc always saves under the name
  # `default_layout`, so persisting it would clobber the user's real debug
  # layout and the next ordinary `ct` trace launch would come up missing
  # those panels.  Never persist a review's layout.
  if data.deepReviewActive:
    return
  # PLAT-45: a reset in flight persists nothing (see `layoutResetPending`).
  if data.ui.layoutResetPending:
    return
  let isEditMode = data.ui.mode == EditMode
  ipc.send "CODETRACER::save-config", js{
    name: cstring"default_layout",
    layout: JSON.stringify(layoutConfig.toJs),
    isEditMode: isEditMode}

var persistModeLayoutHook*: proc(data: Data) {.closure.}
  ## How the shutdown snapshot reaches the per-mode store.
  ##
  ## `ui/mode_layouts.nim` cannot be imported here — it imports `ui_imports`,
  ## which imports this module — so this is the seam, assigned by
  ## `ui/layout.nim`, which already imports both. Nil until the layout is
  ## initialised, and a no-op then: a window that never built a layout has no
  ## arrangement to save.

proc saveCurrentLayoutConfig*(data: Data) =
  ## Persist the latest GoldenLayout geometry at shutdown.
  ##
  ## SPLITTER DRAGS DO NOT TOGGLE `saveLayout`, which is why this exists at all
  ## and why it does more than the `stateChanged` handler does. `saveLayout` is
  ## set by the tab callbacks and by `stackCreated` / `columnCreated` /
  ## `rowCreated` / `itemDestroyed` — every way of changing the layout EXCEPT
  ## resizing it. A user who widens the file tree and reloads has made a change
  ## that no other path records.
  ##
  ## MEASURED: with only the `stateChanged` path, a drag that took the FILES
  ## stack from 304px to 464px left the stored layout at its previous 3071
  ## bytes, and the reload came back at 317px. The drag was the arrangement,
  ## and it was the arrangement that was lost.
  if data.ui.isNil or data.ui.layout.isNil or data.ui.layoutConfig.isNil:
    return
  # PLAT-45: the window is being reloaded onto the default; the snapshot this
  # would take is the arrangement being thrown away.
  if data.ui.layoutResetPending:
    return
  try:
    data.ui.resolvedConfig = data.ui.layout.saveLayout()
    data.saveConfig(data.ui.layoutConfig.fromResolved(data.ui.resolvedConfig))
  except:
    cerror "saveCurrentLayoutConfig: failed to save active layout"
  # AND INTO THE CURRENT MODE'S OWN STORE, which is the half `saveConfig`
  # cannot do: it sends an IPC message, and a browser has no index process to
  # receive it.
  if not persistModeLayoutHook.isNil:
    try:
      persistModeLayoutHook(data)
    except:
      cerror "saveCurrentLayoutConfig: failed to store the mode layout"

when defined(js):
  # NOT `if inElectron` ANY MORE, and the gate was the web's whole persistence
  # story. `beforeunload` is a browser event before it is an Electron one, and
  # restricting the shutdown snapshot to the desktop meant a tab that was
  # reloaded — the ordinary way a web user returns to their work — took the
  # last `stateChanged` save and lost everything after it, which is every
  # resize they had made.
  window.addEventListener(cstring"beforeunload", proc(e: Event) =
    data.saveCurrentLayoutConfig())

proc redrawAll* =
  if not sharedDirectRedraw.isNil:
    try:
      sharedDirectRedraw()
    except:
      cerror "redrawAll: error when calling shared direct redraw"

  data.ui.lastRedraw = now()
data.redraw = redrawAll

proc redrawAfterSessionSwitch* =
  ## Session switching changes Data's active session forwarding while keeping
  ## each GoldenLayout container alive. Refresh the mounted UI surfaces through
  ## the renderer owner so session_switch does not call the broad redraw entry
  ## point directly.
  redrawAll()

proc redrawAfterModeSwitch* =
  ## Edit/debug mode and read-only toggles update global layout/editor state.
  ## Keep the broad mounted-surface refresh owned by the renderer while those
  ## state transitions remain coordinated from ui_js.
  redrawAll()

proc removeLegacyRendererInstanceByKey*(key: cstring) =
  discard

proc removeLegacyRendererInstance*(label: cstring) =
  discard

proc redrawLegacyRendererInstance*(label: cstring): bool =
  return false


# proc getSelectionText: cstring =
#   var text = cstring""
#   let window = cast[JsObject](dom.window)
#   let document = cast[JsObject](dom.document)
#   let documentSelection = document.selection
#   if not window.getSelection.isNil:
#     let selection = window.getSelection()
#     text = cast[cstring](selection.toString())
#   elif not documentSelection.isNil:
#     let selectionRange = documentSelection.createRange()
#     text = cast[cstring](selectionRange.text)
#   # kout text
#   return text

var traceTime = Date.now() # per-replay
const traceRedrawLimit = 500

proc maybeRedrawTraces*(length: int) =
  let newTime = Date.now()
  if length <= 20 and newTime - traceTime > traceRedrawLimit or
     length > 20 and length <= 100 and newTime - traceTime > 5 * traceRedrawLimit or
     length > 100 and newTime - traceTime > 20 * traceRedrawLimit:
    traceTime = newTime
    redrawAll()
  else:
    log cstring(fmt"wait: {(newTime - traceTime)} {20 * traceRedrawLimit}")


  # TODO tabInfo.lowLevelMap = map
  # TODO tabInfo.name = if lowLevel == 2: map.name else: cstring""


proc asmTabLoad*(path: cstring, name: cstring): Future[void] =
  # TODO data.servics.tabLoad(path, name, data.lang, lowLevel=2)
  discard

# INIT

proc loadFlowUI*(ui: cstring): FlowUI =
  if ui == cstring"parallel":
    FlowParallel
  elif ui == cstring"inline":
    FlowInline
  else:
    FlowMultiline



# IPC HANDLERS

var helpers*: Helpers # app-global

proc destroyLayoutInstance(layout: GoldenLayout) {.importjs: "#.destroy()".}

proc resetLayoutState*(data: Data) =
  ## Tear down the current GoldenLayout instance so createUIComponents/tryInitLayout can rebuild from scratch.
  ##
  ## Every component in the old `componentMapping` is unregistered first.
  ## `data.viewsApi` survives the reset (it lives on the session, not on
  ## `data.ui`), so components that are merely dropped from the mapping keep
  ## their handlers subscribed on it; `createUIComponents` then registers a
  ## fresh generation on top.  That is how a re-record or a trace reload used
  ## to double every event handler in the app — most visibly as "Add to
  ## Scratchpad" appending one row per accumulated generation (#612).
  for content, mapping in data.ui.componentMapping:
    # `componentMapping` is only populated per-Content once a layout has been
    # built, so the entries are still nil on the very first reset.
    if mapping.isNil:
      continue
    for id, component in mapping:
      if component.isNil:
        continue
      try:
        component.unregister()
      except:
        cwarn fmt"layout: unregister failed for {content}#{id}: {getCurrentExceptionMsg()}"

  if not data.ui.layout.isNil:
    try:
      destroyLayoutInstance(data.ui.layout)
    except:
      cwarn fmt"layout: destroy failed: {getCurrentExceptionMsg()}"
    data.ui.layout = nil

  let pageLoaded = data.ui.pageLoaded
  let initEventReceived = data.ui.initEventReceived
  let fontSize = data.ui.fontSize
  keepStatusNotificationsAcrossReset(data.ui.status)

  data.ui = Components(
    editors: JsAssoc[cstring, EditorViewComponent]{},
    idMap: JsAssoc[cstring, int]{value: 0, chart: 0},
    layoutSizes: LayoutSizes(startSize: true),
    monacoEditors: @[],
    traceMonacoEditors: @[],
    fontSize: fontSize,
    focusHistory: @[],
    editModeHiddenPanels: @[],
    editModeLayout: nil,
  )
  data.ui.pageLoaded = pageLoaded
  data.ui.initEventReceived = initEventReceived

  for content in Content:
    data.ui.componentMapping[content] = JsAssoc[int, Component]{}
    data.ui.openComponentIds[content] = @[]

  if not data.services.eventLog.isNil:
    data.services.eventLog.restart()

proc createUIComponent(componentState: JsObject) =
  try:
    discard data.makeComponent(
      cast[Content](componentState.content),
      componentState.id.to(int),
      componentState.fullPath.to(cstring),
      componentState.noInfoMessage.to(cstring))
  except ValueError:
    cerror "createUIComponent: " & getCurrentExceptionMsg()

proc createUILayoutComponents(content: JsObject) =
  if content["type"].to(cstring) == cstring"component":
      createUIComponent(content.componentState)
  else:
    for key, contentConfig in content.content:
      createUILayoutComponents(contentConfig)

proc createUIComponents*(data: Data) =
  # create singletons
  discard data.makeMenuComponent()
  discard data.makeBuildComponent()
  discard data.makeErrorsComponent()
  discard data.makeStatusComponent(
    data.buildComponent(0), data.errorsComponent(0), data.ui.searchResults)
  discard data.makeSearchResultsComponent()
  discard data.makeRequestPanelComponent(0)
  discard data.makeCommandPaletteComponent()

  # create components defined in layout — after giving any editor or diff pane
  # whose saved id another tab already uses an id of its own (#835; see
  # `utils.claimWindowUniqueLayoutIds`).
  if not data.ui.resolvedConfig.isNil:
    data.claimWindowUniqueLayoutIds(data.ui.resolvedConfig.root)
    createUILayoutComponents(data.ui.resolvedConfig.root)

proc requestInitialPanelData*(data: Data) =
  ## Ask backend to resend panel data that isn't automatically replayed.
  data.viewsApi.emit(CtEventLoad, EmptyArg())
  # The terminal output's line view asks for the lines it shows
  # (`TerminalOutputVM.setViewport`).

# proc saveNew(data: Data, file: SaveFile) =
#   ipc.send "CODETRACER::save-new", file

# proc saveClose(data: Data, index: int) =
#   ipc.send "CODETRACER::save-close", index

var clearEditorFlowOnReloadHook*: proc(ed: EditorViewComponent) = nil
  ## Installed by `ui/editor.nim`: clears stale flow widgets/zones and flow
  ## Monaco decorations before replacing an editor's text on external reload.

proc clearEditorFlowBeforeReload(ed: EditorViewComponent) =
  if ed.isNil:
    return
  if not clearEditorFlowOnReloadHook.isNil:
    clearEditorFlowOnReloadHook(ed)
  elif not ed.monacoEditor.isNil and not ed.monacoEditor.decorations.toJs.isNil:
    ed.monacoEditor.decorations = ed.monacoEditor.deltaDecorations(
      ed.monacoEditor.decorations, newSeq[DeltaDecoration]())

proc onTabReloaded*(sender: js, response: jsobject(argId=cstring, value=TabInfo)) =
  var tab = data.services.editor.open[response.value.path]
  tab.source = response.value.source
  tab.sourceLines = response.value.sourceLines
  tab.changed = false
  redrawAll()
  tab.reloadChange = true
  let ed = data.ui.editors[response.value.path]
  if not ed.isNil:
    clearEditorFlowBeforeReload(ed)
    ed.monacoEditor.setValue(response.value.source)
  tab.changed = false

proc placeByRRTicks*(stops: var seq[Stop], currentStop: Stop): int =
  var resultIndex: int

  if stops.len == 0:
    stops.add(currentStop)
    resultIndex = 0
  else:
    var startIndex = 0
    var endIndex = stops.len
    while true:
      let midIndex = (startIndex + endIndex) div 2
      let midStop = stops[midIndex]
      var newMidIndex: int
      if currentStop.rrTicks < midStop.rrTicks:
        newMidIndex = (startIndex + midIndex) div 2
        if newMidIndex == midIndex:
          resultIndex = midIndex
          break
        endIndex = midIndex
      elif currentStop.rrTicks > midStop.rrTicks:
        newMidIndex = (midIndex + endIndex) div 2
        if newMidIndex == midIndex:
          resultIndex = midIndex + 1
          break
        startIndex = midIndex
      else:
        resultIndex = midIndex + 1
        break

    stops.insert(@[currentStop], resultIndex)

  return resultIndex

var tracepointStart* = 0i64 # per-replay

proc onContextStartTrace*(sender: js, response: seq[Tracepoint]) =
  data.services.trace.traceSessions.add(TraceSession(
    tracepoints: response,
    id: data.services.trace.traceSessions.len))
  data.pointList.lastTracepoint = 0
  data.pointList.redrawTracepoints = true
  # TODO inline toggleIn(response[0].line, text=cstring(&"log {response[0].expression}"))

proc onContextStartHistory*(sender: js, response: jsobject(inState=bool, expression=cstring)) =
  # TODO
  # # data.inStateHistory = response.inState
  # if response.inState:
  #   data.stateHistory[response.expression] = @[]
  #   data.stateHistoryGraphics[response.expression] = GraphicText
  # else:
  #   data.history.query = response.expression
  #   data.history.results = @[]
  # redrawAll()
  discard

proc onUploadTraceFileReceived*(sender: js, response: jsobject(argId=cstring, value=UploadedTraceData)) =
  jsAsFunction[proc(response: UploadedTraceData): void](data.network.futures["upload-trace-file"][response.argId])(response.value)

proc onDeleteOnlineTraceFileReceived*(sender: js, response: jsobject(argId=cstring, value=bool)) =
  jsAsFunction[proc(response: bool): void](data.network.futures["delete-online-trace-file"][response.argId])(response.value)

# TODO: make some kind of dsl?
# locals
proc onLoadLocalsReceived*(sender: js, response: jsobject(argId=cstring, value=JsAssoc[cstring, Value])) =
  jsAsFunction[proc(response: JsAssoc[cstring, Value]): void](data.network.futures["load-locals"][response.argId])(response.value)

# calltrace / callstack


proc onLoadCallstackReceived*(sender: js, response: jsobject(argId=cstring, value=seq[Call])) =
  jsAsFunction[proc(response: seq[Call]): void](data.network.futures["load-callstack"][response.argId])(response.value)


proc onLoadCallstackDirectChildrenBeforeReceived*(sender: js, response: jsobject(argId=cstring, value=seq[Call])) =
  jsAsFunction[proc(response: seq[Call]): void](data.network.futures["load-callstack-direct-children-before"][response.argId])(response.value)

# value
proc onExpandValueReceived*(sender: js, response: jsobject(argId=cstring, value=Value)) =
  jsAsFunction[proc(response: Value): void](data.network.futures["expand-value"][response.argId])(response.value)

proc onExpandValuesReceived*(sender: js, response: jsobject(argId=cstring, value=seq[Value])) =
  jsAsFunction[proc(response: seq[Value]): void](data.network.futures["expand-values"][response.argId])(response.value)

# editor

proc onTabLoadReceived*(sender: js, response: jsobject(argId=cstring, value=TabInfo)) =
  # cdebug "onTabLoadReceived"
  # console.debug response
  jsAsFunction[proc(response: TabInfo): void](data.network.futures["tab-load"][response.argId])(response.value)

proc onAsmLoadReceived*(sender: js, response: jsobject(argId=cstring, value=Instructions))=
  jsAsFunction[proc(response: Instructions): void](data.network.futures["asm-load"][response.argId])(response.value)
# search

proc onSearchCalltraceReceived*(sender: js, response: jsobject(argId=cstring, value=seq[Call])) =
  jsAsFunction[proc(response: seq[Call]): void](data.network.futures["search-calltrace"][response.argId])(response.value)

# on-  => call service callback and service updates lead to redraw

# await updateCalltrace() => send ipc, and get it back

proc onOpenLocation*(sender: js, response: types.Location) =
  # echo "open location"
  # kout response
  if response.isExpanded:
    discard data.services.editor.openExpanded(response)
  else:
    discard data.openLocation(response.highLevelPath, response.highLevelLine)

proc onCollapseExpansion*(sender: js, response: jsobject(path=cstring, line=int, expansionFirstLine=int, update=MacroExpansionLevelUpdate))  =
  let expandEditorId = cstring(fmt"expanded-{response.expansionFirstLine}")
  if data.ui.editors.hasKey(expandEditorId):
    var editor = data.ui.editors[expandEditorId]
    editor.isExpanded = false
    data.redraw()
  # kout response

proc onCollapseAllExpansion*(sender: js, response: jsobject(path=cstring, line=int, expansionFirstLine=int, update=MacroExpansionLevelUpdate)) =
  ## Collapse all expanded macro view zones across all editors.
  ## Iterates over all editors that have expanded macro sections and
  ## marks each one as not expanded, then triggers a redraw.
  var collapsedAny = false
  for editorId, editor in data.ui.editors:
    if editor.isExpanded:
      editor.isExpanded = false
      collapsedAny = true
    # Also collapse any expanded child editors within this editor
    for line, expandedEditor in editor.expanded:
      if expandedEditor.isExpanded:
        expandedEditor.isExpanded = false
        collapsedAny = true
  if collapsedAny:
    data.redraw()

proc onFollowHistory*(sender: js, response: jsobject(address=cstring)) =
  redrawAll()

proc expand*(path: cstring, line: int) {.exportc, used.} =
  ## Send a macro expansion request to the backend via the DAP protocol.
  ##
  ## The backend looks up the macro_sourcemap for this path/line, resolves
  ## the expansion, and returns a Location with expansion fields populated.
  ## The response is handled by the `ct/update-expansion` DAP response
  ## handler which opens the expanded code inline or in a tab.
  ##
  ## Under `-d:ctInExtension` (the JS suites built with dap's extension arm)
  ## `DapApi` has no `seq` / `sessionId`; the request is the renderer's alone.
  when not defined(ctInExtension):
    # `DapApi.seq` collides with something in this module's import
    # graph: `d.seq` for `d: DapApi` resolves to a typedesc lookup
    # (probably via UFCS visibility of `seq[T]`) before reaching the
    # DapApi field. dap.nim's own scope does not trip this — its
    # imports are narrower — so we read the field through accessors
    # exported there.
    let dap = data.dapApi
    let packet = js{
      `seq`:      readSeq(dap),
      `type`:     cstring"request",
      command:    cstring"ct/update-expansion",
      arguments:  js{
        path: path,
        line: line,
        update: js{
          kind: cstring"MacroUpdateExpand",
          times: 1
        }
      }
    }
    bumpSeq(dap)
    packet["sessionId"] = dap.sessionId
    # The tab's replay, which the main process selects (`dap.stampReplay`).
    packet.stampReplay(dap)
    ipc.send("CODETRACER::dap-raw-message", packet)

var debugResponse* = DebugOutput(kind: DebugResult, output: cstring"") # per-replay

proc onDebugOutput*(sender: js, response: jsobject(output=DebugOutput)) =
  clog fmt"debug output: {response.output}"
  debugResponse = response.output
  # if .replHistory.len > 0 and data.replHistory[^1][1].len == 0:
  #   echo "repl history"
  #   data.replHistory[^1][1] = response.output

  redrawAll()


# data.logs = js{}

# TODO
proc onLogOutput*(sender: js, response: jsobject(debuggerA=cstring, gdb=cstring)) =
  discard

proc onAddBreakpoint*(sender: js, response: jsobject(path=cstring, line=int)) =
  data.services.debugger.addBreakpoint(response.path, response.line)
  data.ui.editors[response.path].refreshEditorLine(response.line)

# `onRunTo` USED TO BE HERE — the receiver half of the dead `CODETRACER::run-to`
# loop described in `services/debugger_service.nim`. Deleted with its sender.

# UI HANDLERS

## JUMP

proc jumpInlineCall*(path: cstring, line: int, name: cstring) =
  ipc.send "CODETRACER::inline-call-jump", types.Location(path: path, line: line, functionName: name)




# TODO
#proc macroExpansionJump*(path: cstring, line: int) {.async.} =
  #await tabLoad(path, cstring"", data.lang)
  #highlightLine(path, line)


proc codeIDJump*(codeID: int64) =
  ipc.send "CODETRACER::codeID-jump", js{codeID: codeID}

proc jumpLocation*(location: types.Location) {.async.} =
  # TODO await tabLoad(location.path, cstring"", data.lang)
  highlightLine(location.path, location.line)

## MOVE
var listingStepsByInstruction*: proc(action: CtEventKind): bool = nil
  ## Whether a step `action` goes by one machine instruction: set by the
  ## window (`ui_js.nim`), which knows the tab's Low Level Code listing. True
  ## while that listing has the keyboard focus and its engine steps by
  ## instruction (`LowLevelCodeVM.instructionStepRequest`) — then the step
  ## carries DAP's `granularity: "instruction"`, as the terminal's and the
  ## GPUI window's do. A hook rather than an import: `ui/` modules import
  ## this one, not the other way round.

proc step*(
    data: Data,
    action: CtEventKind,
    repeat: int = 1,
    fromShortcutArg: bool = false,
    taskId: TaskId = NO_TASK_ID) =
  let taskId = if taskId == NO_TASK_ID: genTaskId(Step) else: taskId
  if fromShortcutArg:
    cdebug &"shortcut for step {action}", taskId
  else:
    cdebug &"renderer: step call for step {action}", taskId

  # FU-E: gate rapid successive DAP step requests on the same in-flight
  # signal used by `dapStep` in ``ui/debug_toolbar.nim``.  Without this guard,
  # holding F10 (or rapid-clicking the toolbar) could queue several
  # `DapNext` requests before the previous `stopped` / `CtCompleteMove`
  # notification landed, racing the UI's `currentStep` / location state
  # and occasionally dropping a request on the backend side.  The
  # middleware flips `data.status.stableBusy` back to `false` on
  # `CtCompleteMove`, so this check naturally re-enables stepping the
  # moment the previous step is acknowledged.
  if not data.status.isNil and data.status.stableBusy:
    cdebug &"renderer: step {action} ignored — prior step still in flight", taskId
    return

  # for now directly depend here on the active view
  # maybe we should instead pass it as arg from the action handlers
  var editorView: EditorView
  if not data.ui.editors[data.services.editor.active].isNil:
    editorView = data.ui.editors[data.services.editor.active].editorView
  else:
    editorView = ViewSource

  # eventually always sending a different custom ct/step with more args?
  data.viewsApi.receive(InternalNewOperation, NewOperation(name: ($action).cstring, stableBusy: true).toJs, data.viewsApi.asSubscriber)
  let stepArgs = DapStepArguments(threadId: 1).toJs # TODO: For now hardcode the threadId
  if not listingStepsByInstruction.isNil and listingStepsByInstruction(action):
    stepArgs["granularity"] = cstring"instruction"
  data.dapApi.sendCtRequest(action, stepArgs)

template forwardContinue*(fromShortcut: bool) =
  data.step DapContinue, fromShortcutArg=fromShortcut

template next*(fromShortcut: bool) =
  data.step DapNext, fromShortcutArg=fromShortcut

template stepIn*(fromShortcut: bool) =
  data.step DapStepIn, fromShortcutArg=fromShortcut

template stepOut*(fromShortcut: bool) =
  data.step DapStepOut, fromShortcutArg=fromShortcut

template reverseContinue*(fromShortcut: bool) =
  data.step DapReverseContinue, fromShortcutArg=fromShortcut

template reverseNext*(fromShortcut: bool) =
  data.step DapStepBack, fromShortcutArg=fromShortcut

template reverseStepIn*(fromShortcut: bool) =
  data.step CtReverseStepIn, fromShortcutArg=fromShortcut

template reverseStepOut*(fromShortcut: bool) =
  data.step CtReverseStepOut, fromShortcutArg=fromShortcut

# proc continueTo(breakpoints) =
#   changeLine(data.lastLine)
#   data.stableBusy = true
#   data.currentOperation = "continue"
#   event data.currentOperation
#   ipc.send "CODETRACER::continue-to", js{breakpoints: breakpoints}

# proc continueToFirst* =
#   if not data.stableBusy:
#     continueTo(data.breakpoints)

proc stopAction* {.locks: 0.}=
  ## *Stop* — end the debugging session and return the workspace to Edit mode.
  ##
  ## This body was `discard` from commit `3fc21a75` (the initial open-source
  ## release) until now, while `src/config/default_config.yaml:75` bound
  ## `SHIFT+F5` to it and `ui_js.nim`'s action table dispatched to it: a
  ## command that was bound, reachable and inert.
  ##
  ## Stop ENDS the session: the replay backend is terminated and the tab
  ## becomes an edit tab a new debugging session can be started in. It is NOT
  ## a pause — *Pause* is a separate, resumable operation that does not exist
  ## yet. The behaviour and the spec citations that settle it are all in
  ## `ui/stop_command.nim`, which is a leaf a node suite can import —
  ## `renderer.nim` is not, which is how an empty body survived here for the
  ## life of the repository.
  discard stopReplaySession(data)


proc swapThemeHrefImpl(link: js; newHref, newName, prevHref, prevName: cstring;
                       onApplied: proc())
    {.importjs: """
(function(link, newHref, newName, prevHref, prevName, onApplied){
  // A swap still loading when the user picks again is abandoned.
  var stale = document.getElementById('theme-pending');
  if (stale && stale.parentNode) { stale.onload = stale.onerror = null; stale.parentNode.removeChild(stale); }
  var next = document.createElement('link');
  next.rel = 'stylesheet';
  next.id = 'theme-pending';
  next.dataset.theme = newName;
  var settled = false;
  function fail(why){
    if (settled) { return; }
    settled = true;
    next.onload = next.onerror = null;
    console.error("[THEME] '" + newName + "' did not apply (" + why +
      "); keeping '" + prevName + "'. This deployment does not serve " +
      newHref);
    if (next.parentNode) { next.parentNode.removeChild(next); }
  }
  function commit(){
    // Abandoned by a later pick while its assets were warming up.
    if (!next.parentNode || document.getElementById('theme-pending') !== next) { return; }
    // Colour transitions would otherwise animate every control from the old
    // theme's fill to the new one (white blocks fading out in dark). Off for
    // the swap, flushed, then back on.
    var still = document.createElement('style');
    still.textContent = '*, *::before, *::after { transition: none !important; }';
    document.head.appendChild(still);
    if (link.parentNode) { link.parentNode.removeChild(link); }
    next.id = 'theme';
    if (onApplied) { onApplied(); }
    void getComputedStyle(document.body).color;
    void document.body.offsetHeight;
    requestAnimationFrame(function(){
      requestAnimationFrame(function(){
        if (still.parentNode) { still.parentNode.removeChild(still); }
      });
    });
  }
  // Everything the new sheet needs to draw, fetched and decoded BEFORE it
  // takes over: its icon images, and the font faces it registered (the
  // same files as the current theme's, but new font objects that would
  // otherwise load lazily and show the system serif for a frame).
  function warmUp(sheet){
    var waits = [];
    var seen = {};
    var re = /url\(\s*["']?([^"')]+)["']?\s*\)/g;
    var rules = sheet.cssRules;
    for (var i = 0; i < rules.length; i++) {
      var text = rules[i].cssText;
      if (text.indexOf('url(') < 0 || rules[i] instanceof CSSFontFaceRule) { continue; }
      var m;
      while ((m = re.exec(text)) !== null) {
        var u = m[1];
        if (u.indexOf('data:') === 0 || seen[u]) { continue; }
        seen[u] = true;
        var img = new Image();
        img.src = new URL(u, next.href).href;
        waits.push(img.decode().catch(function(){}));
      }
    }
    if (document.fonts) {
      document.fonts.forEach(function(face){
        if (face.status === 'unloaded') { waits.push(face.load().catch(function(){})); }
      });
    }
    // Never hold the switch hostage to a slow or missing asset.
    var cap = new Promise(function(done){ setTimeout(done, 1500); });
    Promise.race([Promise.all(waits), cap]).then(function(){
      requestAnimationFrame(commit);
    });
  }
  next.onerror = function(){ fail("the stylesheet did not load"); };
  next.onload = function(){
    if (settled) { return; }
    var rules = null;
    try {
      rules = next.sheet && next.sheet.cssRules;
    } catch (e) {
      // A sheet the document may not read is still a sheet that loaded.
      // Cannot happen same-origin, and guessing "broken" here would drop a
      // working theme.
      settled = true;
      commit();
      return;
    }
    if (!(rules && rules.length > 0)) { fail("the stylesheet parsed to zero rules"); return; }
    settled = true;
    next.onload = next.onerror = null;
    warmUp(next.sheet);
  };
  next.href = newHref;
  // BEFORE the current sheet, so the current one keeps winning every rule
  // (the page does not change at all) until `commit` removes it.
  link.parentNode.insertBefore(next, link);
})(#, #, #, #, #, #)
""".}
  ## Load the theme at `newHref` BEHIND the current `#theme` sheet, warm up
  ## its fonts and icon images, and only then remove the current one (D-48).
  ##
  ## ## Why not just repoint `#theme.href`
  ##
  ## That is what this did until 2026-11-20. Changing a stylesheet link's
  ## `href` drops the old sheet AT ONCE, and the new one applies only after
  ## it has been fetched and parsed — so View → theme painted at least one
  ## frame with no theme at all: system serif text, blank buttons and the
  ## caption bar's icons at their natural (huge) size. Swapping two links on
  ## `load` alone still showed serif text and blank icons for a frame, because
  ## the new sheet's fonts and images load lazily once it applies; hence the
  ## warm-up, capped at 1.5 s. A sheet that fails (below) is
  ## simply removed, so the old theme stays without any revert step.
  ##
  ## ## The swap used to be two unconditional assignments
  ##
  ## `link.href = …; link.dataset.theme = name`, with nothing asking whether the
  ## stylesheet existed. On the web deployment it usually does not: the entry
  ## document declares ONE theme (`rendererThemeStylesPath`), the assembly step
  ## compiles exactly two sheets, and the Themes menu offers FOUR. So three of
  ## the four menu items pointed the link at a URL the bundle does not carry.
  ##
  ## And an absent URL there does not fail — Cloudflare Pages answers anything
  ## it cannot resolve with the SPA entry document at `200 text/html`, which is
  ## measured in this repo (`web_deployment.nim`: "`/nope` 200 — no rule at
  ## all; served anyway"). The browser then drops the previous sheet, takes
  ## delivery of an HTML page, finds no rules in it, and the whole application
  ## renders unstyled — while `dataset.theme` records that the switch
  ## succeeded.
  ##
  ## ## Why the check is "did it produce rules", not "was it an error"
  ##
  ## Both, because the two hosts fail differently. A MIME-rejected sheet fires
  ## `error`; a sheet that is served and parses to nothing fires `load`. Asking
  ## only the first misses the deployed case entirely, which is the one that
  ## has shipped. `cssRules.length > 0` is the question that is true of a real
  ## theme on both hosts and false of an entry document on either.
  ##
  ## THIS IS NOT A SUBSTITUTE FOR THE SERVER ANSWERING 404, and it does not
  ## depend on it. Even against a correct 404 the old code would have unstyled
  ## the app, because it never looked. Making the host 404 is a separate change
  ## with a blocker recorded in `rewritePrefixes` — `/demo` on a language host
  ## is served ONLY by the SPA fallback, so a `404.html` would take it out.

proc ensureBundledDesignFontsImpl() {.importjs: """
(function() {
  if (typeof document === 'undefined' || !document.head) return;
  if (document.getElementById('ct-bundled-design-fonts')) return;
  var faces = [
    { fam: 'SpaceGrotesk', weight: 300, style: 'normal', file: 'SpaceGrotesk-Light.woff2', fmt: 'woff2', dsRel: 'SpaceGrotesk_Complete/Fonts/WEB/fonts/SpaceGrotesk-Light.woff2' },
    { fam: 'SpaceGrotesk', weight: 400, style: 'normal', file: 'SpaceGrotesk-Regular.woff2', fmt: 'woff2', dsRel: 'SpaceGrotesk_Complete/Fonts/WEB/fonts/SpaceGrotesk-Regular.woff2' },
    { fam: 'SpaceGrotesk', weight: 500, style: 'normal', file: 'SpaceGrotesk-Medium.woff2', fmt: 'woff2', dsRel: 'SpaceGrotesk_Complete/Fonts/WEB/fonts/SpaceGrotesk-Medium.woff2' },
    { fam: 'SpaceGrotesk', weight: 600, style: 'normal', file: 'SpaceGrotesk-SemiBold.woff2', fmt: 'woff2', dsRel: 'SpaceGrotesk_Complete/Fonts/WEB/fonts/SpaceGrotesk-SemiBold.woff2' },
    { fam: 'SpaceGrotesk', weight: 700, style: 'normal', file: 'SpaceGrotesk-Bold.woff2', fmt: 'woff2', dsRel: 'SpaceGrotesk_Complete/Fonts/WEB/fonts/SpaceGrotesk-Bold.woff2' },
    { fam: 'SpaceMono', weight: 400, style: 'normal', file: 'SpaceMono-Regular.ttf', fmt: 'truetype', dsRel: 'SpaceGrotesk_Complete/Fonts/Space_Mono/SpaceMono-Regular.ttf' },
    { fam: 'SpaceMono', weight: 700, style: 'normal', file: 'SpaceMono-Bold.ttf', fmt: 'truetype', dsRel: 'SpaceGrotesk_Complete/Fonts/Space_Mono/SpaceMono-Bold.ttf' },
    { fam: 'SpaceMono', weight: 400, style: 'italic', file: 'SpaceMono-Italic.ttf', fmt: 'truetype', dsRel: 'SpaceGrotesk_Complete/Fonts/Space_Mono/SpaceMono-Italic.ttf' },
    { fam: 'SpaceMono', weight: 700, style: 'italic', file: 'SpaceMono-BoldItalic.ttf', fmt: 'truetype', dsRel: 'SpaceGrotesk_Complete/Fonts/Space_Mono/SpaceMono-BoldItalic.ttf' },
    { fam: 'FiraMono', weight: 400, style: 'normal', file: 'FiraMono-Regular.ttf', fmt: 'truetype', dsRel: 'Fira_Mono/FiraMono-Regular.ttf' },
    { fam: 'FiraMono', weight: 500, style: 'normal', file: 'FiraMono-Medium.ttf', fmt: 'truetype', dsRel: 'Fira_Mono/FiraMono-Medium.ttf' },
    { fam: 'FiraMono', weight: 700, style: 'normal', file: 'FiraMono-Bold.ttf', fmt: 'truetype', dsRel: 'Fira_Mono/FiraMono-Bold.ttf' },
    // The code faces a user can pick from View > Fonts (D-81). Shipped only
    // in public/resources/fonts (no design-system copy, so no `dsRel`).
    { fam: 'Fira Code', weight: 400, style: 'normal', file: 'FiraCode/FiraCode-Regular.woff2', fmt: 'woff2' },
    { fam: 'Fira Code', weight: 700, style: 'normal', file: 'FiraCode/FiraCode-Bold.woff2', fmt: 'woff2' },
    { fam: 'Commit Mono', weight: 400, style: 'normal', file: 'CommitMono/CommitMono-400-Regular.ttf', fmt: 'truetype' },
    { fam: 'Commit Mono', weight: 700, style: 'normal', file: 'CommitMono/CommitMono-700-Regular.ttf', fmt: 'truetype' },
    { fam: 'Commit Mono', weight: 400, style: 'italic', file: 'CommitMono/CommitMono-400-Italic.ttf', fmt: 'truetype' },
    { fam: 'Commit Mono', weight: 700, style: 'italic', file: 'CommitMono/CommitMono-700-Italic.ttf', fmt: 'truetype' },
    { fam: 'Cascadia Code', weight: 400, style: 'normal', file: 'CascadiaCode/CascadiaCode-Regular.woff2', fmt: 'woff2' },
    { fam: 'Cascadia Code', weight: 700, style: 'normal', file: 'CascadiaCode/CascadiaCode-Bold.woff2', fmt: 'woff2' },
    { fam: 'Cascadia Code', weight: 400, style: 'italic', file: 'CascadiaCode/CascadiaCode-Italic.woff2', fmt: 'woff2' },
    { fam: 'Cascadia Code', weight: 700, style: 'italic', file: 'CascadiaCode/CascadiaCode-BoldItalic.woff2', fmt: 'woff2' },
    { fam: 'Victor Mono', weight: 400, style: 'normal', file: 'VictorMono/VictorMono-Regular.woff2', fmt: 'woff2' },
    { fam: 'Victor Mono', weight: 700, style: 'normal', file: 'VictorMono/VictorMono-Bold.woff2', fmt: 'woff2' },
    { fam: 'Victor Mono', weight: 400, style: 'italic', file: 'VictorMono/VictorMono-Italic.woff2', fmt: 'woff2' },
    { fam: 'Victor Mono', weight: 700, style: 'italic', file: 'VictorMono/VictorMono-BoldItalic.woff2', fmt: 'woff2' },
    { fam: 'Rec Mono Linear', weight: 400, style: 'normal', file: 'RecMonoLinear/RecMonoLinear-Regular-1.085.ttf', fmt: 'truetype' },
    { fam: 'Rec Mono Linear', weight: 700, style: 'normal', file: 'RecMonoLinear/RecMonoLinear-Bold-1.085.ttf', fmt: 'truetype' },
    { fam: 'Rec Mono Linear', weight: 400, style: 'italic', file: 'RecMonoLinear/RecMonoLinear-Italic-1.085.ttf', fmt: 'truetype' },
    { fam: 'Rec Mono Linear', weight: 700, style: 'italic', file: 'RecMonoLinear/RecMonoLinear-BoldItalic-1.085.ttf', fmt: 'truetype' }
  ];
  var baseHref = (document.baseURI || (typeof location !== 'undefined' ? location.href : '')) || '';
  var cssLines = [];
  var isFile = baseHref.indexOf('file://') === 0;
  var nodeFs = null, nodePath = null, nodeUrl = null;
  if (isFile && typeof require === 'function') {
    try {
      nodeFs = require('fs');
      nodePath = require('path');
      nodeUrl = require('url');
    } catch (_) {}
  }
  function toFileUrl(p) {
    if (nodeUrl && nodeUrl.pathToFileURL) return nodeUrl.pathToFileURL(p).href;
    return 'file://' + encodeURI(p);
  }
  var appDir = '';
  if (isFile && nodeUrl && nodeUrl.fileURLToPath && nodePath) {
    try { appDir = nodePath.dirname(nodeUrl.fileURLToPath(baseHref)); } catch (_) {}
  }
  var cwd = (typeof process !== 'undefined' && process.cwd) ? process.cwd() : '';
  var envInstall = (typeof process !== 'undefined' && process.env && process.env.CODETRACER_INSTALL_DIR) ? process.env.CODETRACER_INSTALL_DIR : '';

  for (var i = 0; i < faces.length; i++) {
    var f = faces[i];
    var srcs = [];
    if (isFile && nodeFs && nodePath) {
      var candidates = [];
      if (appDir) {
        candidates.push(nodePath.join(appDir, 'public', 'resources', 'fonts', f.file));
        if (f.dsRel) candidates.push(nodePath.resolve(appDir, '..', '..', 'libs', 'codetracer-design-system', f.dsRel));
        candidates.push(nodePath.resolve(appDir, '..', '..', 'src', 'public', 'resources', 'fonts', f.file));
      }
      if (envInstall) {
        candidates.push(nodePath.join(envInstall, 'public', 'resources', 'fonts', f.file));
        if (f.dsRel) candidates.push(nodePath.join(envInstall, 'libs', 'codetracer-design-system', f.dsRel));
      }
      if (cwd) {
        candidates.push(nodePath.join(cwd, 'src', 'public', 'resources', 'fonts', f.file));
        if (f.dsRel) candidates.push(nodePath.join(cwd, 'libs', 'codetracer-design-system', f.dsRel));
      }
      for (var c = 0; c < candidates.length; c++) {
        try {
          if (nodeFs.existsSync(candidates[c])) {
            srcs.push("url('" + toFileUrl(candidates[c]) + "') format('" + f.fmt + "')");
            break;
          }
        } catch (_) {}
      }
    }
    if (srcs.length === 0) {
      try {
        var u1 = new URL('public/resources/fonts/' + f.file, baseHref).href;
        srcs.push("url('" + u1 + "') format('" + f.fmt + "')");
      } catch (_) {
        srcs.push("url('public/resources/fonts/" + f.file + "') format('" + f.fmt + "')");
      }
      if (!isFile && f.dsRel) {
        srcs.push("url('/libs/codetracer-design-system/" + f.dsRel + "') format('" + f.fmt + "')");
      }
    }
    cssLines.push(
      "@font-face { font-family: '" + f.fam + "'; font-weight: " + f.weight +
      "; font-style: " + f.style + "; font-display: swap; src: " + srcs.join(', ') + "; }"
    );
  }
  var st = document.createElement('style');
  st.id = 'ct-bundled-design-fonts';
  st.textContent = cssLines.join('\n');
  document.head.appendChild(st);
  if (document.fonts && document.fonts.load) {
    Promise.all([
      document.fonts.load('400 14px "SpaceGrotesk"'),
      document.fonts.load('500 14px "SpaceGrotesk"'),
      document.fonts.load('400 14px "SpaceMono"'),
      document.fonts.load('700 14px "SpaceMono"')
    ]).then(function() {
      if (typeof window !== 'undefined' && window.monaco && window.monaco.editor && window.monaco.editor.remeasureFonts) {
        try { window.monaco.editor.remeasureFonts(); } catch (_) {}
      }
    }).catch(function() {});
  }
})()
""".}

proc ensureBundledDesignFonts*() =
  ## Guarantee SpaceGrotesk, SpaceMono, and FiraMono `@font-face` rules resolve
  ## against self-contained `public/resources/fonts/` (or verified repo paths)
  ## in relocated Electron bundles, Nix packages, and isolated XDG environments.
  ensureBundledDesignFontsImpl()

ensureBundledDesignFonts()

proc loadTheme*(name: cstring; onApplied: proc() = nil) =
  ## `onApplied` runs once the theme is on screen: after the new stylesheet
  ## has loaded, or at once when `name` is already the current theme.
  ## Swap the theme stylesheet for `name`.
  ##
  ## THE DIRECTORY COMES OFF THE LINK THAT IS ALREADY THERE, and it has to,
  ## because the two hosts spell it differently and this proc runs on both:
  ##
  ##   src/frontend/index.html            href='frontend/styles/…'   relative
  ##   platform/web_deployment.nim        href="/frontend/styles/…"  absolute
  ##
  ## The relative one is right for a document loaded off a filesystem. The
  ## absolute one is right for a document served at many addresses, which is
  ## why every other reference in the web entry document is absolute too.
  ##
  ## THIS COMPOSED A RELATIVE PATH UNCONDITIONALLY, and so made the theme a
  ## function of URL DEPTH on the web. A relative reference resolves against the
  ## document's directory. `/noir` has no directory part, so
  ## `frontend/styles/x.css` resolved to `/frontend/styles/x.css` and worked —
  ## which is why this survived. At a two-segment address the directory is
  ## `/noir/`, the same string resolves to `/noir/frontend/styles/x.css`, and
  ## the deployment's own `/noir/*` rewrite answers THAT with the entry
  ## document. The browser parses `index.html` as CSS, finds no rules, and the
  ## whole application renders unstyled — panes included, so the Build pane
  ## stays parked off-screen and a user cannot read its output at all.
  ##
  ## `/noir/new` and `/noir/demo` are both two-segment addresses. This was not
  ## introduced by either; it was latent behind the one-segment route.
  ##
  ## Reading the DOM property rather than the attribute is deliberate: `.href`
  ## is already resolved against the document, so the prefix it yields is
  ## correct on both hosts without this proc having to know which one it is on.
  ensureBundledDesignFonts()
  var link = jq("#theme")
  let currentTheme = cast[JsObject](link).dataset.theme.to(cstring)
  if currentTheme != name:
    # Cut the cache-busting query BEFORE looking for the last separator, so a
    # second swap composes off the first one's path and not off its `?theme=`.
    var resolved = $cast[JsObject](link).href.to(cstring)
    let query = resolved.find('?')
    if query >= 0:
      resolved = resolved[0 ..< query]
    let cut = resolved.rfind('/')
    # An href with no separator at all cannot happen from either document, but
    # falling back to the historical relative spelling keeps a malformed one
    # behaving exactly as it did before rather than producing an empty path.
    let prefix = if cut >= 0: resolved[0 .. cut] else: "frontend/styles/"
    let linkValue = cstring(fmt"{prefix}{name}_theme_electron.css?theme={now()}")
    # Through `swapThemeHrefImpl`, which keeps the CURRENT href and name so it
    # can put them back. Assigning `.href` and `.dataset.theme` here directly is
    # what let a theme the deployment does not carry render the application
    # unstyled while reporting success; see that proc.
    let previousHref = cast[JsObject](link).href.to(cstring)
    swapThemeHrefImpl(cast[js](link), linkValue, name, previousHref, currentTheme,
                      onApplied)
  elif not onApplied.isNil:
    onApplied()


let monacoThemeNames* = JsAssoc[cstring, cstring]{"mac classic": cstring"codetracerWhite", # TODO
                                                  "default white": cstring"codetracerWhite",
                                                  "default black": cstring"codetracerDark", # TODO
                                                  "default dark": cstring"codetracerDark"}

let themeProgramNames* = JsAssoc[cstring, cstring]{"mac classic": cstring"mac_classic",
                                                   "default white": cstring"default_white",
                                                   "default black": cstring"default_black",
                                                   "default dark": cstring"default_dark"}

let themeNames*: array[4, cstring] = [cstring"mac classic",
                                      cstring"default white",
                                      cstring"default black",
                                      cstring"default dark"];

proc loadThemeFromName*(name: cstring) =
  var programName = themeProgramNames[name]
  let monacoTheme = monacoThemeNames[name]
  if not (programName.isNil or monacoTheme.isNil):
    # The editor follows the stylesheet IN THE SAME FRAME: switched first, it
    # showed the new theme's editor inside the old theme's app (D-48).
    loadTheme(programName, proc() = loadMonacoTheme(monacoTheme))
  if data.startOptions.shellUi:
    loadShellTheme(data, programName)
  data.config.theme = programName

proc loadThemeForIndex*(index: int) =
  let name = themeNames[index]
  loadThemeFromName(name)


# var resizedLowLevel = false


proc openInstructions*(data: Data, name: cstring) =
  data.openTab(name, ViewInstructions)
  data.ui.openViewOnCompleteMove[ViewInstructions] = true

proc openTargetSource*(data: Data, path: cstring) =
  data.openTab(path, ViewTargetSource) # , LangC)
  data.ui.openViewOnCompleteMove[ViewTargetSource] = true

proc openAlternativeView*(data: Data, id: int) =
  if id == 1:
    case data.trace.lang:
    of LangC, LangCpp, LangRust, LangGo:
      data.openInstructions(data.services.debugger.location.asmName)
    of LangNim:
      data.openTargetSource(data.services.debugger.cLocation.path)
    else:
      discard
  elif id == 2:
    case data.trace.lang:
    of LangNim:
      data.openInstructions(data.services.debugger.cLocation.asmName)
    else:
      discard

proc openProject*(project: Project) {.async.} =
  ipc.send "CODETRACER::open-project", project.toJs


## CLICK

proc highlightLine*(path: cstring, line: int) =
  # cdebug "highlightLine: " & $path & ":" & $line
  # cdebug "active = " & $path
  data.services.editor.active = path
  let editor = data.ui.editors[path]
  data.services.editor.switchHistory(path, editor.editorView)
  var tabInfo = data.services.editor.activeTabInfo()
  if tabInfo.isNil:
    return

  tabInfo.highlightLine = line
  redrawAll()
  discard windowSetTimeout((proc =
    tabInfo.highlightLine = -1
    redrawAll()), 2000)

proc gotoLine*(line: int, highlight: bool = false, change: bool = false) {.exportc.} =
  # echo "gotoLine ", line
  if line > 2:
    var active = data.services.editor.active
    var tab = data.services.editor.activeTabInfo() # data.services.editor.open[active]
    if tab.isNil:
      return

    tab.viewLine = line
    if not tab.monacoEditor.isNil:
      # echo "revealLine", line
      if highlight:
        # Always center when navigating to a specific line (e.g. from Find in
        # Files).  revealLineInCenter unconditionally scrolls the line to the
        # middle of the viewport so the user immediately sees the result.
        # revealLineInCenterIfOutsideViewport is used for debugger stepping
        # where constantly re-centering would be jarring.
        tab.monacoEditor.revealLineInCenter(parseJSInt(cast[cstring](line)), Immediate)
        highlightLine(active, line)
      else:
        tab.monacoEditor.revealLineInCenterIfOutsideViewport(parseJSInt(cast[cstring](line)), Immediate)
      if change:
        data.services.editor.changeLine = false

proc focusComponent*(data: Data, component: Component) =
  cast[kdom.Element](dom.window.document.activeElement).blur()
  data.ui.activeFocus = component
  discard component.onFocus()

proc focusEditorView*(data: Data) =
  ## Focus the active editor tab.
  ##
  ## It used to focus `componentMapping[Content.EditorView][0]` and the active
  ## tab's Monaco instance — two different editors whenever editor 0 was not
  ## the active one, and a nil component when there was no editor 0 at all:
  ## after it was closed, or in any tab but the first, whose editor ids are
  ## unique across the window (#835, `utils.WindowUniqueIdContents`).
  let active = data.services.editor.active
  if active.isNil or not data.ui.editors.hasKey(active):
    return
  let editor = data.ui.editors[active]
  focusComponent(data, editor)
  if not editor.monacoEditor.isNil:
    cast[JsObject](editor.monacoEditor).focus()

proc focusFirstOfClass(classes: cstring) =
  ## Put the DOM focus on the first element carrying `classes` (a pane's
  ## focusable body, `tabindex` set by its view) — the element the key
  ## router's scope path is read from. Nothing when the pane is not mounted.
  let found = kdom.document.getElementsByClassName(classes)
  if found.len > 0 and not found[0].isNil:
    found[0].focus()

proc focusEventLog*(data: Data) =
  let map = data.ui.componentMapping
  focusComponent(data, map[Content.EventLog][0])
  focusFirstOfClass("component-container eventLog")

proc focusCalltrace*(data: Data) =
  ## `layout.focus-pane(call-trace)` (`Alt+C`). The view's focusable body is
  ## `.calltrace-view` (the IsoNim call trace); the `component-container
  ## calltrace-view` pair this looked for is no longer drawn, so the lookup
  ## threw and the focus stayed where it was — every key after `Alt+C` still
  ## reached the editor.
  let map = data.ui.componentMapping
  focusComponent(data, map[Content.Calltrace][0])
  focusFirstOfClass("calltrace-view")

proc switchTab*(change: int) {.exportc.} =
  var panel = data.ui.activeEditorPanel
  var active = panel.getActiveContentItem()
  var index = -1
  var i = 0

  for element in panel.contentItems:
    if active == element:
      index = i
      break
    i += 1
  if index == -1:
    return

  let length = panel.contentItems.len
  var newIndex = index + change

  if newIndex >= length:
    newIndex = 0
  elif newIndex < 0:
    newIndex = length - 1

  panel.setActiveContentItem(panel.contentItems[newIndex])

proc switchTabHistory*(data: Data) {.exportc, locks: 0.} =
  log "tabs: switchTabHistory"
  # get editor service
  let editorService = data.services.editor

  # check if we already reach first tab in history
  if editorService.historyIndex == 0:
    # cycle again through history
    editorService.historyIndex =  editorService.tabHistory.len - 1
    cdebug "tabs: switchTabHistory: 0, cycle again through history: historyIndex -> " &
      $editorService.historyIndex
  else:
    cdebug "tabs: switchTabHistory: historyIndex = " & $editorService.historyIndex &
         " -> " & $(editorService.historyIndex - 1)

    editorService.historyIndex = editorService.historyIndex - 1
  let newTab: EditorViewTabArgs = editorService.tabHistory[editorService.historyIndex]
  if data.ui.mode != CalltraceLayoutMode:
    data.openTab(newTab.name, newTab.editorView)

proc openLocation*(data: Data, path: cstring, line: int, col: int = utils.NO_COLUMN) {.async.} =
  # Pass line to openTab so the built-in mechanisms handle scroll reliably:
  #   - already-open tab  → showTab calls editor.focusLine(line) immediately
  #   - new tab           → openNewEditorView polls every 10ms until Monaco
  #                         is mounted, then calls focusLine
  utils.openTab(data, path, ViewSource, line=line, col=col)
  # Additionally apply the orange flash highlight via a poll that targets the
  # specific tab key.  focusLine (above) only scrolls; this adds the visual
  # indicator so the user knows exactly which line was matched.
  let tabKey = editorTabPath(path, ViewSource)
  proc applyHighlight() =
    if not data.ui.editors.hasKey(tabKey):
      discard windowSetTimeout(applyHighlight, 50)
      return
    let editorComp = data.ui.editors[tabKey]
    if editorComp.isNil or isNull(editorComp.monacoEditor):
      discard windowSetTimeout(applyHighlight, 50)
      return
    editorComp.monacoEditor.revealLineInCenter(
      parseJSInt(cast[cstring](line)), Immediate)
    highlightLine(tabKey, line)
  discard windowSetTimeout(applyHighlight, 50)

proc openFile* =
  ipc.send "CODETRACER::open-tab", js{}

proc reopenLastTab*(data: Data) {.locks: 0.} =
  let editorService = data.services.editor
  if editorService.closedTabs.len == 0:
    return

  let tab = editorService.closedTabs[editorService.closedTabs.len - 1]
  data.openTab(tab.name, tab.editorView)

# openNewTab is used only to open a new empty file
# for open any other kind of tab - use openLayoutTab !
proc openNewTab*(data: Data) {.locks: 0.} =
  ## Open a new, empty, unsaved buffer and focus it.
  ##
  ## Reached from the menu's New File action (`ui_js.nim`'s `newTab`) and, since
  ## issue #735, from the welcome screen's "New file" start option by way of
  ## `ui_js.onNoTrace`.
  ##
  ## ## Why this does not call `openTab`
  ##
  ## It used to, and the sequence could not work. `openTab` branches on whether
  ## `data.services.editor.open` already has the tab: absent, it calls
  ## `openNewEditorView`, which creates the component; present, it calls
  ## `showTab`, which requires `data.ui.editors` to have one already. This proc
  ## put the `TabInfo` into `open` on the line before, so it always took the
  ## second branch, and `showTab` ended at
  ## `cerror "tabs: no editor in showTab for #untitled0"` and returned. No
  ## component was ever created, so no layout container was opened, and the
  ## `data.ui.editors[path]` on the next line was `undefined`. The gesture
  ## produced a console error and nothing else.
  ##
  ## Registering the tab is not the thing to drop, because `openNewEditorView`
  ## is the wrong path for a buffer that has no source to fetch: it builds a
  ## `Location` and `await`s `tabLoad`, which sends `CODETRACER::tab-load` for
  ## `#untitled0`. On the desktop `index/files.open` would fail to read it; in a
  ## browser tab nothing answers at all and the await never settles. An untitled
  ## buffer's content is the empty string by construction and there is nobody to
  ## ask.
  ##
  ## So it goes straight to `makeEditorViewDetailed`, which is the half of
  ## `openNewEditorView` that runs AFTER the source arrives — register the tab,
  ## make the component, open the layout container, make it active. That is not
  ## a side entrance: it is the proc `openNewEditorView` itself calls once the
  ## `tab-load` answers, so an untitled buffer is created by the same sequence
  ## every ordinary file tab is created by, and `openNoSourceView` open-codes
  ## the identical steps for a pane it likewise holds the content of.
  ##
  ## Do NOT model this on `utils.makeEditorView`. It calls
  ## `makeEditorViewDetailed` and then repeats that proc's
  ## `makeEditorViewComponent` + `openLayoutTab` tail itself, and
  ## `makeEditorViewComponent` raises `editor <name> exists` for a name already
  ## in `ui.editors` — so the second call should always throw. That is its own
  ## defect, untouched here and deliberately not built on.
  ##
  ## The `TabInfo` below carries what a loaded one would have carried:
  ## `received: true` (nothing is pending), `viewLine: 1`, and a `location`
  ## marked `missingPath` because there is no file behind it.
  let path = cstring(fmt"#untitled{data.services.editor.untitledIndex}")
  data.services.editor.untitledIndex += 1

  let lang = fromPath(path)
  let location = types.Location(
    path: path,
    line: 1,
    highLevelPath: path,
    highLevelLine: 1,
    functionName: cstring"",
    missingPath: true)
  let tabInfo = TabInfo(
    overlayExpanded: -1,
    highlightLine: NO_LINE,
    viewLine: 1,
    changed: true,
    untitled: true,
    received: true,
    loading: false,
    name: path,
    path: path,
    source: cstring"",
    lastSyncedSource: cstring"",
    sourceLines: @[cstring""],
    location: location,
    lang: lang)

  data.removeEditorFromClosedTabs(path)
  data.removeEditorFromLoading(path)
  data.makeEditorViewDetailed(path, ViewSource, tabInfo, location)
  if data.ui.editors.hasKey(path):
    data.focusComponent(data.ui.editors[path])
  else:
    # `makeEditorViewDetailed` creates the component before it opens the layout
    # container, so a miss here means the creation itself failed. Focusing
    # `undefined` is what this line used to do on EVERY call; saying so is what
    # makes the next report about the real failure.
    cerror "editor: openNewTab: no editor component for " & $path
  # TODO
  if not data.services.search.paths.hasKey(path):
    data.services.search.pathsPrepared.add(fuzzysort.prepare(path))
    data.services.search.paths[path] = true
  # TODO functionsPrepared ?
  data.redraw()
  # ipc.send "CODETRACER::new-tab", js{path: path}

proc getMonacoOfActiveEditor(data: Data): MonacoEditor =
  let activeEditorPath = data.services.editor.active
  let editor = data.ui.editors[activeEditorPath]
  return editor.monacoEditor

proc getMonacoSelectionText*(data: Data): cstring =
  let monaco = data.getMonacoOfActiveEditor()
  let selection = monaco.getSelection()
  let monacoRange = newMonacoRange(
    selection.startLineNumber,
    selection.startColumn,
    selection.endLineNumber,
    selection.endColumn)
  let textModel = monaco.getModel()
  textModel.getValueInRange(monacoRange)

proc removeTextAtCurrentPosition*(monaco: MonacoEditor, numChars: int) =
  let currentPosition = monaco.getPosition()
  let model = monaco.getModel()

  let lineNumber = currentPosition.lineNumber
  let column = currentPosition.column
  var startLine = lineNumber
  var startColumn = column

  # Traverse backward to calculate the start position
  var remainingChars = numChars
  while remainingChars > 0:
    if startColumn > 1:
      let charsToRemove = min(remainingChars, startColumn - 1)
      startColumn -= charsToRemove
      remainingChars -= charsToRemove
    else:
      # If we're at the beginning of the line, move to the previous line
      if startLine > 1:
        startLine -= 1
        startColumn = model.getLineMaxColumn(startLine)
        remainingChars -= 1 # Account for '\n'
      else:
        break

  # Ensure the edit range is valid
  let editRange = newMonacoRange(
    startLine, startColumn,
    lineNumber, column
  )

  # Execute the delete operation
  monaco.executeEdits(cstring"", @[
    MonacoEditOperation(
      forceMoveMarkers: true,
      `range`: editRange,
      text: "" # Replace the range with an empty string
    )])

proc insertTextAtCurrentPosition*(monaco: MonacoEditor, text: cstring) =
  let currentPosition = monaco.getPosition()
  let editRange = newMonacoRange(
    currentPosition.lineNumber,
    currentPosition.column,
    currentPosition.lineNumber,
    currentPosition.column)

  monaco.executeEdits(cstring"", @[
    MonacoEditOperation(
      forceMoveMarkers: true,
      `range`: editRange,
      text: text)])

proc clipboardCopy*(text: cstring) =
  ## Through the facade rather than through `electron.clipboard` directly
  ## (NS1). The refusal path matters as much as the success one: on a platform
  ## without `capClipboardWrite` this is a named `pkNotSupported` outcome
  ## instead of a `TypeError` on an undefined `electron`.
  discard ctPlatform().clipboard.writeText($text)

proc readClipboard*(done: proc(text: cstring)) =
  ## Hand the clipboard's text to `done`; say in the log when it cannot be read.
  let pending = ctPlatform().clipboard.readText()
  proc onText(outcome: PlatformOutcome[string]) =
    if outcome.ok: done(outcome.value.cstring)
    else: cerror "clipboard: cannot be read: " & outcome.error.message
  proc onFailure(message: string) =
    cerror "clipboard: cannot be read: " & message
  pending.onComplete(onText, onFailure)
  drainPlatformCallbacks()

proc clipboardPaste*(data: Data) =
  data.ui.menu.activeDomElement.toJs.focus()
  let activeElement = cast[dom.Node](dom.window.document.activeElement)

  # Reading the clipboard is a separate capability from writing it, because the
  # two fail separately: a browser grants `writeText` on a user gesture and
  # gates `readText` behind a permission prompt. `capClipboardRead` is what the
  # menu consults before offering Paste at all — this is the backstop.
  if not ctPlatform().can(capClipboardRead):
    return

  var clipboardText = cstring""
  let pending = ctPlatform().clipboard.readText()

  proc onText(outcome: PlatformOutcome[string]) =
    if outcome.ok: clipboardText = outcome.value.cstring

  proc onFailure(message: string) = discard

  pending.onComplete(onText, onFailure)
  drainPlatformCallbacks()

  if activeElement.isNil or clipboardText == cstring"":
    return

  let monaco = data.getMonacoOfActiveEditor()

  if not monaco.viewModel.hasFocus:
    if activeElement.nodeName == "INPUT":
      activeElement.toJs.value = clipboardText
    elif activeElement.nodeName == "TEXTAREA":
      activeElement.toJs.textContent = clipboardText
  else:
    monaco.insertTextAtCurrentPosition(clipboardText)

proc openPreferences*(data: Data) =
  # can be a panel going up similar to search results
  # TODO
  discard

proc saveDialog*(data: Data, path: cstring, handler: proc: void) =
  vex.dialog.open(js{
    message: cstring"",
    input: cstring(&"{path} changed, save?"),
    buttons: @[
      vex.dialog.buttons.YES, vex.dialog.buttons.NO
    ],
    callback: proc (update: bool) =
      if update:
        data.saveFiles(path)
        data.services.editor.open[path].changed = false
      else:
        data.services.editor.open[path].changed = false
      handler()
  })

let FUZZY_OPTIONS = FuzzyOptions(
  limit: 20,
  allowTypo: true,
  threshold: -10000
)

proc onCommandSearch*(query: cstring) {.async.} =
  # echo query
  data.services.search.queries[SearchCommandRealTime] = query
  # fuzzysort.goAsync(data.commandData.query, data.commandData.prepared).then(proc(results: seq[FuzzyResult]) =
  let tokens = query.split(cstring" ")
  var fuzzyQuery = cstring""
  var prepared: seq[js] = @[]
  # kout tokens
  if tokens.len == 1:
    let commandQuery = tokens[0]
    fuzzyQuery = commandQuery
    prepared = data.services.search.commandsPrepared
    data.services.search.activeCommandName = cstring""
  else:
    let searchQuery = tokens[1]
    fuzzyQuery = searchQuery
    data.services.search.activeCommandName = tokens[0]

    if tokens[0] == "open":
      prepared = data.services.search.pathsPrepared
    elif tokens[0] == "view":
      prepared = data.services.search.functionsInSourcemapPrepared
    else:
      prepared = @[]

  let results = await fuzzysort.goAsync(
    # data.services.search.queries[SearchCommandRealTime],
    fuzzyQuery,
    prepared,
    FUZZY_OPTIONS) #.then(proc(results: seq[FuzzyResult]) =
  # kout results
  data.services.search.results[SearchCommandRealTime] = results.mapIt(
    if it.obj.isNil:
      SearchResult(path: it.target, text: it.target)
    else:
      let function = it.obj.to(Function)
      SearchResult(text: it.target, path: function.path, line: function.line))
  data.redraw()


# `loadFileDialog` was here: a one-line `electron.dialog.showOpenDialogSync`.
# It is DELETED rather than migrated onto `download.openFileDialog`, and the
# reason is worth a note so it is not helpfully restored.
#
# It was called from nowhere — no `.nim`, `.js`, `.ts` or `.html` in the tree
# referenced it — and it DISCARDED its own result: `showOpenDialogSync`
# returns the chosen paths and this proc had no return type. So there was
# nothing to preserve. Migrating it would have meant carrying a dialog that
# opens and throws the answer away onto two more platforms, and the facade's
# `download.openFileDialog` already exists for a caller that actually wants
# one.

proc paletteModePrefix(mode: SearchMode): cstring =
  ## The text a search mode starts the palette's input with: the command
  ## prefix, `:grep ` or `:sym ` (VS Code's `>` / `#` for its show-commands
  ## and show-all-symbols); nothing for the file search.
  case mode
  of SearchCommandRealTime: cstring(commandPrefix)
  of SearchFindInFiles: cstring":grep "
  of SearchFindSymbol: cstring":sym "
  else: cstring""

proc firePaletteInput(input: JsObject) {.importjs:
  "(#)?.dispatchEvent(new Event('input'))".}
  ## The palette's input handler (`command.onInput`) lists what the field
  ## holds; a value set from code raises no `input` event of its own.

proc search*(data: Data, mode: SearchMode, query: cstring = cstring"") =
  cdebug fmt"search: {query}"
  if not data.ui.commandPalette.active:
    # data.services.search.queries[mode] = cstring""
    data.ui.commandPalette.results = @[]
    # TODO command component
    # data.activeFocus = Content.EditorView
    data.ui.commandPalette.active = true
    # The input takes the keyboard once it is mounted — IF THE PALETTE IS
    # STILL OPEN. A choice made within the delay closed the palette and handed
    # the keyboard to its destination (`command.runChosen`); focusing the
    # hidden input afterwards took it back from the editor the choice opened.
    proc focusPaletteInput() =
      let input = cstring"#command-query-text"
      data.ui.commandPalette.inputField = cast[dom.Node](jq(input))
      if data.ui.commandPalette.active:
        cast[kdom.Node](data.ui.commandPalette.inputField).focus()
        # The mode's prefix, as the branch below writes it for a palette
        # that is already open: `Find Symbol` chosen IN the palette closes it
        # first (`command.runChosen`) and lands here.
        # Only into an empty field: the input is visible and focusable
        # before this delay ends, and text typed into it meanwhile (`:wincmd
        # o` typed as the palette appears) was replaced by the prefix.
        let prefix = paletteModePrefix(mode)
        if query.len == 0 and prefix.len > 0 and
           data.ui.commandPalette.inputField.toJs.value.to(cstring).len == 0:
          data.ui.commandPalette.inputField.toJs.value = prefix
        # List what the field holds now: the start screen for an empty field,
        # the mode's rows for a prefix (D-113). Nothing was listed until a key
        # was typed.
        firePaletteInput(data.ui.commandPalette.inputField.toJs)
    discard windowSetTimeout(focusPaletteInput, 200)

  else:
    data.ui.commandPalette.selected = 0
    let input = cstring"#command-query-text"
    if query.len == 0:
      discard windowSetTimeout(
        proc =
          data.ui.commandPalette.inputField = cast[dom.Node](jq(input))
          if not data.ui.commandPalette.active:
            return  # closed within the delay: see the branch above
          cast[kdom.Node](data.ui.commandPalette.inputField).focus()
          let prefix = paletteModePrefix(mode)
          if prefix.len > 0:
            data.ui.commandPalette.inputField.toJs.value = prefix
            firePaletteInput(data.ui.commandPalette.inputField.toJs)
        ,
        100
      )
    else:
      discard windowSetTimeout(proc =
       let element = jq(input)
       element.toJs.value = query
       let event = dom.window.toJs.document.createEvent(cstring"Event")
       event.initEvent(cstring"keydown")
       event.keyCode = ENTER_KEY_CODE # enter
       # TODO do we need event.which
       element.toJs.dispatchEvent(event), 50)

    data.ui.activeFocus = data.ui.commandPalette
  data.redraw()


proc commandSearch*(data: Data, query: cstring = cstring"") =
  data.search(SearchCommandRealTime, query)

proc fileSearch*(data: Data, query: cstring = cstring"") =
  data.search(SearchFileRealTime, query)

proc fixedSearch*(data: Data, query: cstring = cstring"") =
  data.search(SearchFixed, query)

proc findInFiles*(data: Data, query: cstring = cstring"") =
  data.search(SearchFindInFiles, query)

proc findSymbol*(data: Data, query: cstring = cstring"") =
  data.search(SearchFindSymbol, query)

proc toggleTraceSettings*(id: int) =
  if data.ui.componentMapping[Content.Trace].hasKey(id):
    var trace = TraceComponent(data.ui.componentMapping[Content.Trace][id])
    trace.showSettings = not trace.showSettings
    data.redraw()


# todo
proc lowAsm*(data: Data): bool =
  false # data.lang == LangNim and data.lowLevel == 2 or data.lang in {LangC, LangCpp, LangRust} and data.lowLevel == 1



proc moveTab*(right: bool = true) =
  discard
  # let panel = data.ui.activeEditorPanel
  # TODO


proc moveTab*(path: cstring) =
  discard
  # TODO
  # var viewers = sys.panels.filterIt(it.kind == Single and it.homogeneous and it.content == Content.EditorView)
  # if viewers.len == 0:
  #   return
  # var viewer = viewers[0]
  # for i, tab in data.tabManager.tabList:
  #   if tab == path:
  #     data.tabManager.active = path
  #     viewer.activeTab = viewer.tabs[i]
  #     break
  # redraw()

proc appendContextMenuBrowserHint*(container: dom.Element) =
  ## Append the one NON-INTERACTIVE row: the line naming the browser's own way
  ## to reach its native menu, now that we suppress it properly.
  ##
  ## Everything about this row is chosen so it cannot read as a command, because
  ## a row that looks selectable and does nothing is the defect this product is
  ## already tracking three instances of. It carries neither `context-menu-item`
  ## nor `ct-menu-item` (those are the hover highlight, the pointer cursor and
  ## what keyboard traversal and the GUI suite select on), it gets no `onclick`,
  ## no `tabindex`, `role="presentation"` and `aria-hidden`, and the stylesheet
  ## gives it `pointer-events: none` so it cannot even be the target of a click.
  ##
  ## The text, and why it names browsers, is in
  ## `viewmodel/views/context_menu_hint.nim`.
  let text = contextMenuBrowserHint(electron_presence.inElectron)
  if text.len == 0:
    return
  let hintRow = kdom.document.createElement("div")
  hintRow.classList.add(cstring ContextMenuHintClass)
  hintRow.id = cstring ContextMenuHintId
  hintRow.setAttribute(cstring"role", cstring"presentation")
  hintRow.setAttribute(cstring"aria-hidden", cstring"true")
  hintRow.textContent = cstring text
  container.append(cast[dom.Element](hintRow))

var contextMenuKeepOpen: seq[bool]
var rendererMenuDismissInstalled = false

proc rendererTargetInside(container: kdom.Element; ev: Event): bool {.importjs: """
  (function(c, e){ return !!(c && e && e.target && c.contains(e.target)); })(#, #)
""".}
proc rendererStopProp(ev: Event) {.importjs: "(function(e){ if (e && e.stopPropagation) e.stopPropagation(); })(#)".}

proc showContextMenu*(options: seq[ContextMenuItem], x: int, yPos: int): void =
  let container = dom.document.getElementById("context-menu-container")
  container.style.display = "flex"
  container.innerHTML = ""
  contextMenuHandlers.setLen(options.len)
  contextMenuKeepOpen.setLen(options.len)
  for i, option in options:
    contextMenuHandlers[i] = option.handler
    contextMenuKeepOpen[i] = option.keepOpen
    if option.isSeparator:
      let sep = kdom.document.createElement("div")
      sep.classList.add("ct-menu-separator")
      sep.setAttribute("role", "separator")
      container.append(cast[dom.Element](sep))
      continue
    if option.isSectionHeader:
      let hdr = kdom.document.createElement("div")
      hdr.classList.add("ct-menu-section-header")
      hdr.setAttribute("role", "presentation")
      hdr.textContent = option.name
      container.append(cast[dom.Element](hdr))
      continue
    let newElement = kdom.document.createElement("div")
    let itemContainer = kdom.document.createElement("div")
    itemContainer.classList.add("context-menu-item-container")
    newElement.classList.add("context-menu-item")
    newElement.classList.add("ct-menu-item")
    newElement.id = cstring(fmt"menu-item-{i}")
    if option.keepOpen:
      let checkEl = kdom.document.createElement("span")
      checkEl.classList.add("ct-menu-item-check")
      if option.checked:
        checkEl.classList.add("is-checked")
        checkEl.textContent = cstring(if option.isRadio: "●" else: "✓")
      else:
        checkEl.textContent = cstring(if option.isRadio: "○" else: "")
      cast[dom.Element](newElement).append(cast[dom.Element](checkEl))
    let labelEl = kdom.document.createElement("span")
    labelEl.classList.add("ct-menu-item-label")
    # `textContent`, not `innerHTML` — see the twin of this loop in
    # `viewmodel/views/context_menu_bridge.nim`.  A menu label is a label.
    labelEl.textContent = option.name
    cast[dom.Element](newElement).append(cast[dom.Element](labelEl))
    # A DISABLED ROW IS NOT A ROW WITH A HANDLER THAT DECLINES.  The handler is
    # not registered at all, `aria-disabled` says so to anything that is not
    # looking at pixels, and `.ct-menu-item--disabled` carries
    # `pointer-events: none` (`styles/components/menu_item.styl`) so the click
    # cannot land on it in the first place.  Twin of this block:
    # `viewmodel/views/context_menu_bridge.nim`.
    if option.disabled:
      newElement.classList.add("ct-menu-item--disabled")
      newElement.setAttribute("aria-disabled", "true")
    else:
      newElement.onclick = proc(ev: Event) {.nimcall.} =
        let targetId = $cast[kdom.Element](ev.toJs.currentTarget).id
        var shouldKeep = false
        if targetId.startsWith("menu-item-"):
          let itemIndex = parseInt(targetId["menu-item-".len..^1])
          if itemIndex >= 0 and itemIndex < contextMenuKeepOpen.len:
            shouldKeep = contextMenuKeepOpen[itemIndex]
          if shouldKeep:
            rendererStopProp(ev)
          if itemIndex >= 0 and itemIndex < contextMenuHandlers.len and
             not contextMenuHandlers[itemIndex].isNil:
            contextMenuHandlers[itemIndex](ev)
        if not shouldKeep:
          cast[kdom.Element](dom.document.getElementById("context-menu-container")).style.display = "none"
    # Show BOTH disabledReason and live shortcut hint when a disabled item also
    # carries a keyboard binding (`TR-AREQ2` + `TR-AREQ3`), never overwriting
    # the shortcut.
    let sublabel =
      if option.disabled and option.disabledReason.len > 0:
        if option.hint.len > 0 and ($option.hint) notin ($option.disabledReason):
          cstring(($option.disabledReason) & " · " & ($option.hint))
        else:
          option.disabledReason
      else:
        option.hint
    if sublabel != "":
      let hint = kdom.document.createElement("span")
      hint.classList.add("ct-menu-item-sublabel")
      hint.id = cstring(fmt"menu-hint-{i}")
      hint.textContent = sublabel
      cast[dom.Element](newElement).append(cast[dom.Element](hint))
    cast[dom.Element](itemContainer).append(cast[dom.Element](newElement))
    container.append(cast[dom.Element](itemContainer))

  appendContextMenuBrowserHint(cast[dom.Element](container))

  let contextWidth = cast[dom.Element](container).clientWidth
  let clientWidth = cast[int](dom.window.toJs.innerWidth)
  let contextHeight = cast[dom.Element](container).clientHeight
  let clientHeight = cast[int](dom.window.toJs.innerHeight)
  # Anchor the menu corner closest to the cursor:
  # default is top-left at cursor; flip horizontally if too far right,
  # flip vertically if too far down.
  let tooFarRight = x + contextWidth > clientWidth
  let tooFarDown  = yPos + contextHeight > clientHeight
  let leftPos = max(0, if tooFarRight: x - contextWidth else: x)
  let topPos  = max(0, if tooFarDown:  yPos - contextHeight else: yPos)
  container.style.top = cstring(fmt"{topPos}px")
  container.style.left = cstring(fmt"{leftPos}px")

  if not rendererMenuDismissInstalled:
    rendererMenuDismissInstalled = true
    kdom.document.addEventListener("click", proc(e: Event) =
      let c = dom.document.getElementById("context-menu-container")
      if not c.isNil and not rendererTargetInside(cast[kdom.Element](c), e):
        c.style.display = "none")

    kdom.document.addEventListener("keydown", proc(e: Event) =
      if cast[int](e.toJs.keyCode) == ESC_KEY_CODE:
        let c = dom.document.getElementById("context-menu-container")
        if not c.isNil:
          c.style.display = "none")

  # Close context menu if clicked outside on any other element
  try:
    let editorWindow = dom.document.getElementsByClassName("editor")
    let traceWindow = dom.document.getElementsByClassName("trace")
    let callTraceWindow = dom.document.getElementsByClassName("calltrace-view")
    let eventLogWindow = dom.document.getElementsByClassName("eventLog")
    for editor in editorWindow:
      editor.toJs.addEventListener("click", proc(e: Event) =
        container.style.display = "none")
    for trace in traceWindow:
      trace.toJs.addEventListener("click", proc(e: Event) =
        container.style.display = "none")
    for calltrace in callTraceWindow:
      calltrace.toJs.addEventListener("click", proc(e: Event) =
        container.style.display = "none")
    for eventLog in eventLogWindow:
      eventLog.toJs.addEventListener("click", proc(e: Event) =
        container.style.display = "none")
  except:
    discard

# DEBUGGER

proc debugProgram(command: cstring) {.exportc.} =
  ipc.send "CODETRACER::debug-program", command

proc readLog {.exportc.} =
  ipc.send "CODETRACER::read-log"

proc debugCT(cmd: cstring) {.exportc.} =
  # debug codetracer write js expression that will eval in debugger
  # js: debugCT("pool.stable.mainLocation")
  ipc.send "CODETRACER::debug-ct", cmd

proc debugRepl*(expression: cstring) {.exportc.} =
  # TODO: await
  ipc.send "CODETRACER::debug-gdb", DebugGdbArg(process: cstring"stable", expression: expression)

proc debugGDB*(process: cstring, cmd: cstring) {.exportc.} =
  # debug GDB name the process you need (stable, trace, etc) and add the comma
  # js: debugGDB("stable", "pi 2 + 2")
  ipc.send "CODETRACER::debug-gdb", js{process: process, cmd: cmd}

var startedSent = false # per-replay

proc onStarted*(sender: js, response: js) =
  if not startedSent:
    # echo "started"
    startedSent = true
    ipc.send "CODETRACER::started", js{}

proc openThreeWayMergeTab(data: Data, path, base, ours, theirs: cstring) =
  let mergePath = cstring("merge:" & $path)
  let content = cstring(buildThreeWayMergeDocument($path, $base, $ours, $theirs))
  data.makeEditorView(mergePath, content, ViewSource, LangUnknown)

## Refresh any open Monaco editors that point at the changed path.
proc reloadOpenFileFromDisk(data: Data, targetPath: cstring) {.async.} =
  echo fmt"reload-file: received request for {targetPath}"
  let currentLocation = data.services.debugger.location
  let currentSourcePath = sourceRevisionPath(currentLocation)
  let targetSourcePath = canonicalSourceRevisionPath(targetPath)
  let currentHasRevisionIdentity = sourceRevisionHasIdentity(currentLocation)
  var deferDiskReload = false

  if targetSourcePath.len > 0:
    for name, tab in data.services.editor.open:
      let tabLocationPath = sourceRevisionPath(tab.location)
      let tabMatchesTarget =
        sameSourceRevisionPath(name, targetSourcePath) or
        sameSourceRevisionPath(tab.path, targetSourcePath) or
        sameSourceRevisionPath(tabLocationPath, targetSourcePath)
      if not tabMatchesTarget:
        continue

      if sourceRevisionHasIdentity(tab.location):
        data.services.editor.cacheSourceRevision(tab.location, tab.source)
        deferDiskReload = true
      elif currentHasRevisionIdentity and currentLocation.line > 0 and
          sameSourceRevisionPath(currentSourcePath, targetSourcePath):
        data.services.editor.cacheSourceRevision(currentLocation, tab.source)
        deferDiskReload = true

  if deferDiskReload:
    try:
      let diskContent = await readFileUtf8(targetPath)
      if not diskContent.isNil:
        data.services.editor.pendingDiskSourceByPath[targetSourcePath] = diskContent
        data.services.editor.pendingDiskSourceByPath[targetPath] = diskContent
    except:
      cwarn fmt"reload-file: deferred revision read failed for {targetPath}: {getCurrentExceptionMsg()}"
    return

  for name, tab in data.services.editor.open:
    # Match either by the tab key (usual case) or the stored path in TabInfo
    if targetSourcePath.len > 0 and
        not sameSourceRevisionPath(name, targetSourcePath) and
        not sameSourceRevisionPath(tab.path, targetSourcePath):
      continue
    if not data.ui.editors.hasKey(name):
      continue

    let editorView = data.ui.editors[name]
    try:
      var reloadLocation = tab.location
      if targetPath.len > 0:
        reloadLocation.highLevelPath = targetPath
        reloadLocation.path = targetPath

      var refreshed = await data.services.editor.tabLoad(reloadLocation, editorView.editorView, tab.lang, forceReload = true)
      var newSource = refreshed.source
      # `tabLoad(forceReload)` stored a fresh TabInfo under `name`; the
      # mounted editor still edits `tab`. See `utils.keepLiveTab`.
      data.services.editor.keepLiveTab(name, tab)

      # Always prefer the actual file contents on disk to avoid stale cache issues.
      try:
        let diskContent = await readFileUtf8(targetPath)
        if not diskContent.isNil and diskContent.len > 0:
          newSource = diskContent
      except:
        cwarn fmt"reload-file: fs read failed for {targetPath}: {getCurrentExceptionMsg()}"

      let editorBuffer =
        if editorView.monacoEditor.isNil: cstring(nil)
        else: editorView.monacoEditor.getValue()
      # Arms the reload guard only when the buffer is replaced below. See
      # `utils.applyDiskSource`.
      let replaceBuffer = tab.applyDiskSource(newSource, editorBuffer)

      if not editorView.monacoEditor.isNil:
        # Keep the existing model to avoid Monaco "already exists" errors; just replace buffer contents.
        clog fmt"reload-file: applying refreshed content to {name} ({tab.path}); len before={editorBuffer.len}, len after={newSource.len}, changed={replaceBuffer}"
        if replaceBuffer:
          # Clear stale flow decorations and inline value widgets BEFORE
          # `setValue` replaces `(1,1)..(EOF,EOL)`, preventing Monaco from
          # stretching stale branch/skip decorations across the entire file
          # (the all-green editor flash during agent edits).
          clearEditorFlowBeforeReload(editorView)
          editorView.monacoEditor.setValue(tab.source)
    except:
      cerror fmt"reload-file: failed to refresh {name}: {getCurrentExceptionMsg()}"

proc checkPendingReRecord*(data: Data)
proc reRecordCurrent*(data: Data, projectOnly: bool)
proc resolveFileConflict*(data: Data, action: FileConflictAction, path: cstring)
proc abandonPendingReRecord*(data: Data, reason: string)
proc noteReRecordFinished*(data: Data)

proc updateDialog(data: Data, path: cstring) {.async.} =
  let tab =
    if data.services.editor.open.hasKey(path):
      data.services.editor.open[path]
    else:
      nil
  if tab.isNil:
    await data.reloadOpenFileFromDisk(path)
    ipc.send "CODETRACER::no-reload-file", js{path: path}
    return

  let diskSource =
    try:
      await readFileUtf8(path)
    except:
      cwarn fmt"external-change: failed to read changed file {path}: {getCurrentExceptionMsg()}"
      cstring""

  # `ui/file_conflict_dialog` and not an `&"""..."""` here: this string used to
  # interpolate `path` into `innerHTML`, and a path is not markup.  `<`, `>`,
  # `"` and `'` are legal POSIX filename characters, and the path arriving on
  # `CODETRACER::change-file` is whatever a trace, a workspace or an ACP agent
  # named.  The builder writes it with `textContent`.
  let overlay = buildFileConflictOverlay(path)

  proc closeDialog() =
    overlay.toJs.remove()

  proc handleAction(action: cstring) =
    closeDialog()
    # Map the button to the model's vocabulary so a queued re-record request
    # can be resolved by `resolveFileConflict` rather than by four ad-hoc
    # branches.  Two of those branches used to clear `pendingReRecord`
    # silently, which is one of the ways issue #603 left the UI idle.
    let resolved =
      if action == cstring"discard": fcaDiscardMemory
      elif action == cstring"save": fcaSaveMemory
      elif action == cstring"merge": fcaOpenMerge
      else: fcaKeepEditing
    try:
      case resolved
      of fcaDiscardMemory:
        # Clear `changed` synchronously: the gate below reads it, and the
        # reload itself completes asynchronously.
        tab.changed = false
        discard data.reloadOpenFileFromDisk(path)
      of fcaOpenMerge:
        let ours =
          if not tab.monacoEditor.isNil:
            tab.monacoEditor.getValue()
          else:
            tab.source
        let base =
          if not tab.lastSyncedSource.isNil:
            tab.lastSyncedSource
          else:
            tab.source
        data.openThreeWayMergeTab(path, base, ours, diskSource)
      of fcaSaveMemory, fcaKeepEditing:
        # `fcaSaveMemory`'s saves are dispatched by `resolveFileConflict`,
        # which saves *every* dirty buffer — the gate needs all of them.
        discard
      data.resolveFileConflict(resolved, path)
    except:
      cerror fmt"external-change: failed to handle {action} for {path}: {getCurrentExceptionMsg()}"
      # A throw here must never leave a re-record request armed with nothing
      # left to drain it.
      data.abandonPendingReRecord(
        "Re-recording aborted: could not resolve the conflict for " & $path)
    ipc.send "CODETRACER::no-reload-file", js{path: path}

  wireFileConflictActions(overlay, handleAction)

  kdom.document.body.appendChild(overlay)


proc onChangeFile*(sender: js, response: jsobject(path=cstring)) {.async.} =
  let tab =
    if data.services.editor.open.hasKey(response.path):
      data.services.editor.open[response.path]
    else:
      nil
  if not tab.isNil and classifyExternalChange(tab.changed) == ecdPrompt:
    await data.updateDialog(response.path)
  else:
    await data.reloadOpenFileFromDisk(response.path)
    ipc.send "CODETRACER::no-reload-file", response

proc onReloadFile*(sender: js, response: jsobject(path=cstring)) {.async.} =
  await data.reloadOpenFileFromDisk(response.path)

proc openNormalEditor* =
  # TODO
  discard

proc saveTargets*(data: Data): seq[SaveTarget] =
  ## Snapshot `services.editor.open` for the pure model in `file_conflicts`.
  ##
  ## `open` is not a list of visible source tabs: `tabLoad` also inserts
  ## calltrace and instruction tabs (keyed `path:functionName-key`) and it
  ## inserts every tab straight from the IPC payload, long before the Monaco
  ## editor component mounts.  `editorReady` records that distinction so the
  ## save path can skip entries it cannot read a buffer from.
  ##
  ## A NON-NIL POINTER IS NOT A LIVE BUFFER, and the difference destroyed a
  ## user's files. `editorReady` was `not tab.monacoEditor.isNil`, and nothing
  ## in this tree ever nils or disposes that field — `initMonacoForEditor`
  ## returns early when it is already set — so after a GoldenLayout swap
  ## orphaned the widget, the pointer still referred to it. Monaco's
  ## `getValue()` does not throw on a widget whose model is gone; it returns
  ## `''` (`codeEditorWidget.js`: `if (!this._modelData) { return ''; }`). So
  ## the save read an empty string from a dead editor and wrote it over the
  ## file. `getModel()` is the question that separates the two.
  for name, tab in data.services.editor.open:
    if tab.isNil:
      continue
    var hasLiveModel = false
    if not tab.monacoEditor.isNil:
      try:
        hasLiveModel = not tab.monacoEditor.toJs.getModel().isNil
      except:
        hasLiveModel = false
    result.add SaveTarget(
      name: $name,
      changed: tab.changed,
      untitled: tab.untitled,
      editorReady: hasLiveModel)

proc dispatchSaveEffect(data: Data, effect: ReRecordEffect,
                        saveAs: bool): bool =
  ## Send one save message.  Returns whether it actually went out — callers
  ## use the count to decide whether anything can ever answer them.
  let name = effect.target.cstring
  if not data.services.editor.open.hasKey(name):
    return false
  let tab = data.services.editor.open[name]
  if tab.isNil or tab.monacoEditor.isNil:
    return false
  try:
    let value = tab.monacoEditor.toJs.getValue().to(cstring)
    # THE BUFFER'S OWN ACCOUNT OF WHETHER ANYONE CHANGED IT.
    #
    # `getVersionId()` starts at 1 for a freshly constructed model and rises on
    # every edit, so it is the one fact that separates "the user emptied this
    # file" from "this editor was rebuilt and never held the file". A mode
    # transition destroys the editor's pane and another rebuilds it; the
    # rebuilt instance answers `getValue()` with `""`, and until this guard the
    # save wrote that through to storage and the user's work was gone after a
    # reload. See `file_conflicts.classifyWrite`.
    #
    # `-1` when the model cannot be reached, which `classifyWrite` treats as
    # unproven: a buffer that cannot answer must not be able to delete a file.
    var edits = -1
    try:
      let model = tab.monacoEditor.toJs.getModel()
      if not model.isNil:
        edits = model.getVersionId().to(int)
    except:
      edits = -1
    #
    # AN UNTITLED BUFFER HAS NO STORED COPY to protect: a New File buffer is
    # built empty at version 1, which is exactly the wipe's provenance, and
    # saving it empty must still reach the save-as chooser (issue #792).
    let verdict = classifyWrite(BufferProvenance(
      contentLength: value.len, editsSinceLoad: edits,
      untitled: effect.kind == rreSaveUntitled))
    if verdict == tvRefuseUnproven:
      # NOT COUNTED AS DISPATCHED. The caller uses the count to decide whether
      # anything can ever answer it, and nothing will answer a message that was
      # never sent — reporting this as sent is how a re-record queue waits for
      # ever.
      cerror fmt"saveFiles: refused to truncate {name}"
      data.viewsApi.errorMessage(cstring(refusalSentence($name)))
      return false
    tab.source = value
    if effect.kind == rreSaveUntitled:
      ipc.send "CODETRACER::save-untitled",
        js{name: name, raw: tab.source, saveAs: true, bufferEdits: edits}
    else:
      ipc.send "CODETRACER::save-file",
        js{name: name, raw: tab.source, saveAs: saveAs, bufferEdits: edits}
    result = true
  except:
    # A single unreadable buffer must not stop the other saves, and must not
    # be silently counted as dispatched — see issue #603, where the very first
    # such throw escaped `saveFiles` after the re-record queue had been armed
    # and before anything was sent.
    cerror fmt"saveFiles: could not save {name}: {getCurrentExceptionMsg()}"
    result = false

proc saveFiles*(data: Data, path: cstring = cstring"", saveAs: bool = false): int {.discardable.} =
  ## Write the modified buffers back to disk via the main process.
  ## Returns the number of save messages dispatched.
  ##
  ## A SKIP IS REPORTED, because the skip is now reachable. `editorReady` used
  ## to mean "the `monacoEditor` field is not nil", which was true of an
  ## orphaned widget, so such a tab was saved — with the empty string Monaco
  ## answers for a widget whose model is gone. It now means the editor has a
  ## live model, so that tab is correctly left alone. But a DIRTY tab that is
  ## skipped is a save the user asked for and did not get, and a silent no-op on
  ## the save path is the same class of defect as the wipe it replaces: the user
  ## presses Ctrl+S, nothing happens, and nothing says so.
  let targets = data.saveTargets()
  for effect in saveEffects(targets, $path, saveAs):
    if data.dispatchSaveEffect(effect, saveAs):
      inc result
  for tab in targets:
    if not tab.changed or tab.editorReady:
      continue
    if path.len > 0 and tab.name != $path:
      continue
    cerror fmt"saveFiles: {tab.name} has unsaved changes but no live editor"
    data.viewsApi.errorMessage(cstring(
      "'" & tab.name & "' has unsaved changes but its editor is no longer " &
      "live, so it was not saved. Its stored copy is unchanged. Reopen the " &
      "file to recover the tab, then save again."))

proc buildRecordEnv(envDump: cstring): JsObject =
  ## Convert the serialized environment captured in trace metadata back into
  ## a JS object so we can replay `codetracer record` under the same env vars.
  if envDump.isNil or envDump.len == 0:
    return nil

  var envObject = JsObject{}
  let dump = $envDump
  for line in dump.splitLines():
    if line.len == 0:
      continue
    let sep = line.find('=')
    if sep <= 0:
      continue

    let name = line[0 ..< sep]
    let value = line[sep + 1 .. ^1]
    envObject[name.cstring] = value.cstring

  envObject

proc resetBeforeRestart*(data: Data) =
  for content, mapping in data.ui.componentMapping:
    for id, component in mapping:
      try:
        component.resetBeforeRestart()
      except:
        cwarn fmt"resetBeforeRestart exception for {content}#{id}: {getCurrentExceptionMsg()}"

proc runTestsRefusal*(data: Data): string =
  ## Why no test may run in this window now, or "" when one may
  ## (`recording_runs.runTestRefusal`, from the loaded recording).
  runTestRefusal(not data.trace.isNil,
                 not data.trace.isNil and data.trace.ownRecording)

proc runTests*(data: Data, options: RunTestOptions): string =
  ## Send the run to the main process: "" when it was sent, otherwise the
  ## sentence saying why it was not, which the caller shows and settles on.
  result = data.runTestsRefusal()
  if result.len > 0:
    return
  # A `keepWindow` run records and stays (the Test Results row's `⟳`): no new
  # trace will arrive in this window, so neither the restart kind nor the
  # component reset that prepares the window for one applies — resetting here
  # would blank the very pane the user asked to stay in.
  if not options.keepWindow:
    data.lastRestartKind = RestartNewTrace
    if not options.newWindow:
      data.resetBeforeRestart()
  data.ipc.send("CODETRACER::run-test", options)

proc runTestSuite*(data: Data, workspaceRoot: string) =
  ## The desktop Test Results pane's header ▶: ask the main process to run
  ## `ct test run` over `workspaceRoot`. Answered, on every exit, with
  ## `CODETRACER::test-suite-settled` (`index/traces.onRunTestSuite`).
  ##
  ## No restart and no reset: a suite run loads nothing into this window.
  data.ipc.send(cstring"CODETRACER::run-test-suite",
                js{workspaceRoot: cstring(workspaceRoot)})

proc runProgram*(data: Data, workspaceRoot: string) =
  ## The project's Run (Edit-Mode-Toolbar.md §9.4): ask the main process to
  ## record the program of the project at `workspaceRoot` (`ct record
  ## <folder>`). Answered, on every exit, with `CODETRACER::program-run-
  ## settled` (`index/traces.onRunProgram`). Loads nothing into this window:
  ## the host opens the recording where it is placed.
  data.ipc.send(cstring"CODETRACER::run-program",
                js{workspaceRoot: cstring(workspaceRoot)})

proc openRecordingById*(data: Data, recordingId: string) =
  ## Enter an EXISTING recording in this window, running nothing — the Test
  ## Results row's `⏵`. The same IPC the welcome screen's recent-traces list
  ## and the tab-vs-window policy already use (`index/traces
  ## .onLoadRecentTrace`: `prepareForLoadingTrace` + `loadExistingRecord`),
  ## rather than a second path to the same two calls.
  ##
  ## PREPARED EXACTLY AS `runTests` PREPARES AN OPENING RUN: the main process
  ## answers both with the same `prepareForLoadingTrace` + `loadExistingRecord`
  ## pair into this window, so the renderer is readied the same way for the
  ## trace that arrives — the restart kind the middleware reads, and the
  ## component reset.
  data.lastRestartKind = RestartNewTrace
  data.resetBeforeRestart()
  data.ipc.send(cstring"CODETRACER::load-recent-trace",
                js{traceId: cstring(recordingId)})

const reRecordWatchdogMs = 15_000
  ## How long a queued re-record request may wait for its saves before it is
  ## abandoned with a visible error.  The queue is only drained by
  ## `CODETRACER::saved-file` / `CODETRACER::save-file-error`; if the main
  ## process never answers at all — the one failure mode the gate cannot
  ## observe — this is what keeps the UI from waiting forever in silence.

var reRecordWatchdog = -1  # app-global `setTimeout` handle, -1 when disarmed

proc cancelReRecordWatchdog() =
  if reRecordWatchdog >= 0:
    windowClearTimeout(reRecordWatchdog)
    reRecordWatchdog = -1

proc pendingReRecordQueue(data: Data): ReRecordQueueRef =
  ## The in-flight request, or a fresh inactive one.
  ##
  ## The queue lives in `Data.pendingReRecord` so its lifetime still matches
  ## the session, and clearing that field on completion keeps the previous
  ## "nil means nothing pending" observable intact.
  if data.pendingReRecord.isNil:
    ReRecordQueueRef()
  else:
    cast[ReRecordQueueRef](data.pendingReRecord)

proc safeStr(s: cstring): string =
  ## `$s`, but `""` for a field that is `null` or `undefined`.
  ##
  ## Needed because the JS `$` is `cstrToNimstr`, which reads `c.length` with no
  ## guard (`lib/system/jssys.nim`) and therefore throws a `TypeError` on an
  ## absent field rather than yielding an empty string.  Trace metadata comes
  ## across IPC as a plain JSON object, so a field the writer never set arrives
  ## as `undefined`.
  ##
  ## Sixteen other frontend modules carry a byte-identical private copy of this
  ## (`ui/welcome_screen.nim:44`, `ui/repl.nim:64`, …).  Hoisting all seventeen
  ## into one exported helper is worth doing and is deliberately NOT done here:
  ## an exported `safeStr` would join the overload set of every module that
  ## already has a private one, and resolving that is a wider change than this
  ## fix should carry.
  if s.isNil:
    ""
  else:
    $s

proc launchReRecord(data: Data, projectOnly: bool): bool {.discardable.} =
  ## Build/record a new trace for the current target.  Only reached once every
  ## modified buffer is on disk.
  ##
  ## Returns whether `CODETRACER::new-record` actually went out.  The caller
  ## needs to know: the single-flight latch is held from the moment the model
  ## decides to dispatch, and a launch that bails out here would otherwise
  ## hold it forever with no recorder to release it.
  ##
  ## The trace can disappear while the saves are in flight (session switch,
  ## trace teardown), so it is re-checked here rather than only at request
  ## time.
  if data.trace.isNil:
    data.viewsApi.warnMessage(cstring"No trace is loaded; nothing to re-record.")
    return false
  let refusal = reRecordRefusal(data.trace.ownRecording)
  if refusal.len > 0:
    data.viewsApi.warnMessage(cstring(refusal))
    return false
  if data.trace.program.len == 0:
    data.viewsApi.errorMessage(cstring"Current trace does not define a program to run.")
    return false

  # The derivation lives in `file_conflicts.planRecordLaunch` so it can be
  # exercised without Electron — see issue #747 and
  # `src/tests/gui/tests/welcome-screen/re_record_queue_vm_test.nim`.  What is
  # left here is reading the session and sending the message.
  let plan = planRecordLaunch(RecordLaunchInputs(
    program: safeStr(data.trace.program),
    workdir: safeStr(data.trace.workdir),
    locationPath: safeStr(data.services.debugger.location.path),
    noirProject: data.trace.lang == LangNoir))

  var args: seq[cstring] = @[plan.programArg.cstring]
  for arg in data.trace.args:
    args.add(arg)

  var options = JsObject{}
  if plan.cwd.len > 0:
    # A REQUEST, not an instruction: `Trace.workdir` says where the program ran
    # when it was recorded, and the main process is the one that can tell
    # whether that directory still exists.  It validates this before spawning
    # (`index/traces.nim`, `classifyRecordLaunch`), because an unvalidated
    # `options.cwd` is exactly what made `spawn` answer `ENOENT` in #747.
    options["cwd".cstring] = cast[JsObject](plan.cwd.cstring)

  let envObject = buildRecordEnv(data.trace.env)
  if not envObject.isNil:
    options["env".cstring] = envObject

  options[cstring"stdio"] = cstring"ignore"

  data.resetBeforeRestart()

  data.viewsApi.infoMessage(cstring"Building/recording a new trace…")
  data.ipc.send(
    "CODETRACER::new-record",
    js{
      filename: plan.filename.cstring,
      args: args,
      options: options,
      projectOnly: projectOnly,
    }
  )
  # No `recordBackend` field: the index's live-MCR branch — the one exit of
  # `onNewRecord` that reports neither `successful-record` nor `failed-record`
  # — is gated on `recordBackend == "mcr"` and is therefore unreachable from
  # here.  Every path a re-record can take ends in a message that releases the
  # single-flight latch.
  result = true

proc applyReRecordEffects(data: Data, queue: ReRecordQueueRef,
                          effects: seq[ReRecordEffect]) =
  ## Perform what the pure model decided, then publish the queue state.
  ##
  ## Every path through the model ends in exactly one of: saves dispatched and
  ## the queue armed, a recording launched, or a visible error/warning with the
  ## queue cleared.  "Nothing happened and nothing was said" is not reachable
  ## from here — that was issue #603.
  var launch = false
  for effect in effects:
    case effect.kind
    of rreSaveFile, rreSaveUntitled:
      if not data.dispatchSaveEffect(effect, saveAs = false):
        # The model already accounted for the buffers it knew it could not
        # save; a failure here is a late one (the editor went away between
        # the snapshot and the send) and must not inflate `savesInFlight`.
        if queue.savesInFlight > 0:
          queue.savesInFlight -= 1
    of rreDispatchRecord:
      launch = true
    of rreError:
      data.viewsApi.errorMessage(effect.message.cstring)
    of rreWarn:
      data.viewsApi.warnMessage(effect.message.cstring)

  if queue.active:
    data.pendingReRecord = cast[JsObject](queue)
    # A queue that is still waiting but has nothing in flight can never be
    # answered; fail it now rather than let the watchdog take 15 seconds.
    if queue.savesInFlight == 0:
      data.abandonPendingReRecord(reRecordStalledMessage)
      return
    cancelReRecordWatchdog()
    reRecordWatchdog = windowSetTimeout(
      proc = data.abandonPendingReRecord(reRecordTimedOutMessage),
      reRecordWatchdogMs)
  elif queue.recording:
    # The saves are done and the recorder is running.  The request stays
    # observable so the next Ctrl+R is refused instead of starting a second
    # recorder beside this one (issue #603), but the save watchdog is
    # disarmed: nothing is waiting for a save any more, and a build can
    # legitimately outlast it by minutes.
    data.pendingReRecord = cast[JsObject](queue)
    cancelReRecordWatchdog()
  else:
    data.pendingReRecord = nil
    cancelReRecordWatchdog()

  if launch and not data.launchReRecord(queue.projectOnly):
    # Nothing was sent, so nothing will report back.  Release the latch here
    # or every later Ctrl+R is refused by a recording that never started.
    data.noteReRecordFinished()

proc abandonPendingReRecord*(data: Data, reason: string) =
  ## Give up on a queued re-record request, loudly.
  if data.pendingReRecord.isNil:
    return
  let queue = data.pendingReRecordQueue()
  data.applyReRecordEffects(queue, abandonReRecord(queue[], reason))

proc noteReRecordFinished*(data: Data) =
  ## The index reported the outcome of a recording we launched
  ## (`CODETRACER::successful-record` / `CODETRACER::failed-record`).
  ##
  ## This is the single-flight latch's only release, so it has to run for a
  ## failure just as much as for a success — a failed re-record that left the
  ## latch set would refuse every subsequent attempt, which is a worse version
  ## of the bug it exists to fix.
  if data.pendingReRecord.isNil:
    return
  let queue = data.pendingReRecordQueue()
  data.applyReRecordEffects(queue, noteRecordFinished(queue[]))

proc reRecordCurrent*(data: Data, projectOnly: bool) =
  ## Save edits and restart the recorder for the current file or project
  ##   base args on current trace for now, but we might start a different target
  ##   TODO: maybe rethink this more?
  if data.trace.isNil:
    data.viewsApi.warnMessage(cstring"No trace is loaded; nothing to re-record.")
    return
  let refusal = reRecordRefusal(data.trace.ownRecording)
  if refusal.len > 0:
    data.viewsApi.warnMessage(cstring(refusal))
    return
  data.lastRestartKind = RestartRerecord

  # maybe it's ok to also rebuild/re-record directly
  # if data.ui.mode != EditMode:
  #   data.viewsApi.warnMessage(cstring"Switch to edit mode before re-recording.")
  #   return

  # Continue the request already in flight rather than allocating a fresh
  # queue over the top of it.  Allocating unconditionally is what made the
  # model's single-flight guard unreachable: every press arrived at
  # `requestReRecord` with a pristine, idle queue, so every press dispatched
  # (issue #603).
  let queue = data.pendingReRecordQueue()
  let refused = queue.active or queue.recording
  let effects = requestReRecord(queue[], data.saveTargets(), projectOnly)
  if refused:
    # Report why, and leave the in-flight request exactly as it is — in
    # particular without pushing its save watchdog further out, which is what
    # republishing an unchanged queue would do.
    for effect in effects:
      if effect.kind == rreWarn:
        data.viewsApi.warnMessage(effect.message.cstring)
    return
  data.applyReRecordEffects(queue, effects)

proc noteReRecordSaveOutcome*(data: Data, failed: bool) =
  ## Feed one `saved-file` / `save-file-error` reply into the queued request.
  if data.pendingReRecord.isNil:
    return
  let queue = data.pendingReRecordQueue()
  data.applyReRecordEffects(
    queue, noteSaveOutcome(queue[], data.saveTargets(), failed))

proc checkPendingReRecord*(data: Data) =
  ## Called when a file finished saving successfully.
  data.noteReRecordSaveOutcome(failed = false)

proc resolveFileConflict*(data: Data, action: FileConflictAction,
                          path: cstring) =
  ## Apply the user's answer to the "File changed on disk" dialog, including
  ## its effect on a queued re-record request.
  let queue = data.pendingReRecordQueue()
  data.applyReRecordEffects(
    queue, applyConflictAction(queue[], action, data.saveTargets(), $path))

proc restartSubsystem*(data: Data, name: cstring) =
  data.lastRestartKind = RestartSubsystem
  data.ipc.send(
    "CODETRACER::restart-subsystem",
    name
  )

# The arrow keys pass a message row by (`CommandPanelResult.note`, D-112): it
# is not something Enter can run.
proc commandSelectPrevious* =
  let palette = data.ui.commandPalette
  var i = palette.selected - 1
  while i >= 0 and palette.results[i].note:
    i -= 1
  if i >= 0:
    palette.keyNavigation = true
    palette.selected = i
    redrawAll()

proc commandSelectNext* =
  let palette = data.ui.commandPalette
  var i = palette.selected + 1
  while i < palette.results.len and palette.results[i].note:
    i += 1
  if i < palette.results.len:
    palette.keyNavigation = true
    palette.selected = i
    redrawAll()

proc setOpen* =
  ipc.send "CODETRACER::set-open"

proc openTraceDialog*(data: Data) =
  ## Show file dialog to select trace folder
  data.ipc.send("CODETRACER::open-trace-dialog", js{})

proc openTraceInNewTab*(data: Data) =
  ## Create a new session tab and show the trace dialog so the user can
  ## load a trace into the new tab (Issue 2: "Open in New Tab" menu item).
  ## Importing createNewSession would create a circular dependency, so
  ## instead we rely on the caller having access to it via ui_js imports.
  ## This proc is a thin wrapper called from the action handler in ui_js.
  data.ipc.send("CODETRACER::open-trace-dialog", js{})

proc newDefaultRecordFormForRenderer(): NewTraceRecord =
  NewTraceRecord(
    defaultOutputFolder: true,
    status: RecordStatus(kind: RecordInit),
    args: @[],
    executable: cstring"",
    languageHint: cstring"",
    targetKind: cstring"recordTargetAuto",
    recordBackend: cstring"mcr",
    formValidator: RecordScreenFormValidator(
      validExecutable: true,
      invalidExecutableMessage: cstring"",
      validOutputFolder: true,
      invalidOutputFolderMessage: cstring"",
      validWorkDir: true,
      invalidWorkDirMessage: cstring"",
      requiredFields: JsAssoc[cstring, bool]{
        "executable": true,
        "workDir": false,
        "outputFolder": false
      }
    )
  )

proc showRecordNewTraceDialog*(data: Data) =
  ## Show the new-record-screen from welcome_screen
  if not data.ui.welcomeScreen.isNil:
    data.ui.welcomeScreen.welcomeScreen = false
    data.ui.welcomeScreen.newRecordScreen = true
    data.ui.welcomeScreen.openOnlineTrace = false
    data.ui.welcomeScreen.newRecord = newDefaultRecordFormForRenderer()
    data.redraw()
  else:
    data.viewsApi.warnMessage(cstring"Welcome screen not available")

proc recordWithConfigIndex*(data: Data, configIndex: int) =
  ## Record with a specific launch configuration by index
  if not data.ui.layout.isNil:
    data.lastRestartKind = RestartRerecord
  data.ipc.send("CODETRACER::record-with-launch-config", js{configIndex: configIndex})

proc recordFromLaunchConfig*(data: Data, actionData: JsObject = nil) =
  ## Record with a launch configuration
  ## If actionData contains configIndex, use that config directly
  ## Otherwise, if only one config exists, use it; if none, request loading them

  # Check if a specific config was selected from the menu via actionData
  if not actionData.isNil and not actionData["configIndex"].isUndefined:
    let configIndex = actionData["configIndex"].to(int)
    data.recordWithConfigIndex(configIndex)
    return

  # No specific config selected
  if data.ui.launchConfigs.len == 0:
    # No configs loaded yet, request them from the backend
    if not data.ui.layout.isNil:
      data.lastRestartKind = RestartRerecord
    data.ipc.send("CODETRACER::record-from-launch", js{})
  elif data.ui.launchConfigs.len == 1:
    # Only one config, record with it directly
    data.recordWithConfigIndex(0)
  else:
    # Multiple configs but none selected - this happens when clicking
    # "Record from Launch Config..." directly. Just show a notification.
    data.viewsApi.infoMessage(cstring"Select a configuration from Debug > Launch Configurations")

var scrollAssembly* = -1 # per-replay

export event_log_service, debugger_service, editor_service, flow_service, search_service, shell_service, utils
