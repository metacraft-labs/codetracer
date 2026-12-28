## The Omniscience display mode of the main code editor: Default, Inline or
## Timeline, chosen per editor in its right-click menu ("Omniscience · This
## Editor").
##
## Default is the flow component's own drawing (`ui/flow.nim`). Inline and
## Timeline are drawn by the shared overlay the Unified Diff uses
## (`review_omniscience_overlay.placeReviewOmniscience`), fed with the editor's
## live values (`editor_omniscience_annotations`). While one of them is on, the
## editor carries `data-omniscience-mode`, and `flow.styl` hides Default's value
## chips there; the loop controls stay, so a loop's pass is still chosen the
## usual way and the overlay redraws for it.
##
## The overlay is redrawn whenever the flow has drawn its values (after a step,
## a loop control move or a new flow) through `flow.flowValuesRenderedHook`, and
## only when something it draws from changed.

import std/[dom, jsffi, strutils, tables]
import ui_imports
import ./flow
import ./review_omniscience_overlay
from ./review_diff_editor import udContentWidth, udRemoveContentWidget,
  udRemoveViewZone, udCreateDecorationsCollection, udCollectionSet
from ./flow_display_modes_editor import fdmSyncConnectorEndpoints,
  fdmOnDidScrollChange, fdmRequestAnimFrame, ConnectorLabelGapPx
import ../viewmodel/viewmodels/omniscience_options
import ./editor_omniscience_annotations
from ../viewmodel/viewmodels/flow_layout import FlowValueDisplayFilter, FlowLayoutWindow

type
  EditorOmniOverlay = ref object
    widgets: seq[JsObject]
    zones: seq[int]
    inlineDecos: JsObject
    signature: string
    scrollHook: JsObject
    syncQueued: bool

var editorOmniOptions = initTable[string, OmniscienceEditorOptions]()
var editorOmniOverlays = initTable[string, EditorOmniOverlay]()
var nextEditorOmniInstanceId = 0

proc jsGetOrAssignOmniId(obj: JsObject; nextId: int): int {.importjs: """
  (function(o, nid) {
    if (!o) return 0;
    if (!o.__ctOmniInstId) o.__ctOmniInstId = nid;
    return o.__ctOmniInstId;
  })(#, #)
""".}

proc editorOmniInstanceId(editor: EditorViewComponent): int =
  inc nextEditorOmniInstanceId
  jsGetOrAssignOmniId(editor.toJs, nextEditorOmniInstanceId)

proc editorInstanceOmniKey*(editor: EditorViewComponent): string =
  ## This editor instance's key in the per-editor option tables.
  $editor.name & "#" & $editorOmniInstanceId(editor)

proc editorOmniscienceOptions*(editor: EditorViewComponent): OmniscienceEditorOptions =
  ## The options this editor draws with: its own once its menu changed them,
  ## the saved default until then.
  editorOmniOptions.getOrDefault(editorInstanceOmniKey(editor),
                                 getDefaultOmniscienceOptions())

proc editorDomNode(editor: EditorViewComponent): dom.Element =
  if editor.isNil or editor.monacoEditor.isNil:
    return nil
  cast[dom.Element](editor.monacoEditor.toJs.getDomNode())

proc modeName(mode: OmniscienceDisplayMode): string =
  case mode
  of odmDefault: "default"
  of odmInline: "inline"
  of odmTimeline: "timeline"

proc markEditorMode(editor: EditorViewComponent; opts: OmniscienceEditorOptions) =
  let node = editor.editorDomNode()
  if node.isNil:
    return
  node.setAttribute(cstring"data-omniscience-mode", cstring(modeName(opts.displayMode)))
  node.setAttribute(cstring"data-flow-filter", cstring(
    case opts.valueFilter
    of fvdfBefore: "before"
    of fvdfAfter: "after"
    of fvdfBeforeAndAfter: "both"))
  node.setAttribute(cstring"data-label-alignment", cstring(
    if opts.labelAlignment == olaAlignedColumn: "aligned-column" else: "after-code"))

proc clearOverlay(editor: EditorViewComponent; overlay: EditorOmniOverlay) =
  let ed = editor.monacoEditor
  if not ed.isNil:
    for widget in overlay.widgets:
      ed.udRemoveContentWidget(widget)
    for zone in overlay.zones:
      ed.udRemoveViewZone(zone)
    if not overlay.inlineDecos.isNil:
      overlay.inlineDecos.udCollectionSet(newSeq[JsObject]().toJs)
  overlay.widgets = @[]
  overlay.zones = @[]
  overlay.signature = ""

