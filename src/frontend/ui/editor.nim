import
  std/[ cstrutils, jsre, options ],
  ui_imports, trace, debug_toolbar, menu, flow, value, no_source, kdom, panel_host,
  session_viewmodels,
  ../viewmodel/session_vm,
  shortcut_labels,
  trace_macro, trace_static,
  editor_scope,
  editor_decoration_layers, trace_redraw_policy,
  flow_line_styles, flow_condition_highlight, review_flow_adapter, review_flow_selection,
  ../[ renderer, communication, event_helpers, lsp_router ],
  ../../common/[ ct_event, review_source_paths ]

from welcome_screen import resetView
from breakpoint_condition_dialog import showBreakpointConditionDialog
from std/os import extractFilename
from ./plugin_hooks import pluginMarksChanged
from ../lib/electron_presence import inElectron
from ../view_vocabulary/markdown_text import markdownText
from ./flow_chip_fit import installChipFit
import ./editor_chrome
from ./origin_chain_runtime import originHopMarksVisible, setOriginHopMarksRestyle

proc findTRNode(node: js): js =
  ## The table row `node` is in (or is).
  return if node.tagName.to(cstring) == cstring("TR"):
    node else: findTRNode(node.parentNode)

# The generated-code operation's open path, reached from the context menu
# below. Imported for exactly these three symbols; `generated_code` imports
# `ui_imports` and the viewmodels and nothing from here, so there is no cycle.
from generated_code import generatedCodeCommandsAt, showGeneratedCode
from ../viewmodel/viewmodels/generated_code_operation import
  TargetCommand, TargetAvailability, gaEnabled, gaDisabled, commandLabel
from dom import createElement
from mode_layouts import isEditingMode
from ../viewmodel/viewmodels/diff_document import editorLanguageForPath
from ../viewmodel/viewmodels/run_control_ownership import rollbackRunSpinner

# ---------------------------------------------------------------------------
# ViewModel layer (Shared-DOM-Front-Ends D7.4 (a)). The editor's debugging
# state is the session's: the execution line, the gutter marks and the values
# come from the shared editor surface (`editor_points.webEditorSurface`), the
# breakpoints from the session store's one producer (`sdk/breakpoints`), and
# Monaco's line styles are re-applied by an effect over the surface's inputs
# (`watchEditorPoints`). The text is Monaco's own buffer; whether web editing
# goes through the shared editing core is PLAT-67's question. The inline flow
# is still drawn by `ui/flow.nim`'s FlowComponent (D7.4 (b) is open).
# ---------------------------------------------------------------------------
import std/[json, tables]
import ../viewmodel/page_lifetime
from ../viewmodel/input/editor_pointer import PointerElement, PointerButton,
  PointerOperation, pointerOperation, pointerModsOf
from ./chord_display import displayedChord
from ../viewmodel/editor/word_classifier import UsualWordSeparators
from ../viewmodel/backend/backend_service import BackendService, BackendFuture
import ../viewmodel/store/replay_data_store
from ../viewmodel/viewmodels/editor_vm import
  EditorVM, createEditorVM
import ./editor_points
import ../view_vocabulary/editor_replay_classes
from ../lib/monaco_appearance import installMonacoGutterSeparator
import ./word_wrap
# The shared flow line-styling rule over the flow model's window.
from ../viewmodel/viewmodels/flow_vm import flowStyledLinesOf
from ../viewmodel/viewmodels/flow_layout import textOf, FlowValueDisplayFilter
import ../viewmodel/viewmodels/omniscience_options
# The developer setting `sharedEditor`: the source editor is the shared
# editing core behind Monaco's API (`shared_editor_facade`) instead of Monaco.
import ./shared_editor, ./shared_editor_facade, ./shared_editor_flag,
  ./editor_surface,
       ./shared_editor_lsp
from isonim/core/owner import createRoot
from isonim/core/computation import createEffect
from isonim/core/batch import untrack
from isonim/core/signals import val
when defined(js):
  import isonim/web/web_renderer
  from isonim/web/dom_api import nil
  from ../viewmodel/views/isonim_editor_view import renderEditorPanel
  # The generic view expands the DSL here.
  import isonim/core/computation
  import isonim/dsl/components
# The IsoNim editor view owns direct editor containers for top-level and
# expansion editors; Monaco still manages the container's internal DOM.

# Module-level EditorVM instance: the session's (`initEditorVMFromSession`),
# or a stub-backed one before the session exists.
var editorVMInstance: EditorVM
var editorVMStore: ReplayDataStore

when defined(js):
  var pendingEditorHosts = JsAssoc[int, dom_api.Element]{}
    ## Editors whose host GoldenLayout's factory handed over before their
    ## source was installed (a restored layout's tab): `resumeEditorMount`
    ## finishes each mount when `utils.openTab` installs the source.

# ---------------------------------------------------------------------------
# ViewModel bridge procs — sync legacy event data into the parallel store.
# ---------------------------------------------------------------------------

proc applyColumnBreakpointDecorations*(self: EditorViewComponent)
proc applyEventualStylesLines*(self: EditorViewComponent)

var disposePointWatch: proc()
var drawnMarks = JsAssoc[cstring, JsAssoc[int, int]]{}
  ## The mark each open editor's gutter last drew per line (`EditorMark`'s
  ## ordinal), so a change to the store's rows redraws only the lines whose
  ## mark changed.

proc watchEditorPoints(store: ReplayDataStore) =
  ## Redraw the gutter lines and the column marks of every open editor when
  ## the session store's point rows change — the answer to a breakpoint
  ## request arrives after the click, so the gutter follows the store rather
  ## than the click.
  if not disposePointWatch.isNil:
    disposePointWatch()
    disposePointWatch = nil
  drawnMarks = JsAssoc[cstring, JsAssoc[int, int]]{}
  createRoot proc(dispose: proc()) =
    disposePointWatch = dispose
    createEffect proc() =
      let rows = store.pointList.rows.val
      if data.isNil or data.ui.isNil or data.ui.editors.isNil:
        return
      for path, editor in data.ui.editors:
        if editor.isNil or editor.monacoEditor.isNil:
          continue
        var now = JsAssoc[int, int]{}
        for r in rows:
          if cstring(r.path) == path and r.line >= 1:
            now[r.line] = ord(gutterMarkFor($path, r.line))
        let before =
          if drawnMarks.hasKey(path): drawnMarks[path] else: JsAssoc[int, int]{}
        for line, mark in now:
          if not before.hasKey(line) or before[line] != mark:
            editor.refreshEditorLine(line)
        for line, mark in before:
          if not now.hasKey(line):
            editor.refreshEditorLine(line)
        drawnMarks[path] = now
        editor.applyColumnBreakpointDecorations()
        editor.updateGlyphMarks()

    # MONACO FOLLOWS THE EDITOR SURFACE (Shared-DOM-Front-Ends D7.4 (a)): the
    # execution line, the flow's line styles and the marks are re-applied
    # whenever an input of the surface changes — the stop, the position, the
    # flow's styled lines — rather than when this component hears a move.
    createEffect proc() =
      discard store.stop.val
      discard store.debugger.val
      if data.isNil or data.ui.isNil or data.ui.editors.isNil:
        return
      for path, editor in data.ui.editors:
        if not editor.isNil and not editor.monacoEditor.isNil:
          editor.applyEventualStylesLines()

# §11.4.4: the plugins' marks are drawn again in every open editor when the
# plugins push new ones (`plugin_panes` calls this; the marks are drawn by
# `updateGlyphMarks`).
pluginMarksChanged = proc() =
  if data.isNil or data.ui.isNil or data.ui.editors.isNil:
    return
  for path, editor in data.ui.editors:
    if not editor.isNil and not editor.monacoEditor.isNil:
      editor.updateGlyphMarks()

proc initEditorVMFromSession*(vm: EditorVM) =
  ## Hand the pane the session's `EditorVM` — the one
  ## `initializePanelViewModels` built on the session's store, so every
  ## reader of the session sees the same instance (Shared-DOM-Front-Ends D1).
  ##
  ## If a stub-backed instance already exists (created before the session
  ## was available), it is replaced so the panel uses the real backend.
  let store = vm.store
  if editorVMInstance != nil:
    clog "EditorVM: replacing existing instance with shared-store version"
  editorVMStore = store
  editorVMInstance = vm
  # The gutter and the editor's breakpoint actions read and write the
  # session store's points (`editor_points`, `sdk/breakpoints`).
  setEditorPointStore(store)
  watchEditorPoints(store)
  clog "EditorVM: parallel ViewModel instance created (shared store)"

proc initEditorVM() =
  ## Lazily create the parallel EditorVM backed by a stub
  ## BackendService.  Fallback when no shared store has been provided
  ## via `initEditorVMFromSession`.
  if editorVMInstance != nil:
    return

  let stubSend = proc(command: string, args: JsonNode): BackendFuture[JsonNode] =
    when defined(js):
      result = newPromise proc(resolve: proc(resp: JsonNode)) =
        resolve(%*{})
    else:
      var fut = newFuture[JsonNode]("stub-backend")
      fut.complete(%*{})
      result = fut

  let stubBackend = BackendService(
    sendProc: stubSend,
    onEventProc: proc(handler: proc(event: JsonNode)) = discard,
    disconnectProc: proc() = discard,
  )

  editorVMStore = createPageLived(proc(): ReplayDataStore =
    createReplayDataStore(stubBackend))
  editorVMInstance = createPageLived(proc(): EditorVM = createEditorVM(editorVMStore))
  clog "EditorVM: parallel ViewModel instance created (stub backend)"

proc ownPaneStore(self: EditorViewComponent): ReplayDataStore =
  ## The store of the tab that holds `self` (`session_viewmodels.ownPaneVM`).
  let vm = ownPaneVM(self, editorVMInstance, editorVM)
  if vm.isNil: nil else: vm.store

proc stringifyMove(o: JsObject): cstring {.importjs: "JSON.stringify(#)".}
  ## A `ct/complete-move` body as JSON text, for `applyStopLocation`.

proc syncEditorDebuggerPosition(store: ReplayDataStore;
                                rrTicks: int, path: cstring, line: int;
                                sourceGeneration: int = 0;
                                sourceDigest: cstring = cstring"") =
  ## Mirror the legacy debugger position into the ViewModel store so
  ## the EditorVM's activeFileName memo sees the updated location.
  ##
  ## `store` is the store of the tab whose component received the move —
  ## that tab's, shown or not (`ownPaneStore`), never the shown tab's for
  ## another tab's move.
  if store.isNil:
    return
  let ticks = cast[uint64](rrTicks)
  store.updateDebuggerPosition(
    ticks, $path, line,
    sourceGeneration = sourceGeneration,
    sourceDigest = $sourceDigest)
  clog fmt"EditorVM: synced debugger rrTicks={ticks}"

include system/timers

type langstring = cstring

const EDITOR_GUTTER_PADDING = 2 #px

proc getLineFunctionName(self: EditorViewComponent, line: int): cstring
proc removeClasses(index: int, class: cstring, name: string)
proc styleLines(
  self: EditorViewComponent,
  editor: MonacoEditor,
  baseLines: seq[MonacoLineStyle],
  flowLines: seq[MonacoLineStyle],
  flowDataAvailable: bool)
proc ensureExpanded*(self: EditorViewComponent, expanded: EditorViewComponent, line: int)
proc editorLineJump(self: EditorViewComponent, line: int, behaviour: JumpBehaviour)
proc sourceCallJump(self: EditorViewComponent, path: cstring, line: int, targetToken: cstring, behaviour: JumpBehaviour)
proc initMonacoForEditor(self: EditorViewComponent, host: JsObject)
proc editorAfterRedraw(self: EditorViewComponent)
proc scheduleInitialFlowLoad(self: EditorViewComponent)
proc takeOverEditorRendering(self: EditorViewComponent)
proc renderExpandedEditorDirect(self: EditorViewComponent)

proc insideLocation(x: float, y: float, location: HTMLBoundingRect): bool =
  x >= location.left and x <= location.right and y >= location.top and y <= location.bottom

proc nameAt(self: EditorViewComponent; line, column: int): string =
  ## The word Monaco finds at `line:column` of this editor's text, or "".
  if self.monacoEditor.isNil or line <= 0 or column <= 0:
    return ""
  let model = self.monacoEditor.getModel()
  if model.isNil:
    return ""
  let word = model.toJs.getWordAtPosition(js{lineNumber: line, column: column})
  if word.isNil or jsUndefined == word:
    return ""
  $word.word.to(cstring)

proc clearViewZones*(self: EditorViewComponent) =
  self.monacoEditor.changeViewZones do (view: js):
    for viewZone in self.viewZones:
      view.removeZone(viewZone)

# EXPORTED for the key router: `editor.toggle-macro-expansion` (a palette
# operation with no default chord, rebindable in `keybindings.json`) reaches it
# through `key_router.toggleMacroExpansionHook`, installed by `ui_js`. It used
# to be the Monaco `commands` table's `ALT+KeyE`, which ran it instead of
# focusing the Event Log whenever the caret was in the editor.
var pointerEditor*: EditorViewComponent = nil
  ## The editor view the pointer last moved over (its `onMouseMove`). The
  ## expansion toggle acts on the line under the pointer, so it belongs to
  ## this editor, not to the one with the keyboard or the active one: opening
  ## an expansion makes ITS editor the active one, and the toggle sent there
  ## found no expansion and left the open one open (codetracer-pm issue
  ## 2026-11-17).

proc toggleMacroExpansion*(self: EditorViewComponent) =
  if self.lastMouseMoveLine != -1:
    if self.expanded.hasKey(self.lastMouseMoveLine):
      self.expanded[self.lastMouseMoveLine].isExpanded = not self.expanded[self.lastMouseMoveLine].isExpanded
      self.data.redraw()
      if not expansionsChangedHook.isNil:
        expansionsChangedHook(self)
    else:
      expand(self.path, self.lastMouseMoveLine)

func getLine(editor: MonacoEditor): int =
  editor.getPosition().lineNumber

func getLineAndColumn(editor: MonacoEditor): (int, int) =
  let position = editor.getPosition()

  (position.lineNumber, position.column)

func loadCallName(lineText: cstring, column: int): cstring =
  if column >= lineText.len:
    return NO_NAME

  var i = column

  while i >= 0 and (lineText[i].isAlphaNumeric or lineText[i] == '_'):
    i -= 1

  var start = i + 1
  i = column + 1

  while i < lineText.len and (lineText[i].isAlphaNumeric or lineText[i] == '_'):
    i += 1

  var finish = i - 1
  lineText.slice(start, finish + 1)

proc runEditorJump*(self: EditorViewComponent; operation: string): bool =
  ## PLAT-68: the three debugger jumps aimed at the caret, as the router
  ## resolves them (they used to be entries of Monaco's `commands` table):
  ## `debugger.smart-jump` (`Ctrl+F8`), `debugger.run-to-cursor` (`Ctrl+F10`,
  ## Visual Studio's) and `debugger.source-call-jump` (`Ctrl+F11`, into the
  ## call named at the caret). Answers whether `operation` was one of them.
  let editor = self.monacoEditor
  if editor.isNil or not editor.hasTextFocus():
    return false
  case operation
  of "debugger.smart-jump":
    self.editorLineJump(editor.getLine(), SmartJump)
  of "debugger.run-to-cursor":
    self.editorLineJump(editor.getLine(), ForwardJump)
  of "debugger.source-call-jump":
    let position = editor.getPosition()
    let targetToken = editor.toJs.getModel().getWordAtPosition(position)
    if not targetToken.isNil:
      self.sourceCallJump(self.name, position.lineNumber,
        if not targetToken.word.isNil: cast[cstring](targetToken.word)
        else: cstring"", SmartJump)
  else:
    return false
  true

proc markEditorScope*(self: EditorViewComponent, editor: MonacoEditor) =
  ## PLAT-68: the Monaco instance is the EDITOR element of the scope path
  ## (`ui/key_router.desktopScopePath` reads it off the DOM focus chain), so
  ## its keys resolve through the one router — Monaco's own `commands` table
  ## and the config chords mirrored into it are gone, and every chord runs
  ## once. Monaco's `readOnly` context key stays for its own contributions.
  self.readOnly = editor.toJs.createContextKey(cstring"readOnly", self.data.ui.readOnly)
  # The editor element is the editor VIEW — the `.code-editor` container the
  # click focuses (it is focusable, and a press on the read-only text lands
  # its focus there), with Monaco inside it.
  let node = editorScopeElement(editor)
  if not node.isNil and not node.isUndefined:
    discard node.setAttribute(cstring"data-scope-kind", cstring"editor")
    discard node.setAttribute(cstring"data-scope-id", cstring("editor:" & $self.path))

proc closeEditorTab*(data: Data, id: cstring) =
  cdebug "tabs: closeEditorTab " & $id
  if not data.ui.editors.hasKey(id):
    raise newException(Exception, "There is not any editor with the given id.")

  # get the editor
  let editor = data.ui.editors[id]
  unregisterLspEditor(editor)

  # remove editor from open editors registry
  if editor.service.open.hasKey(id):
    discard jsDelete(editor.service.open[id])

  # remove all instances of editor's path from tab history
  let newTabHistory = data.services.editor.tabHistory.filterIt(
    it.name != id
  )

  data.services.editor.tabHistory = newTabHistory
  data.services.editor.historyIndex = data.services.editor.tabHistory.len - 1

  cdebug "tabs: closeEditorTab: historyIndex -> " & $data.services.editor.historyIndex

  # remove editor component from editors registry
  let editorId = editor.id
  discard jsDelete(data.ui.editors[id])

  # remove editor renderer instance (may already be absent if IsoNim-mounted)
  renderer.removeLegacyRendererInstanceByKey(id)

  when defined(js):
    if pendingEditorHosts.hasKey(editorId):
      discard jsDelete(pendingEditorHosts[editorId])

  # add editor to closed tabs registry
  let header = EditorViewTabArgs(name: id, editorView: editor.editorView)
  data.services.editor.closedTabs.add(header)

  # set editor view type panel to nil
  if editor.service.open.len == 0:
    data.ui.editorPanels[EditorView.ViewSource] = nil
    cdebug "editor: on close tab, no tabs left: active = nil"
    data.services.editor.active = nil

proc closeActiveTab*(data: Data) {.locks: 0.} =
  var panel = data.ui.activeEditorPanel
  var active = panel.getActiveContentItem()
  var oldActive = data.services.editor.active

  if data.services.editor.open.hasKey(oldActive) and data.services.editor.open[oldActive].changed:
    data.saveDialog(oldActive, proc = data.closeActiveTab())
  elif data.services.editor.open.hasKey(oldActive):
    active.toJs.remove()
    data.closeEditorTab(oldActive)
  else:
    cwarn "editor: closing tab, but  implemented close expanded.nim"

proc getBoundingClientRect(s: js): HTMLBoundingRect {.importcpp: "#.getBoundingClientRect()".}

proc removeClasses(index: int, class: cstring, name: string) =
  let elements = jqall(&"#{name}-{index} .{class}")

  for element in elements:
    cast[ClassList](element.classList).remove(class)

proc disableDebugShortcuts*(self: EditorViewComponent) =
  console.log("EDITOR VIEW COMPONENT")
  console.log(self)
  if not self.isNil and not self.readOnly.isNil:
    self.readOnly.set(false)

proc enableDebugShortcuts*(self: EditorViewComponent) =
  console.log("EDITOR VIEW COMPONENT")
  console.log(self)
  if not self.isNil and not self.readOnly.isNil:
    self.readOnly.set(true)

proc highlightTag(path: cstring, tag: Tag, name: cstring) =
  var line = -1
  var highlightEditor = data.ui.editors[path].monacoEditor
  if tag.kind == TagLine and tag.line != -1:
    line = tag.line
  else:
    let regex = if tag.kind == TagRegex: tag.regex else: name
    let location = cast[seq[js]](highlightEditor.getModel().findMatches(regex, false, true, false, false))
    if location.len > 0:
      line = cast[int](location[0][cstring"range"].startLineNumber)
  if line != -1:
    highlightLine(data.services.editor.active, line)
    gotoLine(line)

proc toDeltaDecorations(
    textModel: MonacoTextModel,
    lines: seq[MonacoLineStyle]): seq[DeltaDecoration] =
  ## Translate our line-style descriptions into Monaco decoration requests.
  ## Split out of ``styleLines`` so the base and the flow layer are built by
  ## the same code path and cannot drift apart.
  result = @[]
  for lineItem in lines:
    let line = lineItem
    let lineContent = textModel.getLineContent(line.line)
    let endIndex = lineContent.len() + 1
    let startIndex = textModel.getLineFirstNonWhitespaceColumn(line.line)
    if not line.afterContent.isNil:
      # An *injected text* decoration: Monaco renders `after.content` as a real
      # inline span at the range's end position, carrying `inlineClassName`.
      # The range is collapsed there because injected text is placed at the end
      # position and a non-empty range would additionally style the line's own
      # text with the chip's class.  `showIfCollapsed` keeps it alive on an
      # empty line, whose only column is 1.
      result.add(DeltaDecoration(
        `range`: newMonacoRange(line.line, endIndex, line.line, endIndex),
        options: js{
          showIfCollapsed: true,
          after: js{
            content: line.afterContent,
            inlineClassName: line.afterClass,
            inlineClassNameAffectsLetterSpacing: true}}))
      continue
    let hasExplicitCols = line.startColumn > 0 and line.endColumn > line.startColumn
    let rangeStart =
      if hasExplicitCols: min(line.startColumn, endIndex)
      else: startIndex
    let rangeEnd =
      if hasExplicitCols: min(line.endColumn, endIndex)
      else: endIndex
    if hasExplicitCols and rangeEnd <= rangeStart:
      continue
    let clsStr = if line.class.isNil: "" else: $line.class
    let isExecLine = "on" in clsStr.splitWhitespace()
    let opts = js{
      isWholeLine: (if hasExplicitCols: false
                    else: isWholeLineStyle(clsStr, classSet = not line.class.isNil)),
      stickiness: 1,
      className: line.class,
      inlineClassName: line.inlineClass}
    if isExecLine:
      opts["marginClassName"] = cstring"ct-gutter-exec-row"
    elif not line.marginClass.isNil:
      opts["marginClassName"] = line.marginClass
    if not line.lineNumberClass.isNil:
      opts["lineNumberClassName"] = line.lineNumberClass
    result.add(DeltaDecoration(
      `range`: newMonacoRange(line.line, rangeStart, line.line, rangeEnd),
      options: opts))

proc styleLines(
    self: EditorViewComponent,
    editor: MonacoEditor,
    baseLines: seq[MonacoLineStyle],
    flowLines: seq[MonacoLineStyle],
    flowDataAvailable: bool) =
  ## Apply the editor's Monaco line decorations as TWO independently tracked
  ## layers (see ``ui/editor_decoration_layers.nim`` for the rules and for the
  ## #594 post-mortem).
  ##
  ## ``baseLines`` (current-line highlight, diff / DeepReview stripes, origin
  ## chain hops) is recomputed from inputs that are always available, so it is
  ## replaced on every call. ``flowLines`` (``flow-taken`` / ``flow-not-taken``
  ## and the per-line hit / skip / unknown styles) is derived from omniscience
  ## flow data, which is *absent* for the whole window between ``loadFlow``
  ## installing a fresh ``FlowComponent`` and ``ct/updated-flow`` delivering
  ## its payload — a window that ``onCompleteMove`` opens on every single step.
  ## Pushing the resulting empty set into Monaco is what made the conditional
  ## branch colours disappear, so during that window the previous flow layer is
  ## retained instead.
  if editor.decorations.toJs.isNil:
    editor.decorations = @[]

  let textModel = self.monacoEditor.getModel()
  if textModel.isNil:
    return

  let baseDecorations = toDeltaDecorations(textModel, baseLines)
  let computedFlowDecorations = toDeltaDecorations(textModel, flowLines)
  let flowLayer = nextFlowDecorationLayer(
    previous = flowDecorationLayer(self.decorations),
    computed = computedFlowDecorations,
    flowDataAvailable = flowDataAvailable)

  self.decorations = mergeDecorationLayers(baseDecorations, flowLayer)

  editor.decorations = editor.deltaDecorations(
    editor.decorations,
    self.decorations.mapIt(it[0]))

  if not self.data.ui.welcomeScreen.isNil:
    self.data.ui.welcomeScreen.resetView()

proc applyColumnBreakpointDecorations*(self: EditorViewComponent) =
  ## M6 — Column-Aware Replay Navigation: render column-anchored
  ## breakpoint markers as Monaco inline decorations.
  ##
  ## For each registered breakpoint with ``column > 0`` (i.e. a
  ## breakpoint placed via ``DebuggerService.addColumnBreakpoint`` or
  ## the M6 Alt+click affordance below) we emit a Monaco decoration
  ## spanning ``(line, column..column+1)`` with the
  ## ``ct-column-breakpoint-marker`` inline class and a hover tooltip
  ## naming the bound column.  This satisfies two M6 deliverables:
  ##
  ##   * "Marker visibly anchors to the column, not the line start —
  ##      column position survives editor scroll / resize."  Monaco
  ##      anchors decorations to text positions, so they track scroll
  ##      / resize automatically.
  ##   * "Hovering an existing column breakpoint shows the bound
  ##      column in a tooltip" via the decoration's ``hoverMessage``.
  ##
  ## The decoration IDs are stored on ``self.columnBreakpointDecorations``
  ## so the next call diffs against them via ``deltaDecorations``,
  ## the standard Monaco update pattern.  Breakpoints without a
  ## bound column (legacy line-only) contribute no decoration —
  ## their visual representation remains the gutter dot rendered by
  ## ``editorLineNumber`` in ``ui/trace.nim``.
  if self.monacoEditor.isNil:
    return
  var newDecorations: seq[DeltaDecoration] = @[]
  # The session store's armed column breakpoints (`editor_points`).
  let anchored = anchoredBreakpointsIn($self.path)
  if anchored.len > 0:
    let textModel = self.monacoEditor.getModel()
    for b in anchored:
      let line = b.line
      var column = b.column
      var endColumn = column + 1
      # Clamp to the actual line length so the marker never extends
      # past the line's terminator — Monaco rejects out-of-range
      # decoration ranges silently and we'd lose the marker.
      if not textModel.isNil:
        let maxColumn = textModel.getLineMaxColumn(line)
        if maxColumn >= 1:
          if column > maxColumn:
            column = maxColumn
          if endColumn > maxColumn:
            endColumn = maxColumn
          if endColumn <= column:
            endColumn = column + 1
      # Plain text in Monaco's markdown hover (`markdownText`): the condition
      # is the user's own text, and must show as written.
      let hoverText = cstring(markdownText("Column breakpoint at line " & $line &
                              ", column " & $b.column &
                              (if b.condition.len > 0: ", when " & b.condition
                               else: "")))
      # Computed here, not inside `js{…}`: the literal builds a closure, and `b`
      # is a `lent` loop variable, which a closure cannot capture (the Nix
      # build's compiler refuses it: "cannot be captured as it would violate
      # memory safety").
      let markerClass =
        if b.condition.len > 0:
          cstring"ct-column-breakpoint-marker ct-breakpoint-conditional"
        else: cstring"ct-column-breakpoint-marker"
      newDecorations.add(DeltaDecoration(
        `range`: newMonacoRange(line, column, line, endColumn),
        options: js{
          inlineClassName: markerClass,
          stickiness: 1,
          hoverMessage: js{value: hoverText}}))
  self.columnBreakpointDecorations = self.monacoEditor.deltaDecorations(
    self.columnBreakpointDecorations, newDecorations)


proc setColumnBreakpoint*(
    self: EditorViewComponent;
    tabInfo: TabInfo;
    line: int;
    column: int) =
  ## M6 — a breakpoint anchored at the column, through the session's one
  ## breakpoint producer (`sdk/breakpoints`). The gutter dot and the
  ## column-anchored decoration follow the store's rows
  ## (`watchEditorPoints`).
  setAnchoredBreakpoint(editorPointStore(), $tabInfo.name, line, column)


const
  # Monaco's `MouseTargetType`.
  MouseTargetGutterGlyphMargin = 2
  MouseTargetGutterLineNumbers = 3
  MouseTargetGutterLineDecorations = 4

proc toggleInlineBreakpointAt*(self: EditorViewComponent; path: cstring;
                               line, column: int) =
  ## Shift+F9 and the context menu's inline entry, at the caret. The column
  ## rule is the shared one (`sdk/breakpoints.inlineBreakpointPlan`).
  var lastColumn = 0
  let textModel = self.monacoEditor.getModel()
  if not textModel.isNil:
    lastColumn = textModel.getLineMaxColumn(line)
  toggleInlineBreakpoint(editorPointStore(), $path, line, column, lastColumn)


