## The review's diff editor: Monaco's inline diff editor over a reviewed
## file, with the review's decorations, and the Monaco bindings the value
## band beside the changed lines is drawn with (the recorded values Deep
## Review shows; ``ui/review_omniscience_overlay.placeReviewOmniscience``
## draws it).
##
## This is the half of ``ui/unified_diff.nim`` that needs nothing of the
## application: no ``Data``, no layout, no session. It takes Monaco editors
## and a ``DiffDocument``, and draws. The diff tab
## (``UnifiedDiffComponent``) drives it from the active review, and the
## StoryBook bundle (``storybook_components.nim``), which has no ``Data``,
## drives it from a story's review, so the two draw a review's file with one
## implementation: the same editor options and the same decorations.
##
## Monaco's diff editor API:
## https://microsoft.github.io/monaco-editor/typedoc/functions/editor.createDiffEditor.html

when not defined(js):
  {.error: "review_diff_editor.nim requires the JS backend".}

import std/[dom, jsffi]
import ../lib/monaco_lib
import ../viewmodel/viewmodels/[diff_document, review_flow_overlay, vcs_vm]
from ./shared_editor import ScrollbarPx, HScrollbarPx
from ../../common/flow_condition_types import isConditionMarkClass

# ---------------------------------------------------------------------------
# Monaco FFI
# ---------------------------------------------------------------------------

proc udCreateDiffEditor*(divId: cstring, options: JsObject): js
  {.importjs: "monaco.editor.createDiffEditor(document.getElementById(#), #)".}
  ## UD-1: the unified diff is Monaco's own diff editor in inline mode.
  ##
  ## The binding already existed (`lib/monaco_lib.nim`'s `createDiffEditor`,
  ## used by `ui/agent_activity.nim`); this is the same call reached the same
  ## way the rest of this module reaches Monaco, by element id rather than by
  ## the `MonacoEditorOptions` object, because the option set a diff editor
  ## takes (`renderSideBySide`, `hideUnchangedRegions`, `diffAlgorithm`,
  ## `experimental.useTrueInlineView`) is wider than that record describes.

proc udCreateModel*(value: cstring, language: cstring): js
  {.importjs: "monaco.editor.createModel(#, #)".}
  ## A real model with a real language, which is the whole point of UD-1: a
  ## tokenizer runs over it.

proc udDisposeModel*(model: js)
  {.importjs: "(function(m) { if (m) { m.dispose(); } })(#)".}

proc udSetDiffModel*(editor: js, original: js, modified: js)
  {.importjs: "#.setModel({ original: #, modified: # })".}

proc udDiffModifiedEditor*(editor: js): MonacoEditor
  {.importjs: "#.getModifiedEditor()".}

proc udDiffOriginalEditor*(editor: js): MonacoEditor
  {.importjs: "#.getOriginalEditor()".}

proc udDisposeDiffEditor*(editor: js)
  {.importjs: "(function(e) { if (e) { e.dispose(); } })(#)".}

proc udCreateDecorationsCollection*(editor: MonacoEditor, decorations: js): js
  {.importjs: "#.createDecorationsCollection(#)".}

proc udCollectionSet*(collection: js, decorations: js)
  {.importjs: "#.set(#)".}

proc udSetValue*(editor: MonacoEditor, value: cstring)
  {.importjs: """
  (function(editor, value) {
    var model = editor.getModel();
    // `setValue` on an unchanged value still resets the undo stack and
    // re-runs the tokenizer over the whole document; on a diff editor it also
    // forces a full re-diff of both sides. Expansion re-publishes both models
    // on every click, and only one of them usually changes.
    if (model && model.getValue() !== value) { model.setValue(value); }
  })(#, #)"""}

proc udForceTokenization*(model: js, maxLines: int) {.importjs: """
  (function(model, maxLines) {
    if (!model || typeof model.getLineCount !== 'function') { return; }
    var count = model.getLineCount() | 0;
    if (count <= 0) { return; }
    var upTo = count > maxLines ? maxLines : count;
    // `model.tokenization` is where monaco-editor 0.54 keeps it; the bare
    // `model.forceTokenization` is the older spelling. Neither is guaranteed
    // by `monaco.d.ts`, so a build without either must degrade to the
    // untokenized deleted lines rather than throw during a tab mount.
    var owner = (model.tokenization && typeof model.tokenization.forceTokenization === 'function')
      ? model.tokenization
      : (typeof model.forceTokenization === 'function' ? model : null);
    if (!owner) {
      console.warn('unified diff: this Monaco has no forceTokenization; ' +
                   'deleted lines will render without syntax tokens');
      return;
    }
    try {
      owner.forceTokenization(upTo);
    } catch (err) {
      console.warn('unified diff: forcing tokenization of the original model failed', err);
    }
  })(#, #)""".}
  ## Tokenize the ORIGINAL model up front, so the deleted lines are coloured.
  ##
  ## Monaco's inline diff draws each deletion as a `view-lines line-delete`
  ## view zone, and it builds that zone from the ORIGINAL model's tokens —
  ## `oe.originalRange.mapToLineArray(n => Ae.tokenization.getLineTokens(n))`
  ## in the shipped bundle. `getLineTokens` returns whatever tokenization has
  ## already reached; it does not ask for any.
  ##
  ## And nothing ever asks. Tokenization is driven by what is RENDERED, and in
  ## an inline diff the original editor is a few-pixel gutter strip that never
  ## renders a line of text — so every deleted line came back as one `mtk1`
  ## run, whatever language the model was created with. UD-1 measured exactly
  ## that and recorded `experimental.useTrueInlineView` as the only known fix;
  ## it is not, and that option was never really a fix for this, because it
  ## also merges each deletion and its replacement into one line, which is a UX
  ## decision rather than a rendering one — and it would have removed the
  ## before/after pair the `diff-intraline` view exists to show.
  ##
  ## Capped, because this is synchronous work proportional to the file. A diff
  ## whose old side is longer than the cap keeps flat deleted lines past it,
  ## which is the pre-existing behaviour rather than a new failure.

