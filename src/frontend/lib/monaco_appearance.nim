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

  proc installMonacoGutterSeparator*(editor: JsObject) {.importjs: """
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
        var sepLeft = foldingOn
          ? Math.max(0, Math.round(info.contentLeft) - 19)
          : Math.max(0, Math.round(info.contentLeft) - 1);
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
    ## Mount and synchronize a 1px vertical `.ct-gutter-separator` inside
    ## Monaco's `.margin` matching SharedEditor's gutter divider in both Dark
    ## and Light themes, positioned to the left of the 19px folding lane when
    ## folding is active or at `contentLeft - 1` when folding is off.

func gutterSlot(class: string; guarded = false): string =
  ## One slot of the gutter. A press on the pointer lane or the number reaches
  ## Monaco, which selects the line (Editor-Pane.md MC.5); the VCS lane stops
  ## `mousedown`, because Monaco resolves a press there to its folding band.
  "<div class='" & class & "'" &
    (if guarded: " onmousedown='event.stopPropagation()'" else: "") &
    "></div>"

func editorGutterLineMarkup*(lineText: string; lineClass = "";
                             runTestHtml = ""; executionLine = false): string =
  ## The custom gutter of one editor line: the HTML CodeTracer hands to
  ## Monaco's `lineNumbers` option, which Monaco puts in the line-number
  ## cell (https://microsoft.github.io/monaco-editor/typedoc/interfaces/editor.IEditorOptions.html#lineNumbers).
  ## The stylesheet (`styles/components/text_editor.styl`, `.gutter` and
  ## its lanes) lays the slots out left to right: the run-test slot, the
  ## execution-pointer arrow (`gutter-highlight-active` on the line the
  ## replay is stopped on), the line number and the VCS band, clear of
  ## Monaco's folding lane. The breakpoint and tracepoint marks are not here:
  ## they are Monaco's glyph margin, left of this cell (`ui/trace.updateGlyphMarks`).
  ##
  ## The app's editors (`EditorViewComponent.editorLineNumber`) and the
  ## StoryBook editor build their gutter here, so both draw the same one; the
  ## native story hosts draw the same markup through
  ## `view_vocabulary/editor_frame_view`.
  let highlight =
    if executionLine: gutterSlot("gutter-highlight-active")
    else: gutterSlot("gutter-no-highlight")
  let lineHtml = "<div class='gutter-line'>" & lineText & "</div>"
  # The run slot goes in FIRST, before the highlight, so its `z-index`
  # contest with the current-line arrow is decided by the stylesheet rather
  # than by document order, and the markup reads in the lane order the
  # stylesheet's header describes.
  "<div class='gutter " & lineClass & "' data-line=" & lineText &
    ">" & runTestHtml & highlight & lineHtml &
    gutterSlot("diff-line", guarded = true) & "</div>"

when defined(js):
  func editorGutterLineHtml*(lineText: cstring; lineClass: cstring = "";
                             runTestHtml: cstring = "";
                             executionLine = false): cstring =
    ## `editorGutterLineMarkup` as the JavaScript string Monaco's
    ## `lineNumbers` answers.
    cstring(editorGutterLineMarkup($lineText, $lineClass, $runTestHtml,
                                   executionLine))