proc toggleGlyphEnabled(self: EditorViewComponent; path: cstring; line: int) =
  ## Gesture 8: enable or disable the line's breakpoint; nothing on a line with
  ## none (`DebuggerService.enable` acts only on one the line has).
  let held = breakpointOn($path, line)
  if held.isSome:
    discard setBreakpointEnabled(editorPointStore(), $path, line,
                                 not held.get.enabled)

proc isEditorInEditState*(self: EditorViewComponent): bool =
  ## True whenever the editor is actively in an editing state — either Edit mode
  ## (`switchToEdit`) or editable mode toggled via `Ctrl+E` (`toggleReadOnly`).
  ## While editing, replay overlays (omniscience pills, loop sliders, execution
  ## pointer/highlight, and tracepoint view zones) are hidden so the user edits
  ## a clean code surface.
  not self.isNil and not self.data.isNil and not self.data.ui.isNil and
    (isEditingMode(self.data.ui.mode) or not self.data.ui.readOnly)

proc clearFlowOverlayForSourceReload*(self: EditorViewComponent) =
  ## Clear stale flow widgets, view zones, loop sliders, and Monaco flow/exec
  ## decorations BEFORE replacing the editor buffer (`setValue`) on an external
  ## file reload.
  ##
  ## Without this, Monaco's `setValue` replaces `(1,1)..(EOF,EOL)` while old
  ## decorations are still attached, stretching stale branch/skip decorations
  ## across the entire file (the all-green editor flash during agent edits) and
  ## leaving old inline value pills colliding with the updated source lines.
  if self.isNil:
    return
  if not self.path.isNil and self.path.len > 0:
    resetFlowValueChangeTrackerForFile($self.path)
  if not self.flow.isNil:
    try:
      self.flow.clear()
    except:
      discard
  if not self.monacoEditor.isNil:
    self.styleLines(self.monacoEditor, @[], @[], flowDataAvailable = true)

clearEditorFlowOnReloadHook = clearFlowOverlayForSourceReload

method clear*(self: EditorViewComponent) =
  if not self.flow.isNil:
    self.flow.clear()
  if self.isEditorInEditState():
    for _, trace in self.traces:
      if not trace.isNil:
        trace.hideTraceViewZoneForEditMode()
    self.applyEventualStylesLines()
    self.updateLineNumbersOnly()

func has(tab: TabInfo, instruction: Instruction, i: int, offset: int64): bool =
  if i + 1 < tab.instructions.instructions.len:
    var limit = tab.instructions.instructions[i + 1].offset

    result = offset >= instruction.offset and offset < limit
  else:
    result = offset >= instruction.offset

method position*(self: EditorViewComponent): int =
  let offset = editorStop().frameOffset
  if offset >= 0 and offset != NO_OFFSET:
    for i, instruction in self.tabInfo.instructions.instructions:
      if self.tabInfo.has(instruction, i, offset):
        return i + 1

  return NO_OFFSET

proc colorLines(self: EditorViewComponent): seq[MonacoLineStyle] =
  var lines: seq[MonacoLineStyle] = @[]
  var tabInfo = self.tabInfo

  # In Edit state, suppress the replay execution-line highlight so the editor
  # presents a clean editing surface.
  if self.isEditorInEditState():
    if not tabInfo.isNil and tabInfo.highlightLine != NO_LINE:
      lines.add(MonacoLineStyle(line: tabInfo.highlightLine, class: cstring"highlight"))
      self.monacoEditor.revealLineInCenterIfOutsideViewport(tabInfo.highlightLine)
    return lines

  # THE EXECUTION LINE IS THE SESSION'S (Shared-DOM-Front-Ends D7.4 (a)):
  # the source view's is the editor surface's — the line the terminal and
  # GPUI mark for the same position — and the C source, instruction and
  # call views place it from the stop's whole location (`editorStop`).
  let stop = editorStop()
  case self.editorView:
  of ViewSource:
    if stop.isExpanded:
      if stop.line > 0 and cstring(stop.path) == tabInfo.name:
        # e.g. 2 - 1 + 1 -> 2. 2 - 2 + 1 -> 1
        let line = stop.line - stop.expansionFirstLine + 1
        lines.add(MonacoLineStyle(line: line, class: cstring(executionLineClass(line))))
    else:
      let line = webEditorSurface($tabInfo.name, 1, 0, nil).executionLine
      if line > 0:
        lines.add(MonacoLineStyle(line: line, class: cstring(executionLineClass(line))))

  of ViewTargetSource:
    if stop.cLine > 0 and cstring(stop.cPath) == tabInfo.name:
      let mappedLine = targetSourceFormattedLine(tabInfo.name, stop.cLine)
      lines.add(MonacoLineStyle(line: mappedLine, class: cstring(executionLineClass(mappedLine))))

  of ViewInstructions:
    if self.data.trace.lang in {LangC, LangCpp, LangRust, LangGo} and cstring(stop.asmName) == self.name or
       self.data.trace.lang == LangNim and cstring(stop.cAsmName) == self.name:
      var position = self.position()
      if position != NO_POSITION:
        lines.add(MonacoLineStyle(line: position, class: cstring(executionLineClass(position))))

  of ViewCalltrace:
      let currentLocationName = cstring(stop.path & ":" & stop.functionName & "-" & stop.key)
      if currentLocationName == self.name:
        if stop.line > 0 and stop.line in stop.functionFirst .. stop.functionLast:
          lines.add(MonacoLineStyle(line: stop.line - stop.functionFirst + 1, class: cstring(ExecutionLineCallClass)))

  else:
    discard

  if tabInfo.highlightLine != NO_LINE:
    lines.add(MonacoLineStyle(line: tabInfo.highlightLine, class: cstring"highlight"))
    self.monacoEditor.revealLineInCenterIfOutsideViewport(tabInfo.highlightLine)

  lines

proc isLineStyleSet(conditionFlowLines: seq[MonacoLineStyle], position: int): bool =
  MonacoLineStyle(line: position, inlineClass: cstring"line-flow-hit") notin conditionFlowLines

proc activeLoopIterations(flow: FlowComponent): seq[(int, int)] =
  ## Currently displayed `(loopIndex, iteration)` for every loop in `flow`,
  ## reading `loopStates` (the live source of truth updated on moves and slider
  ## scrubs) and falling back to `flowLoops` if a loop's state has not been
  ## created yet.
  result = @[]
  if flow.isNil or flow.flow.isNil:
    return
  for loopIdx in 1 ..< flow.flow.loops.len:
    if flow.loopStates.hasKey(loopIdx):
      result.add((loopIdx, flow.loopStates[loopIdx].activeIteration))
    else:
      let regLine = flow.flow.loops[loopIdx].registeredLine
      if flow.flowLoops.hasKey(regLine):
        let ls = flow.flowLoops[regLine].loopStep
        if ls.loopIndex == loopIdx:
          result.add((loopIdx, ls.iteration))

proc flowStyleLines(self: EditorViewComponent, conditionFlowLines: seq[MonacoLineStyle]): seq[MonacoLineStyle] =
  var lines: seq[MonacoLineStyle] = @[]
  var flow = self.flow

  if not flow.isNil and not flow.flow.isNil:
    # Track per-iteration active loop lines so loop-body lines skipped on the
    # currently selected iteration dim with `line-flow-skip` instead of staying
    # lit from earlier iterations.
    var activeLoopSpecs: seq[tuple[loopIndex, iteration, registeredLine: int]] = @[]
    for flowLoop in flow.flowLoops:
      let curLoopStep = flowLoop.loopStep
      if curLoopStep.loopIndex >= 0 and curLoopStep.loopIndex < flow.flow.loops.len:
        activeLoopSpecs.add((
          loopIndex: curLoopStep.loopIndex,
          iteration: curLoopStep.iteration,
          registeredLine: flow.flow.loops[curLoopStep.loopIndex].registeredLine,
        ))
    var stepSpecs: seq[tuple[loopIndex, iteration, line: int]] = @[]
    if activeLoopSpecs.len > 0:
      for st in flow.flow.steps:
        stepSpecs.add((loopIndex: st.loopIndex, iteration: st.iteration, line: st.line))
    let skippedLoopBodyLines = skippedActiveLoopBodyLines(activeLoopSpecs, stepSpecs)

    # The per-line decision lives in `ui/flow_line_styles.nim` so it can be
    # unit-tested headlessly, and so the guard it carries is shared with every
    # other reader of `branchesTaken`. Before RV-5 this loop indexed
    # `branchesTaken[0][0]` with no bounds check — a latent `IndexDefect` that
    # aborted the whole of `applyEventualStylesLines`.
    let activeIters = activeLoopIterations(flow)
    for styled in flowStyledLinesOf(flow.flow[], flow.flow.finished, activeIters):
      if isLineStyleSet(conditionFlowLines, styled.position):
        lines.add(MonacoLineStyle(
          line: styled.position,
          inlineClass: cstring(flowLineStyleClassForIteration(
            styled.kind, styled.position, skippedLoopBodyLines))))

  lines

proc reviewFileForTab(self: EditorViewComponent): DeepReviewFileData =
  ## The review dataset's entry for the file THIS editor tab shows, or nil.
  ##
  ## The single place either full-file overlay decides "is this my file?", so
  ## §5.1's diff highlights and §5.3's flow overlay cannot disagree about it —
  ## and they did: both used to spell the question `file.path == self.path`,
  ## with the dataset's repo-relative `src/main.nr` on the left and the tab's
  ## path on the right.  When the two differed at all the answer was always
  ## "no", so Full Files mode drew zero decorations of either kind; measured
  ## over the book's own worked example it was 0 added, 0 modified, and the
  ## diff tab's 8 flow lines and 36 value chips unchanged by opening the file.
  ##
  ## The rule itself lives in `common/review_source_paths` because the index
  ## process asks the same question when it serves the tab's text, and a
  ## second implementation of it would be a second chance to get it wrong.
  result = nil
  if not self.data.deepReviewActive or self.data.deepReviewData.isNil:
    return
  var paths: seq[string] = @[]
  for file in self.data.deepReviewData.files:
    paths.add($file.path)
  let index = reviewFileIndexForPath(paths, $self.path)
  if index >= 0:
    result = self.data.deepReviewData.files[index]

proc reviewFlowStyleLines(self: EditorViewComponent): seq[MonacoLineStyle] =
  ## The review's Omniscience overlay on a full-file editor tab
  ## (DeepReview-GUI.md §5.3: "The same Omniscience data from the associated
  ## traces is overlaid on the file in its normal form […] Use the standard
  ## Omniscience appearance").
  ##
  ## A review launched over an exported dataset loads no recording, so no
  ## `FlowComponent` is ever created for this tab and `flowStyleLines` above has
  ## nothing to work from. The overlay's input is the dataset (§7), so the
  ## dataset is adapted into a `FlowUpdate` here and handed to the *same*
  ## `flowStyledLines` — the classes, the guard and the hit/skip/unknown
  ## decision are one implementation, not two.
  ##
  ## Which invocation is displayed is the reviewer's choice, made with the
  ## in-editor selector the diff tab renders (`ui/unified_diff.nim`); this tab
  ## follows the same per-file, per-function ordinals so both surfaces of one
  ## review agree about which call they are showing.
  ##
  ## The **inline values** §4.4 names come with the classes: each captured
  ## variable becomes one name chip and one value box, injected after the line's
  ## own text with the debugger's own flow chip classes. Never a text comment —
  ## `afterContent` carries the value, and `afterClass` the standard classes.
  result = @[]
  if self.editorView != ViewSource:
    return
  let file = self.reviewFileForTab()
  if not file.isNil:
    let path = $file.path
    let functions = reviewFunctionInvocations(file)
    for fn in functions:
      let ordinal = reviewInvocationOrdinal(path, fn.functionKey)
      let invocation =
        reviewInvocationIndex(functions, fn.functionKey, ordinal)
      # A function the changeset only *calls* has a `callCount` and no flow
      # (RV-4 gap 8): it is skipped rather than annotated with somebody else's
      # execution.
      if invocation == NoInvocation:
        continue
      let plan = reviewFlowPlan(file, invocation)
      if not plan.found:
        continue
      var update = FlowUpdate()
      # The file-taking overload: it carries the structured values the
      # materialized collector writes (UD-3) into the `FlowUpdate`, so both of
      # a review's surfaces hold the recorder's own `Value`s rather than a
      # synthesis from a rendering.
      fillFlowUpdate(file, plan, update, ViewSource)
      let view = update.viewUpdates[ViewSource]
      # The loop iteration the reader picked with the diff tab's loop control,
      # for every loop this invocation entered — so a line inside a loop shows
      # the pass the reader asked for on both surfaces of the review.
      var iterations: seq[(int, int)] = @[]
      for loopIndex in 1 ..< plan.loops.len:
        iterations.add(
          (loopIndex, reviewLoopIteration(path, fn.functionKey, loopIndex)))
      for styled in flowStyledLines(view, update.finished):
        result.add(MonacoLineStyle(
          line: styled.position,
          inlineClass: cstring(flowLineStyleClass(styled.kind))))
      # §4.4's inline values. Walked over the function's own span rather than
      # over `flowStyledLines`, which starts at `functionFirst + 1` because the
      # declaration line cannot be *skipped* — it can still have captured a
      # parameter, and `format_output`'s `input` is exactly that case. The model
      # line IS the source line here (this tab shows the whole file), so no
      # mapping is needed, unlike the diff tab's synthetic document.
      for position in plan.functionFirst .. plan.functionLast:
        let stepIndex = plan.stepAtLine(position, iterations)
        if stepIndex < 0:
          continue
        for chip in reviewValueChips(plan.steps[stepIndex]):
          result.add(MonacoLineStyle(
            line: position,
            afterContent: cstring(" " & reviewValueChipName(chip)),
            afterClass: cstring(ReviewInlineValueNameClass)))
          result.add(MonacoLineStyle(
            line: position,
            afterContent: cstring(chip.text),
            afterClass: cstring(ReviewInlineValueBoxClass)))

proc lineTextAt(self: EditorViewComponent; position: int): string =
  if position < 1:
    return ""
  if not self.monacoEditor.isNil:
    try:
      let model = self.monacoEditor.getModel()
      if not model.isNil and position <= model.getLineCount():
        return $cast[cstring](model.getLineContent(position))
    except:
      discard
  if not self.tabInfo.isNil and position <= self.tabInfo.sourceLines.len:
    return $self.tabInfo.sourceLines[position - 1]
  ""

proc allSourceLines(self: EditorViewComponent): seq[string] =
  result = @[]
  if not self.monacoEditor.isNil:
    try:
      let model = self.monacoEditor.getModel()
      if not model.isNil:
        let lineCount = model.getLineCount()
        result = newSeq[string](lineCount)
        for ln in 1 .. lineCount:
          result[ln - 1] = $cast[cstring](model.getLineContent(ln))
        return
    except:
      discard
  if not self.tabInfo.isNil and self.tabInfo.sourceLines.len > 0:
    result = newSeq[string](self.tabInfo.sourceLines.len)
    for i, ln in self.tabInfo.sourceLines:
      result[i] = $ln

proc collectConditionVarValues(self: EditorViewComponent; flow: FlowComponent;
                               loopId, loopIteration, position: int): Table[string, string] =
  ## Gather recorded Flow variable values available at `position` within
  ## `(loopId, loopIteration)` so compound conditions (`a && b`, `a || b`) can
  ## highlight each evaluated sub-condition independently.
  result = initTable[string, string]()
  if flow.isNil or flow.flow.isNil:
    return
  # Pass 1: outer (non-loop) steps at or before `position`.
  for step in flow.flow.steps:
    if step.loopIndex == 0 and step.line > 0 and step.line <= position:
      for v in step.beforeValues:
        if v.expression.len > 0 and not v.value.isNil:
          result[v.expression] = textOf(v)
      for v in step.afterValues:
        if v.expression.len > 0 and not v.value.isNil:
          result[v.expression] = textOf(v)
  # Pass 2: steps inside the active `(loopId, loopIteration)` up to `position`.
  if loopId != 0:
    for step in flow.flow.steps:
      if step.loopIndex == loopId and step.iteration == loopIteration and
         step.line > 0 and step.line <= position:
        for v in step.beforeValues:
          if v.expression.len > 0 and not v.value.isNil:
            result[v.expression] = textOf(v)
        for v in step.afterValues:
          if v.expression.len > 0 and not v.value.isNil:
            result[v.expression] = textOf(v)
  # Pass 3: earlier branch outcomes in the same `(loopId, loopIteration)` whose
  # condition expression was already proven true/false and whose base variable
  # was not mutated between that branch and `position`.
  if loopId >= 0 and loopId < flow.flow.branchesTaken.len and
     loopIteration >= 0 and loopIteration < flow.flow.branchesTaken[loopId].len:
    let bt = flow.flow.branchesTaken[loopId][loopIteration].table
    for bLine, bStateOrd in bt:
      if bLine < position and
         bStateOrd >= ord(low(BranchState)) and bStateOrd <= ord(high(BranchState)):
        let bState = BranchState(bStateOrd)
        if bState in {Taken, NotTaken}:
          let bText = self.lineTextAt(bLine)
          let langPath = if self.path.isNil: "" else: $self.path
          let cr = extractConditionRange(bText, langPath)
          if cr.found:
            let condExpr = bText[cr.startIdx ..< cr.endIdx].strip()
            if condExpr.len > 0 and not result.hasKey(condExpr):
              let dotPos = condExpr.find('.')
              let baseIdent = if dotPos > 0: condExpr[0 ..< dotPos].strip() else: condExpr
              var mutated = false
              for step in flow.flow.steps:
                if step.loopIndex == loopId and
                   (loopId == 0 or step.iteration == loopIteration) and
                   step.line > bLine and step.line <= position:
                  for v in step.afterValues:
                    if v.expression == condExpr or v.expression == baseIdent:
                      mutated = true
                      break
                if mutated:
                  break
              if not mutated:
                result[condExpr] = if bState == Taken: "true" else: "false"

proc conditionToLine(self: EditorViewComponent, loopId: int, loopIteration: int): seq[MonacoLineStyle] =
  var lines: seq[MonacoLineStyle] = @[]
  var flow = self.flow

  if not flow.isNil and not flow.flow.isNil and
     loopId >= 0 and loopId < flow.flow.branchesTaken.len and
     loopIteration >= 0 and loopIteration < flow.flow.branchesTaken[loopId].len:
    # The flow model keeps a branch's state as `BranchState`'s ordinal.
    let branchTable = flow.flow.branchesTaken[loopId][loopIteration].table
    if branchTable.len > 0:
      var branchOutcomes = initTable[int, bool]()
      var varValuesByLine = initTable[int, Table[string, string]]()
      for position, state in branchTable:
        let typ =
          if state >= ord(low(BranchState)) and state <= ord(high(BranchState)):
            BranchState(state)
          else: Unknown
        if (position >= flow.flow.location.functionFirst and position <= flow.flow.location.functionLast) or
          (flow.flow.location.functionFirst == -1 and flow.flow.location.functionLast == -1):
          case typ:
          of Taken, NotTaken:
            branchOutcomes[position] = (typ == Taken)
            varValuesByLine[position] =
              self.collectConditionVarValues(flow, loopId, loopIteration, position)
            if position in flow.flow.relevantStepCount:
              lines.add(MonacoLineStyle(line: position, inlineClass: cstring"line-flow-hit"))
            else:
              lines.add(MonacoLineStyle(line: position, inlineClass: cstring"line-flow-skip"))

          of Unknown:
            # NOTHING IS PAINTED — see `Omniscience-Flow.md`.
            discard

      if branchOutcomes.len > 0:
        let langPath = if self.path.isNil: "" else: $self.path
        let sourceLines = self.allSourceLines()
        let condSpansByLine = computeFileConditionHighlights(
          sourceLines, langPath, branchOutcomes, varValuesByLine)
        for lineNo, condSpans in condSpansByLine:
          for span in condSpans:
            lines.add(MonacoLineStyle(
              line: lineNo,
              startColumn: span.startCol,
              endColumn: span.endCol,
              inlineClass: cstring(conditionHighlightClass(span.kind))))

  lines

proc conditionStyleLines(self: EditorViewComponent): seq[MonacoLineStyle] =
  let currentPosition = editorStop().highLevelLine
  let currentRRTicks = int(editorStop().rrTicks)
  let flow = self.flow
  var lines: seq[MonacoLineStyle] = @[]

  # THE GUARD BELONGS TO THE PASS IT GUARDS, and it used to be hoisted out
  # here, over both.
  #
  # `branchesTaken.len > 0 and branchesTaken[0].len > 0 and not
  # branchesTaken[0][0].table.isNil` is a bounds/nil check for the OUTER pass's
  # `[0][0]` access. Hoisted, it also suppressed the LOOP pass — so a payload
  # whose outer table is missing (one not built by `FlowViewUpdate::new`: a
  # hand-built window, a partially decoded one) drew no branch colour at all,
  # including for conditionals whose state sits in `branchesTaken[loop]
  # [iteration]` and is perfectly well-formed. `conditionToLine` performs
  # exactly these three checks for whichever cell it is asked for, so the
  # hoisted copy was redundant for the pass it was written for and wrong for
  # the other one.
  #
  # This is NOT where issue #758 lived — measured, not assumed. On the issue's
  # own program the outer table is non-empty and the gate passes
  # (`src/db-backend/tests/flow_branch_state_test.rs`). The defect was in the
  # backend, which never produced a per-iteration `NotTaken` for a lone `if`.
  # The gate is fixed here because the diagnostic had to rule it out anyway and
  # left it standing as a latent second failure.
  if not flow.isNil and not flow.flow.isNil:
    # conditions outside of loops:
    lines.add(self.conditionToLine(0, 0))
    # conditions inside of loops (for each loop's currently active iteration):
    for (loopIdx, iterIdx) in activeLoopIterations(flow):
      lines.add(self.conditionToLine(loopIdx, iterIdx))

  lines

proc diffStyleLines(self: EditorViewComponent): seq[MonacoLineStyle] =
  var lines: seq[MonacoLineStyle] = @[]
  for file in self.data.startOptions.diff.files:
    if file.currentPath == self.path:
      for chunk in file.chunks:
        for diffLine in chunk.lines:
          case diffLine.kind:
          of DiffLineKind.NonChanged:
            discard
          of DiffLineKind.Deleted:
            discard
          of DiffLineKind.Added:
            lines.add(MonacoLineStyle(line: diffLine.currentLineNumber, class: cstring"diff-added"))

  lines

proc deepReviewDiffStyleLines(self: EditorViewComponent): seq[MonacoLineStyle] =
  ## Build diff decoration lines from DeepReview data for the current file.
  ## When DeepReview mode is active, this checks the review data for diff
  ## hunks matching the editor's file path and produces line styles:
  ##   - Added lines in pure-addition hunks: green border (``line-diff-added``)
  ##   - Added lines in mixed hunks (modification): yellow border (``line-diff-modified``)
  ## Removed lines are not decorated since they have no position in the new file.
  var lines: seq[MonacoLineStyle] = @[]
  let file = self.reviewFileForTab()
  if file.isNil or file.diff.isNil:
    return lines

  for hunk in file.diff.hunks:
    # Determine if hunk has both removals and additions (= modification).
    var hasRemoved = false
    var hasAdded = false
    for line in hunk.lines:
      let lt = $line.`type`
      if lt == "removed":
        hasRemoved = true
      elif lt == "added":
        hasAdded = true

    let isModification = hasRemoved and hasAdded

    for line in hunk.lines:
      let lt = $line.`type`
      if lt != "added":
        continue
      if line.newLine < 1:
        continue
      let className = if isModification:
        cstring"line-diff-modified"
      else:
        cstring"line-diff-added"
      lines.add(MonacoLineStyle(line: line.newLine, class: className))
  lines

proc originHopStyleLines(self: EditorViewComponent): seq[MonacoLineStyle] =
  ## Value Origin Tracking (M4) — co-exist with omniscience-flow
  ## decorations via distinct CSS classes (`ct-origin-hop-gutter` /
  ## `ct-origin-hop-line`) per spec §8.1. The gutter is wide enough
  ## to render both a flow glyph and an origin glyph side-by-side, so
  ## the two layers do not overwrite each other.
  ##
  ## The chain's per-hop locations are read from the shared
  ## `OriginChainVM.activeChain` signal via the host bridge stored on
  ## the editor view component. Until the bridge is installed (e.g.
  ## in standalone unit tests of the editor view) the proc returns an
  ## empty seq so the existing flow / condition / diff layers remain
  ## untouched.
  result = @[]
  if self.activeOriginHopLines.len == 0:
    return
  # Only while the Value origin pane shows the chain: closing it (× or Esc)
  # takes the marks away (§8.1, #1030); showing it again brings them back.
  if not originHopMarksVisible():
    return
  let tabPath = self.tabInfo.location.path
  for hopLine in self.activeOriginHopLines:
    if hopLine.path == tabPath and hopLine.line > 0:
      # D-124: the hop line's number in the editor's accent, and a faint
      # tint of it across the row, gutter included.
      result.add(MonacoLineStyle(line: hopLine.line,
                                 class: cstring"ct-origin-hop-gutter",
                                 inlineClass: cstring"ct-origin-hop-line",
                                 marginClass: cstring"ct-origin-hop-margin",
                                 lineNumberClass: cstring"ct-origin-hop-number"))

proc applyEventualStylesLines*(self: EditorViewComponent) =
  ## Recompute and re-apply every Monaco line decoration this editor owns.
  ##
  ## Exported (#594) because it is the ONLY producer of the ``flow-taken`` /
  ## ``flow-not-taken`` conditional-branch styles, and the two moments at which
  ## flow data actually becomes paintable — the ``ct/updated-flow`` event and
  ## tab (re)activation — live outside this proc's original call sites.
  if self.monacoEditor.isNil:
    return

  let colorLineList = self.colorLines()
  let deepReviewDiffLines = self.deepReviewDiffStyleLines()
  let originHopLines = self.originHopStyleLines()
  if self.isEditorInEditState():
    # Authoritatively clear all flow/branch decorations (pass `flowDataAvailable
    # = true` with an empty list so `nextFlowDecorationLayer` wipes any prior
    # flow layer instead of retaining it).
    let baseLines = concat(colorLineList, deepReviewDiffLines)
    self.styleLines(self.monacoEditor, baseLines, @[], flowDataAvailable = true)
    return

  let conditionFlowLines = self.conditionStyleLines()
  # var diffLineList = self.diffStyleLines()
  let flowLineList = self.flowStyleLines(conditionFlowLines)

  # Layer split, see `styleLines` / `ui/editor_decoration_layers.nim`:
  # everything derived from `self.flow.flow` goes into the flow layer, which is
  # retained rather than wiped while a flow reload is in flight.
  # §5.3 — a review's flow comes from the dataset, so it is available whenever
  # the review is, with no `FlowComponent` and no recording behind it. It joins
  # the flow layer because it *is* flow: the layer-retention rule of #594 must
  # apply to it identically.
  let reviewFlowLines = self.reviewFlowStyleLines()
  let baseLines = concat(colorLineList, concat(deepReviewDiffLines, originHopLines))
  let flowLines = concat(concat(flowLineList, reviewFlowLines), conditionFlowLines)
  let flowDataAvailable =
    (not self.flow.isNil and not self.flow.flow.isNil) or
    reviewFlowLines.len > 0

  self.styleLines(self.monacoEditor, baseLines, flowLines, flowDataAvailable)

proc statusWidgetDom(self: FlowComponent, line: int): Node =
  var dom = cast[Node](document.createElement(cstring"div"))
  var target = cast[Node](document.createElement(cstring"div"))
  dom.appendChild(target)
  # Scoped to this component (`flow.widgetIdScope`): the component that
  # replaces it registers its own status widget before this one is removed.
  let id = cstring(&"flow-status-widget-{self.widgetIdScope}-{line}")
  target.id = id
  cast[Element](target).classList.add(cstring"flow-status-widget")
  self.statusDom = dom
  return dom

proc ensureStatusWidget(self: FlowComponent, line: int) =
  var add = false

  if self.statusWidget.isNil:
    add = true
  elif cast[int](self.statusWidget.getPosition().position.lineNumber) != line:
    self.editorUI.monacoEditor.removeContentWidget(self.statusWidget)
    self.statusWidget = nil
    add = true
  else:
    add = false

  if add:
    let dom = self.statusWidgetDom(line)
    self.statusWidget = self.addContentWidget(dom, line, self.maxFlowLineWidth, &"flow-status-widget-{self.widgetIdScope}-{line}", isStatusWidget = true)

const flowStatusTexts: array[FlowUpdateStateKind, string] = [
  "not loading",
  "waiting for start ..",
  "loading ...",
  "finished"
];

