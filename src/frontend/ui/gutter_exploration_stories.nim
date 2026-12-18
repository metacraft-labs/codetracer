## CodeTracer Gutter Options & Alternative Gutter Exploration Stories.
##
## Mounts three production-backed interactive stories inside IsoNim Editor /
## StoryBook using the real `SharedEditor` and real `Monaco` engines:
##   1. `gutter-exploration` / `shared`  — Interactive SharedEditor with live
##      knobs (`rail` | `nested` | `ide-full` | `compact`, Folding, Fold Icons,
##      VCS, Diagnostics) + click-any-line / preset pills to move the active
##      execution pointer across plain, breakpoint, conditional BP, tracepoint,
##      combined BP+TP, disabled BP, and error/quick-fix lines.
##   2. `gutter-exploration` / `monaco`  — Exact parity Monaco counterpart with
##      the same knobs and interactive execution-line switching.
##   3. `gutter-exploration` / `gallery` — Spacious 2×2 visual comparison board
##      showing Option A (Left Rail), Option B (Nested Pointer), Option C
##      (Full Modern IDE), and Option D (Compact Debugger) side-by-side with a
##      shared live execution-line switcher and single-row nested glyph matrix.

when not defined(js):
  {.error: "gutter_exploration_stories.nim requires the JS backend".}

import std/[dom, jsffi, strutils, tables]
import isonim/web/dom_api as isonim_dom

import ../lib/[gutter_icons, monaco_appearance]
from ../view_vocabulary/editor_dom_frame import DecoRequest
import ../view_vocabulary/editor_replay_classes
import ../viewmodel/viewmodels/[editor_chrome_settings, gutter_services_vm]
import ./[shared_editor, shared_editor_facade]

type
  GutterStoryHooks* = object
    whenMonacoLoaded*: proc(onReady: proc())
    whenFontsLoaded*: proc(fontSize: int; family: cstring; onReady: proc())
    storyAppTheme*: proc(): string
    setMonacoTheme*: proc(name: cstring)
    afterNextFrame*: proc(f: proc())

  GutterStorySettings = object
    style: GutterStyle
    folding: bool
    foldControls: FoldControlsMode
    showVcs: bool
    showDiagnostics: bool

const
  GutterDemoPath = "src/settlement_guard.nr"
  GutterDemoSource = """// Settlement invariant verifier & replay guard
pub struct VaultState {
    pub balance: Field,
    pub nonce: u64,
}

pub fn verify_transfer(vault: &mut VaultState, amount: Field) -> bool {
    let fee = compute_protocol_fee(amount);
    if amount == 0 {
        return false;
    }
    let total = amount + fee;
    assert(vault.balance as u64 >= total as u64);
    vault.balance -= total;
    vault.nonce += 1;
    true
}

fn compute_protocol_fee(amount: Field) -> Field {
    let bps: u64 = 25;
    ((amount as u64) * bps / 10_000) as Field
}"""

  # Compact 15-line version for the 2×2 Gallery so all lines fit with zero scrollbars
  GalleryDemoSource = """pub struct Vault {
    pub balance: u64,
    pub nonce: u64,
}
pub fn verify(v: &mut Vault, amt: u64) {
    let fee = protocol_fee(amt);
    if amt == 0 {
        return;
    }
    let total = amt + fee;
    assert(v.balance >= total);
    v.balance -= total;
    v.nonce += 1;
    emit_ok(v.nonce);
}"""

  # Real git HEAD baselines compared live by `VcsGutterService` (Myers diff).
  GutterDemoHeadBaseline = """// Settlement invariant verifier & replay guard
pub struct VaultState {
}

pub fn verify_transfer(vault: &mut VaultState, amount: u64) -> bool {
    let fee = compute_protocol_fee(amount);
    if amount == 0 {
        return false;
        // removed legacy zero-transfer audit hook
    }
    let total = amount;
    assert(vault.balance as u64 >= total as u64);
    true
}

fn compute_protocol_fee(amount: Field) -> Field {
    let bps: u64 = 25;
    ((amount as u64) * bps / 10_000) as Field
}"""

  GalleryDemoHeadBaseline = """pub struct Vault {
}
pub fn verify(v: &mut Vault, amt: Field) {
    let fee = protocol_fee(amt);
    if amt == 0 {
        return;
        // removed legacy guard
    }
    let total = amt;
    assert(v.balance >= total);
    emit_ok(v.nonce);
}"""

  DefaultExecLine = 12
  GalleryDefaultExecLine = 10

  # Exploration (22-line) debug marks seeded into `GutterServicesVM`
  DemoBreakpoints = [
    (7,  "gutter-glyph-tracepoint"),
    (9,  "gutter-glyph-breakpoint gutter-glyph-conditional"),
    (12, "gutter-glyph-breakpoint"),
    (14, "gutter-glyph-breakpoint-tracepoint"),
    (16, "gutter-glyph-breakpoint-disabled"),
  ]

  # Gallery (15-line) debug marks seeded into `GutterServicesVM`
  GalleryBreakpoints = [
    (5,  "gutter-glyph-tracepoint"),
    (7,  "gutter-glyph-breakpoint gutter-glyph-conditional"),
    (10, "gutter-glyph-breakpoint"),
    (12, "gutter-glyph-breakpoint-tracepoint"),
    (14, "gutter-glyph-breakpoint-disabled"),
  ]

  ExecPresets = [
    (8,  "L8 Plain",       dgkNone),
    (12, "L12 Breakpoint", dgkBreakpoint),
    (9,  "L9 Conditional", dgkBreakpointConditional),
    (7,  "L7 Tracepoint",  dgkTracepoint),
    (14, "L14 BP+TP",      dgkBreakpointTracepoint),
    (16, "L16 Disabled",   dgkBreakpointDisabled),
    (13, "L13 Error",      dgkNone),
  ]

  GalleryPresets = [
    (6,  "Plain",   dgkNone),
    (10, "BP",      dgkBreakpoint),
    (7,  "Cond",    dgkBreakpointConditional),
    (5,  "Trace",   dgkTracepoint),
    (12, "BP+TP",   dgkBreakpointTracepoint),
    (14, "Off",     dgkBreakpointDisabled),
  ]