proc udRebuildDeletedLineZones*(diffEditor: js) {.importjs: """
  (function(e) {
    if (!e || typeof e.updateOptions !== 'function') { return; }
    try {
      // Toggled and restored in the SAME synchronous block, so the option ends
      // where `initEditor` set it and no diff is ever computed under the other
      // value — what the pair does is invalidate the computation that builds
      // the zones, which is the only public way in.
      //
      // `ignoreTrimWhitespace` and not `renderIndicators`: both were tried in
      // the running product and only this one rebuilds the zones. The zones
      // are rebuilt when the DIFF result changes, not when a rendering option
      // does, so an option the diff does not depend on invalidates nothing.
      e.updateOptions({ ignoreTrimWhitespace: true });
      e.updateOptions({ ignoreTrimWhitespace: false });
    } catch (err) {
      console.warn('unified diff: could not rebuild the deleted-line zones', err);
    }
  })(#)""".}
  ## Rebuild the deleted lines' view zones, so they pick up the tokens.
  ##
  ## Monaco builds each zone ONCE, out of whatever `getLineTokens` answers at
  ## that instant, and never rebuilds it when tokenization catches up — there
  ## is no `onDidChangeTokens` path into that computation. Measured in the
  ## running product, and the measurement is what this pair of calls is for:
  ## the original model's line 4 (`  let y = x * 2;`) reports nine tokens with
  ## foregrounds `[1,23,1,25,1,25,1,34,25]`, and the zone rendered from it
  ## carries a single `mtk1` run. Forcing the tokenization earlier does not
  ## help — it is already done by then; forcing the ZONE to be rebuilt does,
  ## and turns the same line into `mtk1 mtk23 mtk25 mtk34 mtk17`.
  ##
  ## Scheduled rather than run inline, and re-checked rather than fired once:
  ## the invalidation only helps once a zone EXISTS to be rebuilt, and the diff
  ## is computed off the main thread, so "one macrotask later" is a guess. See
  ## `scheduleDeletedLineTokens`.

proc udDeletedLineTokenClasses*(hostId: cstring): int {.importjs: """
  (function(hostId) {
    var host = document.getElementById(hostId);
    if (!host) { return -1; }
    var zones = host.querySelectorAll('.view-lines.line-delete');
    if (zones.length === 0) { return -1; }
    var seen = {};
    var count = 0;
    zones.forEach(function(zone) {
      zone.querySelectorAll("span[class^='mtk']").forEach(function(span) {
        var m = /\bmtk\d+\b/.exec(span.className);
        if (m && !seen[m[0]]) { seen[m[0]] = true; count += 1; }
      });
    });
    return count;
  })(#)""".}
  ## How many distinct `mtk<n>` token classes the deleted lines carry, or `-1`
  ## when there is no deleted line to ask about.
  ##
  ## `1` is Monaco's "I have no tokens for these" answer and is what the defect
  ## looks like; `-1` is a diff with no deletion in it, which is not a defect
  ## and must not be retried forever.

const DiffTokenizeLineLimit* = 5000
  ## How far `udForceTokenization` will tokenize an original model in one go.
  ##
  ## Whole-file models (UD-2) mean this is the file's length, not a hunk's, so
  ## it needs a ceiling. 5000 lines of a Monarch grammar is a few milliseconds;
  ## the largest file in the review corpora is two orders of magnitude under
  ## it, and a reviewer scrolling a 5000-line diff has other problems.

proc udUpdateOptions*(editor: MonacoEditor, options: JsObject)
  {.importjs: "#.updateOptions(#)".}

proc udUpdateDiffOptions*(diffEditor: js, options: JsObject)
  {.importjs: "(function(e, o) { if (e) { e.updateOptions(o); } })(#, #)".}
  ## Options on the DIFF editor rather than on one of its two code editors —
  ## `hideUnchangedRegions` is the diff's, not a code editor's.

proc udOnMouseDown*(editor: MonacoEditor, handler: proc(e: js))
  {.importjs: "#.onMouseDown(#)".}

proc udHiddenLineSet*(editor: MonacoEditor; diffEditor: js = nil): JsObject {.importjs: """
  (function(e, de) {
    var hidden = {};
    var markRange = function(s, end) {
      s = s | 0; end = end | 0;
      for (var ln = s; ln <= end; ln++) {
        if (ln > 0) hidden[ln] = true;
      }
    };
    try {
      var vm = e && (typeof e._getViewModel === 'function' ? e._getViewModel() : (e._modelData && e._modelData.viewModel));
      var areas = null;
      if (e && typeof e.getHiddenAreas === 'function') {
        areas = e.getHiddenAreas();
      } else if (vm && typeof vm.getHiddenAreas === 'function') {
        areas = vm.getHiddenAreas();
      }
      if (Array.isArray(areas)) {
        for (var i = 0; i < areas.length; i++) {
          var r = areas[i];
          if (r) markRange(r.startLineNumber, r.endLineNumber);
        }
      }
    } catch (err) {}
    try {
      var model = de && de._diffModel && de._diffModel.get && de._diffModel.get();
      var regions = model && model.unchangedRegions && model.unchangedRegions.get();
      if (Array.isArray(regions)) {
        for (var j = 0; j < regions.length; j++) {
          var reg = regions[j];
          if (!reg) continue;
          var top = (reg.visibleLineCountTop && typeof reg.visibleLineCountTop.get === 'function') ? reg.visibleLineCountTop.get() : 0;
          var bot = (reg.visibleLineCountBottom && typeof reg.visibleLineCountBottom.get === 'function') ? reg.visibleLineCountBottom.get() : 0;
          var hiddenCount = (reg.lineCount | 0) - (top | 0) - (bot | 0);
          if (hiddenCount > 0 && typeof reg.modifiedLineNumber === 'number') {
            var s = (reg.modifiedLineNumber | 0) + (top | 0);
            markRange(s, s + hiddenCount - 1);
          }
        }
      }
    } catch (err) {}
    return hidden;
  })(#, #)""".}