func flowStatusText(status: FlowUpdateState): string =
  result = flowStatusTexts[status.kind]
  if status.kind == FlowLoading:
    result = result & " " & $status.steps

proc redrawFlowInfo(self: FlowComponent, centerLine: int, loadingLine: int) =
  let line = if self.status.kind == FlowWaitingForStart: centerLine else: loadingLine
  self.ensureStatusWidget(line)

  let text = flowStatusText(self.status)
  self.statusWidget.domNode.childNodes[0].innerText = cstring(text)

proc redrawFlow(self: EditorViewComponent) =
  if self.isEditorInEditState():
    if not self.flow.isNil:
      self.flow.clear()
    return
  var tabInfo = self.tabInfo

  if self.flow.tab.isNil:
    self.flow.tab = tabInfo
    if self.flow.tab.isNil:
      cerror fmt"flow: tab in service is still nil {self.path}"
      return

  try:
    if self.flow.maxFlowLineWidth == 0:
      let minimapLeft = self.flow.editorUI.monacoEditor
        .getOption(LAYOUT_INFO).minimap.minimapLeft
      let editorContentLeft = self.flow.editorUI.monacoEditor
        .getOption(LAYOUT_INFO).contentLeft

      self.flow.maxFlowLineWidth = self.flow.calculateMaxFlowLineWidth()
      self.flow.flowViewWidth = minimapLeft - self.flow.maxFlowLineWidth
  except:
    cerror "flow: max flow line width " & getCurrentExceptionMsg()

  if self.flow.flow.isNil:
    return

proc applyOriginChainHopLines*(self: EditorViewComponent, chain: JsObject) =
  ## Value Origin Tracking (M4) — populate `self.activeOriginHopLines`
  ## from the decoded `ct/updated-origin-chain` event body so the
  ## existing `originHopStyleLines` proc emits Monaco decorations on
  ## the hop lines.  The wire body matches the typed
  ## `OriginChain` JSON shape (spec §4.1); we walk `hops[i].location`
  ## fields directly because the editor only needs `(path, line, stepId)`.
  ##
  ## Coexists with the omniscience-flow / condition / diff decoration
  ## layers — `applyEventualStylesLines` concatenates all four lists
  ## with distinct CSS classes per spec §8.1.
  self.activeOriginHopLines = @[]
  if chain.isNil:
    return
  let hops = chain[cstring"hops"]
  if hops.isNil or hops.isUndefined:
    return
  let length = cast[int](hops.length)
  for i in 0 ..< length:
    let hop = hops[i]
    if hop.isNil or hop.isUndefined:
      continue
    let loc = hop[cstring"location"]
    if loc.isNil or loc.isUndefined:
      continue
    let path = cast[cstring](loc[cstring"path"])
    let line = cast[int](loc[cstring"line"])
    let stepId =
      if hop[cstring"stepId"].isNil or hop[cstring"stepId"].isUndefined: 0'i64
      else: cast[int64](hop[cstring"stepId"])
    if path.isNil or path.len == 0 or line <= 0:
      continue
    self.activeOriginHopLines.add(
      OriginHopLineRef(path: path, line: line, stepId: stepId))
  # Re-apply the Monaco line styles so the new hop decorations land in
  # the editor — same trigger the flow / diff layers use after they
  # update their own state.
  if not self.monacoEditor.isNil:
    self.applyEventualStylesLines()

# The Value origin pane started or stopped showing a chain: every open editor
# redraws its line marks, so the chain's hop marks appear or go (§8.1, #1030).
setOriginHopMarksRestyle(proc() =
  if data.isNil or data.ui.isNil or data.ui.editors.isNil:
    return
  for _, editor in data.ui.editors:
    if not editor.isNil and not editor.monacoEditor.isNil:
      editor.applyEventualStylesLines())

method register*(self: EditorViewComponent, api: MediatorWithSubscribers) =
  self.api = api
  api.subscribe(CtCompleteMove, proc(kind: CtEventKind, response: MoveState, sub: Subscriber) =
    discard self.onCompleteMove(response)
  )
  # Value Origin Tracking (M4) — keep the editor's `activeOriginHopLines`
  # in sync with the active chain so `originHopStyleLines` returns
  # non-empty when a chain is live (spec §8.1 editor decorations).
  api.subscribe(CtUpdatedOriginChain, proc(kind: CtEventKind, response: JsObject, sub: Subscriber) =
    self.applyOriginChainHopLines(response)
  )
  api.emit(InternalLastCompleteMove, EmptyArg())
  self.scheduleInitialFlowLoad()


proc sourceLineJump(self: EditorViewComponent, path: cstring, line: int, behaviour: JumpBehaviour) =
  self.api.emit(
    CtSourceLineJump,
    SourceLineJumpTarget(
      path: path,
      line: line,
      behaviour: behaviour,
    )
  )
  self.api.emit(
    InternalNewOperation,
    NewOperation(
      name: fmt"Source line jump - {line}",
      stableBusy: true,
    )
  )

proc sourceCallJump(self: EditorViewComponent, path: cstring, line: int, targetToken: cstring, behaviour: JumpBehaviour) =
  self.api.emit(
    CtSourceCallJump,
    SourceCallJumpTarget(
      path: path,
      line: line,
      token: targetToken,
      behaviour: behaviour,
    )
  )
  self.api.emit(
    InternalNewOperation,
    NewOperation(
      name: fmt"Source call jump - {targetToken}",
      stableBusy: true,
    )
  )

proc editorLineJump(self: EditorViewComponent, line: int, behaviour: JumpBehaviour) =
  if self.editorView == ViewTargetSource and self.data.trace.lang == LangNim:
    # For ViewTargetSource (C code view), resolve formatted editor line -> raw C
    # line first, then use the sourcemap to find the corresponding Nim line.
    let rawCLine = targetSourceRawLine(self.name, line)
    let sm = self.data.sourcemap
    if not sm.isNil and sm.loaded and sm.cToNim.hasKey(self.name):
      let cLineMap = sm.cToNim[self.name]
      if cLineMap.hasKey(rawCLine):
        let nimMapping = cLineMap[rawCLine]
        let nimPathID = nimMapping[0]
        let nimLine = nimMapping[1]
        if sm.nimSources.hasKey(nimPathID):
          let nimPath = sm.nimSources[nimPathID]
          # Highlight the corresponding Nim line in the source view
          highlightLine(nimPath, nimLine)
          return
    # Fall through to normal line jump if no mapping found
    self.sourceLineJump(self.name, rawCLine, behaviour)
  elif self.tabInfo.lang != LangAsm:
    self.sourceLineJump(self.name, line, behaviour)
  elif 0 <= line - 1 and line - 1 <= self.tabInfo.instructions.instructions.len():
    self.sourceLineJump(self.name, self.tabInfo.instructions.instructions[line-1].highLevelLine, behaviour)

type
  AmbiguousFunctionCallException = object of ValueError

proc getTokenFromPosition(self: EditorViewComponent, position: js): cstring =
  try:
    let model = self.monacoEditor.toJs.getModel()
    let currentWord = model.getWordAtPosition(position)

    if currentWord.isNil:
      return cstring""

    result = if not currentWord.word.isNil: cast[cstring](currentWord.word) else: cstring""

    let lang = fromPath(cstring(editorStop().path))

    if lang == LangRust:
      let xidRegex = newRegExp(r"^\w$")
      let lineNumber = cast[int](position.lineNumber)
      let lineContent = $cast[cstring](model.getLineContent(lineNumber))
      var startColumn = cast[int](currentWord.startColumn) - 1
      var endColumn = cast[int](currentWord.endColumn) - 2

      while startColumn > 0 and (lineContent[startColumn - 1] == ':' or cstring($lineContent[startColumn - 1]).contains(xidRegex)):
        startColumn -= 1

      while endColumn < lineContent.len - 1 and (lineContent[endColumn + 1] == ':' or cstring($lineContent[endColumn + 1]).contains(xidRegex)):
        endColumn += 1

      result = lineContent[startColumn..endColumn]
      if lineContent.count($result) != 1:
        raise newException(AmbiguousFunctionCallException, &"Multiple calls of '{result}' on line {lineNumber}.")
  except AmbiguousFunctionCallException:
    raise
  except:
    cerror getCurrentExceptionMsg()
    result = ""


proc startEditorTestAt*(self: EditorViewComponent; line: int;
                        isPythonTest = false)
  ## The editor's Run-test for the test at `line`; defined with the widget.

proc runTest(self: EditorViewComponent, testName: cstring, path: cstring,
             line: int, column: int): string =
  ## "" when the run was sent, otherwise why it was not (`renderer.runTests`).
  let options = RunTestOptions(
    testName: testName,
    path: path,
    line: line,
    column: column,
    newWindow: false,
  )
  self.data.runTests(options)

# ---------------------------------------------------------------------------
# THE EDIT-MODE HALF OF THE EDITOR'S CONTEXT MENU
#
# Reported against `noirstudio.dev`: "the right click menu content over the
# editor area is not context dependent (Edit vs Debug). Most of the entries are
# debug operations."  Both halves of that sentence were true and they had
# different causes:
#
#   * every entry `createContextMenuItems` built was a replay operation and
#     none of them was gated on the mode, so Edit mode offered ten commands
#     with no session to act on; and
#   * there were no editing entries AT ALL.  `contextmenu: false` on the Monaco
#     options (`:1953`, `:2839`) switches off Monaco's own menu — that was the
#     fix for the earlier "I see BOTH menus" report — and nothing replaced the
#     commands it used to carry.  So the surviving menu was not the union of
#     the two.  It was one of them, and it was the debugger's.
#
# What is NOT taken from Monaco is the decision about which rows exist: that is
# `data.ui.mode`'s, the same signal a mode transition already owns its panels
# with (`ui/mode_layouts.isEditingMode`).
#
# NO KEYBOARD HINTS ON THESE ROWS, deliberately.  Their chords are Monaco's
# stock keybindings, not CodeTracer's, and `Editor-Pane.md` § Mouse Gestures
# settles that this product must not print a chord it does not bind: "the
# reader presses it, nothing happens, and there is no error to search for".
# Ctrl+V in the Paste reason below is the exception that proves the rule —
# that one is the BROWSER's own gesture, which is exactly why the row that
# cannot offer Paste has to name it.
# ---------------------------------------------------------------------------

proc monacoActionIsSupported(editor: js; id: cstring): bool {.importjs:
  "(function(e,i){ try { var a = e && e.getAction && e.getAction(i); " &
  "if (!a) return false; " &
  "return (typeof a.isSupported === 'function') ? !!a.isSupported() : true; } " &
  "catch (x) { return false; } })(#, #)".}
  ## Monaco's own verdict on whether a command can run here, and the reason
  ## this menu can offer language commands without pretending.
  ##
  ## Two distinct answers are folded into one boolean on purpose:
  ##
  ##   * `getAction` returns NULL when the action is not in this build at all.
  ##     Measured against the assembled web bundle: `editor.action.rename` and
  ##     `editor.action.formatDocument` ARE there, and
  ##     `editor.action.revealDefinition` and the clipboard trio are NOT —
  ##     monaco-editor registers goto-symbol as a separate contribution and
  ##     registers cut/copy/paste as commands rather than editor actions, so
  ##     neither is reachable through `getAction` no matter what the editor's
  ##     state is.  That is why the clipboard rows below are built by hand
  ##     instead.
  ##   * `isSupported()` evaluates the action's own precondition against the
  ##     live context keys — `editorHasRenameProvider` for Rename Symbol,
  ##     `editorHasDocumentFormattingProvider && !editorReadonly` for Format
  ##     Document.  This is what makes "a file with no language server gets no
  ##     Rename row" true by asking rather than by a table we maintain: #134
  ##     already has three registries and this must not become a fourth.

proc monacoRunAction(editor: js; id: cstring) {.importjs:
  "(function(e,i){ try { e.focus(); var a = e && e.getAction && e.getAction(i); " &
  "if (a) a.run(); } catch (x) { console.error('ct: menu action failed', i, x); } })(#, #)".}
  ## `focus()` FIRST.  Clicking a menu row moves focus out of the editor, and
  ## these actions are written against the FOCUSED editor's selection — `rename`
  ## refuses outright without `editorTextFocus`.  Without this the rows would be
  ## present, enabled, and inert, which is the defect class this change is about.

# --- The clipboard, by hand -------------------------------------------------
#
# `getAction('editor.action.clipboardCopyAction')` is null in this build (see
# above), so the three clipboard rows are implemented against the model and
# `navigator.clipboard` rather than delegated.  The empty-selection behaviour
# is Monaco's own `emptySelectionClipboard` default — copy/cut with no
# selection takes the whole line — so the menu and the keyboard agree.

proc clipboardCanWrite(): bool
  {.importjs: "(!!(navigator.clipboard && navigator.clipboard.writeText))".}
proc clipboardCanRead(): bool
  {.importjs: "(!!(navigator.clipboard && navigator.clipboard.readText))".}
  ## `readText` is the one that actually varies: Electron has it, Chromium has
  ## it behind a permission prompt, and Firefox does not expose it to a page at
  ## all.  Asked rather than inferred from a user-agent string.

proc monacoClipboardCopy(editor: js) {.importjs:
  "(function(e){ try { e.focus(); var m = e.getModel(); var s = e.getSelection(); " &
  "if (!m || !s) return; " &
  "var t = s.isEmpty() ? (m.getLineContent(s.startLineNumber) + '\\n') " &
  ": m.getValueInRange(s); " &
  "navigator.clipboard.writeText(t).catch(function(x){ " &
  "console.error('ct: copy refused by the clipboard', x); }); } " &
  "catch (x) { console.error('ct: copy failed', x); } })(#)".}

proc monacoClipboardCut(editor: js) {.importjs:
  "(function(e){ try { e.focus(); var m = e.getModel(); var s = e.getSelection(); " &
  "if (!m || !s) return; " &
  "var r = s.isEmpty() ? new monaco.Range(s.startLineNumber, 1, " &
  "s.startLineNumber + 1, 1) : s; " &
  "var t = m.getValueInRange(r); " &
  "navigator.clipboard.writeText(t).then(function(){ " &
  "e.executeEdits('ct-context-menu', [{ range: r, text: '', " &
  "forceMoveMarkers: true }]); }).catch(function(x){ " &
  "console.error('ct: cut refused by the clipboard', x); }); } " &
  "catch (x) { console.error('ct: cut failed', x); } })(#)".}
  ## THE DELETION WAITS FOR THE WRITE.  A cut that removed the text and then
  ## failed to put it on the clipboard would be a delete, and the user asked
  ## for a move.

proc monacoInsertClipboardText(editor: js; text: cstring) {.importjs:
  "(function(e, t){ try { e.focus(); var s = e.getSelection(); if (!s) return; " &
  "e.executeEdits('ct-context-menu', [{ range: s, text: t, " &
  "forceMoveMarkers: true }]); } " &
  "catch (x) { console.error('ct: paste failed', x); } })(#, #)".}

proc monacoPasteFromBrowser(editor: js) {.importjs:
  "(function(e){ try { e.focus(); navigator.clipboard.readText().then(function(t){ " &
  "var s = e.getSelection(); if (!s) return; " &
  "e.executeEdits('ct-context-menu', [{ range: s, text: t, " &
  "forceMoveMarkers: true }]); }).catch(function(x){ " &
  "console.error('ct: the clipboard refused to be read', x); }); } " &
  "catch (x) { console.error('ct: paste failed', x); } })(#)".}

proc monacoClipboardPaste(editor: js) =
  ## A browser asks its user whether the page may read the clipboard. The
  ## desktop's page may not (`index/navigation_guard`) and has the application's
  ## own access to it instead.
  if inElectron:
    readClipboard(proc(text: cstring) = editor.monacoInsertClipboardText(text))
  else:
    editor.monacoPasteFromBrowser()

type
  EditMenuEntry = object
    ## One Monaco-backed row, and the rule for what to do when Monaco says its
    ## command cannot run.
    name: cstring
    action: cstring
    reason: cstring
      ## Empty means HIDE the row when unsupported; non-empty means show it
      ## DISABLED carrying this sentence.  The split is `Edit-Mode-Toolbar.md`
      ## §8's, and it is the difference between "this verb does not apply to
      ## this file" and "this verb applies and cannot run right now".
    writableOnly: bool
      ## Whether READ-ONLYNESS ALONE can explain `isSupported()` saying no.
      ##
      ## This exists because folding two causes into one boolean produced a
      ## menu that answered the same question two ways.  With the editor made
      ## read-only inside Edit mode, Cut and Paste greyed out and said why,
      ## while Toggle Line Comment and Replace silently vanished — and all four
      ## are the same case: the verb applies in this mode and cannot run until
      ## the user clears one flag.
      ##
      ## Set only where Monaco's precondition is read-onlyness and NOTHING
      ## else.  `formatDocument` and `rename` also require a provider, so an
      ## unsupported one of those may be unsupported for a reason that has
      ## nothing to do with the flag, and a row blaming `Ctrl+E` for a missing
      ## language server would be a confident wrong answer.  Those keep hiding.

const
  EditModeActionEntries: array[5, EditMenuEntry] = [
    # ALL FIVE HIDE RATHER THAN DISABLE when unsupported, because for every one
    # of them "unsupported" means the language has no provider for it — the verb
    # has not been refused, it was never on offer.  §8's own example: "a folder
    # of notes gets no row of dead buttons".
    EditMenuEntry(name: "Toggle Line Comment",
      action: "editor.action.commentLine", reason: "", writableOnly: true),
    EditMenuEntry(name: "Format Document",
      action: "editor.action.formatDocument", reason: ""),
    EditMenuEntry(name: "Rename Symbol", action: "editor.action.rename",
      reason: ""),
    EditMenuEntry(name: "Find", action: "actions.find", reason: ""),
    EditMenuEntry(name: "Replace",
      action: "editor.action.startFindReplaceAction", reason: "",
      writableOnly: true),
  ]

  DebugModeActionEntries: array[1, EditMenuEntry] = [
    # FIND SURVIVES INTO DEBUG MODE and Replace does not, which is the whole of
    # the rule: a user reading a recorded run searches the source constantly,
    # and the editor they are reading it in is read-only.
    EditMenuEntry(name: "Find", action: "actions.find", reason: ""),
  ]

const ReadOnlyReason = cstring"the editor is read-only — Ctrl+E makes it writable"
  ## ONE SENTENCE, ONE SPELLING.  Cut, Paste, Toggle Line Comment and Replace
  ## all fail for this one reason, and four independently worded versions of it
  ## is how a user comes to think they are four different situations.

proc monacoActionItem(self: EditorViewComponent,
                      entry: EditMenuEntry;
                      writable: bool): ContextMenuItem =
  ## `nil` when the row must not exist at all, so every call site tests it.
  #
  # WRITABILITY IS ASKED FIRST, AND IT OVERRULES MONACO.  Measured on the
  # assembled bundle: with the editor read-only,
  # `startFindReplaceAction.isSupported()` still answers TRUE — Monaco is happy
  # to open its find widget and let its own replace buttons be the thing that
  # refuses.  Offering Replace there is a dead affordance one level down, and
  # deferring to `isSupported` would have shipped it. What the user needs is the
  # flag's name, on the row they clicked.
  if entry.writableOnly and not writable:
    return ContextMenuItem(
      name: entry.name,
      hint: "",
      handler: proc(e: Event) = discard,
      disabled: true,
      disabledReason: ReadOnlyReason)
  if monacoActionIsSupported(self.monacoEditor.toJs, entry.action):
    let id = entry.action
    return ContextMenuItem(
      name: entry.name,
      hint: "",
      handler: proc(e: Event) = monacoRunAction(self.monacoEditor.toJs, id))
  if entry.reason.len > 0:
    return ContextMenuItem(
      name: entry.name,
      hint: "",
      handler: proc(e: Event) = discard,
      disabled: true,
      disabledReason: entry.reason)
  return nil

proc editorIsWritable(self: EditorViewComponent; editing: bool): bool =
  ## Whether a change the user makes would be accepted.  Three facts, and all
  ## three have to hold: the mode is an editing one, the independent read-only
  ## flag is clear (`Ctrl+E`), and this is not a review dataset.
  editing and not self.data.ui.readOnly and not self.data.isReviewDatasetSession()

proc clipboardItems(self: EditorViewComponent;
                    editing: bool): seq[ContextMenuItem] =
  ## Cut / Copy / Paste, with the two axes that decide each row stated
  ## separately: whether the SURFACE can do it at all, and whether the EDITOR
  ## will accept the change.
  ##
  ## Copy is in both menus — a user reading a recording copies source out of it
  ## constantly.  Cut and Paste are absent from the Debug menu rather than
  ## disabled in it, because the Debug editor's read-onlyness is not a passing
  ## condition a user could clear; it is what the mode is.
  let writable = self.editorIsWritable(editing)

  if editing:
    if not clipboardCanWrite():
      result.add ContextMenuItem(name: "Cut", hint: "",
        handler: proc(e: Event) = discard, disabled: true,
        disabledReason: "this page cannot reach the clipboard — press Ctrl+X")
    elif not writable:
      # REACHABLE INSIDE EDIT MODE, which is why this is a disabled row and not
      # an absent one: `Ctrl+E` toggles editability independently of the mode
      # (`ui_js.toggleReadOnly`, and `Mode-Transitions.md` §9
      # `Mode.ReadOnlyDoesNotMoveMode` requires the two to be independent).  The
      # verb applies here; it cannot run until the user clears that flag, and
      # the row says which flag.
      result.add ContextMenuItem(name: "Cut", hint: "",
        handler: proc(e: Event) = discard, disabled: true,
        disabledReason: ReadOnlyReason)
    else:
      result.add ContextMenuItem(name: "Cut", hint: "",
        handler: proc(e: Event) = monacoClipboardCut(self.monacoEditor.toJs))

  if clipboardCanWrite():
    result.add ContextMenuItem(name: "Copy", hint: "",
      handler: proc(e: Event) = monacoClipboardCopy(self.monacoEditor.toJs))
  else:
    result.add ContextMenuItem(name: "Copy", hint: "",
      handler: proc(e: Event) = discard, disabled: true,
      disabledReason: "this page cannot reach the clipboard — press Ctrl+C")

  if editing:
    if not clipboardCanRead():
      result.add ContextMenuItem(name: "Paste", hint: "",
        handler: proc(e: Event) = discard, disabled: true,
        disabledReason: "your browser will not let a page read the clipboard — press Ctrl+V")
    elif not writable:
      result.add ContextMenuItem(name: "Paste", hint: "",
        handler: proc(e: Event) = discard, disabled: true,
        disabledReason: ReadOnlyReason)
    else:
      result.add ContextMenuItem(name: "Paste", hint: "",
        handler: proc(e: Event) = monacoClipboardPaste(self.monacoEditor.toJs))

proc generatedTargetHandler(path: cstring; line: int; targetId: string;
    openTarget: proc(path: cstring; line: int; targetId: string)): proc(e: Event) =
  # Factory parameters belong to this target, even after the menu loop ends.
  result = proc(e: Event) = openTarget(path, line, targetId)

proc generatedCodeMenuItems*(commands: seq[TargetCommand]; path: cstring; line: int;
    openTarget: proc(path: cstring; line: int; targetId: string)): seq[ContextMenuItem] =
  ## Build the target entries with the same cursor position used by the editor.
  for command in commands:
    if command.availability == gaDisabled:
      result.add ContextMenuItem(
        name: commandLabel(command.target),
        hint: "",
        handler: proc(e: Event) = discard,
        disabled: true,
        disabledReason: command.reason)
    elif command.availability == gaEnabled:
      result.add ContextMenuItem(
        name: commandLabel(command.target),
        hint: "shows what the line under the cursor compiled to",
        # THE CURSOR IS THE ARGUMENT. GCL-D10: the operation takes a
        # position, not a project — a listing opened over a whole project
        # has no anchor to place the reader at, and its entry names are
        # the compiler's rather than the developer's.
        handler: generatedTargetHandler(path, line, command.target.id, openTarget))


# Fill contextMenu with ContextMenuItem variables and return it to be used in the context menu
proc nimTraceLines*(self: EditorViewComponent): seq[string] =
  ## The Monaco model's lines, for the Nim trace offer.
  if self.monacoEditor.isNil:
    return @[]
  let model = self.monacoEditor.toJs.getModel()
  if model.isNil:
    return @[]
  let count = cast[int](model.getLineCount())
  for ln in 1 .. count:
    result.add $cast[cstring](model.getLineContent(ln))

proc caretLine*(self: EditorViewComponent): int =
  ## The 1-based line of the editor's caret (Monaco's position), 1 when the
  ## editor has none yet.
  if self.monacoEditor.isNil:
    return 1
  let pos = self.monacoEditor.toJs.getPosition()
  if pos.isNil: 1 else: max(1, cast[int](pos.lineNumber))

proc runNimTraceAtCaret*(self: EditorViewComponent; action: NimTraceAction) =
  ## An `editor.trace-*` operation (its chord, the palette): the caret's
  ## position, traced through the shared ViewModel.
  if self.monacoEditor.isNil:
    return
  let pos = self.monacoEditor.toJs.getPosition()
  if pos.isNil:
    return
  startNimTrace(self.data, action, self.path,
                cast[int](pos.lineNumber), cast[int](pos.column),
                self.nimTraceLines())

var editorLocalOmniscienceOpts = initTable[string, OmniscienceEditorOptions]()
var editorLocalOmniscienceJustSaved = initTable[string, bool]()
var nextEditorOmniInstanceId = 0

proc jsGetOrAssignOmniId(obj: js; nextId: int): int {.importjs: """
  (function(o, nid) {
    if (!o) return 0;
    if (!o.__ctOmniInstId) o.__ctOmniInstId = nid;
    return o.__ctOmniInstId;
  })(#, #)
""".}

proc editorInstanceOmniKey(self: EditorViewComponent): string =
  inc nextEditorOmniInstanceId
  let iid = jsGetOrAssignOmniId(self.toJs, nextEditorOmniInstanceId)
  $self.name & "#" & $iid

proc jsSetEditorOmniAttrs(ed: js; modeStr, filterStr, alignStr: cstring) {.importjs: """
  (function(ed, modeStr, filterStr, alignStr) {
    if (!ed || !ed.monacoEditor || typeof ed.monacoEditor.getDomNode !== 'function') return;
    var node = ed.monacoEditor.getDomNode();
    if (!node) return;
    node.setAttribute('data-omniscience-mode', modeStr);
    node.setAttribute('data-flow-filter', filterStr);
    node.setAttribute('data-label-alignment', alignStr);
  })(#, #, #, #)
""".}

proc applyLocalOmniscienceAttrs(self: EditorViewComponent;
                                opts: OmniscienceEditorOptions) =
  let m = case opts.displayMode
    of odmDefault: "default"
    of odmInline: "inline"
    of odmTimeline: "timeline"
  let f = case opts.valueFilter
    of fvdfBefore: "before"
    of fvdfAfter: "after"
    of fvdfBeforeAndAfter: "both"
  let a = if opts.labelAlignment == olaAlignedColumn: "aligned-column" else: "after-code"
  jsSetEditorOmniAttrs(self.toJs, cstring(m), cstring(f), cstring(a))