proc gJsNew(): JsObject {.importjs: "({})@".}
proc gCreateMonaco(host: JsObject; opts: JsObject): JsObject {.importjs: "monaco.editor.create(#, #)".}
proc gSetHtml(el: dom.Element; html: cstring) {.importjs: "(#.innerHTML = #)".}
proc gIsLightTheme(): bool {.importjs: "(document.documentElement.dataset.codetracerTheme === 'light')".}

proc bindLineClick(el: dom.Element; ln: int; cb: proc(line: int)) =
  ## Dedicated proc scope so Nim's JS backend never shares a hoisted loop var
  ## across click closures.
  el.addEventListener("click", proc(ev: dom.Event) =
    cb(ln))

proc readRootAttr(attr, dflt: cstring): string =
  var v: cstring
  {.emit: [v, " = document.documentElement.getAttribute(", attr, ") || ", dflt, ";"].}
  $v

proc readGutterStorySettings(defaultStyle = gsNested): GutterStorySettings =
  let rawStyle = readRootAttr(cstring"data-ct-gutter-style", cstring($defaultStyle))
  let (okS, st) = parseGutterStyle(rawStyle)
  result.style = if okS: st else: defaultStyle
  let rawFold = readRootAttr(cstring"data-ct-folding", cstring"on")
  result.folding = rawFold != "off"
  let rawFoldVis = readRootAttr(cstring"data-ct-fold-controls", cstring"always")
  let (okF, fm) = parseFoldControlsMode(rawFoldVis)
  result.foldControls = if not result.folding: fcmNever elif okF: fm else: fcmAlways
  result.showVcs = readRootAttr(cstring"data-ct-gutter-git-changes", cstring"on") != "off"
  result.showDiagnostics = readRootAttr(cstring"data-ct-gutter-diagnostics", cstring"on") != "off"

proc observeStoryAttrs(cb: proc()): JsObject {.importjs: """
  (function(cb) {
    if (typeof MutationObserver === 'undefined') return null;
    var obs = new MutationObserver(function() { cb(); });
    obs.observe(document.documentElement, {
      attributes: true,
      attributeFilter: [
        'data-codetracer-theme',
        'data-ct-gutter-style',
        'data-ct-folding',
        'data-ct-fold-controls',
        'data-ct-gutter-git-changes',
        'data-ct-gutter-diagnostics'
      ]
    });
    return { dispose: function() { obs.disconnect(); } };
  })(#)""".}

proc disposeHandle(h: JsObject) {.importjs: "(function(h){ if (h && h.dispose) h.dispose(); })(#)".}

proc createStoryGutterVM(forGallery = false): GutterServicesVM =
  ## Build a real, live `GutterServicesVM` backed by `VcsGutterService`
  ## (comparing against the real HEAD baseline), `LspGutterService`
  ## (diagnostics + quick-fix code actions), and `FoldingGutterService`.
  let vm = createGutterServicesVM()
  let src = if forGallery: GalleryDemoSource else: GutterDemoSource
  let head = if forGallery: GalleryDemoHeadBaseline else: GutterDemoHeadBaseline
  vm.openDocument(GutterDemoPath, "file:///" & GutterDemoPath, src, 0'i64,
                  baselineText = head, hasBaseline = true)
  if forGallery:
    vm.setExecutionLine(GalleryDefaultExecLine)
    vm.setTracepoint(5)
    vm.setBreakpoint(7, enabled = true, conditional = true, condition = "amt > 0")
    vm.setBreakpoint(10, enabled = true)
    vm.setBreakpoint(12, enabled = true)
    vm.setTracepoint(12)
    vm.setBreakpoint(14, enabled = false)
    discard vm.lsp.applyPublishedDiagnostics(vm.uri, vm.documentVersion, [
      LspDiagnosticItem(line1: 6, col1: 5, endLine1: 6, endCol1: 30,
                        severity: ldsInformation, source: "noir-lsp",
                        message: "Inferred fee rate: 25 bps"),
      LspDiagnosticItem(line1: 7, col1: 8, endLine1: 7, endCol1: 16,
                        severity: ldsWarning, source: "noir-lsp",
                        message: "Zero-amount transfer short-circuits fee accounting"),
      LspDiagnosticItem(line1: 11, col1: 12, endLine1: 11, endCol1: 21,
                        severity: ldsError, source: "noir-lsp",
                        message: "Unchecked arithmetic overflow on vault balance")
    ])
    discard vm.lsp.applyCodeActions(vm.uri, vm.documentVersion, 10, [
      LspCodeActionItem(title: "Use checked_add(amt, fee)", kind: "quickfix",
                        line1: 10, isPreferred: true)
    ])
  else:
    vm.setExecutionLine(DefaultExecLine)
    vm.setTracepoint(7)
    vm.setBreakpoint(9, enabled = true, conditional = true, condition = "amount > 0")
    vm.setBreakpoint(12, enabled = true)
    vm.setBreakpoint(14, enabled = true)
    vm.setTracepoint(14)
    vm.setBreakpoint(16, enabled = false)
    discard vm.lsp.applyPublishedDiagnostics(vm.uri, vm.documentVersion, [
      LspDiagnosticItem(line1: 8, col1: 5, endLine1: 8, endCol1: 42,
                        severity: ldsInformation, source: "noir-lsp",
                        message: "Protocol fee helper inlined into circuit"),
      LspDiagnosticItem(line1: 9, col1: 8, endLine1: 9, endCol1: 19,
                        severity: ldsWarning, source: "noir-lsp",
                        message: "Comparing Field directly against literal 0"),
      LspDiagnosticItem(line1: 13, col1: 12, endLine1: 13, endCol1: 32,
                        severity: ldsError, source: "noir-lsp",
                        message: "Unchecked Field-to-u64 cast may truncate high bits"),
      LspDiagnosticItem(line1: 20, col1: 9, endLine1: 20, endCol1: 22,
                        severity: ldsHint, source: "noir-lsp",
                        message: "Consider extracting BPS constant")
    ])
    discard vm.lsp.applyCodeActions(vm.uri, vm.documentVersion, 12, [
      LspCodeActionItem(title: "Add checked overflow guard for total = amount + fee",
                        kind: "quickfix", line1: 12, isPreferred: true)
    ])
  vm

