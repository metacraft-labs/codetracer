## How CodeTracer's Monaco editors look: the code face and the two colour
## themes, `codetracerDark` and `codetracerWhite`.
##
## A leaf module (it imports nothing of the app but the generated design
## tokens, a table of constants) so that every Monaco host can
## reach the one definition: the app's editors through `renderer.nim`
## (`ensureMonacoThemesDefined`, `monacoThemeName`) and `utils.nim`
## (`CODE_FONT_FAMILY`), and the StoryBook bundle
## (`storybook_components.nim`), which has no `Data` to reach `renderer.nim`
## through. A second copy of either would be the drift `renderer.nim`'s notes
## on Monaco's silent theme fallback describe.
##
## The theme documents are the checked-in Monaco theme JSONs under
## `src/public/third_party/monaco-themes/themes/customThemes/json/`, read at
## Nim compile time and emitted as object literals, so no runtime fetch (and
## no ordering against the asset pipeline) is involved.
##
## ONE THING IS WRITTEN INTO THEM HERE: the find highlights. Monaco reads a
## colour only as a literal under its own id, and the documents' own
## `colors` held `findMatch` / `findMatchHighlight` — not Monaco ids — so
## Monaco drew its `vs-dark` defaults (Find-And-Incremental-Search.md
## OQ-F6). The documents' `codetracer` block names the design system's
## `colors/editor/surface/find-match` tokens instead, which
## `scripts/tokens-to-styl.sh` resolves to `editor-theme/findMatch` /
## `findMatchHighlight` — the tokens the terminal and GPUI paint — and
## `withFindColours` puts those hexes under `editor.findMatchBackground` /
## `editor.findMatchHighlightBackground` at compile time. Monaco's theme API:
## https://microsoft.github.io/monaco-editor/docs.html#functions/editor.defineTheme.html

import std/[json, strutils]

import ../styles/generated/design_tokens
import ../viewmodel/viewmodels/editor_chrome_settings
import ./gutter_icons

const
  CodeFontFamily* = "SpaceMono, monospace"
    ## The face for every code surface in the app: the editors, the trace and
    ## agent editors, and the unified diff.
  DefaultEditorFontSize* = 16
    ## The editors' font size until the user changes it (`data.ui.fontSize`).
  CodeTracerWhiteTheme* = "codetracerWhite"
  CodeTracerDarkTheme* = "codetracerDark"
  whiteThemeDoc =
    staticRead("../../public/third_party/monaco-themes/themes/customThemes/json/codetracerWhite.json")
  darkThemeDoc =
    staticRead("../../public/third_party/monaco-themes/themes/customThemes/json/codetracerDark.json")

proc withFindColours(def: string; mode: DesignMode): string {.compileTime.} =
  ## The theme document with the find highlights under Monaco's colour ids,
  ## from the generated `editor-theme/*` tokens of `mode`.
  var doc = parseJson(def)
  doc["colors"]["editor.findMatchBackground"] =
    %DesignTokenHex[dtEditorThemeFindMatch][mode]
  doc["colors"]["editor.findMatchHighlightBackground"] =
    %DesignTokenHex[dtEditorThemeFindMatchHighlight][mode]
  $doc

const
  whiteThemeDef* = withFindColours(whiteThemeDoc, dmLight)
  darkThemeDef* = withFindColours(darkThemeDoc, dmDark)
    ## The two documents as Monaco is given them (exported for the suite that
    ## holds the find colours to the tokens).

proc themeCssVariables(def, prefix: string): string {.compileTime.} =
  ## The theme's colours under `prefix` as the CSS variables Monaco's theme
  ## service writes for them (`diffEditor.insertedTextBackground` ->
  ## `--vscode-diffEditor-insertedTextBackground`), as one declaration list.
  let colors = parseJson(def){"colors"}
  if colors.isNil: return ""
  for key, value in colors.pairs:
    if key.startsWith(prefix) and value.kind == JString:
      result.add "--vscode-" & key.replace('.', '-') & ": " & value.getStr & "; "

const
  CodeTracerDarkDiffVariables* = themeCssVariables(darkThemeDef, "diffEditor.")
  CodeTracerWhiteDiffVariables* = themeCssVariables(whiteThemeDef, "diffEditor.")
    ## The themes' diff colours as CSS variables: the shared editor's diff
    ## (`ui/shared_diff_editor`) wears them where no Monaco editor has started
    ## Monaco's theme service, which is what writes them for Monaco's own.

func monacoThemeFor*(appTheme: string): string =
  ## The Monaco theme that matches CodeTracer's colour theme. `default_white`
  ## is the only light theme CodeTracer ships; `default_dark`,
  ## `default_black` and `mac_classic` all map to `codetracerDark`.
  if appTheme == "default_white": CodeTracerWhiteTheme else: CodeTracerDarkTheme