proc udIsLineHidden*(hiddenSet: JsObject; line: int): bool
  {.importjs: "((h, l) => Boolean(h && h[l]))(#, #)".}

proc udHiddenLineKey*(hiddenSet: JsObject): cstring {.importjs: """
  (function(h) {
    if (!h) return '';
    return Object.keys(h).sort(function(a, b) { return Number(a) - Number(b); }).join(',');
  })(#)""".}
  ## Canonical stable string for a hidden-line set so `onDidUpdateDiff` events
  ## that do not change which lines are hidden (e.g. `udRebuildDeletedLineZones`
  ## toggling `ignoreTrimWhitespace`) do not trigger redundant ViewZone rebuilds.

proc udOnDidChangeHiddenAreas*(editor: MonacoEditor; diffEditor: js; handler: proc()) {.importjs: """
  (function(e, de, cb) {
    try {
      if (e && typeof e.onDidChangeHiddenAreas === 'function') {
        e.onDidChangeHiddenAreas(function() { cb(); });
      }
    } catch (err) {}
    try {
      if (de && typeof de.onDidUpdateDiff === 'function') {
        de.onDidUpdateDiff(function() { cb(); });
      }
    } catch (err) {}
  })(#, #, #)""".}

proc udOnFirstDiffReady*(diffEditor: js; fallbackMs: int; handler: proc()) {.importjs: """
  (function(de, fallbackMs, cb) {
    var fired = false;
    var disp = null;
    var timer = null;
    var run = function() {
      if (fired) return;
      fired = true;
      if (timer !== null) { clearTimeout(timer); timer = null; }
      if (disp && typeof disp.dispose === 'function') {
        try { disp.dispose(); } catch (_) {}
        disp = null;
      }
      cb();
    };
    try {
      if (de && typeof de.onDidUpdateDiff === 'function') {
        disp = de.onDidUpdateDiff(function() { run(); });
      }
    } catch (_) {}
    timer = setTimeout(run, fallbackMs > 0 ? fallbackMs : 400);
  })(#, #, #)""".}
  ## Fires `handler` once as soon as Monaco's diff worker finishes its initial
  ## diff computation (unchanged regions collapsed + deleted-line zones placed),
  ## or after `fallbackMs` for empty/identical diffs where `onDidUpdateDiff` may
  ## not fire asynchronously.

proc udSetHostOpacity*(el: dom.Element; opacity: cstring) {.importjs: """
  (function(el, op) {
    if (el && el.style) { el.style.opacity = op; }
  })(#, #)""".}

proc udScrollTop*(editor: MonacoEditor): int
  {.importjs: "#.getScrollTop()".}

proc udSetScrollTop*(editor: MonacoEditor, top: int)
  {.importjs: "#.setScrollTop(#)".}

# Monaco's mouse event carries `target.position` only when the pointer is over
# content (it is absent over the scrollbar, the overview ruler and past the
# last line), so every read below is guarded on the JS side rather than
# through Nim's `isNil`, which does not describe `undefined`.
proc udMouseLine*(e: js): int
  {.importjs: """(function(e) {
    return (e && e.target && e.target.position) ? e.target.position.lineNumber : 0;
  })(#)""".}
proc udMouseShift*(e: js): bool
  {.importjs: "(function(e) { return !!(e && e.event && e.event.shiftKey); })(#)".}
proc udMouseCtrl*(e: js): bool
  {.importjs: """(function(e) {
    return !!(e && e.event && (e.event.ctrlKey || e.event.metaKey));
  })(#)""".}

proc udAddViewZone*(editor: MonacoEditor, zone: js): int {.importjs: """
  (function(editor, zone) {
    var id = null;
    editor.changeViewZones(function(accessor) { id = accessor.addZone(zone); });
    return id;
  })(#, #)""".}
  ## Monaco's view zones can only be mutated inside a `changeViewZones`
  ## transaction, which is why this is a wrapper rather than a direct call.
  ## Identical in shape to `ui/flow.nim`'s `addMonacoViewZone`, which is what
  ## renders the loop iteration slider — §7 asks for the same mechanism, so it
  ## is the same call.

proc udRemoveViewZone*(editor: MonacoEditor, zoneId: int) {.importjs: """
  (function(editor, id) {
    editor.changeViewZones(function(accessor) { accessor.removeZone(id); });
  })(#, #)""".}

proc udReplaceViewZones*(editor: MonacoEditor; oldIds: seq[int];
                         zones: seq[JsObject]): seq[int] {.importjs: """
  (function(editor, oldIds, zones) {
    var added = [];
    if (!editor || typeof editor.changeViewZones !== 'function') return added;
    editor.changeViewZones(function(accessor) {
      if (oldIds) {
        for (var i = 0; i < oldIds.length; i++) {
          if (oldIds[i] !== null && oldIds[i] !== undefined) {
            try { accessor.removeZone(oldIds[i]); } catch (_) {}
          }
        }
      }
      if (zones) {
        for (var j = 0; j < zones.length; j++) {
          if (zones[j]) {
            added.push(accessor.addZone(zones[j]));
          }
        }
      }
    });
    return added;
  })(#, #, #)""".}
  ## Atomically remove old ViewZones and insert replacement ViewZones inside a
  ## single `changeViewZones` transaction so selectors never flash out for a frame.