proc createContextMenuItems(self: EditorViewComponent, ev: js): seq[ContextMenuItem] =
  # Editor context menu items
  var callLine:                   ContextMenuItem
  var callLineForward:            ContextMenuItem
  var callLineBackward:           ContextMenuItem
  var toggleBreakpoint:           ContextMenuItem
  var toggleBreakpointState:      ContextMenuItem
  var deleteBreakpoints:          ContextMenuItem
  var deleteAllBreakpoints:       ContextMenuItem
  var addDeleteTracepoint:        ContextMenuItem
  var toggleTracepoint:           ContextMenuItem
  var targetToken:                cstring
  var contextMenu:                seq[ContextMenuItem]

  # Trace context menu items
  var addToScratchpad:     ContextMenuItem
  var expandTraceValue:    ContextMenuItem

  var tabInfo = self.tabInfo

  if ev.isNil or ev.target.isNil or ev.target.position.isNil:
    return contextMenu

  # THE MODE OWNS THE MENU, and it is read here — once, at the moment the menu
  # is built — rather than kept in a field that a mode transition would have to
  # remember to update.  `applyModeLayout` already owns the panels this way
  # ("a mode transition owns its panels"); a second mechanism for knowing the
  # mode is a second thing that can be stale, and a stale one here shows the
  # user the previous mode's commands.
  #
  # `isEditingMode` rather than `== EditMode`: `LayoutMode` has five members
  # and three of them are editing modes.  Writing the comparison inline is what
  # quietly files `QuickEditMode` under Debug, which is why that predicate
  # exists (`ui/mode_layouts.nim:161`).
  let editing = isEditingMode(self.data.ui.mode)

  var line = cast[int](ev.target.position.lineNumber)
  let path = tabInfo.name

  var isDetailNil = ev.target.detail.isNil or ev.target.detail.isUndefined
  var isAfterLineNil = true
  if not isDetailNil:
    isAfterLineNil = ev.target.detail.afterLineNumber.isNil

  if isDetailNil or isAfterLineNil:
    if editing:
      # THE EDITING COMMANDS, which is the half of the menu that has been
      # missing since Monaco's own menu was switched off.  They lead because
      # this is the mode the user is typing in.
      contextMenu &= self.clipboardItems(editing = true)
      let writable = self.editorIsWritable(editing = true)
      for entry in EditModeActionEntries:
        let item = self.monacoActionItem(entry, writable)
        if not item.isNil:
          contextMenu &= item
    else:
      # A REPLAY SESSION IS WHAT THESE ACT ON, so they are absent without one
      # rather than disabled.  `editorLineJump` asks the backend to move the
      # session's position; in Edit mode there is no position and no session,
      # and ten greyed-out rows saying so is still a menu about debugging.
      contextMenu &= self.clipboardItems(editing = false)
      for entry in DebugModeActionEntries:
        # `writable = false`: the Debug editor is read-only by definition, and
        # no entry in this list is `writableOnly`, so nothing is disabled on
        # that account here.
        let item = self.monacoActionItem(entry, writable = false)
        if not item.isNil:
          contextMenu &= item

      # Source Line Jump Menu Item
      let sourceLine = ContextMenuItem(
        name: "Jump to line",
        hint: "Ctrl+Click",
        handler: proc(e: Event) =
          self.editorLineJump(line, SmartJump)
      )
      # RUN TO CURSOR IS THIS ENTRY, and it is why it is named after the command
      # rather than after the mechanism. `codetracer-specs`
      # `GUI/Debugging-Features/Debugger-Controls.md` § "Running to a line"
      # settles that Run to Cursor is a *behaviour of the line jump*, not a
      # second command beside it — "naming the same capability twice, once per
      # surface, is how a reader ends up searching for a command that was never
      # built". `ForwardJump` is that behaviour, and until it was honoured by
      # `Handler::find_step_for_jump` this entry did exactly what "Jump to line"
      # did, which is how the capability came to look present and be absent.
      let sourceLineForward = ContextMenuItem(
        name: "Run to Cursor",
        hint: "Ctrl+F10",
        handler: proc(e: Event) =
          self.editorLineJump(line, ForwardJump)
      )
      let sourceLineBackward = ContextMenuItem(
        name: "Jump backward to line",
        hint: "",
        handler: proc(e: Event) =
          self.editorLineJump(line, BackwardJump)
      )
      contextMenu &= sourceLine
      contextMenu &= sourceLineForward
      contextMenu &= sourceLineBackward

    # SHOW GENERATED CODE. `Generated-Code-Listing.md` §10 (GCL-D19): the
    # surface is in NO mode's default layout, and "an on-demand open path must
    # exist — removing the pane from the default layout without adding the open
    # path would remove the feature". This is that path, and it is outside the
    # `editing` split above because §1 puts the operation in BOTH modes, from
    # the same gesture: what a line compiled to is a fact about the program,
    # not about whether a recording is open.
    #
    # ONE ROW PER TARGET, EACH WITH ITS OWN NAME (GCL-D11). Noir contributes
    # Show ACIR, Show Brillig and Show SSA; Nim contributes Show Generated C
    # and Show Assembly. A single "Show Assembly Code" row cannot mean all of
    # those, which is what `openAlternativeView`'s positional `id: int` has
    # been doing — "level 1" means disassembly for C and generated C for Nim,
    # and the name of the thing being opened exists nowhere.
    #
    # A LANGUAGE WITH NO TARGET CONTRIBUTES NO ROW — absent, not disabled,
    # because there is nothing to explain. A target that exists and cannot be
    # produced is the disabled case, and it carries the build proposal's own
    # sentence (GCL-D17).
    contextMenu.add generatedCodeMenuItems(generatedCodeCommandsAt(path), path, line,
      proc(targetPath: cstring; targetLine: int; targetId: string) =
        showGeneratedCode(self.data, targetPath, targetLine, targetId))

    try:
      targetToken = self.getTokenFromPosition(ev.target.position)
      # copied/adapted from getTokenFromPosition
      let model = self.monacoEditor.toJs.getModel()
      let lineContent = $cast[cstring](model.getLineContent(line))
      if lineContent.strip == "#[test]":
        # for now trying to guess where the function name for rust is
        # e.g.
        # ```
        # #[test]
        # fn test_1() {
        # ..
        # }
        # THE EDITOR'S RUN-TEST, NOT A SECOND DISPATCH (Test-Results-Pane.md
        # §9.7): it called `renderer.runTests` directly, around the host, so
        # the recording was loaded INTO the edit session, the pane began no
        # run and nothing spun. `startEditorTestAt` is the inline widget's own
        # path — through the host where one is installed.
        let runTest = ContextMenuItem(
          name: "Re-record and replay this test",
          hint: "try to rebuild/re-record and replay this test",
          handler: proc(e: Event) =
            self.startEditorTestAt(line)
        )
        contextMenu &= runTest
      # Call Line Jump Menu Item
      if targetToken != "":
        callLine = ContextMenuItem(
          name: "Jump to call",
          hint: "Ctrl+Alt+Click",
          handler: proc(e: Event) =
            self.sourceCallJump(self.name, line, targetToken, SmartJump)
        )
        callLineForward = ContextMenuItem(
          name: "Jump forward to call",
          hint: "",
          handler: proc(e: Event) =
            self.sourceCallJump(self.name, line, targetToken, ForwardJump)
        )
        callLineBackward = ContextMenuItem(
          name: "Jump backward to call",
          hint: "",
          handler: proc(e: Event) =
            self.sourceCallJump(self.name, line, targetToken, BackwardJump)
        )
      else:
        let handler = proc(e: Event) = self.api.errorMessage("No word selected.")

        callLine = ContextMenuItem(
          name: "Jump to call",
          hint: "Ctrl+Alt+Click",
          handler: handler
        )
        callLineForward = ContextMenuItem(
          name: "Jump forward to call",
          hint: "", handler: handler)
        callLineBackward = ContextMenuItem(
          name: "Jump backward to call",
          hint: "",
          handler: handler
        )
    except AmbiguousFunctionCallException:
      let msg = getCurrentExceptionMsg()
      let handler = proc(e: Event) = self.api.errorMessage msg

      callLine = ContextMenuItem(
        name: "Jump to call",
        hint: "Ctrl+Alt+Click",
        handler: handler
      )
      callLineForward = ContextMenuItem(
        name: "Jump forward to call",
        hint: "",
        handler: handler
      )
      callLineBackward = ContextMenuItem(
        name: "Jump backward to call",
        hint: "",
        handler: handler
      )

    # DEBUG-ONLY, for the same reason the line jumps are: `sourceCallJump`
    # moves the replay position.  The items above are still CONSTRUCTED in Edit
    # mode — the `try` that builds them also builds the both-mode
    # "Re-record and replay this test" row, and splitting it would give the
    # token resolution and its `AmbiguousFunctionCallException` two spellings.
    # They are simply not appended.
    if not editing:
      contextMenu &= callLine
      contextMenu &= callLineForward
      contextMenu &= callLineBackward

    # BREAKPOINTS ARE IN BOTH MENUS, and that is a decision rather than an
    # omission.  `Mode-Transitions.md` §5 lists them among the things a
    # transition preserves, with the reason: "they belong to the project, not
    # to the session".  A developer who marks a line before recording is doing
    # the ordinary thing, and the gutter already accepts that gesture in Edit
    # mode — a context menu that refused it would disagree with the gutter
    # beside it.
    #
    # Delete/Add Breakpoint Menu Item
    let held = breakpointOn($path, line)
    if held.isSome:
      toggleBreakpoint = ContextMenuItem(
        name: "Delete breakpoint",
        hint: "Click dot",
        handler: proc(e: Event) =
          discard deleteBreakpoint(editorPointStore(), $path, line)
      )
      # Enable/Disable Breakpoint
      if held.get.enabled:
        toggleBreakpointState = ContextMenuItem(
          name: "Disable breakpoint",
          hint: "",
          handler: proc(e: Event) =
            discard setBreakpointEnabled(editorPointStore(), $path, line, false)
        )
      else:
        toggleBreakpointState = ContextMenuItem(
          name: "Enable breakpoint",
          hint: "",
          handler: proc(e: Event) =
            discard setBreakpointEnabled(editorPointStore(), $path, line, true)
        )

      contextMenu &= toggleBreakpointState

    # Add/Delete Breakpoint Menu Item
    else:
      toggleBreakpoint = ContextMenuItem(
        name: "Add breakpoint",
        hint: "Click gutter",
        handler: proc(e: Event) =
          toggleBreakpoint(editorPointStore(), $path, line)
      )

    contextMenu &= toggleBreakpoint

    # Editor-Pane.md § Inline breakpoints: at the press, whose column the right
    # click resolved, and with the active base's chord as its hint.
    let inlineColumn =
      if ev.target.position.isNil: 1
      else: cast[int](ev.target.position.column)
    contextMenu &= ContextMenuItem(
      name: (if columnBreakpointAt(breakpointsInFile($path), line, inlineColumn):
               "Remove Inline Breakpoint"
             else: "Add Inline Breakpoint"),
      hint: displayedChord(aInlineBreakpoint),
      handler: proc(e: Event) =
        self.toggleInlineBreakpointAt(path, line, inlineColumn))

    # Breakpoints-And-Tracepoints.md § Conditional breakpoints: on a line
    # with a breakpoint, its condition — the column breakpoint at the press
    # when there is one, else the line's (`sdk/breakpoints.conditionTarget`).
    let conditioned = conditionTarget(breakpointsInFile($path), line, inlineColumn)
    if conditioned.isSome:
      let target = conditioned.get
      let location =
        if target.column >= 2:
          ($path).extractFilename & ":" & $line & ", column " & $target.column
        else: ($path).extractFilename & ":" & $line
      contextMenu &= ContextMenuItem(
        name: "Edit breakpoint condition",
        hint: "",
        handler: proc(e: Event) =
          showBreakpointConditionDialog(cstring(location),
            cstring(target.condition), proc(condition: cstring) =
              discard setBreakpointCondition(editorPointStore(), $path, line,
                                             target.column, $condition)))

    # Delete Breakpoints in file: offered when THIS file holds one, and it
    # deletes this file's breakpoints only.
    if breakpointsInFile($path).len > 0:
      deleteBreakpoints = ContextMenuItem(
        name: "Delete breakpoints in file",
        hint: "",
        # One `setBreakpoints` with none for this file (`clearBreakpoints`).
        handler: proc(e: Event) =
          clearBreakpoints(editorPointStore(), $path)
      )

      contextMenu &= deleteBreakpoints

    # Delete ALL Breakpoints in project
    if anyBreakpoints():
      deleteAllBreakpoints = ContextMenuItem(
        name: "Delete ALL breakpoints",
        hint: "",
        handler: proc(e: Event) =
          clearBreakpoints(editorPointStore())
      )

      contextMenu &= deleteAllBreakpoints

    # TRACEPOINTS AND THE SCRATCHPAD ARE DEBUG-ONLY, and unlike breakpoints
    # they are not project state.  A tracepoint is an expression evaluated
    # against a recorded trace (`toggleTrace` -> `updateExpansion`), and
    # "Add value to scratchpad" values the name at the stop the session is
    # in (`editor_points.valueInScope`).  Neither has any referent before a
    # recording exists, so neither is offered — a disabled "Add tracepoint"
    # would be a row about debugging in a menu that is meant to be about
    # editing.
    if not editing:
      # Delete/Add tracepoint field
      if not self.traces[line].isNil:
        addDeleteTracepoint = ContextMenuItem(
          name: "Delete tracepoint",
          hint: "",
          handler: proc (e: Event) =
            self.traces[line].closeTrace()
        )

        # Enable/Disable tracepoint
        if self.traces[line].isDisabled:
          toggleTracepoint = ContextMenuItem(
            name: "Enable tracepoint",
            hint: "",
            handler: proc(e: Event) =
              self.toggleTrace(path, line)
              self.traces[line].toggleTraceState()
          )
        else:
          toggleTracepoint = ContextMenuItem(
            name: "Disable tracepoint",
            hint: "",
            handler: proc(e: Event) =
              self.traces[line].toggleTraceState()
              self.toggleTrace(path, line)
          )

        contextMenu &= toggleTracepoint

      # Add/Delete tracepoint field
      else:
        addDeleteTracepoint = ContextMenuItem(
          name: "Add tracepoint",
          hint: "Enter",
          handler: proc(e: Event) =
            self.toggleTrace(self.name, line)
        )

      contextMenu &= addDeleteTracepoint

      # Add the clicked name's value to the Scratchpad: the name under the
      # pointer, valued at the stop by the session (`valueInScope`).
      let clickedName = self.nameAt(self.lastMouseMoveLine, self.lastMouseClickCol)
      let clickedValue = valueInScope(clickedName)
      if clickedValue.isSome:
        let name = clickedName
        let valueText = clickedValue.get
        addToScratchpad = ContextMenuItem(name: "Add value to scratchpad", hint: "", handler: proc(e: Event) =
          discard editor_points.addToScratchpad(name, valueText)
          self.data.redraw())
        contextMenu &= addToScratchpad

      # Per-editor multi-modification Omniscience options (Replay/Debug mode only):
      # every toggle modifies ONLY this editor instance and stays open (`keepOpen = true`)
      # so multiple adjustments can be made before dismissing the menu.
      let edKey = editorInstanceOmniKey(self)
      if not editorLocalOmniscienceOpts.hasKey(edKey):
        editorLocalOmniscienceOpts[edKey] = getDefaultOmniscienceOptions()
      let curOpts = editorLocalOmniscienceOpts[edKey]
      let justSaved = editorLocalOmniscienceJustSaved.getOrDefault(edKey, false)
      let menuSpecs = buildOmniscienceContextMenuSpec(
        curOpts, globalOmniscienceRegistry,
        includeModeSelector = true,
        justSavedDefault = justSaved)
      let menuX =
        if not ev.event.isNil and not ev.event.posx.isNil: cast[int](ev.event.posx)
        else: 160
      let menuY =
        if not ev.event.isNil and not ev.event.posy.isNil: cast[int](ev.event.posy)
        else: 120
      contextMenu &= ContextMenuItem(isSeparator: true)
      for sp in menuSpecs:
        case sp.kind
        of omaHeader:
          contextMenu &= ContextMenuItem(name: cstring(sp.label), isSectionHeader: true)
        of omaSeparator:
          contextMenu &= ContextMenuItem(isSeparator: true)
        of omaSetDisplayMode, omaSetValueFilter, omaToggleLabelAlignment, omaSetAsDefault:
          let specCopy = sp
          let keyCopy = edKey
          let evCopy = ev
          let selfCopy = self
          let xCopy = menuX
          let yCopy = menuY
          contextMenu &= ContextMenuItem(
            name: cstring(sp.label),
            hint: cstring(sp.hint),
            disabled: sp.disabled,
            keepOpen: true,
            checked: sp.checked,
            isRadio: sp.isRadio,
            handler: proc(e: Event) =
              var opts = editorLocalOmniscienceOpts.getOrDefault(
                keyCopy, getDefaultOmniscienceOptions())
              if specCopy.kind == omaSetAsDefault:
                saveDefaultOmniscienceOptions(opts)
                editorLocalOmniscienceJustSaved[keyCopy] = true
              else:
                editorLocalOmniscienceJustSaved[keyCopy] = false
                if applyMenuAction(opts, globalOmniscienceRegistry, specCopy):
                  editorLocalOmniscienceOpts[keyCopy] = opts
                  applyLocalOmniscienceAttrs(selfCopy, opts)
                  if not selfCopy.flow.isNil:
                    selfCopy.data.redraw()
              # Refresh menu checkmarks & hints in place without closing!
              showContextMenu(createContextMenuItems(selfCopy, evCopy), xCopy, yCopy))
  else:
    # NO MODE GATE HERE, and it is not an oversight.  This arm is reached only
    # when the right-click landed inside a tracepoint's results table
    # (`ev.target.detail.afterLineNumber` is Monaco's view-zone id), and a view
    # zone holding trace results cannot exist without a recording.  The arm is
    # unreachable in Edit mode by construction rather than by a condition, so a
    # condition here would be one nothing could ever make false.
    let className = cast[cstring](ev.target.element.className)
    if not ($className).startsWith("flow"):
      var datatable: js

      try:
        datatable = self.traces[line].dataTable.context
      except:
        line -= 1
        datatable = self.traces[line].dataTable.context

      # Check how many values the trace datatable has
      # and generate the context menu based on that information
      try:
        let target = ev.target.element.findTRNode()
        let dataTableRow = datatable.row(target)
        let traceValue = cast[Stop](datatableRow.data())
        if traceValue.locals.len > 1:
          for localValue in traceValue.locals:
            # Add values to scratchpad
            let tempValue = localValue
            capture tempValue:
              addToScratchpad = ContextMenuItem(
                name: &"Add {tempValue[0]} to scratchpad",
                hint: "",
                handler: proc(e: Event) =
                  self.api.openValueInScratchpad(
                    ValueWithExpression(
                      expression: tempValue[0],
                      value: tempValue[1]))
                  self.data.redraw()
              )

              contextMenu &= addToScratchpad

              # Expand values
              expandTraceValue = ContextMenuItem(
                name: &"Expand {tempValue[0]} value",
                hint: "",
                handler: proc(e: Event) =
                  self.traces[line].showExpandValue(tempValue, line)
                  self.data.redraw()
              )

              contextMenu &= expandTraceValue

          # Add all values to scratchpad
          contextMenu &= ContextMenuItem(
            name: "Add all values to scratchpad",
            hint: "",
            handler: proc(e: Event) =
              for localValue in traceValue.locals:
                self.api.openValueInScratchpad(
                  ValueWithExpression(
                    expression: localValue[0],
                    value: localValue[1]))
                self.data.redraw()
          )

        else:
          # Add value to scratchpad
          addToScratchpad = ContextMenuItem(
            name: "Add value to scratchpad",
            hint: "CTRL+<click on value>",
            handler: proc(e: Event) =
              self.api.openValueInScratchpad(
                ValueWithExpression(
                  expression: traceValue.locals[0][0],
                  value: traceValue.locals[0][1]))
              self.data.redraw()
          )

          contextMenu &= addToScratchpad

          # Expand value
          expandTraceValue = ContextMenuItem(
            name: "Expand value",
            hint: "",
            handler: proc(e: Event) =
              self.traces[line].showExpandValue(traceValue.locals[0], line)
              self.data.redraw()
          )

          contextMenu &= expandTraceValue

      except:
        discard

  # IN BOTH MENUS.  The two Nim entries below MAKE a recording rather than
  # navigating one — they send an LSP request and open the resulting `.ct`
  # trace in a new session tab — so they are the same class as Build and Run,
  # which `Mode-Transitions.md` §8.3 keeps working in both modes for the same
  # reason: "a developer who hits Build reflexively means it".
  #
  # Nim's compile-time tracing (M11, CTFS-M-StaticBlockTrace): which of the
  # entries the caret offers is the shared ViewModel's answer
  # (`nim_tracing_vm.availableNimTraceActions`, the terminal's and GPUI's
  # too) over the document's lines — a macro call on any line of code, a
  # static block inside a `static:` block or on a `static(expr)`, a constant
  # inside a `const` declaration, never a routine's own line.
  if tabInfo.lang == LangNim:
    let traceLine = line
    let traceCol = cast[int](ev.target.position.column)
    let tracePath = self.path
    let traceData = self.data
    let lines = self.nimTraceLines()
    let offered = availableNimTraceActions($tracePath, lines, traceLine,
                                           traceCol)
    for action in [ntaMacro, ntaStaticBlock, ntaConstant]:
      if action notin offered:
        continue
      let chosen = action
      contextMenu &= ContextMenuItem(
        name: cstring(nimTraceLabelOf(chosen)),
        hint: "",
        handler: proc(e: Event) =
          # The editor's 1-based position; the ViewModel decides the wire's.
          startNimTrace(traceData, chosen, tracePath, traceLine, traceCol,
                        lines))

  return contextMenu

proc getSourceLineDomIndex(self:EditorViewComponent, position: int): int =
  var result: int
  let editorId = self.id
  let overlayNodes = jq(&"#editorComponent-{editorId} .monaco-editor .view-overlays").children
  let marginOverlayNodes = jq(&"#editorComponent-{editorId} .monaco-editor .margin-view-overlays").children

  for index, overlayNode in marginOverlayNodes:
    let gutter = findNodeInElement(cast[Node](overlayNode),".gutter")
    let dataLine = cast[cstring](gutter.getAttribute("data-line"))

    if cast[int](dataLine) == position:
      result = index
      break

  return result

proc valueTooltipDom(name, valueText: string; column: int): Node =
  ## The value of a clicked name, as a row under its line: `name = value`,
  ## indented to the name's column. Multi-line structured previews (such as
  ## Nim AST `treeRepr`) preserve indentation with `white-space: pre`.
  let row = document.createElement(cstring"div")
  row.class = cstring"ct-editor-value-tooltip"
  row.style.paddingLeft = cstring(&"{max(0, column - 1) * 9}px")
  let nameSpan = document.createElement(cstring"span")
  nameSpan.class = cstring"value-name"
  nameSpan.textContent = cstring(name & " = ")
  let valueSpan = document.createElement(cstring"span")
  valueSpan.class = cstring"value-expanded-text"
  if '\n' in valueText:
    valueSpan.style.whiteSpace = cstring"pre"
    valueSpan.style.display = cstring"block"
  valueSpan.textContent = cstring(valueText)
  row.appendChild(nameSpan)
  row.appendChild(valueSpan)
  cast[Node](row)

proc renderValueTooltip(self: EditorViewComponent) =
  ## Editor-Pane.md gesture 5: a plain click on a name shows its value at
  ## the stop, in a row under the clicked line. The name is the word Monaco
  ## finds at the click; its value is the session's (`valueTooltipInScope`),
  ## using the `treeRepr`-style representation for Nim AST nodes and the
  ## shared inline value for everything else. A click on anything with no
  ## value in scope shows nothing.
  if self.monacoEditor.isNil:
    return
  self.currentTooltip = (0, 0, 0)
  if not self.viewZones.isNil:
    self.clearViewZones()
  let name = self.nameAt(self.lastMouseClickLine, self.lastMouseClickCol)
  let value = valueTooltipInScope(name)
  if value.isNone:
    return
  let line = self.lastMouseClickLine
  let text = value.get
  let heightLines =
    if '\n' in text:
      min(18, text.splitLines().len + 1)
    else:
      1
  self.currentTooltip = (self.lastMouseClickCol, self.lastMouseClickCol, line)
  let viewZone = js{
    afterLineNumber: line,
    heightInLines: heightLines,
    domNode: valueTooltipDom(name, text, self.lastMouseClickCol)
  }
  self.monacoEditor.changeViewZones do (view: js):
    var zoneId = cast[int](view.addZone(viewZone))
    self.viewZones[line] = zoneId

const DELAY: int64 = 400 # milliseconds

proc sourceOrCallJump(self: EditorViewComponent, position: js) =
  let currentTime: int64 = now()

  if currentTime - self.lastScrollFireTime <= DELAY:
    let targetToken = self.getTokenFromPosition(position)

    if targetToken != "":
      self.sourceCallJump(
        self.name,
        self.lastMouseMoveLine,
        targetToken,
        SmartJump
      )
    else:
      self.editorLineJump(self.lastMouseMoveLine, SmartJump)

  else:
    self.editorLineJump(self.lastMouseClickLine, SmartJump)

  self.lastScrollFireTime = currentTime

proc adoptFlowWindows*(self: EditorViewComponent,
                       windows: seq[FlowLayoutWindow])

proc loadFlow*(self: EditorViewComponent, location: types.Location) =
  ## Give this editor a fresh inline-flow component for the stop at
  ## `location`.
  # # possible to test/debug diff flow TEMP HACK:
  # if flowMode != FlowMode.Diff:
  #  return

  # Retire the component we are about to replace.
  #
  # A `FlowComponent` schedules deferred work on itself — `scheduleFlowRedraw`
  # and the five `scheduleActiveLoopIterationValueRender` timers — and those
  # closures keep the component alive long after this assignment drops the last
  # reference the editor holds. Without this flag the retired component's timer
  # fires ~100 ms into the new load, runs a full `redrawFlow()`, and re-creates
  # the Monaco view zones (and the loop-iteration control inside them) from the
  # location it was built for: the PREVIOUS debugger position.
  #
  # Two visible failures came out of that (#593, #595). The zombie zones are
  # tracked only in the retired component's `loopViewZones`, so the live
  # component's `clear()` cannot remove them and the editor ends up with two
  # loop controls; and the zombie's control shows the previous iteration, so the
  # next arrow click read that stale number, recomputed the same target it had
  # already jumped to, and the counter stopped advancing.
  #
  # It is deliberately a "stop painting" flag rather than a teardown: until the
  # replacement has rendered, the retired component's DOM is what the user sees
  # and clicks, and its `loopStates` carry the optimistic iteration
  # `selectLoopIteration` just wrote, which is exactly what a rapid second
  # click must read.
  let prevFlow = self.flow
  if not self.flow.isNil:
    self.flow.superseded = true

  self.flow = FlowComponent(
    handoffFlow: prevFlow,
    api: self.api,
    id: self.id,
    flow: nil,
    tab: self.tabInfo,
    location: location,
    multilineZones: JsAssoc[int, MultilineZone]{},
    flowDom: JsAssoc[int, Node]{},
    shouldRecalcFlow: false,
    flowLoops: JsAssoc[int, FlowLoop]{},
    flowLines: JsAssoc[int, FlowLine]{},
    activeStep: FlowLayoutStep(rrTicks: -1),
    selectedLine: -1,
    selectedLineInGroup: -1,
    selectedStepCount: -1,
    multilineValuesDoms: JsAssoc[int, JsAssoc[cstring, Node]]{},
    loopLineSteps: JsAssoc[int, int]{},
    inlineDecorations: JsAssoc[int, InlineDecorations]{},
    editorUI: self,
    editor: self.service,
    service: self.data.services.flow,
    data: self.data,
    lineGroups: JsAssoc[int, Group]{},
    status: FlowUpdateState(kind: FlowWaitingForStart),
    statusWidget: nil,
    # `sliderWidgets` used to be initialised here.  Nothing ever wrote to it
    # (the only writer was an `isSliderWidget = true` argument to
    # `addContentWidget` that had no call site), so every reader — linked-slider
    # sync, slider cleanup and the slider resize pass — was an unconditional
    # no-op, and the guard it fed made `makeSlider` destroy and recreate the
    # loop slider on every step.  Removed with the #562 fix; see the notes in
    # `ui/flow.nim` for why reviving it with `flowLines` would not be
    # behaviour-preserving.
    lineWidgets: JsAssoc[int, js]{},
    multilineWidgets: JsAssoc[int, JsAssoc[cstring, js]]{},
    stepNodes: JsAssoc[int, kdom.Node]{},
    loopStates: JsAssoc[int, LoopState]{},
    viewZones: JsAssoc[int, int]{},
    loopViewZones: JsAssoc[int, int]{},
    loopColumnMinWidth: 15,
    shrinkedLoopColumnMinWidth: 8,
    pixelsPerSymbol: 8,
    distanceBetweenValues: 10,
    distanceToSource: 50,
    inlineValueWidth: 80,
    bufferMaxOffsetInPx: 300,
    maxWidth: 0,
    modalValueComponent: JsAssoc[cstring, ValueComponent]{},
    pendingRenderTimerId: -1
  )
  self.flow.valueMode = BeforeValueMode

  # The window itself is loaded per stop by the session's stop loader
  # (`spFlow`) and reaches this component through `watchSessionFlowWindows`.
  # If the session already holds the window of this stop — the loader's
  # answer arrived before the editor built this component — it is drawn now.
  let windows = sessionFlowWindows()
  if windows.len > 0 and windows[0].rrTicks == location.rrTicks:
    self.adoptFlowWindows(windows)

var onMonacoEditorReady*: proc()
  ## Installed by `ui_js`: an editor got its Monaco instance (the BUILD
  ## panel's marks are put on it, `ui/build.refreshBuildEditorMarks`).

proc createMonacoEditor*(selector: cstring, options: MonacoEditorOptions): MonacoEditor =
  result = monaco.editor.create(jq(selector), options)
  installMonacoGutterSeparator(cast[JsObject](result))