when defined(js):
  import std/jsffi

  proc defineCodeTracerMonacoThemes*() =
    ## Register both themes with the page's `monaco`. Raises (a JavaScript
    ## error) when Monaco has not loaded; callers that may run before it
    ## catch that and retry later.
    {.emit: "monaco.editor.defineTheme('" & CodeTracerWhiteTheme & "', " & whiteThemeDef & ")\n".}
    {.emit: "monaco.editor.defineTheme('" & CodeTracerDarkTheme & "', " & darkThemeDef & ")\n".}

  const monacoNestedGlyphStylesCss = monacoNestedGlyphCss()

  proc installMonacoNestedGlyphStyles*() =
    ## Inject CSS rules for Monaco `.cgmr` nested debug/execution SVG glyphs
    ## once per document (shared single source of truth with `SharedEditor`).
    let css = cstring(monacoNestedGlyphStylesCss)
    {.emit: ["""
      (function(cssText) {
        if (typeof document === 'undefined') return;
        if (document.getElementById('ct-monaco-nested-glyph-styles')) return;
        var el = document.createElement('style');
        el.id = 'ct-monaco-nested-glyph-styles';
        el.textContent = cssText;
        (document.head || document.documentElement).appendChild(el);
      })(""", css, ");"].}

  proc applyMonacoGutterAttributes*(editor: JsObject; style: cstring;
                                    showVcs, showDiag: bool;
                                    foldCtrl: cstring = cstring"mouseover";
                                    activeNum = true) =
    ## Stamp CodeTracer's gutter configuration attributes onto a Monaco
    ## editor's DOM root so CSS lanes, nested SVG glyphs, diagnostics, VCS
    ## indicators, and fold controls stay in 1:1 parity with `SharedEditor`.
    installMonacoNestedGlyphStyles()
    {.emit: ["""
      (function(ed, style, showVcs, showDiag, foldCtrl, activeNum) {
        if (!ed || typeof ed.getDomNode !== 'function') return;
        var root = ed.getDomNode();
        if (!root || root.classList.contains('ct-shared-editor')) return;
        root.setAttribute('data-ct-gutter-style', style || 'rail');
        root.setAttribute('data-ct-gutter-git-changes', showVcs ? 'true' : 'false');
        root.setAttribute('data-ct-gutter-diagnostics', showDiag ? 'true' : 'false');
        root.setAttribute('data-ct-fold-controls', foldCtrl || 'mouseover');
        root.setAttribute('data-ct-gutter-active-line-number', activeNum ? 'true' : 'false');
      })(""", editor, ", ", style, ", ", showVcs, ", ", showDiag, ", ", foldCtrl, ", ", activeNum, ");"].}

  proc installMonacoGutterSeparatorRaw(editor: JsObject) {.importjs: """
    (function(ed) {
      if (!ed || typeof ed.getDomNode !== 'function') return;
      function sync() {
        var root = ed.getDomNode && ed.getDomNode();
        if (!root || root.classList.contains('ct-shared-editor')) return;
        var margin = root.querySelector('.margin');
        if (!margin) return;
        var sep = margin.querySelector(':scope > .ct-gutter-separator');
        if (!sep) {
          sep = document.createElement('div');
          sep.className = 'ct-gutter-separator';
          sep.setAttribute('role', 'presentation');
          margin.appendChild(sep);
        }
        var info = ed.getLayoutInfo && ed.getLayoutInfo();
        if (!info || !info.contentLeft) {
          sep.style.display = 'none';
          return;
        }
        var rawOpts = ed.getRawOptions ? ed.getRawOptions() : null;
        var foldingOn = !(rawOpts && rawOpts.folding === false);
        if (rawOpts && rawOpts.showFoldingControls === 'never') foldingOn = false;
        var style = root.getAttribute('data-ct-gutter-style') || 'rail';
        var foldLane = foldingOn ? (style === 'compact' ? 15 : 19) : 0;
        var contentLeft = Math.round(info.contentLeft);
        var glyphW = Math.round(info.glyphMarginWidth || 0);
        var gutterW = Math.max(0, contentLeft - glyphW);
        var sepLeft = foldingOn
          ? Math.max(0, contentLeft - foldLane)
          : Math.max(0, contentLeft - 1);
        margin.style.setProperty('--ct-monaco-glyph-w', glyphW + 'px');
        margin.style.setProperty('--ct-monaco-gutter-w', gutterW + 'px');
        margin.style.setProperty('--ct-monaco-fold-w', foldLane + 'px');
        margin.style.setProperty('--ct-monaco-fold-left', (sepLeft + 1) + 'px');
        sep.style.display = 'block';
        sep.style.left = sepLeft + 'px';
        var sl = ed.getScrollLeft ? ed.getScrollLeft() : 0;
        margin.classList.toggle('margin-scrolled', sl > 0);
      }
      sync();
      if (ed.__ctGutterSepInstalled) return;
      ed.__ctGutterSepInstalled = true;
      var disposables = [];
      if (typeof ed.onDidLayoutChange === 'function') {
        disposables.push(ed.onDidLayoutChange(sync));
      }
      if (typeof ed.onDidScrollChange === 'function') {
        disposables.push(ed.onDidScrollChange(sync));
      }
      if (typeof ed.onDidChangeConfiguration === 'function') {
        disposables.push(ed.onDidChangeConfiguration(sync));
      }
      if (typeof ed.onDidDispose === 'function') {
        ed.onDidDispose(function() {
          for (var i = 0; i < disposables.length; i++) {
            try { disposables[i] && disposables[i].dispose && disposables[i].dispose(); } catch (_) {}
          }
          disposables.length = 0;
        });
      }
    })(#)""".}

  proc installMonacoGutterSeparator*(editor: JsObject) =
    ## Mount and synchronize a 1px vertical `.ct-gutter-separator` inside
    ## Monaco's `.margin` matching SharedEditor's gutter divider in both Dark
    ## and Light themes, and ensure nested SVG glyph rules are installed.
    installMonacoNestedGlyphStyles()
    installMonacoGutterSeparatorRaw(editor)