proc udLineNumberFn*(labels: seq[cstring]): js
  {.importjs: """(function(labels) {
    return function(n) {
      return (n >= 1 && n <= labels.length) ? labels[n - 1] : '';
    };
  })(#)""".}
  ## Monaco's ``lineNumbers`` option accepts a callback returning the label for
  ## a model line.  That is how one gutter carries the two columns the DOM
  ## renderer drew side by side (``deepreview-unified-gutter-old`` / ``-new``);
  ## the labels themselves are built by ``diff_document.lineNumberLabels``.


proc monacoDecorations*(doc: DiffDocument;
                       selected: openArray[(int, int)]): seq[JsObject] =
  ## Turn the pure decorations into Monaco descriptors.  One per line, whole
  ## line, with the `+` / `-` marker in the line-decorations lane.
  result = @[]
  for decoration in decorationsFor(doc, selected):
    # Read EVERY field this descriptor needs into a local *before* building it.
    #
    # `js{...}` closes over every expression it is given, and `items` over the
    # `seq[DiffDecoration]` `decorationsFor` returns yields `lent
    # DiffDecoration` — a borrowed view of an element of a temporary seq.
    # Capturing that view in a closure that outlives the loop iteration is
    # exactly the lifetime error the compiler refuses ("'decoration' is of
    # type <lent DiffDecoration> which cannot be captured"), and it refuses it
    # on the JavaScript backend, where this proc actually runs.  Copying the
    # scalars out first means the closure captures owned values, which is what
    # it needs: the descriptor is handed to Monaco and kept, while the seq
    # backing `decoration` is gone by the time this proc returns.
    #
    # `marginClass` is here because it was NOT, and one missed field is enough:
    # the rule is per-EXPRESSION, so hoisting four of five left the fifth
    # reading `decoration` inside the closure and `nix build .#codetracer` died
    # compiling `ui.js` at the `marginClassName:` line — the same diagnostic the
    # paragraph above describes, from the one site it did not cover. Anything
    # added to this descriptor must be read into a local here too.
    let
      lineNumber = decoration.line
      lineClass = cstring(decoration.className)
      gutterClass = cstring(decoration.gutterClassName)
      lineNumberClass = cstring(decoration.lineNumberClassName)
      marginClass = cstring(decoration.marginClassName)
      labelClass = cstring(decoration.inlineClassName)
    result.add(js{
      range: js{
        startLineNumber: lineNumber,
        startColumn: 1,
        endLineNumber: lineNumber,
        endColumn: 1
      },
      options: js{
        isWholeLine: true,
        className: lineClass,
        linesDecorationsClassName: gutterClass,
        # Colours the `+` / `-` the gutter LABEL carries since UD-1.
        lineNumberClassName: lineNumberClass,
        # Paints the margin as well as the content, so the `@@` divider is a
        # full-bleed separator sharing its left edge with a collapsed region's
        # band. Empty on every other kind — see `diff_document.marginClassFor`.
        marginClassName: marginClass,
        # The `@@` divider's text set as a label, not code; empty on every
        # other kind — see `diff_document.DiffHunkHeaderLabelClass`.
        inlineClassName: labelClass
      }
    })

proc monacoFlowDecorations*(decorations: seq[ReviewFlowDecoration]):
    seq[JsObject] =
  ## The standard Omniscience appearance: an *inline* class over the line's
  ## text, or over exact 1-based columns when `startColumn`/`endColumn` are
  ## specified (for per-condition `.flow-cond-true` / `.flow-cond-false` /
  ## `.flow-cond-skipped` highlights), matching `editor.nim`'s
  ## `toDeltaDecorations` (`isWholeLine: false`).
  result = @[]
  for decoration in decorations:
    # Owned copies before the descriptor — see `monacoDecorations` above for
    # why a `lent` loop variable cannot cross into a `js{...}` closure.
    let
      lineNumber = decoration.modelLine
      startCol = if decoration.startColumn > 0: decoration.startColumn else: 1
      endCol =
        if decoration.startColumn > 0 and decoration.endColumn > decoration.startColumn:
          decoration.endColumn
        else:
          100000
      inlineClass = cstring(decoration.inlineClassName)
      range = js{
        startLineNumber: lineNumber,
        startColumn: startCol,
        endLineNumber: lineNumber,
        endColumn: endCol
      }
    # The green / red behind an evaluated condition goes on as Monaco's
    # `className`, not `inlineClassName`: Monaco puts an inline class on every
    # syntax-coloured piece of the range (`target`, ` !==`, ` null`), each with
    # its own corners, which read as borders between the words (Nikolay,
    # 2026-12-14). A `className` range is ONE box in the layer behind the text
    # (`.cdr.flow-cond-*`, flow.styl), as the desktop editor draws it.
    # `flow-cond-skipped` and the line classes stay inline: they fade the text.
    if isConditionMarkClass(decoration.inlineClassName):
      result.add(js{
        range: range,
        options: js{isWholeLine: false, className: inlineClass}
      })
    else:
      result.add(js{
        range: range,
        options: js{isWholeLine: false, inlineClassName: inlineClass}
      })

# ---------------------------------------------------------------------------
# The parallel value band (UD-3)
# ---------------------------------------------------------------------------
#
#   "Keep the standard CodeTracer Omniscience appearance, produced by the same
#    code path as normal debugging […] Inline variable values MUST NOT be
#    rendered as text comments."  — DeepReview-GUI.md §4.4
#
# RV-5 met the "not a comment" half with Monaco *injected text* carrying the
# debugger's class names. UD-3 replaces it, because injected text cannot be the
# debugger's surface in the two ways that matter:
#
#   * it starts where the code line happens to END, so the values are a ragged
#     trailing strip rather than the aligned columns the flow view draws — and
#     a strip that starts further right is a strip that is cut off sooner,
#     which is the clipping every UD-1 and UD-2 reviewer reported;
#   * it is a flat run of spans, so a loop's several passes cannot be laid out
#     side by side at all. RV-5 therefore showed ONE pass and made the loop
#     control the only way to see the others.
#
# What replaced it is the parallel arrangement: one Monaco **content widget**
# per annotated line, anchored at ONE `left` offset for every line, past the
# longest line of the document, with one column per recorded pass. It is drawn
# by `ui/review_omniscience_overlay.placeReviewOmniscience`, with the bindings
# below. (The debugger's own builder of this row, `ui/flow.renderFlow`, had no
# call site and was removed.)