proc storyVcsKindStr(vm: GutterServicesVM; line1: int): string =
  vm.vcs.changeKindAt(line1).toVcsKindStr

proc storyDiagKindStr(vm: GutterServicesVM; line1: int): string =
  let k = vm.lsp.diagnosticKindAt(line1)
  if k == gdkNone: "" else: $k

proc buildSharedDecoRequests(ed: SharedEditor; execLine: int;
                             forGallery = false): seq[DecoRequest] =
  # Execution line highlight
  let execOff = ed.lineStartOffset(execLine - 1)
  result.add DecoRequest(
    fromOffset: execOff,
    toOffset: execOff,
    options: DecoOptions(
      isWholeLine: true,
      className: executionLineClass(execLine),
      marginClassName: "ct-gutter-exec-row"))
  # Breakpoints & tracepoints
  if forGallery:
    for (ln, cls) in GalleryBreakpoints:
      let off = ed.lineStartOffset(ln - 1)
      result.add DecoRequest(
        fromOffset: off, toOffset: off,
        options: DecoOptions(isWholeLine: true, glyphMarginClassName: cls))
    let errStart = ed.offsetAt(11, 12)
    let errEnd = ed.offsetAt(11, 21)
    result.add DecoRequest(
      fromOffset: errStart, toOffset: errEnd,
      options: DecoOptions(inlineClassName: "ct-diag-inline-error"))
    let warnStart = ed.offsetAt(7, 8)
    let warnEnd = ed.offsetAt(7, 16)
    result.add DecoRequest(
      fromOffset: warnStart, toOffset: warnEnd,
      options: DecoOptions(inlineClassName: "ct-diag-inline-warning"))
  else:
    for (ln, cls) in DemoBreakpoints:
      let off = ed.lineStartOffset(ln - 1)
      result.add DecoRequest(
        fromOffset: off, toOffset: off,
        options: DecoOptions(isWholeLine: true, glyphMarginClassName: cls))
    let errStart = ed.offsetAt(13, 12)
    let errEnd = ed.offsetAt(13, 32)
    result.add DecoRequest(
      fromOffset: errStart, toOffset: errEnd,
      options: DecoOptions(inlineClassName: "ct-diag-inline-error"))
    let warnStart = ed.offsetAt(9, 8)
    let warnEnd = ed.offsetAt(9, 19)
    result.add DecoRequest(
      fromOffset: warnStart, toOffset: warnEnd,
      options: DecoOptions(inlineClassName: "ct-diag-inline-warning"))

proc buildMonacoDecoArray(execLine: int; nested: bool): JsObject {.importjs: """
  (function(execLine, nested) {
    var decs = [];
    decs.push({
      range: { startLineNumber: execLine, startColumn: 1, endLineNumber: execLine, endColumn: 1 },
      options: {
        isWholeLine: true,
        className: 'on on-' + execLine,
        marginClassName: 'ct-gutter-exec-row'
      }
    });
    var marks = {
      7: 'gutter-glyph-tracepoint',
      9: 'gutter-glyph-breakpoint gutter-glyph-conditional',
      12: 'gutter-glyph-breakpoint',
      14: 'gutter-glyph-breakpoint-tracepoint',
      16: 'gutter-glyph-breakpoint-disabled'
    };
    if (nested) {
      if (marks[execLine]) {
        marks[execLine] = marks[execLine] + ' ct-glyph-exec-active';
      } else {
        marks[execLine] = 'ct-glyph-exec-active';
      }
    }
    Object.keys(marks).forEach(function(k) {
      var ln = parseInt(k, 10);
      decs.push({
        range: { startLineNumber: ln, startColumn: 1, endLineNumber: ln, endColumn: 1 },
        options: { isWholeLine: true, glyphMarginClassName: marks[k] }
      });
    });
    decs.push({
      range: { startLineNumber: 13, startColumn: 12, endLineNumber: 13, endColumn: 32 },
      options: { inlineClassName: 'ct-diag-inline-error' }
    });
    decs.push({
      range: { startLineNumber: 9, startColumn: 8, endLineNumber: 9, endColumn: 19 },
      options: { inlineClassName: 'ct-diag-inline-warning' }
    });
    return decs;
  })(#, #)""".}

proc configureSharedEditorGutter(ed: SharedEditor; vm: GutterServicesVM;
                                 s: GutterStorySettings;
                                 forGallery = false) =
  var chrome = DefaultEditorChromeSettings
  chrome.gutter.style = s.style
  chrome.gutter.showGitChanges = s.showVcs
  chrome.gutter.showDiagnostics = s.showDiagnostics
  chrome.gutter.showFoldControls = s.foldControls
  chrome.gutter.highlightActiveLineNumber = true
  chrome.scrollbar.visibility = if forGallery: svNever else: svAuto
  chrome.scrollbar.overviewRuler.enabled = not forGallery
  chrome.scrollbar.overviewRuler.showDiagnostics = s.showDiagnostics
  chrome.scrollbar.overviewRuler.showGitChanges = s.showVcs
  vm.setChromeSettings(chrome)
  ed.chromeSettings = chrome.normalized
  ed.options["folding"] = s.folding
  ed.options["glyphMargin"] = true
  ed.options["showFoldingControls"] = cstring($s.foldControls)
  ed.applyGutterSnapshot(vm.viewportSnapshot(1, vm.lineCount))
  ed.flushRender()