proc createMonacoEditorIn(host: JsObject; options: MonacoEditorOptions): MonacoEditor
  {.importjs: "monaco.editor.create(#, #)".}
  ## Monaco on `host` itself: the element need not be in the document yet —
  ## with `automaticLayout` the editor sizes itself once it is laid out.

proc setPageMonacoTheme(name: cstring) {.importjs:
  "(globalThis.monaco && globalThis.monaco.editor && globalThis.monaco.editor.setTheme && globalThis.monaco.editor.setTheme(#))".}

proc createSourceEditorIn(self: EditorViewComponent; host: JsObject;
                          options: MonacoEditorOptions;
                          withLsp = true): MonacoEditor =
  ## The source editor of this pane: Monaco, or — under the developer
  ## setting `sharedEditor` (`shared_editor_flag`) — the shared editing core
  ## drawn as DOM (`shared_editor`), answering Monaco's API
  ## (`shared_editor_facade`), so every caller below works on either: the
  ## source view, a macro expansion and the low-level views alike
  ## (`editor_surface`).
  if sharedEditorEnabled(self.data.config):
    let ed = sharedSurfaceIn(host, cast[JsObject](options), $self.name,
      self.data.ui.fontSize, $codeFontFamily(self.data.ui),
      darkTheme = monacoThemeName(self.data.config.theme) != cstring"codetracerWhite")
    if withLsp and self.editorView == ViewSource and not self.isExpansion:
      # The language server's features, through the document the LSP
      # router syncs for this editor (`lsp_router.lspDocumentOf`).
      let editorId = self.id
      let data = self.data
      installSharedEditorLsp(ed,
        proc(): tuple[kind, uri: string] = lspDocumentOf(editorId),
        proc(path: string; line, column: int) =
          discard data.openLocation(cstring(path), line, column))
    result = cast[MonacoEditor](facadeOf(ed))
  else:
    result = createMonacoEditorIn(host, options)
    installMonacoGutterSeparator(cast[JsObject](result))
  if self.editorView == ViewSource and not self.isExpansion:
    # Soft wrap at the file's mode (`ui/word_wrap`: the configured default,
    # or the file's toggle).
    applyWordWrapToEditor(self.data, result.toJs, $self.path)
  applyEditorChromeToEditor(self.data, result.toJs)

proc updateMonacoGutterWidth(editor: MonacoEditor, fontSize: int) =
  let options = cast[MonacoEditorOptions](editor.getOptions())
  let lineCount = editor.getModel().getLineCount()
  options.lineNumbersMinChars = monacoLineNumbersMinChars(lineCount)
  options.lineDecorationsWidth = monacoLineDecorationsWidth(fontSize)
  editor.updateOptions(options)

proc drawDiffViewZones(self: EditorViewComponent, source: cstring, id: int, lineNumber: int): Node =
  var zoneDom = document.createElement("div")
  zoneDom.id = fmt"diff-view-zone-{self.id}-{id}"
  zoneDom.class = "diff-view-zone"
  zoneDom.style.display = "flex"
  zoneDom.style.fontSize = cstring($self.data.ui.fontSize) & cstring"px"

  var editorDom = document.createElement("div")
  var selector = fmt"diffEditorComponent-{self.id}-{id}"
  editorDom.id = selector

  let editorContentLeft = self.monacoEditor
    .getOption(LAYOUT_INFO).contentLeft + EDITOR_GUTTER_PADDING
  zoneDom.style.left = fmt"-{editorContentLeft}px"
  editorDom.style.height = "100%"

  zoneDom.appendChild(editorDom)

  var lang = fromPath(cstring(editorStop().path))
  let theme = monacoThemeName(self.data.config.theme)
  if not self.diffEditors.hasKey(lineNumber):
    discard setTimeout(proc () =
      # The read-only editor of a recording-with-diff's removed lines: Monaco,
      # or the shared editor under the setting (`editor_surface`).
      self.diffEditors[lineNumber] = self.createSourceEditorIn(
        cast[JsObject](jq("#" & editorDom.id.cstring)),
        MonacoEditorOptions(
          value: source,
          language: cstring(editorLanguageForPath(
            editorStop().path, lang.toCLang())),
          readOnly: true,
          theme: theme,
          automaticLayout: true,
          folding: true,
          fontSize: self.data.ui.fontSize,
          fontFamily: codeFontFamily(self.data.ui),
          fontLigatures: true,
          minimap: js{ enabled: false },
          renderIndentGuides: true,
          find: js{ addExtraSpaceOnTop: false },
          renderLineHighlight: if self.editorView == ViewLowLevelCode: "none".cstring else: "".cstring,
          glyphMargin: true,
          selectOnLineNumbers: false,
          lineNumbers: proc(line: int): cstring = self.editorLineNumber(self.path, line, true, lineNumber),
          lineNumbersMinChars: monacoLineNumbersMinChars(lineCountForGutter(source)),
          lineDecorationsWidth: monacoLineDecorationsWidth(self.data.ui.fontSize),
          showFoldingControls: cstring"always",
          contextmenu: false,
          mouseWheelScrollSensitivity: 0,
          fastScrollSensitivity: 0,
          scrollBeyondLastLine: false,
          smoothScrolling: false,
          scrollbar: js{
            "vertical": "hidden",
            "horizontal": "hidden",
            "useShadows": false
          }
        ),
        withLsp = false
      ),
      0
    )

  return zoneDom

proc clearDiffViewZones(self: EditorViewComponent) =
 for line, zone in self.diffViewZones:
    self.monacoEditor.changeViewZones do (view: js):
      view.removeZone(self.diffViewZones[line].zoneId)

proc addDiffView(self: EditorViewComponent, source: cstring, removedLinesNumber: int, startLineNumber: int, firstDeletedLineNumber: int) =
  var offset = 1 # Offset for proper line placement and number
  var newZoneDom = self.drawDiffViewZones(source, startLineNumber, firstDeletedLineNumber)
  let viewZone = js{
    afterLineNumber: if startLineNumber == 1: 0 else: startLineNumber,
    heightInLines: removedLinesNumber + offset,
    domNode: newZoneDom
  }
  self.monacoEditor.changeViewZones do (view: js):
    var zoneId = cast[int](view.addZone(viewZone))
    self.diffViewZones[startLineNumber] =
      MultilineZone(
        dom: newZoneDom,
        zoneId: zoneId,
        variables: JsAssoc[cstring, bool]{}
      )

proc removeLastChar(cs: cstring): cstring =
  var str = $cs
  if str.len > 0:
    str.setLen(str.len - 1)
  result = str.cstring

proc makeDiffViewZones(self: EditorViewComponent) =
  for file in self.data.startOptions.diff.files:
    if file.currentPath == self.path:
      for chunk in file.chunks:
        var isInDeleteChunk = false
        var removedLinesNumber = NO_LINE # Number for lines to be included
        var firstDeletedLineNumber = NO_LINE
        var startLineNumber = chunk.currentFrom # initial start line for the viewZones
        var source = "".cstring # Source code
        for diffLine in chunk.lines:
          case diffLine.kind:
          of DiffLineKind.Deleted:
            removedLinesNumber.inc()
            source = source & diffLine.text.toCString() & "\n".cstring
            if firstDeletedLineNumber == NO_LINE:
              firstDeletedLineNumber = diffLine.previousLineNumber
            isInDeleteChunk = true
          else:
            if diffLine.kind == DiffLineKind.Added and diffLine.currentLineNumber notin self.diffAddedLines:
              self.diffAddedLines.add(diffLine.currentLineNumber)
            if removedLinesNumber != NO_LINE:
              self.addDiffView(source.removeLastChar(), removedLinesNumber, startLineNumber, firstDeletedLineNumber)
              source = ""
              removedLinesNumber = NO_LINE
              firstDeletedLineNumber = NO_LINE
            else:
              startLineNumber = diffLine.currentLineNumber
            isInDeleteChunk = false
        if isInDeleteChunk:
          self.addDiffView(source, removedLinesNumber, startLineNumber, firstDeletedLineNumber)

proc addContentWidget*(
  self: EditorViewComponent,
  dom: Node,
  line: int,
  column: int,
  id: cstring,
  isStatusWidget: bool = false,
  isSliderWidget: bool = false
): JsObject =
  dom.class = "flow-content-widget"
  var editor = self.monacoEditor

  let widget = js{
    domNode: cast[Node](nil),
    getId: proc: cstring = id,
    getDomNode: (proc: Node =
      if cast[Node](jsthis.domNode).isNil:
        jsthis.domNode = dom
      cast[Node](jsthis.domNode)),
    getPosition: (proc: js =
      js{position: js{lineNumber: parseJSInt(line), column: column}, preference: cast[seq[MonacoContent]](@[EXACT])})
  }

  self.testLines[line].contentWidget = cast[Node](widget)

  editor.addContentWidget(widget)

  return widget

proc makeTestContainer(self: EditorViewComponent, line: int): Node =
  let textModel = self.monacoEditor.getModel()
  let lineContent = textModel.getLineContent(line)
  let editorConfiguration = self.monacoEditor.config
  let lineHeight = editorConfiguration.lineHeight

  result = document.createElement(cstring"div")
  result.setAttribute(cstring"id", cstring(&"editor-test-container-{self.id}-{line}"))
  result.setAttribute(cstring"class", cstring"flow-loop-step-container")
  result.setAttribute(cstring"style", cstring(
    fmt"left: calc({lineContent.len()}ch + 2ch); " &
      fmt"font-size: {data.ui.fontSize - 2}px; " &
      fmt"line-height: {lineHeight - 2}px; " &
      fmt"height: {lineHeight - 2}px; " &
      fmt"background-size: {data.ui.fontSize}px;"))

proc makeTestLineContainer(self: EditorViewComponent, line: int) =
  var dom = cast[Node](document.createElement(cstring"div"))
  let id = cstring(&"ct-test-{self.id}-{line}")

  self.testDom[line] = dom

  discard self.addContentWidget(dom, line, 0, id)

proc ensureTestLineContainer(self: EditorViewComponent, line: int) =
  if not self.testDom.hasKey(line) and self.testLines[line].contentWidget.isNil:
    self.makeTestLineContainer(line)

proc getLineFunctionName(self: EditorViewComponent, line: int): cstring =
  let model = self.monacoEditor.getModel()
  let lineContent = $cast[cstring](model.getLineContent(line))

  let tokens = lineContent.split("fn ")
  var name = "".cstring
  if tokens.len() > 1:
    name = tokens[^1].split("(")[0]

  return name

proc getPythonTestFunctionName(self: EditorViewComponent, line: int): cstring =
  ## Extract Python test function name from a line containing def test_* or async def test_*
  let model = self.monacoEditor.getModel()
  let lineContent = $cast[cstring](model.getLineContent(line))
  let stripped = lineContent.strip()

  # Handle both "def test_*" and "async def test_*"
  var funcPart = ""
  if stripped.startsWith("def test_"):
    funcPart = stripped[4..^1]  # Skip "def "
  elif stripped.startsWith("async def test_"):
    funcPart = stripped[10..^1]  # Skip "async def "
  else:
    return "".cstring

  # Extract function name up to the opening paren
  let parenIdx = funcPart.find('(')
  if parenIdx > 0:
    return funcPart[0..<parenIdx].cstring
  return "".cstring

proc isPythonTestLine(lineContent: string): bool =
  ## Check if a line starts a Python test function (def test_* or async def test_*)
  let stripped = lineContent.strip()
  return stripped.startsWith("def test_") or stripped.startsWith("async def test_")

# ---------------------------------------------------------------------------
# The editor's Run-test control, and the three hooks a host fills in
#
# THIS CONTROL HUNG, and the hang was worse than the missing capability behind
# it: a button that accepts a click and then does nothing teaches a user the
# product is broken, where an absent one teaches nothing. Three separate faults
# produced it and all three are closed here.
#
#   1. THE CLICK WENT NOWHERE ON THE WEB. `runTest` sends
#      `CODETRACER::run-test`, which the Electron index answers and a browser
#      tab does not — `newWebIpc.send` finds no responder, logs "no host for",
#      and drops it. `editorTestRunHook` lets a host take the run instead, and
#      `ui_js` points it at the Noir wasm runner, which is the same one the
#      Test Results pane's ▶ uses.
#   2. THE SPINNER NEVER STOPPED. `loadAnimation` re-armed a 300 ms
#      `setTimeout` unconditionally and `activeTestId` was written in one place
#      and cleared in none, so the animation outlived every outcome — including
#      outcomes that arrived. It now stops when the button is no longer the
#      active one, and `settleEditorTestRun` is what makes it no longer active.
#   3. IT COULD SPIN FOREVER EVEN IF SOMETHING SETTLED IT WRONG. A cap is here
#      as well as the settle, because a control whose only exit is a callback
#      has one way to hang and a control with a deadline has none. Reaching the
#      cap SAYS SO rather than quietly reverting: a run that was abandoned and
#      a run that finished are different facts.
#
# The hooks are `var`s rather than a compile-time branch for the reason
# `noir_build_producer.onProblem` is one: this module is the editor, the runner
# lives behind the platform facade, and `ui_js` is the one place that can see
# both.
# ---------------------------------------------------------------------------

# WHICH LINES DECLARE A TEST is `trace.gutterTestLinesProvider`, and it lives
# there rather than here because `trace.editorLineNumber` is the thing that has
# to ask on every repaint. `addTestActions` reads the same one through
# `trace.gutterTestLinesFor`, so the gutter and the fallback widget cannot
# disagree about which lines have tests.
#
# Nil falls back to the text scan in `addTestActions`, which is what the desktop
# still uses. The two are not equivalent and the catalog is the better one: the
# scan matches `lineStr.strip() == "#[test]"` exactly, so `#[test(should_fail)]`
# and `#[test(should_fail_with = "…")]` get no control at all — two of the
# bundled Noir template's five tests, and precisely the two whose behaviour is
# worth checking.

var editorTestSelectorHook*: proc(path: cstring; attrLine: int): cstring
  ## The RUNNER'S OWN NAME for the test declared at `attrLine` — the
  ## fully-qualified `tests::test_main`, which is the string `nargo test
  ## --exact` compares against. Empty when the catalog has no such test.
  ##
  ## Not the bare function name `getLineFunctionName` splits out of the source:
  ## two modules may each declare `test_main`, and a runner given the bare name
  ## would run both or neither.

var editorTestRunHook*: proc(path: cstring; selector: cstring;
                             line: int): cstring
  ## Take the run. Returns "" when it was taken, or a sentence saying why it
  ## could not be — which the caller shows instead of starting a spinner.
  ##
  ## Nil means no host installed one, and the desktop `CODETRACER::run-test`
  ## path applies unchanged.

var editorSourceChangedHook*: proc(path: cstring)
  ## A VISITOR EDITED `path`. Fired from Monaco's `onDidChangeContent`, once
  ## per change, for genuine edits only.
  ##
  ## "Genuine" is the whole reason this is a hook here rather than a poll of
  ## `tabInfo.changed` somewhere else: the firing site sits inside the existing
  ## `reloadChange` guard, so a `setValue` performed while reloading a tab —
  ## which is a content change and is not an edit — does not reach it. A
  ## consumer that watched the model directly would have to re-derive that
  ## distinction and would get it wrong.
  ##
  ## Nil means no host installed one, which is the desktop's state and the
  ## state of every build before the Constraints pane needed to know.

var editorCursorMovedHook*: proc(path: cstring; line: int)
  ## THE CURSOR MOVED IN `path`, to `line`.

var editorStatusCursorHook*: proc(path: cstring; line: int; col: int)
  ## FIRED FOR EVERY CURSOR EVENT so the status bar can display
  ## the active editor path and Ln/Col without polling.
  ##
  ## `Generated-Code-Listing.md` §6: a generated-code listing is anchored to
  ## the cursor, and the two documents move together while both are readable.
  ## This is the leader's end of that.
  ##
  ## FIRED FOR EVERY CURSOR EVENT MONACO PRODUCES, including column-only moves
  ## and — because a Monaco instance exists per tab — moves in models that are
  ## not on screen. The filtering is deliberately NOT done here: which of them
  ## matter is a property of the consumer's state (is anything open, which tab
  ## is active, has the line actually changed), and a hook that guessed would
  ## have to re-derive that state from the editor, which is the wrong end.
  ## `generated_code_vm.noteCursorMoved` refuses all three, and each refusal is
  ## asserted.
  ##
  ## Nil means no host installed one, which is every build with no
  ## generated-code listing open.

var editorActiveTabChangedHook*: proc(path: cstring; line: int)
  ## THE USER SWITCHED SOURCE TABS, and here is the new tab's own cursor line.
  ##
  ## The line travels WITH the path rather than being fetched afterwards: each
  ## tab carries its own cursor, and a consumer that switched files and then
  ## waited for a cursor event would spend the interval showing the previous
  ## tab's line under the new tab's name.

const editorTestRunFrames = 400
  ## 400 × 300 ms = two minutes. Long enough for a cold 16 MB wasm compiler to
  ## be fetched, instantiated and run over a project; short enough that a
  ## control which lost its answer stops claiming to be working before a user
  ## has decided the product is broken.

var spinningTestEditors: seq[EditorViewComponent] = @[]
  ## Every editor with a Run-test button currently animating. A list rather
  ## than one component because a session can have several editors open and a
  ## settle has to reach all of them; `activeTestId` alone could only ever
  ## describe the last one.

proc restoreTestButton(self: EditorViewComponent; note: cstring) =
  ## Take this editor out of the running state, however the run ended.
  ##
  ## TWO SURFACES, because the control moved and the old one has not been torn
  ## out from under the desktop's Python/Rust flows: the GUTTER slot, whose
  ## running state lives in `trace.gutterRunningTest` and becomes visible
  ## through a repaint, and the legacy inline widget, whose state is a class on
  ## a node. Both are cleared here so a settle cannot leave either spinning.
  if trace.gutterRunningTest.hasKey(self.name):
    trace.gutterRunningTest.del(self.name)
    # A REPAINT IS HOW IT BECOMES VISIBLE. Monaco re-renders the gutter
    # wholesale, so the running class is not a DOM edit that survives — it is
    # read out of the map above on the next render.
    self.updateLineNumbersOnly()
  if self.activeTestId.len == 0:
    return
  let el = cast[Element](jq("#" & self.activeTestId))
  self.activeTestId = cstring""
  if el.isNil:
    return
  el.classList.remove(cstring"active-test-button")
  # TEXT, NOT MARKUP. `note` is a sentence, and `makeTestAction` builds this
  # button's resting label with `createTextNode(cstring"Run test")` — so
  # `textContent` restores it to exactly the node the button was made with,
  # and does it without opening an `innerHTML` sink on a parameter whose
  # population is only literal TODAY. `settleEditorTestRun` is exported with a
  # defaulted `note`, so the next caller decides what lands here; a compiler
  # diagnostic or a recorded program's own error text is the obvious thing to
  # want to show, and through `innerHTML` that would be markup. See
  # `frontend/tests/htmlSinks.test.mjs`, which pins the whole `innerHTML`
  # population precisely so this line has to be argued for rather than added.
  el.textContent = if note.len > 0: note else: cstring"Run test"

proc settleEditorTestRun*(note: cstring = cstring"") =
  ## Stop every spinning Run-test button, however the run ended.
  ##
  ## Called on SETTLE and not on success: a refused run, a red suite and a
  ## green one all end the animation, because all three are answers. The one
  ## state this must never leave behind is "still running" over a run that is
  ## not.
  let editors = spinningTestEditors
  spinningTestEditors = @[]
  for editor in editors:
    editor.restoreTestButton(note)

proc loadAnimation(self: EditorViewComponent, el: Element, testId: cstring,
                   i: int, frame: int) =
  if self.activeTestId != testId:
    # SETTLED, or another test was started from this editor. Either way this
    # button is no longer the active one and the chain ends here — the missing
    # condition that made the original loop unbounded.
    return
  if frame >= editorTestRunFrames:
    self.restoreTestButton(cstring"Run test (timed out)")
    let index = spinningTestEditors.find(self)
    if index >= 0:
      spinningTestEditors.delete(index)
    self.api.errorMessage(
      "The test run did not answer within two minutes. Nothing about the " &
      "test has been established.")
    return
  let frames = ["Running.  ", "Running.. ", "Running..."]
  el.innerHTML = frames[i]
  let nextIndex = (i + 1) mod frames.len
  discard setTimeout(proc() = loadAnimation(self, el, testId, nextIndex,
                                            frame + 1), 300)

proc redrawActiveTestButton(self: EditorViewComponent) =
  let el = cast[Element](jq("#" & self.activeTestId))
  if el.isNil:
    return
  el.classList.add(cstring"active-test-button")
  let testId = self.activeTestId
  discard setTimeout(proc() = loadAnimation(self, el, testId, 0, 0), 0)

proc runTestFromGutter(self: EditorViewComponent; attrLine: int) =
  ## The gutter slot was clicked. One place, so the gutter and the legacy inline
  ## widget cannot start a run two different ways.
  let selector =
    if editorTestSelectorHook.isNil: cstring""
    else: editorTestSelectorHook(self.name, attrLine)
  if selector.len == 0:
    self.api.errorMessage("Could not work out which test this is.")
    return
  if editorTestRunHook.isNil:
    self.api.errorMessage("No host in this build can run the tests.")
    return

  # ARM THE SPINNER BEFORE THE DISPATCH, and the ordering is the whole of a
  # defect rather than a preference.
  #
  # It used to be the other way round, for a reason that reads well and is
  # incomplete: "refuse before showing a running state — a slot that starts
  # spinning over a request nothing took is the defect this control is being
  # repaired for." That covers a hook which REFUSES BY RETURNING A SENTENCE,
  # and it is still handled below. It does not cover a hook that accepts the
  # call and whose dispatch is refused SYNCHRONOUSLY INSIDE IT.
  #
  # That second path is real and it was measured. With the deployment's wasm
  # worker script removed, pressing this control produced
  #
  #     codetracer-noir-build: nbpTest-refused starts=0 reason=pkCancelled
  #
  # and left the slot spinning. `startNoirTestRecording` does the right thing —
  # it notices `activeInFlight` is false and calls `noirTestRunSettled`, which
  # reaches `settleEditorTestRun` — but that ran while `spinningTestEditors`
  # was still EMPTY and `gutterRunningTest` still UNSET, because both were set
  # on the line after the hook returned. The settle swept nothing, and then
  # this proc armed a spinner that no second settle would ever arrive to clear.
  # The two-minute deadline below was the only thing that ended it, which is
  # two minutes of "running" over a run that was refused before the click
  # finished — the user's report almost word for word.
  #
  # Armed first, the same settle finds this editor in the list and clears it,
  # and the refusal path below unwinds what it armed.
  #
  # WHAT WAS THERE BEFORE IS REMEMBERED, because the unwind must put back
  # exactly what this click displaced and no more. The commonest refusal the
  # host now answers is `already-running`, and in that state there IS a real
  # run — this editor's or another tab's — whose slot and whose spinner belong
  # to it. A blanket `settleEditorTestRun()` there would stop the animation on
  # a run that is still going, so a second click would visibly "finish" the
  # first. Recorded before the arm, restored after a refusal.
  let wasSpinning = spinningTestEditors.find(self) >= 0
  let hadRunningSlot = trace.gutterRunningTest.hasKey(self.name)
  let previousSlot =
    if hadRunningSlot: trace.gutterRunningTest[self.name] else: 0
  trace.gutterRunningTest[self.name] = attrLine
  if not wasSpinning:
    spinningTestEditors.add(self)
  self.updateLineNumbersOnly()

  let refusal = editorTestRunHook(self.name, selector, attrLine)
  if refusal.len > 0:
    # Unwind only this click. Another editor can still own an accepted run,
    # so a refusal must never call the global settle. Restore this editor
    # and remove only the membership this click added; preserve any earlier
    # slot and spinner instead.
    if hadRunningSlot:
      trace.gutterRunningTest[self.name] = previousSlot
      self.updateLineNumbersOnly()
    elif wasSpinning:
      trace.gutterRunningTest.del(self.name)
      self.updateLineNumbersOnly()
    else:
      self.restoreTestButton(cstring"Run test")
      rollbackRunSpinner(spinningTestEditors, self, wasSpinning)
    self.api.errorMessage($refusal)
    return

  # ALREADY SETTLED, INSIDE THE CALL. The dispatch was refused or answered
  # synchronously and the settle has already cleared this slot. There is no run
  # to put a deadline on and nothing started, so neither is claimed.
  if not trace.gutterRunningTest.hasKey(self.name):
    return

  # THE DEADLINE APPLIES HERE TOO. `loadAnimation` carries it for the inline
  # widget; this slot has no animation to hang a frame counter on, so the cap is
  # a timeout. Without it a host that never settled would leave the slot
  # spinning for the life of the tab — the exact state this control had.
  discard setTimeout(proc() =
    if trace.gutterRunningTest.hasKey(self.name) and
       trace.gutterRunningTest[self.name] == attrLine:
      self.restoreTestButton(cstring"")
      self.api.errorMessage(
        "The test run did not answer within two minutes. Nothing about the " &
        "test has been established."), editorTestRunFrames * 300)
  self.api.infoMessage(&"\"{selector}\" started")

proc startEditorTestAt*(self: EditorViewComponent; line: int;
                        isPythonTest = false) =
  ## THE EDITOR'S RUN-TEST for the test declared at `line` — the inline
  ## widget's click, and the context menu's "Re-record and replay this test"
  ## (Test-Results-Pane.md §9.7), so the two cannot start a run two different
  ## ways. With a host installed (`editorTestRunHook`) the run is the host's:
  ## the pane's run (§5), this line's widget spinning until it settles, and
  ## the recording opened where §9.1 places it — a new tab by default. Without
  ## one, the desktop's `CODETRACER::run-test` dispatch, as before.
  let scannedName = if isPythonTest:
    self.getPythonTestFunctionName(line)
  else:
    self.getLineFunctionName(line + 1)
  # THE CATALOG'S NAME WHEN THERE IS ONE. `selector` is what a runner is given;
  # `scannedName` is what the source text looks like. They differ by the module
  # path, and the difference decides whether `--exact` selects one test or none.
  let selector =
    if editorTestSelectorHook.isNil: scannedName
    else:
      let fromCatalog = editorTestSelectorHook(self.name, line)
      if fromCatalog.len > 0: fromCatalog else: scannedName
  let testId = &"ct-test-action-{self.id}-{line}"
  if selector.len == 0:
    self.api.errorMessage("Could not work out which test this is.")
    return

  if not editorTestRunHook.isNil:
    # ARM THE SPINNER BEFORE THE DISPATCH, for exactly the reason
    # `runTestFromGutter` does — see the long note there. This arm carried
    # the PRE-FIX ordering: it called the hook first and armed afterwards,
    # so a dispatch refused SYNCHRONOUSLY INSIDE the hook settled while
    # `spinningTestEditors` was still empty and `activeTestId` still unset,
    # swept nothing, and then these lines armed an animation no second
    # settle would ever arrive to clear. `loadAnimation`'s 400-frame cap was
    # the only thing that ended it: two minutes of "Running..." under a
    # `"<selector>" started` message, over a run that was declined before
    # the click finished.
    #
    # The gutter was repaired; this widget is still painted whenever an
    # editor has a `#[test]` or a Python test and no catalog entry for that
    # line, and `editorTestRunHook` is installed globally, so the defect was
    # live on the surviving arm.
    #
    # WHAT WAS THERE BEFORE IS REMEMBERED so the unwind puts back exactly
    # what this click displaced: the commonest refusal is `already-running`,
    # where a real run owns the spinner and a blanket settle would visibly
    # "finish" it.
    let wasSpinning = spinningTestEditors.find(self) >= 0
    let previousTestId = self.activeTestId
    capture testId:
      self.activeTestId = testId
      # The accepted run already owns its animation when this is the same
      # button. Re-arming it would create a second timer chain.
      if not wasSpinning or previousTestId != testId:
        self.redrawActiveTestButton()
    if not wasSpinning:
      spinningTestEditors.add(self)

    let refusal = editorTestRunHook(self.name, selector, line)
    if refusal.len > 0:
      # UNWIND WHAT THIS CLICK ARMED, and no more.
      if wasSpinning:
        if self.activeTestId != previousTestId:
          # Undo only the newly clicked node. restoreTestButton would also
          # clear the gutter owned by the accepted run in this editor.
          let declinedButton = cast[Element](jq("#" & self.activeTestId))
          if not declinedButton.isNil:
            declinedButton.classList.remove(cstring"active-test-button")
            declinedButton.textContent = cstring"Run test"
        # Its existing timer resumes once this synchronous click returns.
        self.activeTestId = previousTestId
      else:
        self.restoreTestButton(cstring"Run test")
        rollbackRunSpinner(spinningTestEditors, self, wasSpinning)
      self.api.errorMessage($refusal)
      return

    # ALREADY SETTLED, INSIDE THE CALL. The dispatch was refused or answered
    # synchronously and the settle has already emptied the list. Nothing is
    # running, so "started" is not claimed and no animation is left behind.
    if spinningTestEditors.find(self) < 0:
      return

    self.api.infoMessage(&"\"{selector}\" started")
    return

  # Refused before anything spins: nothing is sent, so nothing would settle it.
  let refusal = self.data.runTestsRefusal()
  if refusal.len > 0:
    self.api.errorMessage(refusal)
    return
  capture testId:
    self.activeTestId = testId
    self.redrawActiveTestButton()
  if spinningTestEditors.find(self) < 0:
    spinningTestEditors.add(self)
  discard self.runTest(scannedName, self.name, line, 1)
  self.api.infoMessage(&"\"{scannedName}\" started")