proc udAddContentWidget*(editor: MonacoEditor, widget: js)
  {.importjs: "#.addContentWidget(#)".}

proc udRemoveContentWidget*(editor: MonacoEditor, widget: js)
  {.importjs: "#.removeContentWidget(#)".}

proc udContentWidget*(id: cstring, dom: Node, line: int): js {.importjs: """
  (function(id, dom, line) {
    return {
      getId: function() { return id; },
      getDomNode: function() { return dom; },
      getPosition: function() {
        // `0` is `ContentWidgetPositionPreference.EXACT`.
        return { position: { lineNumber: line, column: 1 }, preference: [0] };
      }
    };
  })(#, #, #)""".}
  ## A Monaco content widget, built in JS rather than as a Nim `js{}` literal
  ## of closures.
  ##
  ## This is not stylistic. A `js{ getId: (proc: cstring = widgetId) }` inside a
  ## LOOP closes over a variable Nim's JS backend hoists to the enclosing
  ## function, so every widget of the pass reports the LAST id. Monaco keys
  ## `_contentWidgets` by `getId()`, so adding N of them overwrote one map entry
  ## N times while appending N nodes — and `removeContentWidget` then removed
  ## exactly one of them. Measured: after stepping the invocation selector once,
  ## 9 bands on screen became 16, the previous call's values still beside the
  ## new call's. The JS-level factory gives each widget its own closure.

proc udContentWidth*(editor: MonacoEditor): int {.importjs: """
  (function(e) {
    var info = e.getLayoutInfo ? e.getLayoutInfo() : null;
    return info ? (info.contentWidth | 0) : 0;
  })(#)""".}
  ## The editor's content area in pixels, minimap and rulers excluded. Read
  ## through `getLayoutInfo()` rather than the cached `config.layoutInfo` that
  ## `FlowComponent` uses, because a diff tab has no `EditorViewComponent` to
  ## refresh that cache on resize.

proc udMaxLineOffset*(editor: MonacoEditor, lines: seq[int]): int {.importjs: """
  (function(e, lines) {
    var model = e.getModel();
    if (!model || !lines || lines.length === 0) { return 0; }
    var count = model.getLineCount();
    var cw = 8.4;
    try {
      var fontInfo = e.getOption && typeof monaco !== 'undefined' && monaco.editor && monaco.editor.EditorOption
        ? e.getOption(monaco.editor.EditorOption.fontInfo)
        : null;
      if (fontInfo && fontInfo.typicalHalfwidthCharacterWidth > 0) {
        cw = fontInfo.typicalHalfwidthCharacterWidth;
      }
    } catch (_) {}
    var tabSize = 4;
    try {
      var mOpts = typeof model.getOptions === 'function' ? model.getOptions() : null;
      if (mOpts && mOpts.tabSize > 0) tabSize = mOpts.tabSize;
    } catch (_) {}
    var best = 0;
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i];
      if (line < 1 || line > count) { continue; }
      // Monaco's own measurement when the line is in the viewport; exact
      // visual-column fallback when the line is virtualized off-screen
      // (e.g. a second hunk below the fold, where getOffsetForColumn returns -1).
      var maxCol = model.getLineMaxColumn(line);
      var offset = e.getOffsetForColumn(line, maxCol);
      if (!(offset > 0) && maxCol > 1) {
        var lineText = typeof model.getLineContent === 'function' ? (model.getLineContent(line) || '') : '';
        var visCol = 0;
        var limit = Math.min(maxCol - 1, lineText.length);
        for (var ci = 0; ci < limit; ci++) {
          if (lineText.charCodeAt(ci) === 9) {
            visCol += tabSize - (visCol % tabSize);
          } else {
            visCol += 1;
          }
        }
        offset = visCol * cw;
      }
      if (offset > best) { best = offset; }
    }
    return best | 0;
  })(#, #)""".}
  ## The pixel offset of the end of the widest of `lines`.
  ##
  ## This is `FlowComponent.maxFlowLineWidth`: `recalculateMaxFlowLineWidth`
  ## computes exactly this maximum, and over exactly this set — the lines that
  ## carry flow (`for position, _ in flow.positionStepCounts`), not every line
  ## of the file. Restated here rather than reused because that proc is a
  ## method on a component a review has none of (RV-5 judgement call 3); the
  ## arithmetic, which is the part that decides where the values appear, is
  ## identical.

proc udCharWidth*(editor: MonacoEditor): float {.importjs: """
  (function(e) {
    var model = e.getModel();
    if (!model || model.getLineCount() < 1) { return 0; }
    // Column 11 rather than 2, so a single measurement is averaged over ten
    // characters and a sub-pixel advance does not round to zero.
    var column = model.getLineMaxColumn(1);
    if (column < 11) { return 0; }
    var offset = e.getOffsetForColumn(1, 11) - e.getOffsetForColumn(1, 1);
    return offset > 0 ? offset / 10 : 0;
  })(#)""".}
  ## The width of one character of the editor's font, or 0 when it cannot be
  ## measured yet.