proc overlayFor(editor: EditorViewComponent): EditorOmniOverlay =
  let key = editorInstanceOmniKey(editor)
  if not editorOmniOverlays.hasKey(key):
    editorOmniOverlays[key] = EditorOmniOverlay()
  editorOmniOverlays[key]

proc modelLines(editor: EditorViewComponent): seq[string] =
  let model = editor.monacoEditor.toJs.getModel()
  if model.isNil or model.isUndefined:
    return @[]
  let lines = model.getLinesContent()
  for i in 0 ..< lines.length.to(int):
    result.add($lines[i].to(cstring))

proc syncConnectorsSoon(overlay: EditorOmniOverlay; root: dom.Element) =
  ## Fit the Timeline's leaders to their labels, at most once a frame.
  if overlay.syncQueued or root.isNil:
    return
  overlay.syncQueued = true
  fdmRequestAnimFrame(proc() =
    overlay.syncQueued = false
    fdmSyncConnectorEndpoints(root, ConnectorLabelGapPx))

proc repaintEditorOmniscience*(editor: EditorViewComponent; force = false) =
  ## Draw Inline or Timeline for this editor's current values, or take the
  ## overlay away in Default.
  if editor.isNil or editor.monacoEditor.isNil:
    return
  let opts = editor.editorOmniscienceOptions()
  editor.markEditorMode(opts)
  let overlay = editor.overlayFor()
  let fc = editor.flow
  if opts.displayMode == odmDefault or fc.isNil or fc.flow.isNil or
     not fc.flowIsLive:
    if overlay.widgets.len > 0 or overlay.zones.len > 0 or overlay.signature.len > 0:
      editor.clearOverlay(overlay)
    return

  var selected: seq[tuple[loopIndex: int, iteration: int]] = @[]
  var iterKey = ""
  for loopIndex, state in fc.loopStates:
    if not state.isNil:
      selected.add((loopIndex: loopIndex, iteration: state.activeIteration))
      iterKey.add($loopIndex & ":" & $state.activeIteration & ",")
  let ed = editor.monacoEditor
  let fontSize = if editor.data.isNil or editor.data.ui.isNil: 14 else: editor.data.ui.fontSize
  let signature = [modeName(opts.displayMode), $opts.valueFilter,
                   $opts.labelAlignment, fc.flow.key, $fc.flow.rrTicks,
                   $fc.location.rrTicks, iterKey, $ed.udContentWidth(),
                   $fontSize, $fc.flow.steps.len].join("|")
  if not force and signature == overlay.signature:
    return
  editor.clearOverlay(overlay)

  let lines = editor.modelLines()
  let doc = wholeFileDocument(lines)
  let annotations = editorOmniscienceAnnotations(
    fc.flow[], fc.location.rrTicks, selected, sourceLines = lines)
  let root = editor.editorDomNode()
  let scope = 7000 + editorOmniInstanceId(editor)
  placeReviewOmniscience(
    ed, doc, annotations, scope, fontSize, opts,
    ReviewOmniscienceSink(
      bandLeft: proc(px: int) = discard,
      widget: proc(widget: JsObject) = overlay.widgets.add(widget),
      zone: proc(zoneId: int) = overlay.zones.add(zoneId),
      inlineDecos: proc(decs: seq[JsObject]) =
        if overlay.inlineDecos.isNil:
          overlay.inlineDecos = ed.udCreateDecorationsCollection(decs.toJs)
        else:
          overlay.inlineDecos.udCollectionSet(decs.toJs)),
    rootEl = root,
    onSelectLoopIter = proc(loopIndex, iteration: int) =
      let live = editor.flow
      if live.isNil or live.flow.isNil or loopIndex <= 0 or
         loopIndex >= live.flow.loops.len:
        return
      # What Default's loop arrows do: show the pass and move the debugger
      # to its first statement; the flow then reloads and this redraws.
      live.selectLoopPass(loopIndex, iteration))
  overlay.signature = signature

  if opts.displayMode == odmTimeline and overlay.scrollHook.isNil:
    overlay.scrollHook = fdmOnDidScrollChange(ed, proc() =
      if editor.editorOmniscienceOptions().displayMode == odmTimeline:
        overlay.syncConnectorsSoon(editor.editorDomNode()))

proc setEditorOmniscienceOptions*(editor: EditorViewComponent;
                                  opts: OmniscienceEditorOptions) =
  ## The menu's choice for this editor, drawn at once.
  editorOmniOptions[editorInstanceOmniKey(editor)] = opts
  editor.repaintEditorOmniscience(force = true)

flowValuesRenderedHook = proc(fc: FlowComponent) =
  if not fc.isNil and not fc.editorUI.isNil and fc.editorUI.flow == fc:
    fc.editorUI.repaintEditorOmniscience()