proc makeTestAction(self: EditorViewComponent, line: int, isPythonTest: bool = false): Node =
  # For Python tests, the function name is on the same line (line)
  # For Rust tests, the function is on the next line (line + 1, after #[test])
  let scannedName = if isPythonTest:
    self.getPythonTestFunctionName(line)
  else:
    self.getLineFunctionName(line + 1)
  # THE CATALOG'S NAME WHEN THERE IS ONE. `selector` is what a runner is given;
  # `scannedName` is what the source text looks like. They differ by the module
  # path, and the difference decides whether `--exact` selects one test or none.
  let selector =
    if editorTestSelectorHook.isNil: scannedName
    else:
      let fromCatalog = editorTestSelectorHook(self.name, line)
      if fromCatalog.len > 0: fromCatalog else: scannedName
  let testId = &"ct-test-action-{self.id}-{line}"
  if self.activeTestId == testId:
    discard setTimeout(proc() = redrawActiveTestButton(self), 0)

  result = document.createElement(cstring"div")
  result.setAttribute(cstring"id", cstring(testId))
  result.setAttribute(cstring"class", cstring"flow-parallel flow-parallel-value-single editor-test-action")
  result.setAttribute(cstring"title",
    cstring(if selector.len > 0: "Run " & $selector else: "Run this test"))
  result.appendChild(document.createTextNode(cstring"Run test"))
  result.addEventListener(cstring"click", proc(ev: Event) =
    self.startEditorTestAt(line, isPythonTest))

proc makeFlowLine(self: EditorViewComponent, position: int): FlowLine =
  cdebug fmt"makeFlowLine position {position}"
  FlowLine(
    startBuffer: FlowBuffer(
      kind: FlowLineBuffer,
      position: position,
      loopIds: @[]
    ),
    number: position,
    variablesPositions: JsAssoc[cstring, int]{},
    sortedVariables: JsAssoc[cstring, FlowValueText]{},
    decorationsIds: @[],
    decorationsDoms: JsAssoc[cstring, Node]{},
    stepLoopCells: JsAssoc[int, JsAssoc[int, Node]]{},
    loopContainers: JsAssoc[int, Node]{},
    iterationContainers: JsAssoc[int, Node]{},
    loopIds: @[],
    sliderPositions: @[],
    activeLoopIteration: (-1,-1),
    loopStepCounts: JsAssoc[int, seq[int]]{}
  )

proc addTestActions*(self: EditorViewComponent) =
  # Determine if this is a Python file
  let lang = fromPath(self.name)
  let isPythonFile = lang == LangPythonDb

  # THE CATALOG FIRST, when a host has one. See `trace.gutterTestLinesProvider`:
  # the text
  # scan below cannot see `#[test(should_fail)]`, so on the bundled Noir
  # template it puts a Run button on three of the five tests and none on the
  # two whose behaviour is the most interesting.
  let catalogLines = trace.gutterTestLinesFor(self.name)
  let haveCatalog = catalogLines.len > 0

  # THE GUTTER GETS THE LINES, and this is what moves the control off the end
  # of the source line and into the strip a reader already looks at for
  # per-line actions. `trace.editorLineNumber` reads this map; a repaint is
  # what makes the slots appear.
  if haveCatalog:
    # `gutterTestLinesFor` has already cached the answer the gutter renders
    # from; nothing to publish here.
    #
    # AND ANY INLINE WIDGET FROM AN EARLIER PASS GOES. This proc can run twice
    # for one file — once when it opened, and again when the catalog arrived
    # (`refreshEditorTestControls`) — and the first pass may well have taken
    # the fallback branch and painted inline widgets. Leaving them would put a
    # control in the gutter AND one at the end of the source line for the same
    # test, which is two affordances for one action and a reader having to
    # decide which is real.
    #
    # Not `clearTest`, which is declared below this proc; the same three lines,
    # here, rather than reordering a file this size.
    for testLine in self.testLines:
      if not testLine.contentWidget.isNil:
        self.monacoEditor.removeContentWidget(testLine.contentWidget.toJs)
        testLine.contentWidget = nil
    self.testDom = JsAssoc[int, Node]{}

    self.updateLineNumbersOnly()

  for i, line in self.tabInfo.sourceLines:
    let rLine = i + 1
    let lineStr = $line

    # Check for Rust tests (#[test] attribute)
    #
    # THE INLINE WIDGET IS THE FALLBACK NOW, not the control. When a host
    # supplied a catalog the gutter carries the run control, and painting a
    # second one at the end of the source line would be two affordances for one
    # action — the reader has to decide which is real. Without a catalog (the
    # desktop's Python and Rust flows, which have no `ct test` provider wired
    # into this renderer) the inline widget is still the only one there is.
    let isRustTest =
      if haveCatalog: false
      else: lineStr.strip() == "#[test]" and not isPythonFile
    # Check for Python tests (def test_* or async def test_*)
    let isPythonTest = isPythonFile and isPythonTestLine(lineStr)

    if (isRustTest or isPythonTest) and not self.testDom.hasKey(rLine):
      self.testLines[rLine] = self.makeFlowLine(rLine)

      self.ensureTestLineContainer(rLine)

      let widget = self.testDom[rLine]
      let testContainer = self.makeTestContainer(rLine)
      let parentContainer = self.testDom[rLine]
      let testNode = self.makeTestAction(rLine, isPythonTest)

      testContainer.appendChild(testNode)
      parentContainer.appendChild(testContainer)

proc refreshEditorTestControls*(data: Data) =
  ## Re-derive every open editor's run-test controls from the CATALOG.
  ##
  ## WHY THIS HAS TO EXIST, and it is an ordering fact rather than a nicety.
  ## `addTestActions` runs when a file is opened; the project's test catalog
  ## arrives separately, on `CODETRACER::ns9-panes-catalog`. Nothing sequences
  ## the two. An editor that opened first read an EMPTY catalog, took the
  ## fallback branch, and painted the legacy inline widget — so the gutter had
  ## no run controls at all, and nothing would ever have re-derived them
  ## because `addTestActions` is not called again for a file already open.
  ##
  ## `onNs9PanesCatalog` calls this after `setCatalog`, which is the moment the
  ## answer changes. Idempotent by construction: it rebuilds the line map from
  ## the catalog rather than adding to it.
  if data.isNil or data.ui.isNil or data.ui.editors.isNil:
    return
  for editorId, editor in data.ui.editors:
    if editor.isNil or editor.monacoEditor.isNil:
      continue
    try:
      # FORGET FIRST. The cache holds what the provider said last time, and
      # this proc is called precisely because that answer has changed.
      trace.invalidateGutterTestLines(editor.name)
      editor.addTestActions()
    except CatchableError:
      cerror "refreshEditorTestControls: " & getCurrentExceptionMsg()
    except:
      cerror "refreshEditorTestControls: a non-Nim value was raised"

proc clearTest(self: EditorViewComponent) =
  for testLine in self.testLines:
    if not testLine.contentWidget.isNil:
      self.monacoEditor.removeContentWidget(testLine.contentWidget.toJs)
      testLine.contentWidget = nil
  self.testDom = JsAssoc[int, Node]{}

proc loadPendingFlowIfReady(self: EditorViewComponent): bool =
  if self.isEditorInEditState():
    return false
  if self.api.isNil:
    return false
  if self.tabInfo.isNil or self.tabInfo.monacoEditor.isNil:
    return false
  if not self.shouldLoadFlow:
    return false

  # Prefer the cached complete-move location over tabInfo.location. The latter
  # is the open-tab request shape and can carry rrTicks=0/NO_LINE while Monaco
  # was still mounting.
  let flowLocation =
    if self.hasPendingFlowLocation:
      self.pendingFlowLocation
    else:
      self.tabInfo.location
  if flowLocation.line <= 0:
    return false
  self.loadFlow(flowLocation)
  self.shouldLoadFlow = false
  self.hasPendingFlowLocation = false
  true

proc editorLineCanHostFlow(self: EditorViewComponent, line: int): bool =
  if line <= 0:
    return false
  if self.tabInfo.isNil or self.tabInfo.sourceLines.len == 0:
    return true
  line <= self.tabInfo.sourceLines.len

proc locationPathMatchesEditor(self: EditorViewComponent, location: types.Location): bool =
  if location.path.len > 0 and sameSourceRevisionPath(location.path, self.name):
    return true
  if location.highLevelPath.len > 0 and sameSourceRevisionPath(location.highLevelPath, self.name):
    return true
  if location.lowLevelPath.len > 0 and sameSourceRevisionPath(location.lowLevelPath, self.name):
    return true
  location.path.len == 0 and location.highLevelPath.len == 0 and location.lowLevelPath.len == 0

proc usableInitialFlowLocation(
  self: EditorViewComponent,
  input: types.Location
): tuple[found: bool, location: types.Location] =
  var location = input
  if not self.locationPathMatchesEditor(location):
    return

  if not self.editorLineCanHostFlow(location.line):
    if location.highLevelPath.len > 0 and
        sameSourceRevisionPath(location.highLevelPath, self.name) and
        self.editorLineCanHostFlow(location.highLevelLine):
      location.path = location.highLevelPath
      location.line = location.highLevelLine
    elif location.lowLevelPath.len > 0 and
        sameSourceRevisionPath(location.lowLevelPath, self.name) and
        self.editorLineCanHostFlow(location.lowLevelLine):
      location.path = location.lowLevelPath
      location.line = location.lowLevelLine
    else:
      return

  if location.path.len == 0 and location.highLevelPath.len == 0:
    location.path = self.name

  (true, location)

proc eventFlowLocation(event: ProgramEvent): types.Location =
  types.Location(
    path: event.highLevelPath,
    line: event.highLevelLine,
    event: event.rrEventId,
    highLevelPath: event.highLevelPath,
    highLevelLine: event.highLevelLine,
    rrTicks: event.directLocationRRTicks,
    sourceGeneration: event.sourceGeneration,
    sourceDigest: event.sourceDigest
  )

proc firstEditorFlowLine(self: EditorViewComponent): int =
  if self.tabInfo.isNil:
    return 0
  for i, line in self.tabInfo.sourceLines:
    if ($line).strip.len > 0:
      return i + 1
  if self.tabInfo.sourceLines.len > 0:
    return 1
  0

proc eventFlowLocationForEditor(
  self: EditorViewComponent,
  event: ProgramEvent
): tuple[found: bool, location: types.Location] =
  let directLocation = self.usableInitialFlowLocation(eventFlowLocation(event))
  if directLocation.found:
    return directLocation
  if event.directLocationRRTicks <= 0:
    return
  if event.highLevelPath.len > 0 and not sameSourceRevisionPath(event.highLevelPath, self.name):
    return

  let line = self.firstEditorFlowLine()
  if not self.editorLineCanHostFlow(line):
    return

  (true, types.Location(
    path: self.name,
    line: line,
    event: event.rrEventId,
    highLevelPath: self.name,
    highLevelLine: line,
    rrTicks: event.directLocationRRTicks,
    sourceGeneration: event.sourceGeneration,
    sourceDigest: event.sourceDigest
  ))

proc initialDebuggerFlowLocation(self: EditorViewComponent): tuple[found: bool, location: types.Location] =
  ## The stop the session is at, as the flow's first location.
  let stop = editorStop()
  if stop.path.len == 0:
    return
  self.usableInitialFlowLocation(types.Location(
    path: cstring(stop.path), line: stop.line,
    highLevelPath: cstring(stop.path), highLevelLine: stop.highLevelLine,
    functionName: cstring(stop.functionName), key: cstring(stop.key),
    functionFirst: stop.functionFirst, functionLast: stop.functionLast,
    rrTicks: int(stop.rrTicks), isExpanded: stop.isExpanded,
    expansionFirstLine: stop.expansionFirstLine))

proc initialCachedMoveFlowLocation(self: EditorViewComponent): tuple[found: bool, location: types.Location] =
  if self.service.isNil:
    return

  let candidates = @[
    self.path,
    self.name,
    canonicalSourceRevisionPath(self.path),
    canonicalSourceRevisionPath(self.name)
  ]
  for key in candidates:
    if key.len == 0 or not self.service.completeMoveResponses.hasKey(key):
      continue
    let location = self.usableInitialFlowLocation(self.service.completeMoveResponses[key].location)
    if location.found:
      return location

from isonim/core/signals import val

proc initialCalltraceFlowLocation(self: EditorViewComponent): tuple[found: bool, location: types.Location] =
  ## The first call of the section the session's store holds whose location
  ## the flow can use (the call-trace pane renders the same lines).
  let session = panelSession()
  if session.isNil or session.store.isNil:
    return
  for line in session.store.calltrace.lines.val:
    let location = types.Location(
      path: cstring(line.location.file), line: line.location.line,
      highLevelPath: cstring(line.location.file),
      highLevelLine: line.location.line,
      rrTicks: int(line.rrTicks),
      sourceGeneration: line.location.sourceGeneration,
      sourceDigest: cstring(line.location.sourceDigest))
    let usableLocation = self.usableInitialFlowLocation(location)
    if usableLocation.found and usableLocation.location.rrTicks > 0:
      return usableLocation

proc initialEventLogFlowLocation(self: EditorViewComponent): tuple[found: bool, location: types.Location] =
  if self.data.isNil:
    return

  if not self.data.services.isNil and not self.data.services.eventLog.isNil:
    for event in self.data.services.eventLog.events:
      let location = self.eventFlowLocationForEditor(event)
      if location.found:
        return location

  # The rows the Event Log holds: the session's store, which its pane renders.
  let session = panelSession()
  if not session.isNil and not session.store.isNil:
    for row in session.store.eventLog.rows.val:
      let event = ProgramEvent(
        highLevelPath: cstring(row.file),
        highLevelLine: row.line,
        rrEventId: int(row.eventId),
        directLocationRRTicks: int(row.rrTicks),
        sourceGeneration: row.sourceGeneration,
        sourceDigest: cstring(row.sourceDigest))
      let location = self.eventFlowLocationForEditor(event)
      if location.found:
        return location

proc initialFlowLocation(self: EditorViewComponent): tuple[found: bool, location: types.Location] =
  let tabLocation = self.usableInitialFlowLocation(self.tabInfo.location)
  if tabLocation.found:
    return tabLocation

  let debuggerLocation = self.initialDebuggerFlowLocation()
  if debuggerLocation.found:
    return debuggerLocation

  let cachedMoveLocation = self.initialCachedMoveFlowLocation()
  if cachedMoveLocation.found:
    return cachedMoveLocation

  let eventLogLocation = self.initialEventLogFlowLocation()
  if eventLogLocation.found:
    return eventLogLocation

  let calltraceLocation = self.initialCalltraceFlowLocation()
  if calltraceLocation.found:
    return calltraceLocation

proc loadInitialFlowIfReady(self: EditorViewComponent): bool =
  if self.isEditorInEditState():
    return false
  if self.api.isNil:
    return false
  if self.tabInfo.isNil or self.tabInfo.monacoEditor.isNil:
    return false
  if not self.flow.isNil:
    return false
  if not self.data.config.flow.enabled or
     self.data.ui.mode != DebugMode:
    return false
  let initialLocation = self.initialFlowLocation()
  if not initialLocation.found:
    return false

  self.loadFlow(initialLocation.location)
  true

proc scheduleInitialFlowLoad(self: EditorViewComponent) =
  ## ONE deferred attempt, and no re-emit.
  ##
  ## This used to retry at 20Hz for up to 200 attempts, re-emitting
  ## `InternalLastCompleteMove` on every tick. That emit is not free: the
  ## `middleware.nim` subscriber replays the cached move as a full
  ## `CtCompleteMove` fan-out, and the legacy `StateComponent.onCompleteMove`
  ## -> `onMove` -> `loadLocals` chain (`ui/state.nim`) issues `CtLoadLocals`
  ## on every one of them, unconditionally and with no dedup anywhere along
  ## it. Each reply repainted the pane. On the first jumps into a freshly
  ## opened editor that produced ~145 State-pane mutations over ~4.8s from an
  ## input that never once differed — the rapid re-render the user reported,
  ## with the Calltrace pane stuck on "Loading" underneath it.
  ##
  ## The ViewModel layer was NOT the path, though the first diagnosis said it
  ## was: IsoNim's `writeSignal` compares by value, and `DebuggerState` is a
  ## plain object, so a redundant replay is absorbed before any effect sees
  ## it. `tests/state/state_render_storm_test.nim` pins that, because nothing
  ## at the store layer says it and its own comment reads the other way.
  ##
  ## The poll was standing in for events that already exist. Each of its
  ## three preconditions has one:
  ##
  ##   * `self.api` — set by `register`, which is this proc's only caller.
  ##   * `tabInfo.monacoEditor` — created by `initMonacoForEditor`, and BOTH
  ##     of its call sites (the IsoNim mount loop and
  ##     `renderExpandedEditorDirect`) call `editorAfterRedraw` immediately
  ##     afterwards, which runs `loadPendingFlowIfReady` /
  ##     `loadInitialFlowIfReady`.
  ##   * a usable location — delivered by the `CtCompleteMove` subscription
  ##     installed in `register`, plus the SINGLE `InternalLastCompleteMove`
  ##     replay `register` emits just above this call for an editor opened
  ##     after the debugger has already moved. `onCompleteMove` itself then
  ##     either loads the flow directly (monaco ready) or parks it in
  ##     `pendingFlowLocation` for `editorAfterRedraw` to drain.
  ##
  ## So the only case left for this proc is "monaco was already mounted when
  ## `register` ran" — one attempt on the next turn of the event loop covers
  ## it, and any later arrival is covered by the events above.
  discard setTimeout(
    proc() =
      if self.isNil or not self.flow.isNil:
        return
      if self.loadPendingFlowIfReady():
        return
      discard self.loadInitialFlowIfReady(),
    0)

# ---------------------------------------------------------------------------
# IsoNim primary rendering — Monaco init and after-redraw extracted procs
# ---------------------------------------------------------------------------

proc initMonacoForEditor(self: EditorViewComponent, host: JsObject) =
  ## Initialise Monaco Editor inside `host`.
  ## Shared by the top-level and expanded direct IsoNim editor mount paths.
  ## Runs only once — guarded by `tabInfo.monacoEditor.isNil`.
  var tabInfo = self.tabInfo
  if tabInfo.isNil or not tabInfo.monacoEditor.isNil:
    return

  let path = tabInfo.name
  # DeepReview-GUI.md §5.1: "Keep the review representation read-only by
  # default."  A review opened from a dataset serves every tab out of
  # `DeepReviewFileData.sourceContent` — the file as of the REVIEWED COMMIT —
  # and names the tab by the dataset's repo-relative path, because that is the
  # only name a portable dataset has.  An editable tab therefore has a save
  # target that resolves against the index process's working directory, i.e.
  # wherever `ct review` happened to be typed, and saving would overwrite an
  # unrelated file that merely sits at the same relative path.  There is also
  # nothing to save into: a review has no working tree, only a commit that has
  # already happened.
  let readOnly = self.data.ui.readOnly or self.data.isReviewDatasetSession()

  # The theme definitions used to be emitted here, which made every other
  # Monaco surface depend on a source editor having been created first — see
  # `renderer.ensureMonacoThemesDefined`, which now owns them and which
  # `monacoThemeName` calls for every caller.
  let theme = monacoThemeName(self.data.config.theme)

  var editorReady = false
  try:
    let documentTmp = domWindow.document
    let overflowHost = documentTmp.createElement(cstring("div"))
    overflowHost.className = cstring("monaco-editor")
    documentTmp.body.appendChild(overflowHost)

    cdebug "editor: creating monaco editor " & $self.name
    var lang = fromPath(path)
    if lang == LangNoir:
      lang = LangRust

    cdebug lang

    tabInfo.monacoEditor = self.createSourceEditorIn(
      host,
      MonacoEditorOptions(
        value: tabInfo.source,
        language: cstring(editorLanguageForPath($path, lang.toCLang())),
        readOnly: readOnly,
        theme: theme,
        automaticLayout: true,
        folding: true,
        fontSize: self.data.ui.fontSize,
        fontFamily: codeFontFamily(self.data.ui),
        fontLigatures: true,
        minimap: js{ enabled: false },
        renderIndentGuides: true,
        find: js{ addExtraSpaceOnTop: false },
        renderLineHighlight: if self.editorView == ViewLowLevelCode: "none".cstring else: "".cstring,
        glyphMargin: true,
        selectOnLineNumbers: true,
        wordSeparators: cstring(desktopEditorSettings(self.data).wordSeparators),
        lineNumbers: proc(line: int): cstring = self.editorLineNumber(path, line),
        lineNumbersMinChars: monacoLineNumbersMinChars(lineCountForGutter(tabInfo.source)),
        lineDecorationsWidth: monacoLineDecorationsWidth(self.data.ui.fontSize),
        showFoldingControls: cstring($chromeSettingsOfConfig(self.data.config).settings.gutter.showFoldControls),
        scrollBeyondLastColumn: 0,
        contextmenu: false,
        overflowWidgetsDomNode: overflowHost,
        fixedOverflowWidgets: true
      )
    )

    tabInfo.monacoEditor.config = getConfiguration(tabInfo.monacoEditor)
    tabInfo.monacoEditor.onDidChangeModelContent(proc(event: JsObject) =
      updateMonacoGutterWidth(tabInfo.monacoEditor, self.data.ui.fontSize)
    )
    editorReady = true
  except:
    cerror "editor: " & getCurrentExceptionMsg()
    if tabInfo.monacoEditor.isNil:
      return
  finally:
    if not tabInfo.monacoEditor.isNil:
      self.monacoEditor = tabInfo.monacoEditor
      if self.monacoEditor notin self.data.ui.monacoEditors:
        self.data.ui.monacoEditors.add(self.monacoEditor)
      registerLspEditor(self)
      self.markEditorScope(self.monacoEditor)
      # Build-Output-Pane.md §3.9: the last build's diagnostics in it.
      if not onMonacoEditorReady.isNil:
        onMonacoEditorReady()
    if not editorReady:
      return

  self.monacoEditor = tabInfo.monacoEditor
  if self.monacoEditor notin self.data.ui.monacoEditors:
    self.data.ui.monacoEditors.add(self.monacoEditor)

  tabInfo.monacoEditor.onMouseWheel(proc(e: js) =
    if not self.flow.isNil and self.flow.shouldRecalcFlow:
      self.flow.resizeFlowSlider()
  )

  # Keep every line's value chips inside the editor, so the origin button at
  # each chip's end is never drawn past the edge (flow_chip_fit.nim).
  installChipFit(cast[JsObject](tabInfo.monacoEditor))

  tabInfo.monacoEditor.onDidScrollChange(proc(e: js) =
    let leftPos = fmt"{e.scrollLeft}px".cstring
    for trace in self.traces:
      # A tracepoint's zone is created after the reveal that brings its line
      # on screen (`trace.nim`), and the shared editor reports that reveal's
      # scroll synchronously, before the zone exists: reading its node then
      # threw and the tracepoint never opened.
      if not trace.viewZone.isNil and not trace.viewZone.isUndefined and
         not trace.viewZone.domNode.isNil:
        trace.viewZone.domNode.style.toJs.left = leftPos
    if not self.flow.isNil and not self.flow.flowLoops.isNil:
      for flowLoop in self.flow.flowLoops:
        if not flowLoop.flowZones.isNil:
          self.flow.leftPos = leftPos
          flowLoop.flowZones.dom.style.toJs.left = leftPos
  )

  tabInfo.monacoEditor.onMouseDown(proc(e: js) =
    cdebug "M6 onMouseDown fired ctrl=" & $cast[bool](e.event.ctrlKey) &
      " alt=" & $cast[bool](e.event.altKey) &
      " shift=" & $cast[bool](e.event.shiftKey)
    let targetType = cast[int](e.target.toJs["type"])
    # Input-Routing §5.1: WHAT A PRESS MEANS is the editor's pointer table
    # (`input/editor_pointer.EditorPointerRows`, Editor-Pane.md § Mouse
    # Gestures), the one every front-end reads; this handler hit-tests the
    # element Monaco reports and performs the debugger's half of the answer.
    # Selections (the caret, words, lines, cursors) are Monaco's own on its
    # text surface and need nothing here.
    let element =
      if targetType == MouseTargetGutterGlyphMargin: peGutterGlyph
      elif targetType in [MouseTargetGutterLineNumbers,
                          MouseTargetGutterLineDecorations]: peGutterLineNumber
      else: peText
    let pressButton =
      if cast[bool](e.event.middleButton): pbMiddle
      elif cast[bool](e.event.rightButton): pbRight
      else: pbLeft
    let pressCount = max(1, cast[int](e.event.browserEvent.detail))
    let pressed = pointerOperation(element,
      pointerModsOf(cast[bool](e.event.ctrlKey), cast[bool](e.event.altKey),
                    cast[bool](e.event.shiftKey)),
      pressButton, pressCount)
    if element == peGutterGlyph:
      # Gestures 7 and 8, on the press and by this event's own line. The right
      # button's row is the menu's (`onContextMenu`).
      if pressButton == pbLeft and not e.target.position.isNil:
        let line = cast[int](e.target.position.lineNumber)
        case pressed
        of poToggleBreakpoint:
          toggleBreakpoint(editorPointStore(), $self.name, line)
        of poSetEnabled:
          self.toggleGlyphEnabled(self.name, line)
        else: discard
    elif element == peGutterLineNumber:
      # Monaco's own: every row there is a selection (gestures 9 - 12).
      discard
    elif pressed in {poLineJump, poCallJump} and not e.target.position.isNil:
      self.lastMouseClickLine = self.lastMouseMoveLine
      self.lastMouseClickCol = cast[int](e.target.toJs.position.column)
      var token = ""
      if pressed == poCallJump:
        try:
          token = $self.getTokenFromPosition(e.target.position)
        except AmbiguousFunctionCallException:
          self.api.errorMessage getCurrentExceptionMsg()
          token = "\0"
      if token == "\0":
        discard
      elif token.len > 0:
        try:
          self.sourceCallJump(self.name, self.lastMouseMoveLine, cstring(token),
                              SmartJump)
        except AmbiguousFunctionCallException:
          self.api.errorMessage getCurrentExceptionMsg()
      elif pressed == poLineJump or pressButton == pbMiddle:
        # A middle press with no call under it goes to the line, as the first
        # one did.
        self.editorLineJump(self.lastMouseMoveLine, SmartJump)
    elif e.target.position.isNil or e.target.element.isNil:
      # A press Monaco resolves to no text position (the margin's padding, an
      # overlay widget, a press while the editor is still laying out — the
      # right-click that opens the menu reaches here too): no caret to move.
      # Reading `lineNumber` off the null position threw, and the exception
      # kept the context menu that same press opens from appearing.
      discard
    else:
      let position = e.target.position
      let target = cast[cstring](e.target.element.classList.value).split(" ")[0]
      let line = cast[int](position.lineNumber)
      if target != "fa" and not ui_imports.jslib.startsWith(target, "value"):
        self.lastMouseClickLine = line
        self.lastMouseClickCol = cast[int](e.target.toJs.position.column)
        self.data.redraw()
    self.data.ui.activeFocus = self)

  tabInfo.monacoEditor.onContextMenu(proc(ev: js) =
    console.log(cstring"editor: onContextMenu fired")
    # TWO MENUS, and this is where the second one came from.  Reported
    # 2026-09-02 against ide.codetracer.com: "when I right click in the editor
    # area in the IDE, I see both the browser menu and the CodeTracer menu".
    #
    # `contextmenu: false` in the editor options (`:2508`, and `:1943` for the
    # expansion editor) only stops MONACO's own menu — and it is also what stops
    # Monaco's `ContextMenuController` from ever calling `preventDefault`, so the
    # native `contextmenu` event ran to completion and the browser drew its menu
    # over ours.
    #
    # AND THE GUTTER WAS NOT THE EXCEPTION IT LOOKED LIKE.  The listener below
    # does call `preventDefault`, but only for a breakpoint marker
    # (`isGutterToggleTarget`; it then took `gutter-line` too) — so on the rest of the
    # margin (Monaco's own `.line-numbers`, `.margin`) nothing suppressed
    # anything and the gutter showed two menus as well.  Measured against an
    # assembled bundle before this change: right-clicking `div.gutter` gave
    # `defaultPrevented == false`, exactly like the text surface.  This handler
    # fires for the margin too, so one `preventDefault` here covers both, and
    # `ci/test/menu-and-context-menu-in-browser.sh` asserts each separately.
    #
    # SHIFT IS THE ESCAPE HATCH AND IT IS DELIBERATELY NOT SUPPRESSED.  A page
    # can suppress the native menu but has no API to summon it, so "show the
    # browser menu" cannot be a command in ours.
    #
    # STANDING DOWN, rather than suppressing and trusting the browser to
    # override us, is what makes the gesture work on every engine instead of
    # two.  Measured (see `viewmodel/views/context_menu_hint.nim`): Firefox does
    # not deliver the event at all when Shift is held, but Chromium AND WebKit
    # both do — so on those two what happens next is the PAGE's decision, and a
    # `preventDefault` here would have swallowed the modifier in exactly the
    # browsers where the user would notice.  Returning early means we show
    # nothing and prevent nothing, and the browser's default action for an
    # unprevented `contextmenu` is its own menu.
    if cast[bool](ev.event.toJs.shiftKey):
      return
    # THE GUTTER'S TOGGLE OPENS NO MENU (`Editor-Pane.md`, "On the gutter",
    # gesture 8: a right click in the glyph column toggles the breakpoint's
    # enabled state, and "No menu appears").
    #
    # This listener sits on Monaco's own DOM node, a descendant of the editor
    # container, so for one press it runs BEFORE the container's `contextmenu`
    # listener below — the one that does the toggle. Building a menu here
    # therefore read the breakpoint's state from before the toggle: a right
    # click on an enabled marker showed "Disable breakpoint" for the
    # breakpoint the same press then disabled, and that stale menu stayed
    # open, so the next right click on the text read it instead of a fresh
    # one (codetracer-pm issue 2026-10-04-desktop-editor-menu-offers-disable-
    # for-a-just-disabled-breakpoint). On those targets this handler builds
    # nothing, shows nothing and prevents nothing; the container listener
    # calls `preventDefault` itself, so no browser menu appears either.
    #
    # Placed after the Shift test, which this change leaves as it was. On these
    # targets Shift never reached the browser's menu: the container listener
    # prevents the default whatever the modifiers, before and after this test.
    #
    # `ev.event` is Monaco's `StandardMouseEvent`, whose `target` is the DOM
    # element under the press — the same element the container listener's
    # `ev.target` names.
    if cast[int](ev.target.toJs["type"]) == MouseTargetGutterGlyphMargin:
      # Gesture 8: the glyph column's right click is the toggle alone, and its
      # empty slot does nothing.
      ev.event.preventDefault()
      if not ev.target.position.isNil:
        self.toggleGlyphEnabled(self.name, cast[int](ev.target.position.lineNumber))
      return
    ev.event.preventDefault()
    let contextMenu = createContextMenuItems(self, ev)
    console.log(cstring"editor: context menu items count = " & $contextMenu.len)
    if contextMenu.len > 0:
      showContextMenu(contextMenu, cast[int](ev.event.posx), cast[int](ev.event.posy)))

  tabInfo.monacoEditor.onMouseMove(proc(event: js) =
    let position = event.target.position
    let line = if not position.isNil:
        cast[int](position.lineNumber)
      else:
        (cast[int](event.target.element.parentElement.offsetTop) div 20) + tabInfo.location.expansionFirstLine
    self.lastMouseMoveLine = line
    pointerEditor = self
    # Gesture 7a: the faint dot on the hovered line of the glyph column.
    let hint = if cast[int](event.target.toJs["type"]) == MouseTargetGutterGlyphMargin and
                  not position.isNil: line
               else: 0
    if hint != self.glyphHintLine:
      self.glyphHintLine = hint
      self.updateGlyphMarks())

  tabInfo.monacoEditor.toJs.onMouseLeave(proc(event: js) =
    if self.glyphHintLine != 0:
      self.glyphHintLine = 0
      self.updateGlyphMarks())

  tabInfo.monacoEditor.toJs.getModel().onDidChangeContent(proc =
    # First real edit after a save: `utils.noteEditorContentChange` consumes
    # the reload guard, or marks the tab dirty and answers true; a tab that was
    # clean also gets a `*` in its title so the user can see the file has
    # unsaved changes. Subsequent keystrokes skip the title update.
    let wasClean = not tabInfo.changed
    if noteEditorContentChange(tabInfo):
      if wasClean:
        # self.contentItem (GoldenTab) is never assigned; the real tab lives at
        # self.layoutItem.tab (GoldenContentItem → GoldenTab).  Write the title
        # as text, in the two-component path format used by layout.nim: a path
        # is not markup.
        if not self.layoutItem.isNil and not self.layoutItem.tab.isNil:
          let parts = ($self.name).split('/')
          let displayLabel = if parts.len >= 2: parts[^2] & "/" & parts[^1] else: $self.name
          self.layoutItem.tab.titleElement.textContent = cstring(displayLabel & " *")
      # THE SOURCES MOVED ON, and this is the event that says so. It is placed
      # beside `changed = true` because it is the same fact: everything that
      # makes this tab dirty makes a constraint count taken before it obsolete,
      # and everything the `reloadChange` guard excludes from one must be
      # excluded from the other. Two separate subscriptions could drift; this
      # cannot.
      if not editorSourceChangedHook.isNil:
        editorSourceChangedHook(self.name))

  # THE CURSOR IS THE SUBJECT OF THE GENERATED-CODE OPERATION, and this is
  # where it is read. `Generated-Code-Listing.md` §2 (GCL-D10): the operation
  # takes a POSITION, not a project, because the map the artefact carries runs
  # from generated position back to source position and inverting it is what
  # answers "what did this function of mine become".
  #
  # Subscribed unconditionally rather than only while a listing is open. The
  # alternative — attach on open, detach on close — needs a disposable per tab
  # and a teardown that survives a tab being closed while the listing is not,
  # and the thing it would save is a nil check. `editorCursorMovedHook` is nil
  # for every build with nothing open, so the cost when nothing is listening
  # is one comparison per cursor event.
  tabInfo.monacoEditor.toJs.onDidChangeCursorPosition(proc(ev: js) =
    if ev.isNil or ev.position.isNil:
      return
    let line = cast[int](ev.position.lineNumber)
    let col  = cast[int](ev.position.column)
    if not editorCursorMovedHook.isNil:
      editorCursorMovedHook(self.name, line)
    if not editorStatusCursorHook.isNil:
      editorStatusCursorHook(self.name, line, col))

  # PLAT-68: the instance is a scope element of the one router's path.
  self.markEditorScope(self.monacoEditor)

  cast[Element](host).addEventListener(cstring"click", proc(ev: Event) =
    ev.stopPropagation()
    # The run-test control (K16): the line is in its attribute. The glyph column
    # and the numbers are read from Monaco's mouse events, above.
    let runAttr =
      cast[Element](ev.target).getAttribute(cstring"data-runtest-line")
    if not runAttr.isNil and runAttr.len > 0:
      try:
        self.runTestFromGutter(parseInt($runAttr))
      except CatchableError:
        self.api.errorMessage("This line's run control names no line.")
      return
  )

  self.updateGlyphMarks()

  discard self.loadInitialFlowIfReady()

  if not self.api.isNil:
    self.api.emit(InternalLastCompleteMove, EmptyArg())