proc reviewCharWidthPx*(editor: MonacoEditor; fontSize: int): float =
  ## One character of the editor's font, in pixels.
  ##
  ## Measured off the editor when it can be — `getOffsetForColumn` on a real
  ## line is Monaco's own answer and is right for the font in force — and
  ## estimated from the configured size otherwise, which is only ever the case
  ## before the first layout.
  ## `fontSize` is the configured size the estimate is made from.
  result = float(max(fontSize, 8)) * 0.62
  if editor.isNil:
    return
  let measured = editor.udCharWidth()
  if measured > 0.0:
    result = measured

# ---------------------------------------------------------------------------
# The editor
# ---------------------------------------------------------------------------

proc reviewDiffEditorOptions*(theme: cstring; contextLineCount, fontSize: int;
                              fontFamily: cstring): JsObject =
  ## The options a review's diff editor is created with
  ## (`monaco.editor.createDiffEditor`): Monaco's diff editor in its inline
  ## layout, read-only, collapsing the unchanged regions to
  ## `contextLineCount` lines around each change
  ## (`diff_document.diffContextLineCount`).
  js{
    # UD-1: the unified view is Monaco's diff editor with the side-by-side
    # layout turned off.  Everything the old synthetic document could not do
    # follows from the editor now owning both revisions:
    #   * a tokenizer runs, because each model has a real language;
    #   * the intra-line marking is computed, because there is a before and an
    #     after to compare.
    renderSideBySide: false,
    # ... and stays off.  Monaco otherwise silently switches to the two-pane
    # layout whenever the tab is wider than `renderSideBySideInlineBreakpoint`,
    # which would make the view's identity depend on the window size.
    useInlineViewWhenSpaceIsLimited: false,
    # VCS-Panel.md requires `+` / `-` gutter markers, and there must be
    # exactly one set of them.  Ours are in the gutter LABEL since UD-1
    # (`diff_document.lineNumberLabels` emits `+42` / `-41` / ` 40`, coloured
    # by the `lineNumberClassName` decoration), because the line-decorations
    # lane they used to live in does not fit in the inline diff's original
    # editor — see `applyGutterOptions`.  Monaco's own indicators are
    # therefore turned off rather than stacked on top of them, which is what
    # put a codicon and a `+` in the same 12 pixels.
    renderIndicators: false,
    # Neither side is writable: DeepReview-GUI.md §5.1, "Keep the review
    # representation read-only by default", and a diff buffer has nowhere to
    # write back to.  `originalEditable` defaults to false; it is stated
    # because the *modified* side is the one `readOnly` covers.
    readOnly: true,
    originalEditable: false,
    domReadOnly: true,
    # The gutter's revert arrows and its context menu are write gestures.
    renderMarginRevertIcon: false,
    renderGutterMenu: false,
    # `advanced` is Monaco's current diffing algorithm and the one that
    # produces the word-level marking this milestone is about; `legacy` is
    # kept only for compatibility.
    diffAlgorithm: cstring"advanced",
    # Whitespace-only changes are changes in a code review.
    ignoreTrimWhitespace: false,
    # UD-2: the models are the whole file, and this is what decides which of
    # its lines are on screen.  It is the tab's ONLY notion of that window —
    # DR-R5's per-hunk slice was removed rather than kept beside it.
    #
    #   * `contextLineCount` is computed per document rather than fixed at
    #     three, because the `@@` divider is an unchanged line and three would
    #     collapse it out of sight behind the hunk's own context lines
    #     (`diff_document.diffContextLineCount` explains the arithmetic).
    #   * `revealLineCount` is `ContextExpandStep`, the same amount §4.2's
    #     button used to reveal, so a click, a drag-less press, a keypress and
    #     the menu's first item all move by one increment.
    hideUnchangedRegions: js{
      enabled: true,
      contextLineCount: contextLineCount,
      minimumLineCount: DiffMinimumLineCount,
      revealLineCount: ContextExpandStep
    },
    theme: theme,
    automaticLayout: true,
    folding: false,
    fontSize: fontSize,
    fontFamily: fontFamily,
    # The affordances a DOM diff could not offer, and the reason DR-R4 exists.
    #
    # `renderCharacters` and the column cap are UD-4's: a 52-line corpus fills
    # the whole minimap with block glyphs, and a reviewer read the result as
    # "a flat mid-grey ~#555 slab, far lighter than the #1e1e1e/#252526
    # palette … reads as a misplaced scrollbar". Character shapes break the
    # slab up into something that looks like the file it is a map of, and the
    # cap keeps the map from claiming width the code needs — this tab is ONE
    # PANE of a layout, not a window.
    minimap: js{
      enabled: true,
      renderCharacters: true,
      maxColumn: 60,
      showSlider: cstring"mouseover"
    },
    # ONE navigation rail on the right, not two.
    #
    # A diff editor draws its own overview ruler beside the code editor's, and
    # in the INLINE layout the two are redundant — the same change is marked
    # twice, at different x and, because the two rulers scale differently, at
    # different y. A reviewer measured exactly that: "two overview rulers side
    # by side in #484848 … the red and green mark for the *same* change sit at
    # different x and different y", and another read the pair as "two rails
    # where one is needed". The code editor's own ruler carries the diff
    # decorations' `overviewRuler` marks, so dropping the diff editor's loses
    # no information.
    renderOverviewRuler: false,
    contextmenu: true,
    renderLineHighlight: cstring"none",
    scrollBeyondLastLine: false,
    glyphMargin: false
  }