proc styleLabel(s: GutterStyle): string =
  case s
  of gsRail: "Left Rail"
  of gsNested: "Nested"
  of gsIdeFull: "Full IDE"
  of gsCompact: "Compact"

proc createPresetBar(parent: dom.Element;
                     initialExecLine: int;
                     onSelectLine: proc(ln: int)): tuple[
                       updateActive: proc(ln: int; widthText: string; dark: bool)] =
  let bar = dom.document.createElement("div")
  bar.className = "ct-gutter-story-bar"
  let left = dom.document.createElement("div")
  left.className = "ct-gutter-story-bar-left"
  let lbl = dom.document.createElement("span")
  lbl.className = "ct-gutter-story-label"
  lbl.textContent = "Active Execution Line:"
  left.appendChild(lbl)
  let row = dom.document.createElement("div")
  row.className = "ct-gutter-preset-row"
  var buttons: seq[tuple[ln: int; kind: DebugGlyphKind; label: string; btn: dom.Element]] = @[]
  for (ln, label, kind) in ExecPresets:
    let btn = dom.document.createElement("button")
    btn.className = "ct-gutter-preset-btn"
    btn.setAttribute("type", "button")
    btn.setAttribute("data-exec-preset", cstring($ln))
    bindLineClick(btn, ln, onSelectLine)
    row.appendChild(btn)
    buttons.add (ln, kind, label, btn)
  left.appendChild(row)
  bar.appendChild(left)
  let meta = dom.document.createElement("span")
  meta.className = "ct-gutter-story-meta"
  bar.appendChild(meta)
  parent.appendChild(bar)

  let updateActive = proc(ln: int; widthText: string; dark: bool) =
    for item in buttons:
      let active = item.ln == ln
      item.btn.className = cstring(if active: "ct-gutter-preset-btn is-active"
                                   else: "ct-gutter-preset-btn")
      let icon = debugGlyphSvg(item.kind, execActive = true, dark = dark,
                               nested = true, sizePx = 13)
      gSetHtml(item.btn, cstring(icon & "<span>" & item.label & "</span>"))
    meta.textContent = cstring(widthText)

  updateActive(initialExecLine, "", not gIsLightTheme())
  (updateActive: updateActive)

# ---------------------------------------------------------------------------
# 1. Interactive SharedEditor Gutter Exploration Story
# ---------------------------------------------------------------------------