# WRITE `importjs` BODIES AS CONCATENATED SINGLE-LINE STRINGS, the
# `"..." & "..."` form every proc below uses. NOT as a multi-line triple-quoted
# `{.importjs: """ ... """.}`, however much more readable that is.
#
# Measured, chasing the resize defect this cluster is about: the SAME
# JavaScript, in the multi-line form, did not run — while the emitted `ui.js`
# visibly contained it, at module-init scope, with no page error and the
# renderer otherwise initialising normally. Rewritten as concatenated
# single-line strings it ran immediately, confirmed by markers at every guard.
#
# This has the same shape as the char-code-array trap: the source looks right,
# the emitted output looks present, and a text search over the bundle proves
# nothing about whether it executes. Verify JS-side behaviour by observing an
# effect in the page, never by grepping the bundle. It cost an earlier attempt
# at the fix below three cycles, and it is why that attempt was recorded as
# "measured not to work" when it had in fact never executed.

proc monacoEditorIsAttached(editor: MonacoEditor): bool {.importjs:
  "(function(e){ var n = e && e.getDomNode && e.getDomNode(); " &
  "return !!(n && n.isConnected); })(#)".}
  ## Whether this Monaco instance's DOM node is still in the document.
  ##
  ## The VIEW node is the right subject, and since `monacoEditorAdoptInto`
  ## carries the container and the view together it is also a faithful one:
  ## the two can no longer be in different documents, so "the view is
  ## detached" and "this instance needs re-hosting" mean the same thing.

proc monacoEditorAdoptInto(editor: MonacoEditor; host: js) {.importjs:
  "(function(e,h){ if (!e || !h) return; " &
  "var c = e.getContainerDomNode ? e.getContainerDomNode() : null; " &
  "var n = e.getDomNode ? e.getDomNode() : null; " &
  "var moved = (c && n && c.contains(n)) ? c : n; " &
  "if (!moved || moved === h || moved.contains(h)) return; " &
  "if (moved === c && moved.parentNode !== h) { " &
  "c.removeAttribute('id'); c.removeAttribute('data-isonim-editor-host'); " &
  "c.className = 'ct-monaco-container'; " &
  "c.style.width = '100%'; c.style.height = '100%'; } " &
  "if (moved.parentNode !== h) h.appendChild(moved); " &
  "var relayout = function(){ try { e.layout({ width: h.clientWidth, " &
  "height: h.clientHeight }); } catch (x) {} }; relayout(); " &
  "if (typeof requestAnimationFrame === 'function') " &
  "requestAnimationFrame(relayout); })(#, #)".}
  ## Move an existing Monaco instance into `host` and re-measure it.
  ##
  ## THE CONTAINER MOVES, NOT JUST THE VIEW, and that is the whole of the fix
  ## for "resizing the panel that holds the Monaco editor doesn't resize the
  ## actual editor; the scrollbar stays in place. This is in debug mode."
  ##
  ## Monaco has two roots and they are not interchangeable:
  ##
  ##   `getContainerDomNode()` -> `_domElement`, the node handed to
  ##       `monaco.editor.create`.
  ##   `getDomNode()` -> `_modelData.view.domNode.domNode`, the inner
  ##       `.monaco-editor` view node, which `browser/view.js` sizes with
  ##       `setWidth(layoutInfo.width)` / `setHeight(layoutInfo.height)`.
  ##
  ## `automaticLayout: true` is a `ResizeObserver` ON `_domElement` AND ON
  ## NOTHING ELSE. `browser/config/editorConfiguration.js` calls
  ## `startObserving()` once, in the constructor, and `stopObserving()` only
  ## from `dispose()`; `layout(dimension)` merely forwards to
  ## `observeContainer(dimension)`, so an explicit dimension never disables it
  ## and it cannot be re-pointed at another element afterwards. Read from the
  ## bundled Monaco 0.54.0.
  ##
  ## This proc used to move `getDomNode()` alone, leaving `_domElement`
  ## behind in the pane the layout rebuild had just destroyed. A detached
  ## element's `contentRect` is 0x0 and never changes again, so the observer
  ## stayed "on" while watching an orphan and the editor stopped following its
  ## pane for the rest of that instance's life. Debug mode only, because edit
  ## mode CONSTRUCTS — there `_domElement` is the live host.
  ##
  ## Measured on the assembled bundle, dragging the divider beside the editor
  ## (`ci/test/editor-resize-follows-pane.sh`):
  ##
  ##   before  debug: pane 396 -> 576, editor 396 -> 396, overview ruler
  ##                  182px inside the pane's right edge, layoutInfo off by
  ##                  -180px, `getContainerDomNode().isConnected` false
  ##   after   debug: pane 396 -> 576, editor 396 -> 576, ruler 2px from the
  ##                  edge, layoutInfo off by 0px, container connected
  ##
  ## Edit mode was 871 -> 691 -> 871 with the editor following exactly both
  ## before and after; it is the control arm and it must not change.
  ##
  ## MOVING THE CONTAINER IS A SUPERSET OF MOVING THE VIEW — the view is a
  ## child of the container — so nothing that used to arrive in `host`
  ## stops arriving. What is added is the observer's subject.
  ##
  ## THE MOVED CONTAINER IS NEUTRALISED FIRST, and it has to be. It is the
  ## PREVIOUS `#editorComponent-{id}` isonim panel, carrying that id, the
  ## `editor code-editor tab` classes and `data-isonim-editor-host`; `host` is
  ## the new panel carrying exactly the same ones. Nesting them unaltered
  ## would put a duplicate id in the document and apply `.code-editor`'s
  ## `width: 31.25em` (500px) a second time, inside a pane that is often
  ## narrower than that. Stripped to a classless full-size wrapper it is
  ## invisible to CSS and to `getElementById`, and every product selector over
  ## this subtree is a DESCENDANT one — `#editorComponent-{id} .monaco-editor
  ## .view-overlays` and its siblings in `flow.nim` — so an extra level
  ## between them changes no match.
  ##
  ## THE EXPLICIT `layout()` STAYS. The size has to come from the host: a
  ## `ResizeObserver` does not fire for a node that was already its current
  ## size when it was inserted, and the pane a layout swap has just created has
  ## not been through a browser layout pass yet, hence the second call on the
  ## next frame. A bare `layout()` would re-measure the container, which is
  ## correct now but was not before this change — when it read 0 and
  ## `ElementSizeObserver.measureReferenceDomElement` clamped it with
  ## `Math.max(5, ...)`, which is where the "5x5 editor showing two lines
  ## inside an 880x902 pane" came from. The gate asserts that floor is never
  ## reached, so a fix that traded one report for the other fails there.
  ##
  ## RE-ADOPTING IS SAFE AND INSTALLS NOTHING. Container and view now travel
  ## together, so a later re-host detaches both, `monacoEditorIsAttached`
  ## reports false on the view, and this proc runs again and moves the same
  ## container onward. No observer is registered here, so there is nothing to
  ## leak across repeats; the guards above make a second call into `host` a
  ## no-op followed by a re-measure.

proc monacoEditorSetReadOnly(editor: MonacoEditor; readOnly: bool) {.importjs:
  "#.updateOptions({ readOnly: # })".}
  ## Change ONLY the read-only flag.
  ##
  ## Not `updateOptions(MonacoEditorOptions(readOnly: ...))`: a Nim object
  ## literal carries every other field as well, at its zero value, and Monaco
  ## reads them. Measured — `minimap` arrives as `null` and Monaco's option
  ## reader throws `Cannot read properties of null (reading 'autohide')`, once
  ## per transition, from inside `updateOptions`.

proc monacoEditorSetEditable*(editor: MonacoEditor;
                              readOnly: bool;
                              minimapEnabled: bool) {.importjs:
  "#.updateOptions({ readOnly: #, minimap: { enabled: # } })".}
  ## Change ONLY the editability pair, for the same reason as
  ## `monacoEditorSetReadOnly` above.
  ##
  ## `setEditorsEditable` used to hand `updateOptions` a
  ## `MonacoEditorOptions(readOnly: ..., minimap: ...)` object literal. A Nim
  ## object literal carries EVERY other field too, at its zero value, and
  ## Monaco reads them — so the call that meant "make these editors
  ## read-only" also said `fontSize: 0` and `fontFamily: ""`, and Monaco fell
  ## back to its own defaults for both.
  ##
  ## Measured against the shipped build (`1a427e3e`, noirstudio.dev), the
  ## editor's `.view-line` across one Run:
  ##
  ##   before Run   fontFamily `SpaceMono, monospace, Menlo, ...`   16px
  ##   after  Run   fontFamily `Menlo, Monaco, "Courier New", ...`  12px
  ##   after  Stop  unchanged from the line above
  ##
  ## `monaco.editor.getEditors()[0].getOption(fontFamily)` agrees:
  ## `"SpaceMono, monospace"` at 16 before, Monaco's default at 12 after. The
  ## editor is most of the window, which is why this read as "the font
  ## rendering changes across the board when I enter the debug mode", and
  ## leaving debug mode calls `setEditorsEditable` again — with the same
  ## zero-valued fields — which is why it "never recovers".

proc reattachMonacoIfDetached*(self: EditorViewComponent; host: JsObject) =
  ## Carry a live Monaco instance into the container a layout rebuild just
  ## made for it.
  ##
  ## A MONACO INSTANCE OUTLIVES ITS CONTAINER, and until this existed nothing
  ## noticed. `initMonacoForEditor` returns early when `tabInfo.monacoEditor`
  ## is already set, and the mount site only calls it when that field is nil —
  ## so after a mode transition destroyed the editor's GoldenLayout pane and
  ## another rebuilt it, the field still pointed at the OLD instance, whose DOM
  ## node had gone with the old pane. The fresh container was left empty and
  ## the old instance floated detached.
  ##
  ## Measured on the assembled bundle, Run then Stop: the edit layout came back
  ## with its `src/main.nr` tab and an `editorComponent-0` host 880x902 — and
  ## `document.querySelectorAll(".view-line").length` was 0, with the single
  ## `monaco.editor.getEditors()` entry reporting `isConnected: false` and the
  ## replay session's `readOnly: true`. An Edit mode with an empty editor pane,
  ## which `ci/test/noir-mode-roundtrip.sh` sees as "the editors are writable
  ## again" failing.
  ##
  ## MOVED, NOT RE-CREATED. Re-creating would build the editor from
  ## `tabInfo.source` — the file as it was LOADED — and silently discard
  ## everything the user has typed since; disposing the old one would take its
  ## model with it. Moving the existing DOM node keeps the model, the
  ## selection, the scroll position and the undo history, and is the same
  ## reparenting `ui/layout.nim` already does for auto-hidden panels.
  if self.tabInfo.isNil or self.tabInfo.monacoEditor.isNil:
    return
  if monacoEditorIsAttached(self.tabInfo.monacoEditor):
    return
  if host.isNil:
    return
  monacoEditorAdoptInto(self.tabInfo.monacoEditor, host)
  self.monacoEditor = self.tabInfo.monacoEditor
  # The transition that destroyed the pane may also have changed the mode, and
  # this instance was constructed for the previous one.
  monacoEditorSetReadOnly(
    self.monacoEditor,
    self.data.ui.readOnly or self.data.isReviewDatasetSession())
  cdebug "editor: re-attached monaco for " & $self.name

proc editorAfterRedraw(self: EditorViewComponent) =
  ## Per-redraw work for the editor: flow rendering, line styles, test
  ## actions, inline values, trace/expansion redraws.
  let tabInfo = self.tabInfo
  if tabInfo.isNil:
    return

  let inEditState = self.isEditorInEditState()
  try:
    if self.isExpansion:
      var zoneNode = cast[Node](self.viewZone.domNode)

    if not inEditState and not self.flow.isNil and self.data.config.flow.enabled and self.data.ui.mode == DebugMode:
      self.redrawFlow()
      if not self.flow.flow.isNil:
        self.flow.scheduleActiveLoopIterationValueRender()
    else:
      if not self.flow.isNil:
        self.flow.clear()

    if not inEditState:
      if not self.loadPendingFlowIfReady():
        discard self.loadInitialFlowIfReady()

    # The diff's view zones are this editor's; the diff FLOW is the session's
    # (`FlowVM.diffSession`, loaded once by the stop loader), and its answer
    # reaches the flow overlay through the `ct/updated-flow` subscription.
    if not self.data.startOptions.diff.isNil and
      self.diffViewZones.len() == 0 and
      self.diffAddedLines.len() == 0:
        self.clearDiffViewZones()
        self.makeDiffViewZones()

    self.addTestActions()
    self.applyEventualStylesLines()
    # M6 — refresh column-anchored breakpoint markers so they survive
    # editor scroll / resize and reflect any column breakpoints
    # registered via Alt+click or the M1 `addColumnBreakpoint` API.
    self.applyColumnBreakpointDecorations()

  except Exception as e:
    cerror "afterRedraw redrawFlow" & getCurrentExceptionMsg()

  if not inEditState and self.data.ui.activeFocus == self:
    self.renderValueTooltip()

  # Tracepoint results (#566): this used to unconditionally call
  # `refreshTraceViewZoneDom()` for every expanded tracepoint, on every
  # completed move — including the `CtTraceJump` the results grid's OWN row
  # click emits. That wipes `viewZone.domNode.innerHTML`, detaching the
  # `<table>` the live jQuery-DataTables instance is bound to while leaving
  # `dataTable.context` non-nil, so `renderTableResults` then refused to build
  # a replacement and the `.chart-table` container stayed `hidden`: the grid
  # disappeared after the first jump. Only rebuild when there is genuinely
  # nothing mounted; otherwise refresh the live subtree in place.
  # The decision lives in `ui/trace_redraw_policy.nim` so it is unit-testable
  # (this panel has no ViewModel).
  #
  # In Edit state, hide all mounted tracepoint view zones while preserving their
  # metadata (`expanded`, `source`, etc.) so returning to Debug mode restores them.
  for line, trace in self.traces:
    if trace.isNil:
      continue
    if inEditState:
      trace.hideTraceViewZoneForEditMode()
      continue
    if trace.expanded and trace.viewZone.isNil:
      trace.restoreTraceViewZoneAfterEditMode()
      continue
    case traceRedrawAction(
        expanded = trace.expanded,
        hasViewZone = not trace.viewZone.isNil,
        resultsDomMounted = trace.traceResultsDomMounted())
    of traSkip:
      discard
    of traRefreshInPlace:
      trace.refreshTrace()
      trace.refreshTraceTableLayout()
    of traRebuild:
      trace.refreshTraceViewZoneDom()

  for line, expandedInstance in self.expanded:
    self.ensureExpanded(expandedInstance, line)
    if expandedInstance.isExpanded:
      expandedInstance.renderExpandedEditorDirect()

proc syncDebugOverlaysForEditState*(self: EditorViewComponent) =
  ## Reconcile replay overlays (omniscience pills, loop sliders, execution
  ## pointer/highlight, and tracepoint view zones) immediately when toggling
  ## between Edit and Debug states.
  if self.isNil or self.tabInfo.isNil or self.tabInfo.monacoEditor.isNil:
    return
  if self.isEditorInEditState():
    if not self.flow.isNil:
      self.flow.clear()
    for _, trace in self.traces:
      if not trace.isNil:
        trace.hideTraceViewZoneForEditMode()
    self.applyEventualStylesLines()
    self.updateLineNumbersOnly()
  else:
    self.editorAfterRedraw()
    self.updateLineNumbersOnly()

proc reloadFlowAfterActivation(self: EditorViewComponent) =
  ## Flow-data half of ``refreshFlowAfterActivation``: get the flow either
  ## redrawn or (re)requested, whichever the component's state calls for.
  ## Split out so the decoration repaint below runs on EVERY one of these
  ## branches instead of being skipped by the first early ``return``.
  if self.isEditorInEditState():
    if not self.flow.isNil:
      self.flow.clear()
    return
  if not self.api.isNil and self.flow.isNil:
    self.api.emit(InternalLastCompleteMove, EmptyArg())
  if not self.flow.isNil:
    self.redrawFlow()
    self.flow.scheduleActiveLoopIterationValueRender()
    return
  if self.loadPendingFlowIfReady():
    return
  if self.loadInitialFlowIfReady():
    return
  if self.flow.isNil:
    return
  if self.data.config.flow.enabled and self.data.ui.mode == DebugMode and
     not self.flow.flow.isNil:
    self.flow.redrawFlow()
    self.flow.scheduleActiveLoopIterationValueRender()

proc refreshFlowAfterActivation*(self: EditorViewComponent) =
  if self.isNil:
    return
  if self.tabInfo.isNil or self.tabInfo.monacoEditor.isNil:
    return
  if self.isEditorInEditState():
    self.syncDebugOverlaysForEditState()
    return

  self.reloadFlowAfterActivation()

  # #594: activating a tab must repaint the line decorations too. Neither
  # `redrawFlow` overload touches them (the EditorViewComponent one only
  # recomputes `maxFlowLineWidth`), so without this the newly activated tab
  # showed the flow widgets but no `flow-taken` / `flow-not-taken` colours —
  # while the tab the user came from, which had been repainted by an
  # `onCompleteMove` at an already-loaded rrTicks, kept them. That asymmetry
  # is exactly what the reporter described.
  self.applyEventualStylesLines()
  self.applyColumnBreakpointDecorations()

proc takeOverEditorRendering(self: EditorViewComponent) =
  ## Make the IsoNim editor view this editor's renderer, once Monaco runs in
  ## the host GoldenLayout's factory handed over: the legacy renderer entry is
  ## removed, so `redrawAll()` neither diffs over the Monaco-managed DOM nor
  ## runs this editor's after-redraw work (`onCompleteMove` runs it directly
  ## for an editor `renderedByIsoNim`).
  if self.renderedByIsoNim:
    return
  initEditorVM()
  if editorVMInstance.isNil or self.tabInfo.isNil or
     self.tabInfo.monacoEditor.isNil:
    return
  # Editor tabs use the file path (self.name) as the renderer key.
  if not self.name.isNil:
    renderer.removeLegacyRendererInstanceByKey(self.name)
  self.renderedByIsoNim = true
  clog "IsoNim editor: rendering editorComponent-" & cstring($self.id)

proc editorSourceReady(self: EditorViewComponent): bool =
  not self.service.open.hasKey(self.name) or self.service.open[self.name].received

proc ensureEditorLspStarted(self: EditorViewComponent) =
  if not self.data.lspStarted:
    self.data.ipc.send("CODETRACER::start-lsp", js{})
    self.data.lspStarted = true

when defined(js):
  proc replaceWithIsoNimEditorPanel(self: EditorViewComponent;
                                    host: dom_api.Element): dom_api.Element =
    initEditorVM()
    if editorVMInstance.isNil:
      return nil

    let path =
      if not self.tabInfo.isNil:
        $self.tabInfo.name
      else:
        $self.name
    let depth =
      if not self.tabInfo.isNil:
        self.tabInfo.location.expansionDepth
      else:
        0
    let hostId = cstring(&"editorComponent-{self.id}")

    if dom_api.getAttribute(host, cstring"data-isonim-editor-host") == cstring"true":
      return host

    let r = WebRenderer()
    let panel = renderEditorPanel[WebRenderer, dom_api.Element](
      r,
      editorVMInstance,
      self.id,
      path,
      false,
      depth,
      $hostId)
    let parent = host.parentNode
    if dom_api.isNodeNil(parent):
      return nil

    discard dom_api.replaceChild(parent, dom_api.Node(panel), dom_api.Node(host))
    dom_api.setAttribute(panel, cstring"data-isonim-editor-host", cstring"true")
    panel

  proc finishEditorMount(self: EditorViewComponent; panel: dom_api.Element) =
    ## Create (or carry across) the editor's Monaco instance in `panel`, now
    ## that its source is installed.
    if self.tabInfo.monacoEditor.isNil:
      self.initMonacoForEditor(panel.toJs)
    else:
      # The instance exists but the container is new: a layout rebuild
      # replaced the pane under it. `initMonacoForEditor` would decline, so
      # the editor is carried across instead of being left detached.
      self.reattachMonacoIfDetached(panel.toJs)
    if not self.tabInfo.monacoEditor.isNil:
      self.takeOverEditorRendering()
      self.editorAfterRedraw()

  proc renderTopLevelEditorDirect*(self: EditorViewComponent;
                                   host: dom_api.Element) =
    ## Mount the editor into `host`, the container GoldenLayout's
    ## `editorComponent` factory has just built (Shared-DOM-Front-Ends D4:
    ## whoever creates a pane's container mounts the pane, synchronously).
    ##
    ## The IsoNim editor view replaces the placeholder under the same
    ## `editorComponent-{id}` id. Monaco is created in it at once when the
    ## file's source is installed — the usual case, since a tab is opened
    ## after its source is. A restored layout's tab can be built before its
    ## source arrives; that mount is finished by `resumeEditorMount`, which
    ## `utils.openTab` calls when it installs the source.
    self.ensureEditorLspStarted()
    if pendingEditorHosts.hasKey(self.id):
      discard jsDelete(pendingEditorHosts[self.id])

    if self.editorView == ViewNoSource and not self.noInfo.isNil:
      self.noInfo.renderNoSourceShellDirect(host)
      discard self.afterInit()
      return

    let panel = self.replaceWithIsoNimEditorPanel(host)
    if dom_api.isNodeNil(dom_api.Node(panel)):
      cerror "editor: no host to mount editorComponent-" & cstring($self.id) &
        " into"
      return
    discard self.afterInit()

    if self.tabInfo.isNil or not self.editorSourceReady():
      pendingEditorHosts[self.id] = panel
      return
    self.finishEditorMount(panel)

  proc resumeEditorMount*(self: EditorViewComponent) =
    ## Finish a mount `renderTopLevelEditorDirect` left waiting for the
    ## editor's source, now that it is installed. Nothing when none waits.
    if self.isNil or not pendingEditorHosts.hasKey(self.id):
      return
    if self.tabInfo.isNil or not self.editorSourceReady():
      return
    let panel = pendingEditorHosts[self.id]
    discard jsDelete(pendingEditorHosts[self.id])
    self.finishEditorMount(panel)

  editorSourceInstalled = proc(editor: EditorViewComponent) =
    editor.resumeEditorMount()