proc applyReviewDiffGutterOptions*(editor, originalEditor: MonacoEditor;
                                   labels, originalLabels: seq[cstring];
                                   width: int) =
  ## Give each side of the diff editor its own dual old/new gutter.
  ##
  ## Per side rather than once on the diff editor, because a diff editor's
  ## options are handed to both of its code editors and the two models are
  ## renumbered independently: one callback would label the deleted lines with
  ## the *modified* model's numbers, which is how a removed line ends up
  ## claiming the line number of whatever now stands in its place.
  ##
  ## The width is shared (``lineNumberColumnWidth``) so the two columns are the
  ## same size and read as one gutter rather than two.
  ##
  ## ``lineDecorationsWidth: 0`` on the ORIGINAL editor, with the `+` / `-`
  ## marker carried inside the label instead
  ## (``diff_document.lineNumberLabels``).  Monaco sizes the *original* editor
  ## of an inline diff from its ``lineNumbersMinChars`` alone — measured: 3
  ## characters produced a 29px strip around a 65px margin — so a decorations
  ## lane beside the numbers there is not clipped gracefully, it takes the
  ## numbers off screen with it, and a reviewer reported the deleted lines as
  ## unnumbered.
  ##
  ## The MODIFIED editor keeps a lane, and it is half of the gap between the
  ## last digit and the first glyph of the code.  Measured on the running
  ## product with the lane at zero: the label's glyphs ran ``292..317.7`` and
  ## the code started at ``321`` — 3.3px, under half a character, which every
  ## reviewer of every round has read as a collision ("`+ 7fn scale(`",
  ## "`10def format_row`").
  ##
  ## The OTHER half is the `padding-right` on `.line-numbers` in
  ## `styles/components/unified_diff.styl`, and the two are deliberately the
  ## same number.  The reason they need each other is written out there: a
  ## global rule makes `.line-numbers` span the whole margin, so the padding is
  ## what holds the digits off the code — but the padding only holds while the
  ## label still fits the box it shrinks, and the label is exactly
  ## ``lineNumbersMinChars`` characters.  This lane is what buys back the room
  ## the padding spends.  Change one and the other has to move with it.
  ##
  ## The lane draws nothing — ``.ct-diff-gutter-*::before`` is an empty
  ## `content` since UD-1 — so what it contributes is exactly its width.
  ## `width` is `diff_document.lineNumberColumnWidth` of the pair, and
  ## `labels` / `originalLabels` its `lineNumberLabels` for each side.
  # One character at the review's font size (the advance measures 8.57px):
  # enough that the digits and the code read as two columns, small enough that
  # the rail is not a third one.
  const ModifiedLineDecorationsWidth = 8
  # A few pixels above line 1.  UD-2's collapsed-region boundary is drawn by
  # Monaco with `transform: translateY(-10px)`, so a region that begins at the
  # file's first line has its upper drag handle *above* the editor's clipping
  # edge and is cut in half — measured, and reported by a design reviewer as
  # "a rule below but none above".  The padding is what gives that handle
  # somewhere to be.
  # `bottom` reserves the horizontal scrollbar's own height.
  #
  # Monaco draws that bar as an overlay at the bottom of the content, and with
  # `scrollBeyondLastLine: false` the last line is exactly there — so the
  # control that reveals a long line was drawn on top of it. Measured by a
  # reviewer of the view that exists to show this: "a horizontal scrollbar thumb
  # at the pane's bottom … it lies *on top of* the assert line, greying out
  # `assert(final_result == expected,`", and "only 15px of its 20px line height
  # is inside the pane". Twelve pixels of reserved space is the bar's 10px plus
  # a hairline either side.
  let padding = js{ top: 10, bottom: 12 }
  # The horizontal scrollbar, set on the CODE editor rather than on the diff
  # editor.
  #
  # `createDiffEditor` takes the code editors' options too, and most of them do
  # reach both sides — but `scrollbar` set there did not, measured: with
  # `scrollbar: { horizontal: "visible" }` in the diff editor's own option bag,
  # a reviewer of the resulting capture found "no horizontal scrollbar,
  # gradient, or `…` anywhere along the right edge", and the only right-edge
  # element was the VERTICAL slider. So it is applied here, where the option
  # unambiguously belongs to the editor that scrolls.
  #
  # `visible` and not the default `auto`: `auto` fades the bar out whenever the
  # pointer is elsewhere, which is the state a reader is in for all of the time
  # they spend reading. Every reviewer of every view has reported the shear —
  # "cut mid-glyph, no ellipsis, no fade, no visible scroll affordance" — and a
  # persistent bar is what VS Code's diff shows in the same place, so the
  # overflow becomes discoverable without inventing an affordance of our own.
  #
  # Sizes: the code editor's strips (Nikolay, 2026-12-18) — 12px on the right,
  # 14px along the bottom (`ScrollbarPx` / `HScrollbarPx`, shared_editor.nim;
  # the bottom was 10px here) — with the panels' 8px handle inside
  # (PANEL_SCROLLBAR_SIZE). The shared editor draws its handle from
  # text_editor.styl and ignores the slider sizes; Monaco's editor, under the
  # setting `sharedEditor: false`, uses them.
  let scrollbar = js{
    horizontal: cstring"visible",
    horizontalScrollbarSize: HScrollbarPx,
    horizontalSliderSize: 8,
    verticalScrollbarSize: ScrollbarPx,
    verticalSliderSize: 8,
    useShadows: true
  }
  editor.udUpdateOptions(js{
    lineNumbers: udLineNumberFn(labels),
    lineNumbersMinChars: width,
    lineDecorationsWidth: ModifiedLineDecorationsWidth,
    padding: padding,
    scrollbar: scrollbar
  })
  if not originalEditor.isNil:
    originalEditor.udUpdateOptions(js{
      lineNumbers: udLineNumberFn(originalLabels),
      lineNumbersMinChars: width,
      lineDecorationsWidth: 0,
      padding: padding
    })


type
  ReviewDiffEditorRefs* = tuple[diffEditor, originalModel: js]
    ## A diff editor and its original model, as their owner holds them now.