proc mountGutterExplorationShared*(container: isonim_dom.Element;
                                   hooks: GutterStoryHooks): proc() =
  let rootDom = cast[dom.Element](container)
  let shell = dom.document.createElement("div")
  shell.className = "ct-gutter-story-shell"
  rootDom.appendChild(shell)

  var disposed = false
  var execLine = DefaultExecLine
  let storyVm = createStoryGutterVM(forGallery = false)
  var editor: SharedEditor = nil
  var decoIds: seq[string] = @[]
  var attrObs: JsObject = nil
  var updateBar: proc(ln: int; widthText: string; dark: bool) = nil

  proc refreshShared() =
    if disposed or editor.isNil: return
    let s = readGutterStorySettings(gsNested)
    let dark = not gIsLightTheme()
    editor.darkTheme = dark
    if dark:
      editor.root.classList.remove("vs")
      editor.root.classList.add("vs-dark")
    else:
      editor.root.classList.remove("vs-dark")
      editor.root.classList.add("vs")
    storyVm.setExecutionLine(execLine)
    configureSharedEditorGutter(editor, storyVm, s)
    decoIds = editor.deltaDecorationOffsets(decoIds, buildSharedDecoRequests(editor, execLine))
    let caret = editor.offsetAt(execLine, 5)
    editor.setSelectionOffsets(caret, caret)
    editor.flushRender()
    if not updateBar.isNil:
      updateBar(execLine, styleLabel(s.style) & " · " & $editor.gutterPx & "px gutter · Click any line", dark)

  let barCtrl = createPresetBar(shell, execLine, proc(ln: int) =
    execLine = ln
    refreshShared())
  updateBar = barCtrl.updateActive

  let host = dom.document.createElement("div")
  host.className = "ct-gutter-story-editor-host"
  host.setAttribute("data-story-pending", "gutter-shared")
  shell.appendChild(host)

  hooks.whenMonacoLoaded(proc() = hooks.whenFontsLoaded(
      DefaultEditorFontSize, cstring(CodeFontFamily), proc() =
    if disposed: return
    try:
      defineCodeTracerMonacoThemes()
    except:
      discard
    let dark = not gIsLightTheme()
    let theme = if dark: CodeTracerDarkTheme else: CodeTracerWhiteTheme
    hooks.setMonacoTheme(cstring(theme))
    let s = readGutterStorySettings(gsNested)
    let editable = readRootAttr(cstring"data-gutter-editable", cstring"false") == "true"
    let opts = gJsNew()
    opts["readOnly"] = not editable
    opts["folding"] = s.folding
    opts["glyphMargin"] = true
    opts["showFoldingControls"] = cstring($s.foldControls)
    opts["scrollBeyondLastLine"] = false
    opts["renderLineHighlight"] = cstring"all"
    opts["wordWrap"] = cstring"off"
    opts["fontSize"] = DefaultEditorFontSize
    opts["fontFamily"] = cstring(CodeFontFamily)
    opts["tabSize"] = 4
    editor = newSharedEditor(cast[JsObject](host), GutterDemoSource, GutterDemoPath,
      "rust", not editable, DefaultEditorFontSize, CodeFontFamily, dark, opts)
    editor.observeSize()
    refreshShared()
    let fac = facadeOf(editor)
    if editable:
      let syncLiveBuffer = proc() =
        if disposed or editor.isNil: return
        let txt = editor.text
        let lines = splitDocumentLines(txt)
        storyVm.currentText = txt
        storyVm.lineCount = max(1, lines.len)
        # The service diffs HEAD against the text it is handed now
        # (`refreshCurrentLines`), so the edited buffer is all it needs.
        storyVm.vcs.setCurrentText(txt)
        storyVm.vcs.setBaselineText(GutterDemoHeadBaseline)
        var diags: seq[LspDiagnosticItem] = @[]
        var qfLine = 0
        for idx, lineText in lines:
          let ln = idx + 1
          if "as u64" in lineText:
            diags.add LspDiagnosticItem(
              line1: ln, col1: 1, endLine1: ln, endCol1: max(2, lineText.len),
              severity: ldsError, source: "noir-lsp",
              message: "Unchecked Field-to-u64 cast may truncate high bits")
          elif "== 0" in lineText:
            diags.add LspDiagnosticItem(
              line1: ln, col1: 1, endLine1: ln, endCol1: max(2, lineText.len),
              severity: ldsWarning, source: "noir-lsp",
              message: "Comparing Field directly against literal 0")
          elif "amount + fee" in lineText and "checked_add" notin lineText:
            qfLine = ln
          elif "protocol_fee(" in lineText:
            diags.add LspDiagnosticItem(
              line1: ln, col1: 1, endLine1: ln, endCol1: max(2, lineText.len),
              severity: ldsInformation, source: "noir-lsp",
              message: "Protocol fee helper inlined into circuit")
        discard storyVm.lsp.applyPublishedDiagnostics(storyVm.uri, 0'u64, diags)
        storyVm.lsp.codeActionsByLine.clear()
        if qfLine >= 1:
          discard storyVm.lsp.applyCodeActions(storyVm.uri, 0'u64, qfLine, [
            LspCodeActionItem(title: "Replace with amount.checked_add(fee)",
                              kind: "quickfix", line1: qfLine, isPreferred: true)
          ])
        else:
          discard storyVm.lsp.applyCodeActions(storyVm.uri, 0'u64, 12, @[])
        storyVm.folding.openDocument(storyVm.uri, txt, 0)
        editor.applyGutterSnapshot(storyVm.viewportSnapshot(1, storyVm.lineCount))
        editor.flushRender()
      let onContent = proc(ev: JsObject) =
        discard ev
        syncLiveBuffer()
      discard fac.onDidChangeModelContent(onContent)
    let onDown = proc(ev: JsObject) =
      if not editable:
        {.emit: """
          var pos = `ev` && `ev`.target && `ev`.target.position;
          if (pos && pos.lineNumber >= 1 && pos.lineNumber <= 22) {
            `execLine` = pos.lineNumber;
          }
        """.}
        refreshShared()
    discard fac.onMouseDown(onDown)
    attrObs = observeStoryAttrs(proc() =
      let isDark = not gIsLightTheme()
      hooks.setMonacoTheme(cstring(if isDark: CodeTracerDarkTheme else: CodeTracerWhiteTheme))
      refreshShared())
    hooks.afterNextFrame(proc() =
      if not disposed:
        refreshShared()
        host.removeAttribute("data-story-pending"))))

  result = proc() =
    disposed = true
    disposeHandle(attrObs)
    if not editor.isNil:
      editor.dispose()

# ---------------------------------------------------------------------------
# 2. Interactive Monaco Gutter Exploration Story (1:1 Parity)
# ---------------------------------------------------------------------------

proc mountGutterExplorationMonaco*(container: isonim_dom.Element;
                                   hooks: GutterStoryHooks): proc() =
  let rootDom = cast[dom.Element](container)
  let shell = dom.document.createElement("div")
  shell.className = "ct-gutter-story-shell"
  rootDom.appendChild(shell)

  var disposed = false
  var execLine = DefaultExecLine
  let storyVm = createStoryGutterVM(forGallery = false)
  var editor: JsObject = nil
  var decoIds: JsObject = nil
  var attrObs: JsObject = nil
  var updateBar: proc(ln: int; widthText: string; dark: bool) = nil

  proc monacoDecoWidth(s: GutterStorySettings): int =
    if s.style == gsCompact:
      if s.folding: 16 else: 8
    elif s.folding:
      21
    else:
      9

  proc monacoMinChars(s: GutterStorySettings): int =
    case s.style
    of gsIdeFull:
      if s.showDiagnostics: 4 else: 2
    of gsCompact: 1
    of gsNested: 2
    of gsRail: 3

  proc refreshMonaco() =
    if disposed or editor.isNil: return
    let s = readGutterStorySettings(gsNested)
    let dark = not gIsLightTheme()
    let theme = if dark: CodeTracerDarkTheme else: CodeTracerWhiteTheme
    hooks.setMonacoTheme(cstring(theme))
    let styleStr = $s.style
    let nested = s.style in {gsNested, gsIdeFull, gsCompact}
    storyVm.setExecutionLine(execLine)
    let lineNumbersCb = proc(ln: int): cstring =
      editorGutterLineHtml(
        cstring($ln),
        executionLine = (ln == execLine),
        gutterStyle = cstring(styleStr),
        diagKind = cstring(if s.showDiagnostics: storyDiagKindStr(storyVm, ln) else: ""),
        vcsKind = cstring(if s.showVcs: storyVcsKindStr(storyVm, ln) else: ""),
        darkTheme = dark)
    let upd = gJsNew()
    upd["folding"] = s.folding
    upd["showFoldingControls"] = cstring($s.foldControls)
    upd["lineDecorationsWidth"] = monacoDecoWidth(s)
    upd["lineNumbersMinChars"] = monacoMinChars(s)
    upd["lineNumbers"] = lineNumbersCb
    upd["theme"] = cstring(theme)
    applyMonacoGutterAttributes(
      editor, cstring(styleStr), s.showVcs, s.showDiagnostics,
      cstring($s.foldControls), activeNum = true)
    let nextDecs = buildMonacoDecoArray(execLine, nested)
    {.emit: """
      `editor`.updateOptions(`upd`);
      `decoIds` = `editor`.deltaDecorations(`decoIds` || [], `nextDecs`);
      `editor`.setPosition({ lineNumber: `execLine`, column: 5 });
      `editor`.layout();
    """.}
    var gutterW = 0
    {.emit: """
      var info = `editor`.getLayoutInfo && `editor`.getLayoutInfo();
      `gutterW` = info && info.contentLeft ? Math.round(info.contentLeft) : 0;
    """.}
    if not updateBar.isNil:
      updateBar(execLine, styleLabel(s.style) & " · " & $gutterW & "px gutter · Click any line", dark)

  let barCtrl = createPresetBar(shell, execLine, proc(ln: int) =
    execLine = ln
    refreshMonaco())
  updateBar = barCtrl.updateActive

  let host = dom.document.createElement("div")
  host.className = "ct-gutter-story-editor-host"
  host.setAttribute("data-story-pending", "gutter-monaco")
  shell.appendChild(host)

  hooks.whenMonacoLoaded(proc() = hooks.whenFontsLoaded(
      DefaultEditorFontSize, cstring(CodeFontFamily), proc() =
    if disposed: return
    try:
      defineCodeTracerMonacoThemes()
    except:
      discard
    let dark = not gIsLightTheme()
    let theme = if dark: CodeTracerDarkTheme else: CodeTracerWhiteTheme
    let s = readGutterStorySettings(gsNested)
    let styleStr = $s.style
    let opts = gJsNew()
    opts["value"] = cstring(GutterDemoSource)
    opts["language"] = cstring"rust"
    opts["readOnly"] = true
    opts["theme"] = cstring(theme)
    opts["automaticLayout"] = true
    opts["folding"] = s.folding
    opts["showFoldingControls"] = cstring($s.foldControls)
    opts["glyphMargin"] = true
    opts["wordWrap"] = cstring"off"
    opts["fontSize"] = DefaultEditorFontSize
    opts["fontFamily"] = cstring(CodeFontFamily)
    opts["fontLigatures"] = true
    opts["minimap"] = js{ enabled: false }
    opts["scrollBeyondLastLine"] = false
    opts["renderLineHighlight"] = cstring"all"
    opts["lineDecorationsWidth"] = monacoDecoWidth(s)
    opts["lineNumbersMinChars"] = monacoMinChars(s)
    opts["contextmenu"] = false
    opts["lineNumbers"] = proc(ln: int): cstring =
      editorGutterLineHtml(
        cstring($ln),
        executionLine = (ln == execLine),
        gutterStyle = cstring(styleStr),
        diagKind = cstring(if s.showDiagnostics: storyDiagKindStr(storyVm, ln) else: ""),
        vcsKind = cstring(if s.showVcs: storyVcsKindStr(storyVm, ln) else: ""),
        darkTheme = dark)
    editor = gCreateMonaco(cast[JsObject](host), opts)
    installMonacoGutterSeparator(editor)
    refreshMonaco()
    let onDown = proc(ev: JsObject) =
      {.emit: """
        var pos = `ev` && `ev`.target && `ev`.target.position;
        if (pos && pos.lineNumber >= 1 && pos.lineNumber <= 22) {
          `execLine` = pos.lineNumber;
        }
      """.}
      refreshMonaco()
    {.emit: "`editor`.onMouseDown(`onDown`);".}
    attrObs = observeStoryAttrs(proc() = refreshMonaco())
    hooks.afterNextFrame(proc() =
      if not disposed:
        refreshMonaco()
        host.removeAttribute("data-story-pending"))))

  result = proc() =
    disposed = true
    disposeHandle(attrObs)
    if not editor.isNil:
      {.emit: "try { `editor`.dispose(); } catch (_) {}".}

# ---------------------------------------------------------------------------
# 3. Gutter: All States Gallery (Spacious 2×2 Visual Comparison Board)
# ---------------------------------------------------------------------------

proc mountGutterAllStatesGallery*(container: isonim_dom.Element;
                                  hooks: GutterStoryHooks): proc() =
  let rootDom = cast[dom.Element](container)
  let gallery = dom.document.createElement("div")
  gallery.className = "ct-gutter-gallery"
  gallery.setAttribute("data-story-pending", "gutter-gallery")
  rootDom.appendChild(gallery)

  var disposed = false
  var sharedExecLine = GalleryDefaultExecLine
  let galleryVm = createStoryGutterVM(forGallery = true)
  var attrObs: JsObject = nil

  # Header with title + shared live execution-state switcher controlling all 4 cards
  let head = dom.document.createElement("div")
  head.className = "ct-gutter-gallery-head"
  let title = dom.document.createElement("div")
  title.className = "ct-gutter-gallery-title"
  title.textContent = "CodeTracer Gutter Architecture — 4 Configurable Styles"
  head.appendChild(title)

  let presetWrap = dom.document.createElement("div")
  presetWrap.className = "ct-gutter-preset-row"
  let presetLbl = dom.document.createElement("span")
  presetLbl.className = "ct-gutter-story-label"
  presetLbl.textContent = "Active Line:"
  presetWrap.appendChild(presetLbl)

  type GalleryPresetBtn = tuple[ln: int; label: string; kind: DebugGlyphKind; el: dom.Element]
  var presetBtns: seq[GalleryPresetBtn] = @[]

  head.appendChild(presetWrap)
  gallery.appendChild(head)

  let grid = dom.document.createElement("div")
  grid.className = "ct-gutter-gallery-grid"
  gallery.appendChild(grid)

  type CardSpec = object
    style: GutterStyle
    title: string
    desc: string
    footer: string
    showDiag: bool

  let specs = [
    CardSpec(
      style: gsRail,
      title: "Option A · Separate Lanes",
      desc: "Default debug column + execution arrow rail",
      footer: "Debug glyph lane · Dedicated execution arrow rail · VCS & 1px divider",
      showDiag: false),
    CardSpec(
      style: gsNested,
      title: "Option B · Nested Pointer",
      desc: "Arrow nests inside BP, Cond ring & Tracepoint",
      footer: "Centered nested pointer saves 6px · Crisp keylines prevent red/yellow vibration",
      showDiag: false),
    CardSpec(
      style: gsIdeFull,
      title: "Option C · Full Modern IDE",
      desc: "Debug + Diagnostics/Quick-Fix + Line # + VCS",
      footer: "",
      showDiag: true),
    CardSpec(
      style: gsCompact,
      title: "Option D · Compact Debugger",
      desc: "High-density split-pane gutter",
      footer: "13px nested pointer · Compact tabular digits · 2px VCS · Slim fold lane",
      showDiag: false),
  ]

  type CardRef = ref object
    spec: CardSpec
    badge: dom.Element
    editorHost: dom.Element
    strip: dom.Element
    editor: SharedEditor
    decoIds: seq[string]

  var cards: seq[CardRef] = @[]

  proc renderIdeStrip(strip: dom.Element; dark: bool) =
    let items = [
      (diagnosticIconSvg(gdkError, dark, 12),    "Error"),
      (diagnosticIconSvg(gdkWarning, dark, 12),  "Warn"),
      (diagnosticIconSvg(gdkInfo, dark, 12),     "Hint"),
      (diagnosticIconSvg(gdkQuickFix, dark, 12), "Quick-Fix"),
      ("<span style='display:inline-block;width:3px;height:11px;border-radius:1px;background:" &
        (if dark: "#4ADE80" else: "#16A34A") & "'></span>", "Added"),
      ("<span style='display:inline-block;width:3px;height:11px;border-radius:1px;background:" &
        (if dark: "#60A5FA" else: "#2563EB") & "'></span>", "Modified"),
      (vcsDeletedTriangleSvg(dark), "Deleted"),
    ]
    var html = "<div class='ct-gutter-matrix-items'>"
    for (icon, lbl) in items:
      html.add "<span class='ct-gutter-legend-chip'>" & icon & "<span>" & lbl & "</span></span>"
    html.add "</div>"
    gSetHtml(strip, cstring(html))

  proc renderPlainLegend(strip: dom.Element; text: string) =
    gSetHtml(strip, cstring("<span class='ct-gutter-legend-chip'>" & text & "</span>"))

  proc refreshPresetButtons(dark: bool) =
    for item in presetBtns:
      let active = item.ln == sharedExecLine
      item.el.className = cstring(if active: "ct-gutter-preset-btn is-active"
                                  else: "ct-gutter-preset-btn")
      let svg = debugGlyphSvg(item.kind, execActive = true, dark = dark, nested = true, sizePx = 13)
      gSetHtml(item.el, cstring(svg & "<span>" & item.label & "</span>"))

  proc refreshCard(c: CardRef; dark: bool; foldingOn: bool; foldMode: FoldControlsMode;
                   showVcs, showDiag: bool) =
    if disposed or c.editor.isNil: return
    c.editor.darkTheme = dark
    if dark:
      c.editor.root.classList.remove("vs")
      c.editor.root.classList.add("vs-dark")
    else:
      c.editor.root.classList.remove("vs-dark")
      c.editor.root.classList.add("vs")
    let cfg = GutterStorySettings(
      style: c.spec.style,
      folding: foldingOn,
      foldControls: foldMode,
      showVcs: showVcs,
      showDiagnostics: c.spec.showDiag and showDiag)
    galleryVm.setExecutionLine(sharedExecLine)
    configureSharedEditorGutter(c.editor, galleryVm, cfg, forGallery = true)
    c.decoIds = c.editor.deltaDecorationOffsets(
      c.decoIds, buildSharedDecoRequests(c.editor, sharedExecLine, forGallery = true))
    let caret = c.editor.offsetAt(sharedExecLine, 5)
    c.editor.setSelectionOffsets(caret, caret)
    c.editor.flushRender()
    c.badge.textContent = cstring($c.editor.gutterPx & "px")

  proc refreshAllCards() =
    let dark = not gIsLightTheme()
    let s = readGutterStorySettings(gsNested)
    refreshPresetButtons(dark)
    for c in cards:
      refreshCard(c, dark, s.folding, s.foldControls, s.showVcs, s.showDiagnostics)
      if c.spec.style == gsIdeFull:
        renderIdeStrip(c.strip, dark)
      else:
        renderPlainLegend(c.strip, c.spec.footer)

  for (ln, label, kind) in GalleryPresets:
    let btn = dom.document.createElement("button")
    btn.className = "ct-gutter-preset-btn"
    btn.setAttribute("type", "button")
    btn.setAttribute("data-gallery-preset", cstring($ln))
    bindLineClick(btn, ln, proc(picked: int) =
      sharedExecLine = picked
      refreshAllCards())
    presetWrap.appendChild(btn)
    presetBtns.add (ln, label, kind, btn)

  for sp in specs:
    let cardEl = dom.document.createElement("section")
    cardEl.className = "ct-gutter-card"
    cardEl.setAttribute("data-gutter-card", cstring($sp.style))

    let ch = dom.document.createElement("header")
    ch.className = "ct-gutter-card-header"
    let tgrp = dom.document.createElement("div")
    tgrp.className = "ct-gutter-card-title-group"
    let ct = dom.document.createElement("div")
    ct.className = "ct-gutter-card-title"
    ct.textContent = cstring(sp.title)
    let desc = dom.document.createElement("div")
    desc.className = "ct-gutter-card-desc"
    desc.textContent = cstring(sp.desc)
    tgrp.appendChild(ct)
    tgrp.appendChild(desc)
    let badge = dom.document.createElement("span")
    badge.className = "ct-gutter-card-badge"
    badge.textContent = "…"
    ch.appendChild(tgrp)
    ch.appendChild(badge)
    cardEl.appendChild(ch)

    let edHost = dom.document.createElement("div")
    edHost.className = "ct-gutter-card-editor"
    cardEl.appendChild(edHost)

    let strip = dom.document.createElement("div")
    strip.className = "ct-gutter-nested-strip"
    cardEl.appendChild(strip)

    grid.appendChild(cardEl)
    cards.add CardRef(
      spec: sp,
      badge: badge,
      editorHost: edHost,
      strip: strip)

  # Single-row bottom showcase strip displaying ALL 6 nested active states
  # + vertical divider + resting states (zero awkward orphan wrap).
  let matrixBar = dom.document.createElement("div")
  matrixBar.className = "ct-gutter-matrix-bar"
  gallery.appendChild(matrixBar)

  proc refreshMatrixBar() =
    let dark = not gIsLightTheme()
    let activeStates = [
      ("Plain",   dgkNone),
      ("BP",      dgkBreakpoint),
      ("Cond BP", dgkBreakpointConditional),
      ("Trace",   dgkTracepoint),
      ("BP+TP",   dgkBreakpointTracepoint),
      ("Disabled", dgkBreakpointDisabled),
    ]
    let restingStates = [
      ("Cond BP", dgkBreakpointConditional),
      ("Trace",   dgkTracepoint),
    ]
    let actBg = if dark: "#404040" else: "#d9d6d1"
    let restBg = if dark: "#282828" else: "#efeeec"
    let borderCol = if dark: "rgba(255,255,255,0.09)" else: "rgba(0,0,0,0.10)"
    var html = "<div class='ct-gutter-matrix-items'>" &
      "<span class='ct-gutter-story-label'>Active Nested:</span>"
    for (lbl, kind) in activeStates:
      let svg = debugGlyphSvg(kind, execActive = true, dark = dark, nested = true, sizePx = 16)
      html.add "<span class='ct-gutter-legend-chip'>" &
        "<span class='ct-gutter-legend-icon' style='background:" & actBg &
        ";border:1px solid " & borderCol & ";'>" & svg & "</span><span>" & lbl & "</span></span>"
    html.add "<span class='ct-gutter-matrix-divider'></span>" &
      "<span class='ct-gutter-story-label'>Resting:</span>"
    for (lbl, kind) in restingStates:
      let svg = debugGlyphSvg(kind, execActive = false, dark = dark, nested = true, sizePx = 16)
      html.add "<span class='ct-gutter-legend-chip'>" &
        "<span class='ct-gutter-legend-icon' style='background:" & restBg &
        ";border:1px solid " & borderCol & ";'>" & svg & "</span><span>" & lbl & "</span></span>"
    html.add "</div>"
    gSetHtml(matrixBar, cstring(html))

  proc bindCardMouseDown(c: CardRef) =
    let fac = facadeOf(c.editor)
    let onDown = proc(ev: JsObject) =
      {.emit: """
        var pos = `ev` && `ev`.target && `ev`.target.position;
        if (pos && pos.lineNumber >= 1 && pos.lineNumber <= 15) {
          `sharedExecLine` = pos.lineNumber;
        }
      """.}
      refreshAllCards()
    discard fac.onMouseDown(onDown)

  hooks.whenMonacoLoaded(proc() = hooks.whenFontsLoaded(
      DefaultEditorFontSize, cstring(CodeFontFamily), proc() =
    if disposed: return
    try:
      defineCodeTracerMonacoThemes()
    except:
      discard
    let dark = not gIsLightTheme()
    let theme = if dark: CodeTracerDarkTheme else: CodeTracerWhiteTheme
    hooks.setMonacoTheme(cstring(theme))
    let s = readGutterStorySettings(gsNested)
    for c in cards:
      let opts = gJsNew()
      opts["readOnly"] = true
      opts["folding"] = s.folding
      opts["glyphMargin"] = true
      opts["showFoldingControls"] = cstring($s.foldControls)
      opts["scrollBeyondLastLine"] = false
      opts["renderLineHighlight"] = cstring"all"
      opts["wordWrap"] = cstring"off"
      opts["scrollbar"] = js{ horizontal: cstring"hidden", vertical: cstring"hidden" }
      opts["fontSize"] = 14
      opts["fontFamily"] = cstring(CodeFontFamily)
      opts["tabSize"] = 4
      c.editor = newSharedEditor(cast[JsObject](c.editorHost), GalleryDemoSource, GutterDemoPath,
        "rust", true, 14, CodeFontFamily, dark, opts)
      c.editor.observeSize()
      bindCardMouseDown(c)
    refreshAllCards()
    refreshMatrixBar()
    attrObs = observeStoryAttrs(proc() =
      let isDark = not gIsLightTheme()
      hooks.setMonacoTheme(cstring(if isDark: CodeTracerDarkTheme else: CodeTracerWhiteTheme))
      refreshAllCards()
      refreshMatrixBar())
    hooks.afterNextFrame(proc() =
      if not disposed:
        refreshAllCards()
        refreshMatrixBar()
        gallery.removeAttribute("data-story-pending"))))

  result = proc() =
    disposed = true
    disposeHandle(attrObs)
    for c in cards:
      if not c.editor.isNil:
        c.editor.dispose()