proc renderExpandedEditorDirect(self: EditorViewComponent) =
  ## Refresh a Monaco macro-expansion editor without registering a Karax
  ## renderer. The view-zone host keeps the stable ``expanded-{line}`` id that
  ## Monaco attaches to, while the host structure comes from the shared IsoNim
  ## editor view.
  if not self.isExpansion or self.viewZone.isNil:
    return

  initEditorVM()
  if editorVMInstance.isNil or self.tabInfo.isNil:
    return

  let hostId = cstring(&"expanded-{self.parentLine}")
  var host = dom_api.getElementById(dom_api.document, hostId)
  if dom_api.isNodeNil(dom_api.Node(host)):
    return

  if dom_api.getAttribute(host, cstring"data-isonim-editor-host") != cstring"true":
    let r = WebRenderer()
    let panel = renderEditorPanel[WebRenderer, dom_api.Element](
      r,
      editorVMInstance,
      self.id,
      $self.tabInfo.name,
      true,
      self.tabInfo.location.expansionDepth,
      $hostId)
    let parent = host.parentNode
    if dom_api.isNodeNil(parent):
      return
    discard dom_api.replaceChild(
      parent,
      dom_api.Node(panel),
      dom_api.Node(host))
    dom_api.setAttribute(panel, cstring"data-isonim-editor-host", cstring"true")
    host = panel

  if self.tabInfo.monacoEditor.isNil:
    self.initMonacoForEditor(host.toJs)

  self.editorAfterRedraw()

expansionsChangedHook = proc(parent: EditorViewComponent) =
  # An expansion opened (`editor_service.openExpanded`) or toggled
  # (`toggleMacroExpansion`) is only recorded on its parent; this adds or
  # removes its view zone now rather than at the next move.
  parent.editorAfterRedraw()

proc ensureExpanded*(self: EditorViewComponent, expanded: EditorViewComponent, line: int) =
  if expanded.viewZone.isNil:
    let id = cstring(&"expanded-{line}")
    var expandedViewZoneNode = createElement(dom.document, cstring"div")
    var editorNode = createElement(dom.document, cstring"div")

    editorNode.toJs.id = id
    editorNode.toJs.classList.add(cstring"expansion")
    expandedViewZoneNode.append(editorNode)

    expanded.viewZone = js{
      afterLineNumber: line,
      heightInLines: 7,
      domNode: expandedViewZoneNode
    }

    self.monacoEditor.changeViewZones do (view: js):
      expanded.zoneId = view.addZone(expanded.viewZone).to(cstring)

    domwindow.toJs.parent = expanded.viewZone.domNode.parentNode
    expanded.isExpanded = true

    return
  else:
    if not expanded.isExpanded:
      if not expanded.zoneId.isNil and expanded.zoneId.len > 0:
        self.monacoEditor.changeViewZones do (view: js):
          try:
            view.removeZone(expanded.zoneId)
            expanded.zoneId = cstring""
          except:
            cerror "editor: non expanded: " & getCurrentExceptionMsg()
    else:
      if expanded.zoneId.isNil or expanded.zoneId.len == 0:
        self.monacoEditor.changeViewZones do (view: js):
          expanded.zoneId = view.addZone(expanded.viewZone).to(cstring)

    discard

method afterInit*(self: EditorViewComponent) {.async.} =
  # ``[NSS-1.64]`` Diagnostic: the noir-space-ship loop-iteration GUI tests
  # ("loop iteration slider tracks remaining shield" and "simple loop
  # iteration jump") open shield.nr fresh via a calltrace-jump to
  # iterate_asteroids and then wait on ``.flow-multiline-value-container``.
  # That widget is rendered by ``flow.nim::makeLoopLine`` only after the
  # ``loadFlow`` -> ``CtUpdatedFlow`` -> ``onUpdatedFlow`` chain runs for
  # the freshly-opened editor.  The replay below is the moment the cached
  # CtCompleteMove (stored by editor_service keyed on
  # ``response.location.highLevelPath`` -- editor_service.nim:42) is
  # delivered to the new EditorViewComponent.  See
  # ``/tmp/isonim-migration.txt`` §5.8 / §1.54 / §1.64.
  let isShield = ($self.path).contains("shield.nr")
  if isShield:
    clog cstring("[NSS-1.64] afterInit: path=" & $self.path &
                 " hasCachedMove=" & $self.service.completeMoveResponses.hasKey(self.path))
  if self.service.completeMoveResponses.hasKey(self.path):
    if isShield:
      let cached = self.service.completeMoveResponses[self.path]
      clog cstring("[NSS-1.64] afterInit: replaying cachedMove rrTicks=" &
                   $cached.location.rrTicks & " line=" & $cached.location.line &
                   " resetFlow=" & $cached.resetFlow &
                   " highLevelPath=" & $cached.location.highLevelPath)
    let cached = self.service.completeMoveResponses[self.path]
    await self.onCompleteMove(cached)
    discard jsDelete(self.service.completeMoveResponses[self.path])
    if cached.location.path.len > 0:
      discard jsDelete(self.service.completeMoveResponses[cached.location.path])
    if cached.location.highLevelPath.len > 0:
      discard jsDelete(self.service.completeMoveResponses[cached.location.highLevelPath])
  elif isShield:
    # Diagnostic: the cached move may have been stored under
    # ``highLevelPath`` while we look it up by ``self.path``.  Walk the
    # responses map and report any entries whose key contains shield.nr
    # so we can spot a key/path mismatch under the IsoNim mount.
    for k, _ in self.service.completeMoveResponses:
      if ($k).contains("shield.nr"):
        clog cstring("[NSS-1.64] afterInit: cachedMove present under key " & $k &
                     " (self.path=" & $self.path & ") -- KEY MISMATCH")

func supportsFlow*(self: EditorViewComponent): bool =
  self.data.config.flow.enabled

type DesktopFindOrigin = object
  ## PLAT-70 Part C (Find-And-Incremental-Search.md §3.5): where the find
  ## started in Monaco — every selection and both scroll offsets — taken when
  ## `find.open` opened the widget, for the palette's **Find: Cancel and
  ## Return** (`find.cancel`). CUA's `Escape` is Monaco's own, which keeps
  ## the match (the user's OQ-F1); this is the other exit, reached by input.
  editor: EditorViewComponent
  selections: JsObject
  scrollTop, scrollLeft: float

var desktopFindOrigin: DesktopFindOrigin

method onFindOrFilter*(self: EditorViewComponent) {.async.} =
  if not self.monacoEditor.isNil:
    let ed = self.monacoEditor.toJs
    desktopFindOrigin = DesktopFindOrigin(
      editor: self, selections: ed.getSelections(),
      scrollTop: ed.getScrollTop().to(float),
      scrollLeft: ed.getScrollLeft().to(float))
  self.monacoEditor.trigger("keyboard".cstring, "actions.find".cstring)

proc cancelEditorFind*(): bool =
  ## `find.cancel` on the desktop: Monaco's find widget closed and the
  ## selections and both scroll offsets put back exactly as they were when
  ## `find.open` ran. Answers whether there was a find to cancel.
  # The shared editor keeps its own origin (its find session's): its
  # widget closes restoring the selection and the scroll it opened over.
  for ed in sharedEditors:
    if ed.find.open:
      ed.closeFindWidget(restore = true)
      ed.focusEditor()
      desktopFindOrigin = DesktopFindOrigin()
      return true
  let o = desktopFindOrigin
  desktopFindOrigin = DesktopFindOrigin()
  if o.editor.isNil or o.editor.monacoEditor.isNil:
    return false
  let ed = o.editor.monacoEditor.toJs
  o.editor.monacoEditor.trigger("keyboard".cstring, "closeFindWidget".cstring)
  discard ed.setSelections(o.selections)
  discard ed.setScrollTop(o.scrollTop)
  discard ed.setScrollLeft(o.scrollLeft)
  discard ed.focus()
  true

proc applySourceRevisionForLocation(self: EditorViewComponent;
                                    location: types.Location) {.async.} =
  if self.tabInfo.isNil:
    return
  let revisionPath = sourceRevisionPath(location)
  if revisionPath.len == 0:
    return
  if revisionPath != self.path and revisionPath != self.name and
      location.path != self.path and location.path != self.name and
      not sameSourceRevisionPath(revisionPath, self.path) and
      not sameSourceRevisionPath(revisionPath, self.name) and
      not sameSourceRevisionPath(location.path, self.path) and
      not sameSourceRevisionPath(location.path, self.name):
    return

  let editorService = self.data.services.editor
  let tabHasRevisionIdentity = sourceRevisionHasIdentity(self.tabInfo.location)
  if tabHasRevisionIdentity and
      sameSourceRevisionPath(sourceRevisionPath(self.tabInfo.location), revisionPath):
    editorService.cacheSourceRevision(self.tabInfo.location, self.tabInfo.source)

  var desiredSource = cstring""
  let pendingPath = canonicalSourceRevisionPath(revisionPath)
  if location.sourceGeneration != 0 and
      editorService.pendingDiskSourceByPath.hasKey(pendingPath):
    desiredSource = editorService.pendingDiskSourceByPath[pendingPath]
    editorService.cacheSourceRevision(location, desiredSource)
  elif location.sourceGeneration != 0 and
      editorService.pendingDiskSourceByPath.hasKey(revisionPath):
    desiredSource = editorService.pendingDiskSourceByPath[revisionPath]
    editorService.cacheSourceRevision(location, desiredSource)
  elif editorService.hasSourceRevision(location):
    desiredSource = editorService.sourceRevisionSource(location)
  elif location.sourceGeneration != 0:
    try:
      let diskSource = await readFileUtf8(revisionPath)
      if not diskSource.isNil and diskSource.len > 0:
        desiredSource = diskSource
        editorService.cacheSourceRevision(location, desiredSource)
    except:
      cwarn fmt"source revision: failed to read {revisionPath}: {getCurrentExceptionMsg()}"
  elif location.sourceGeneration == 0 and
      sourceRevisionHasIdentity(location) and
      not tabHasRevisionIdentity:
    desiredSource = self.tabInfo.source
    editorService.cacheSourceRevision(location, desiredSource)

  if desiredSource.len == 0:
    return

  self.tabInfo.location = location
  if self.tabInfo.source != desiredSource:
    self.tabInfo.source = desiredSource
    self.tabInfo.lastSyncedSource = desiredSource
    self.tabInfo.sourceLines = desiredSource.split(jsNl)
    self.tabInfo.changed = false
    self.tabInfo.reloadChange = false
    if not self.monacoEditor.isNil:
      self.clearFlowOverlayForSourceReload()
      self.monacoEditor.setValue(desiredSource)

proc syncCodeStateLine(self: EditorViewComponent; location: types.Location) =
  ## The Variables pane's code line ("<line> | <source>", `#code-state-line`)
  ## from the editor that shows the stop's file, when that editor has the
  ## line.
  ##
  ## The State pane fills it on the move itself (`state.
  ## syncStoreCodeStateLineInto`), from the tab's editors, retrying for 3 s
  ## while the file's editor is not open yet. On an entry stop the editor can
  ## open later than that — the first `ct/complete-move` comes before the
  ## layout opens the file, and a loaded host measured 3.8 s on a Wasm
  ## recording — and the line stayed empty until the next move. The editor
  ## is given the move again once it is built (`InternalLastCompleteMove`
  ## from `register` and `initMonacoForEditor`), with its source loaded, so
  ## filling the line here does not depend on how long the open took.
  if self.editorView != ViewSource or location.path != self.name or
      self.tabInfo.isNil:
    return
  let line = location.line
  let lines = self.tabInfo.sourceLines
  if line < 1 or line > lines.len:
    return
  let store = self.ownPaneStore()
  if not store.isNil:
    store.updateCodeStateLine(line, $lines[line - 1])

method onCompleteMove*(self: EditorViewComponent, response: MoveState) {.async.} =
  # ``[NSS-1.64]`` Diagnostic for the noir-space-ship loop-iteration GUI
  # blocker (§5.8).  Both failing tests (lines 278, 393 in
  # ``noir-space-ship.spec.ts``) gate on
  # ``.flow-multiline-value-container`` rendered by
  # ``flow.nim::makeLoopLine``.  This log line lets us confirm whether
  # the per-component CtCompleteMove subscription (editor.nim:711) is
  # delivering the iterate_asteroids jump to the shield.nr editor.
  let isShield = ($self.path).contains("shield.nr") or
                 ($response.location.path).contains("shield.nr")
  if isShield:
    clog cstring("[NSS-1.64] EditorVC.onCompleteMove: self.path=" &
                 $self.path & " editorView=" & $self.editorView &
                 " response.path=" & $response.location.path &
                 " line=" & $response.location.line &
                 " rrTicks=" & $response.location.rrTicks &
                 " resetFlow=" & $response.resetFlow &
                 " flowIsNil=" & $self.flow.isNil &
                 " monacoNil=" & $self.tabInfo.isNil)

  # Feed the same position into the parallel ViewModel store.
  initEditorVM()
  syncEditorDebuggerPosition(self.ownPaneStore(),
    response.location.rrTicks,
    response.location.path,
    response.location.line,
    response.location.sourceGeneration,
    response.location.sourceDigest)
  # …and the stop's WHOLE location (`ReplayDataStore.stop`: the function, its
  # call key, the C-level location), which the Low Level Code view's per-stop
  # load asks for (`store.asmFunction`). The session middleware's own
  # `CtCompleteMove` subscription (`ui_js.configureSessionMiddleware`) was its
  # only writer and is not delivered the move on the desktop, so the view
  # asked for nothing at any stop (measured by PLAT-60's Electron capture).
  let stopStore = self.ownPaneStore()
  if not stopStore.isNil:
    stopStore.applyStopLocation(parseJson($stringifyMove(response.toJs)))

  duration("complete move")
  # The move handed again to a pane built after it (`InternalLastCompleteMove`)
  # reaches every editor. One that already shows this stop has nothing to
  # catch up on, and must not take the active editor back from a file the user
  # opened since (Filesystem-Pane.md, "Opening a file").
  let alreadyAtThisStop = response.redelivered and
    self.location.rrTicks == response.location.rrTicks and
    sameSourceRevisionPath(self.location.path, response.location.path)
  self.location = response.location
  await self.applySourceRevisionForLocation(response.location)
  self.syncCodeStateLine(response.location)
  # cdebug fmt"reset Flow {response.resetFlow}"

  if self.editorView == ViewTargetSource and self.data.trace.lang == LangNim and
     response.cLocation.path == self.name:
    if not self.monacoEditor.isNil:
      let mappedLine = targetSourceFormattedLine(self.name, response.cLocation.line)
      self.monacoEditor.revealLineInCenterIfOutsideViewport(mappedLine, Immediate)

  discard setTimeout(proc() = self.updateLineNumbersOnly(), 100)

  for view, isEnabled in self.data.ui.openViewOnCompleteMove:
    if isEnabled:
      case view:
      of ViewInstructions:
        if self.data.trace.lang in {LangC, LangCpp, LangRust, LangGo}:
          self.data.openInstructions(response.location.asmName)
        elif self.data.trace.lang == LangNim:
          self.data.openInstructions(response.cLocation.asmName)

      of ViewTargetSource:
        if self.data.trace.lang == LangNim:
          self.data.openTargetSource(response.cLocation.path)

      else:
        discard

  let sourceFilePath =
    if self.editorView != ViewInstructions:
      self.path
    else:
      self.path.split(cstring":")[0]

  let moveTargetsEditor =
    sameSourceRevisionPath(response.location.path, sourceFilePath) or
    (response.location.highLevelPath.len > 0 and
     sameSourceRevisionPath(response.location.highLevelPath, sourceFilePath))

  if moveTargetsEditor:
    if alreadyAtThisStop:
      discard
    elif not response.location.isExpanded:
      self.service.active = canonicalSourceRevisionPath(response.location.path)
    else:
      self.service.active = cstring(&"expanded-{response.location.expansionFirstLine}")
    self.service.changeLine = true
    self.service.currentLine = response.location.line

    if not self.flow.isNil:
      self.flow.activeStep = FlowLayoutStep(rrTicks: -1)

    # When the debugger position changes within an already-open editor,
    # a stale FlowComponent may still be present from the previous
    # position.  ``redrawFlow()`` only re-renders the existing flow data
    # without re-fetching from the backend, so the loop iteration
    # widgets (.flow-multiline-value-container) computed at the OLD
    # rrTicks would persist or be empty for the NEW rrTicks.  Force a
    # reload whenever the rrTicks differs from what the flow last
    # loaded — this is what the GUI loop-iteration tests
    # (``loop iteration slider tracks remaining shield`` and
    # ``simple loop iteration jump``) depend on after a calltrace jump
    # to ``iterate_asteroids``.  See /tmp/isonim-migration.txt §1.54.
    #
    # A move handed again (`redelivered`: the `InternalLastCompleteMove` an
    # editor asks for when it registers and again once its Monaco is up) to
    # an editor whose flow is already for this stop, loaded or still loading,
    # asks for nothing new. It carries `resetFlow`, so without this check the
    # second ask rebuilt the flow the first had built for the same stop
    # (`tests/complete_move_redelivery_test.nim`).
    let flowAlreadyForThisStop =
      not self.flow.isNil and not self.flow.superseded and
      self.flow.location.rrTicks == response.location.rrTicks and
      self.flow.location.line == response.location.line and
      sameSourceRevisionPath(self.flow.location.path, response.location.path)
    let needsFlowReload =
      self.supportsFlow() and
      not (response.redelivered and flowAlreadyForThisStop) and (
        response.resetFlow or
        self.flow.isNil or
        self.flow.location.rrTicks != response.location.rrTicks
      )
    if needsFlowReload:
      # Do NOT call self.flow.clear() here. The old component's DOM stays
      # visible while the backend loads new flow data, preventing the blank-
      # panel flash. loadFlow() stores the old component in handoffFlow so
      # onUpdatedFlow can remove its zones after the new DOM is built.
      cdebug "flow: create flow again"
      if response.location.line <= 0:
        self.shouldLoadFlow = false
        self.hasPendingFlowLocation = false
      elif self.tabInfo.isNil or self.tabInfo.monacoEditor.isNil:
        self.shouldLoadFlow = true
        # NSS-1.68 FRONTEND fix: capture the move's true location so the deferred
        # loadFlow in ``editorAfterRedraw`` does not fall back to the stale
        # tabInfo.location (rrTicks=0, line=NO_LINE).
        self.pendingFlowLocation = response.location
        self.hasPendingFlowLocation = true
        if isShield:
          # ``[NSS-1.64]`` Diagnostic: monaco not ready yet, so loadFlow
          # is deferred to ``editorAfterRedraw``.  See §1.64.
          clog cstring("[NSS-1.64] EditorVC.onCompleteMove: shouldLoadFlow=true (monaco-not-ready)")
      else:
        if isShield:
          clog cstring("[NSS-1.64] EditorVC.onCompleteMove: calling loadFlow now (monaco-ready)")
        # If the new debugger position is within the same flow window (same
        # function body + same call invocation), reuse the existing FlowComponent
        # instead of creating a new one. FlowComponent.onCompleteMove (called
        # below) handles the in-place update — no CtLoadFlow needed. This keeps
        # the slider DOM alive during rapid slider drags (no focus loss) and
        # avoids accumulating handoffFlow chains that cause view-zone duplication.
        #
        # "Same function" detection:
        #   Primary: compare functionFirst+functionLast+path from the move
        #     response. The backend (dap_handler.rs) enriches every ct/complete-move
        #     Location with the enclosing function's first/last source lines.
        #     When they match the stored values from the last onCompleteMove call,
        #     we're still inside the same function body.
        #   Fallback (functionFirst==0, i.e. backend didn't enrich): use the
        #     rrTicks range of the current flow window's steps (rr traces) or
        #     the source-line range (DB traces with all rrTicks==0).
        let canReuseFlow = block:
          if self.flow.isNil or self.flow.flow.isNil:
            false
          else:
            let prevFunctionFirst = self.flow.location.functionFirst
            let newFunctionFirst = response.location.functionFirst
            if prevFunctionFirst > 0 and newFunctionFirst > 0:
              # Backend enriched both locations: direct function-bounds comparison.
              self.flow.location.path == response.location.path and
              prevFunctionFirst == newFunctionFirst and
              self.flow.location.functionLast == response.location.functionLast
            elif self.flow.flow.steps.len == 0:
              false
            else:
              # Fallback: infer from execution range
              let newTicks = response.location.rrTicks
              if newTicks != 0:
                # rr trace: same function call = rrTicks within step range
                var minTicks = self.flow.flow.steps[0].rrTicks
                var maxTicks = minTicks
                for step in self.flow.flow.steps:
                  if step.rrTicks < minTicks: minTicks = step.rrTicks
                  if step.rrTicks > maxTicks: maxTicks = step.rrTicks
                newTicks >= minTicks and newTicks <= maxTicks
              else:
                # DB trace (rrTicks=0): use source-line range
                var minPos = self.flow.flow.steps[0].line
                var maxPos = minPos
                for step in self.flow.flow.steps:
                  if step.line < minPos: minPos = step.line
                  if step.line > maxPos: maxPos = step.line
                response.location.line >= minPos and response.location.line <= maxPos
        if canReuseFlow:
          discard  # FlowComponent.onCompleteMove (below) handles in-place update
        else:
          self.loadFlow(response.location)
        self.shouldLoadFlow = false
        self.hasPendingFlowLocation = false

    elif self.supportsFlow() and not self.flow.isNil:
      if isShield:
        clog cstring("[NSS-1.64] EditorVC.onCompleteMove: elif branch -- redrawFlow only (no fresh fetch)")
      self.flow.redrawFlow()
      self.adjustEditorWidth()

  if not self.flow.isNil:
    discard self.flow.onCompleteMove(response)

  # For IsoNim-mounted editors, run the after-redraw work directly
  # since the legacy renderer entry has been removed and redrawAll() will not
  # reach this component's afterRedraws callbacks.
  if self.renderedByIsoNim:
    self.editorAfterRedraw()

  self.data.redraw()

proc onSelectFlow*(data: Data) {.async.} =
  await data.ui.editors[data.services.editor.active].flow.select()

proc onSelectState*(data: Data) {.async.} =
  await data.ui.componentMapping[Content.State][0].select()

method onEnter*(self: EditorViewComponent) {.async.} =

  console.log("This gonn get nasty")
  var editor = self.monacoEditor

  if self.data.ui.readOnly and editor.hasTextFocus():
    let line = editor.getLine()
    var flow = self.flow

    if not flow.isNil and flow.selected and flow.selectedStepCount != -1:
      flow.openValue(flow.selectedStepCount, cstring"", before=true)
      discard
    else:
      if data.services.editor.activeTabInfo().changed:
        cwarn("TAB IS EDITED, DOING NOTHING")
      else:
        self.toggleTrace(self.name, line)


  elif self.data.ui.readOnly:
    let line = editor.getLine()
    let code = self.traces[line].monacoEditor.getValue()
    let lineCount = code.split("\n").len()
    let lineHeight = cast[int](self.traces[line].monacoEditor.getOption(LINE_HEIGHT))

    self.traces[line].lineCount = lineCount
    self.traces[line].expandWithEnter(lineCount * lineHeight)
    self.traces[line].monacoEditor.insertTextAtCurrentPosition("\n")

    discard setTimeout(proc() =
      # Monaco's `focus()` puts the caret in the instance's input; the
      # first `textarea` under its DOM node is a read-only IME helper.
      self.traces[line].monacoEditor.focus(),
      1
    )
    data.ui.activeFocus = self.traces[line]

proc adoptFlowWindows*(self: EditorViewComponent,
                       windows: seq[FlowLayoutWindow]) =
  ## Hand the session's flow window to this editor's inline flow, if it has
  ## one and the window is its file's (`FlowComponent.adoptWindows`).
  if self.isEditorInEditState():
    if not self.flow.isNil:
      self.flow.clear()
    return
  if not self.flow.isNil and self.flow.adoptWindows(windows):
    self.adjustEditorWidth()
    # #594: this is the moment the conditional-branch data actually becomes
    # paintable. `onCompleteMove` ran `editorAfterRedraw` synchronously back
    # when `self.flow.flow` was still nil, so the flow decoration layer was
    # merely RETAINED there; nothing in `FlowComponent.adoptWindows` applies
    # line styles. Without this call the colours only ever reappeared by
    # accident, on a later move that happened not to trigger a flow reload.
    self.applyEventualStylesLines()

var disposeFlowWindowsWatch: proc()
  ## The current `watchSessionFlowWindows` root, so a new session's watch
  ## replaces the previous session's instead of running beside it.

proc watchSessionFlowWindows*(data: Data) =
  ## Every editor's inline flow follows the session's flow window
  ## (`FlowVM.layoutWindows`), which the session's stop loader loads per stop
  ## (`spFlow`). Called when the session's `FlowVM` is handed to the renderer
  ## (`flow.initFlowVMFromSession`), again for each new session.
  if not disposeFlowWindowsWatch.isNil:
    disposeFlowWindowsWatch()
    disposeFlowWindowsWatch = nil
  createRoot proc(dispose: proc()) =
    disposeFlowWindowsWatch = dispose
    createEffect proc() =
      let windows = sessionFlowWindows()   # the one read that subscribes
      untrack proc() =
        for _, editor in data.ui.editors:
          editor.adoptFlowWindows(windows)

proc remountSourceEditor*(self: EditorViewComponent) =
  ## Rebuild this editor's instance with the editor `shared_editor_flag`
  ## chooses now — the palette's **Developer: Toggle Shared Editor** in a
  ## running window. The text (edits included), the caret and the scroll go
  ## across; the decorations, the flow and the tracepoint zones belong to the
  ## old instance and are put on the new one by the same calls that put them
  ## on the first (`editorAfterRedraw`, the flow's reload).
  if self.isNil or self.tabInfo.isNil or self.tabInfo.monacoEditor.isNil or
     self.isExpansion or self.editorView != ViewSource:
    return
  let old = self.tabInfo.monacoEditor
  let host = old.toJs.getContainerDomNode()
  if host.isNil or jsUndefined == host:
    return
  let text = old.getValue()
  let position = old.getPosition()
  let scrollTop = old.toJs.getScrollTop()
  unregisterLspEditor(self)
  self.data.ui.monacoEditors = self.data.ui.monacoEditors.filterIt(it != old)
  if not self.flow.isNil:
    self.flow.clear()
    self.flow = nil
  self.viewZones = JsAssoc[int, int]{}
  self.decorations = @[]
  try:
    old.dispose()
  except:
    cwarn "editor: disposing the old editor: " & getCurrentExceptionMsg()
  # The pane's own container (its id, classes, scope stamp and test
  # controls) stays: `dispose` takes away what the old editor drew in it.
  self.tabInfo.monacoEditor = nil
  self.monacoEditor = nil
  self.tabInfo.source = text
  self.initMonacoForEditor(host)
  if self.tabInfo.monacoEditor.isNil:
    return
  if not position.isNil:
    self.tabInfo.monacoEditor.setPosition(position)
  discard self.tabInfo.monacoEditor.toJs.setScrollTop(scrollTop)
  self.editorAfterRedraw()
  discard self.loadInitialFlowIfReady()

proc remountSourceEditors*(data: Data) =
  ## Every open source editor, re-mounted (`remountSourceEditor`).
  if data.isNil or data.ui.isNil or data.ui.editors.isNil:
    return
  for _, editor in data.ui.editors:
    editor.remountSourceEditor()