proc udModelIsDisposed*(model: js): bool {.importjs: """
  (function(m) {
    return !!(m && typeof m.isDisposed === 'function' && m.isDisposed());
  })(#)""".}
  ## Whether a Monaco text model has been disposed (`ITextModel.isDisposed`,
  ## https://microsoft.github.io/monaco-editor/typedoc/interfaces/editor.ITextModel.html#isDisposed).
  ## A model without the method answers `false`.

proc scheduleReviewDeletedLineTokens*(current: proc(): ReviewDiffEditorRefs;
                                      hostId: cstring; attempt: int) =
  ## Repaint the deleted lines with their syntax tokens, once they have any.
  ##
  ## ``current`` answers the diff editor and the original model their owner
  ## holds at the moment it is called, and it is called again on EVERY
  ## attempt. The attempts run for up to 3 s, and in that window the owner
  ## may dispose its editor (``unified_diff.resetEditor``) and create another
  ## (``initEditor``). An editor and a model captured at the first attempt
  ## would by then be disposed, and Monaco throws "Model is disposed!" from
  ## ``getLineCount`` on a disposed model, inside a timer where nothing
  ## catches it. Asking each time ends the chain when the owner holds
  ## nothing, and follows a re-created editor, as the diff tab did when it
  ## read ``self.diffEditor`` on each attempt. A model that is disposed but
  ## still held (an owner that disposes before it clears) ends it too.
  ##
  ## Three facts, all measured in the running product, force this shape:
  ##
  ##   1. Monaco builds each deleted line's view zone out of the ORIGINAL
  ##      model's tokens at the instant the diff first renders, and never
  ##      rebuilds it when tokenization catches up — `getLineTokens` is read
  ##      inside that computation, and nothing in it observes token changes.
  ##   2. So the tokens are not the problem and forcing them earlier does not
  ##      help. By the time a reader looks, the original model's line 4
  ##      (`  let y = x * 2;`) reports nine tokens with foregrounds
  ##      `[1,23,1,25,1,25,1,34,25]` — and the zone rendered from it is one
  ##      `mtk1` run.
  ##   3. Invalidating the diff rebuilds the zone, and the rebuilt zone is
  ##      coloured (`mtk1 mtk23 mtk25 mtk34 mtk17` on that same line).
  ##
  ## Hence: wait for a zone to exist, and repaint it only if it is monochrome.
  ## Bounded (20 tries ~150 ms apart), and self-verifying rather than fired
  ## blind — a nudge issued before the first render invalidates nothing, and a
  ## fixed point that keeps re-nudging would recompute the diff forever.
  const MaxAttempts = 20
  if attempt >= MaxAttempts or current.isNil:
    return
  let (diffEditor, originalModel) = current()
  if diffEditor.isNil or originalModel.isNil or originalModel.udModelIsDisposed():
    return
  let classes = udDeletedLineTokenClasses(hostId)
  if classes > 1:
    # Already coloured — either the repaint landed or this diff never needed
    # one. Either way there is nothing left to do and nothing to retry.
    return
  if classes == 1:
    originalModel.udForceTokenization(DiffTokenizeLineLimit)
    diffEditor.udRebuildDeletedLineZones()
  # `classes == -1` is "no deleted line has rendered yet", which is the normal
  # state for the first few frames and is also the permanent state of a diff
  # that only adds lines. The attempt budget is what tells the two apart
  # without having to ask which one this is.
  discard setTimeout(
    proc() = scheduleReviewDeletedLineTokens(current, hostId, attempt + 1),
    150)


# ---------------------------------------------------------------------------
# The document
# ---------------------------------------------------------------------------

proc reviewText[T](s: T): string =
  ## A dataset string as Nim text: the application's dataset carries
  ## `cstring`s, which may be nil, the native one `string`s.
  when T is cstring:
    if s.isNil: "" else: $s
  else:
    s

proc reviewDiffFileRow*[F](file: F; fileIndex: int;
                           sourceLines: seq[string]): VCSDiffFileRow =
  ## One reviewed file's hunks in the ViewModel's row shape
  ## (`VCSDiffFileRow`), which `diff_document.buildDiffPair` turns into the
  ## two model texts. `fileIndex` is the file's index in the review's files,
  ## the identity a hunk selection names; `sourceLines` the file's full text
  ## (`context_expansion.sourceTextLines` of its `sourceContent`), which the
  ## whole-file models are built from.
  var hunks: seq[VCSHunkRow] = @[]
  for hunk in file.diff.hunks:
    var lines: seq[VCSDiffLineRow] = @[]
    for line in hunk.lines:
      lines.add(VCSDiffLineRow(
        lineType: reviewText(line.`type`),
        content: reviewText(line.content),
        oldLine: line.oldLine,
        newLine: line.newLine))
    hunks.add(VCSHunkRow(
      oldStart: hunk.oldStart,
      oldCount: hunk.oldCount,
      newStart: hunk.newStart,
      newCount: hunk.newCount,
      lines: lines))
  VCSDiffFileRow(
    fileIndex: fileIndex,
    status: reviewText(file.diff.status),
    path: reviewText(file.path),
    additions: file.diff.linesAdded,
    deletions: file.diff.linesRemoved,
    hunks: hunks,
    sourceLines: sourceLines)

proc reviewDiffLineLabels*(pair: DiffPair):
    tuple[labels, originalLabels: seq[cstring]] =
  ## The dual old/new gutter labels of both models
  ## (`diff_document.lineNumberLabels`), for `applyReviewDiffGutterOptions`.
  # The NUMBER column's width; `lineNumberColumnWidth` adds the marker's
  # character on top of it for the option Monaco is given.
  let width = max(lineNumberWidth(pair.original), lineNumberWidth(pair.modified))
  for label in lineNumberLabels(pair.modified, dsModified, width):
    result.labels.add(cstring(label))
  for label in lineNumberLabels(pair.original, dsOriginal, width):
    result.originalLabels.add(cstring(label))