func gutterSlot(class: string; guarded = false): string =
  ## One slot of the gutter. A press on the pointer lane or the number reaches
  ## Monaco, which selects the line (Editor-Pane.md MC.5); the VCS lane stops
  ## `mousedown`, because Monaco resolves a press there to its folding band.
  "<div class='" & class & "'" &
    (if guarded: " onmousedown='event.stopPropagation()'" else: "") &
    "></div>"

func editorGutterLineMarkup*(lineText: string; lineClass = "";
                             runTestHtml = ""; executionLine = false;
                             gutterStyle = "rail"; diagKind = "";
                             vcsKind = ""; darkTheme = true): string =
  ## The custom gutter of one editor line: the HTML CodeTracer hands to
  ## Monaco's `lineNumbers` option, which Monaco puts in the line-number
  ## cell (https://microsoft.github.io/monaco-editor/typedoc/interfaces/editor.IEditorOptions.html#lineNumbers).
  ## Supports all 4 configurable gutter styles (`rail`, `nested`, `ide-full`,
  ## `compact`), optional diagnostics/quick-fix slot, and crisp VCS diff marks
  ## (added/modified bar + bottom-anchored red deleted triangle).
  let nestedMode = gutterStyle in ["nested", "ide-full", "compact"]
  let highlight =
    if executionLine and not nestedMode: gutterSlot("gutter-highlight-active")
    else: gutterSlot("gutter-no-highlight")
  let diagHtml =
    if gutterStyle == "ide-full":
      let dk = parseDiagnosticKind(diagKind)
      let svg = if dk != gdkNone: diagnosticIconSvg(dk, darkTheme, 13) else: ""
      "<div class='ct-gutter-diag-slot" &
        (if dk != gdkNone: " ct-diag-" & $dk else: "") &
        "' onmousedown='event.stopPropagation()'>" & svg & "</div>"
    else:
      ""
  let lineHtml = "<div class='gutter-line'>" & lineText & "</div>"
  var extraCls = lineClass
  let vcsNorm = vcsKind.strip.toLowerAscii
  if vcsNorm == "added" and "diff-added-gutter" notin extraCls:
    extraCls = (extraCls & " diff-added-gutter").strip
  elif vcsNorm == "modified" and "diff-modified-gutter" notin extraCls:
    extraCls = (extraCls & " diff-modified-gutter").strip
  elif vcsNorm == "deleted" and "diff-deleted-gutter" notin extraCls:
    extraCls = (extraCls & " diff-deleted-gutter").strip
  let diffInner =
    if vcsNorm == "deleted": vcsDeletedTriangleSvg(darkTheme)
    else: ""
  let diffHtml = "<div class='diff-line" &
    (if vcsNorm == "deleted": " ct-diff-deleted-tri" else: "") &
    "' onmousedown='event.stopPropagation()'>" & diffInner & "</div>"
  "<div class='gutter " & extraCls & "' data-line=" & lineText &
    ">" & runTestHtml & diagHtml & highlight & lineHtml & diffHtml & "</div>"

when defined(js):
  func editorGutterLineHtml*(lineText: cstring; lineClass: cstring = "";
                             runTestHtml: cstring = "";
                             executionLine = false;
                             gutterStyle: cstring = cstring"rail";
                             diagKind: cstring = cstring"";
                             vcsKind: cstring = cstring"";
                             darkTheme = true): cstring =
    ## `editorGutterLineMarkup` as the JavaScript string Monaco's
    ## `lineNumbers` answers.
    cstring(editorGutterLineMarkup($lineText, $lineClass, $runTestHtml,
                                   executionLine, $gutterStyle, $diagKind,
                                   $vcsKind, darkTheme))
