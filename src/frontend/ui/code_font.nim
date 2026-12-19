## ui/code_font.nim — the desktop's and the browser build's code face
## (View > Fonts, D-81), over the shared list `viewmodels/code_font_setting`.
##
## * THE STYLESHEETS follow one custom property. Every code rule's
##   `font-family` starts with `var(--ct-code-font, "SpaceMono")`
##   (`styles/components/font_stacks.styl`), so a choice is one property on
##   the root element and no stylesheet is rebuilt.
## * THE EDITORS do not read stylesheets: Monaco, and the shared editor that
##   answers Monaco's options, measure the face they are given as an option.
##   `utils.codeFontFamily` reads `currentCodeFontEditorFamily` here, so every
##   editor made after a choice takes it; the editors already open are told by
##   the desktop's action (`ui_js.selectCodeFont`) once the face has loaded —
##   measured before it loads, the cells would be the fallback's width.
## * THE CHOICE IS REMEMBERED in the renderer's `localStorage`
##   (`CodeFontStorageKey`), as the layout settings and the base keymap are
##   (`ui/layout_preference`): a preference this small needs no file, and a
##   lost or unreadable value is the default, Space Mono.
## * SF MONO is not ours to ship. macOS carries it inside Terminal.app; on a
##   Mac this registers that copy under "SF Mono" (`registerSystemCodeFaces`).
##   Silka Mono is a commercial font: it shows where it is installed, and the
##   stack's Space Mono stands in where it is not.

import std/jsffi

import ../types
import ../viewmodel/viewmodels/code_font_setting

export code_font_setting

proc jsReadCodeFont(key: cstring): cstring {.importjs: """
  (function(k) {
    try {
      if (typeof localStorage === 'undefined' || localStorage === null) return '';
      var v = localStorage.getItem(k);
      return (v === null || v === undefined) ? '' : v;
    } catch (e) { return ''; }
  })(#)""".}

proc jsWriteCodeFont(key, value: cstring) {.importjs: """
  (function(k, v) {
    try {
      if (typeof localStorage === 'undefined' || localStorage === null) return;
      localStorage.setItem(k, v);
    } catch (e) { }
  })(#, #)""".}

proc jsSetCodeFontProperty(stack: cstring) {.importjs: """
  (function(s) {
    if (typeof document === 'undefined' || !document.documentElement) return;
    document.documentElement.style.setProperty('--ct-code-font', s);
  })(#)""".}

proc jsWhenFacesLoaded(face: cstring; then: proc()) {.importjs: """
  (function(face, then) {
    var done = false;
    function finish() { if (!done) { done = true; then(); } }
    if (typeof document === 'undefined' || !document.fonts || !document.fonts.load) {
      finish();
      return;
    }
    // The two weights code is drawn in; the italic follows on first use.
    // A face that cannot load (Silka Mono where it is not installed) settles
    // too, and the editors measure the Space Mono that stands in for it.
    var first = face.split(',')[0];
    Promise.all([
      document.fonts.load('400 16px ' + first),
      document.fonts.load('700 16px ' + first)
    ]).then(finish, finish);
    setTimeout(finish, 3000);
  })(#, #)""".}

proc registerSystemCodeFaces() {.importjs: """
  (function() {
    if (typeof document === 'undefined' || !document.head) return;
    if (document.getElementById('ct-system-code-fonts')) return;
    if (typeof process === 'undefined' || process.platform !== 'darwin') return;
    if (typeof require !== 'function') return;
    var fs = null, url = null;
    try { fs = require('fs'); url = require('url'); } catch (_) { return; }
    // Terminal.app's copy, on every macOS since 10.15 (Catalina). Read where
    // it lies; nothing is copied.
    var dir = '/System/Applications/Utilities/Terminal.app/Contents/Resources/Fonts/';
    var faces = [
      { weight: 400, style: 'normal', file: 'SF-Mono-Regular.otf', ps: 'SFMono-Regular' },
      { weight: 700, style: 'normal', file: 'SF-Mono-Bold.otf', ps: 'SFMono-Bold' },
      { weight: 400, style: 'italic', file: 'SF-Mono-RegularItalic.otf', ps: 'SFMono-RegularItalic' },
      { weight: 700, style: 'italic', file: 'SF-Mono-BoldItalic.otf', ps: 'SFMono-BoldItalic' }
    ];
    var lines = [];
    for (var i = 0; i < faces.length; i++) {
      var f = faces[i];
      var srcs = ["local('" + f.ps + "')"];
      try {
        if (fs.existsSync(dir + f.file)) {
          srcs.push("url('" + url.pathToFileURL(dir + f.file).href + "') format('opentype')");
        }
      } catch (_) {}
      lines.push("@font-face { font-family: 'SF Mono'; font-weight: " + f.weight +
                 "; font-style: " + f.style + "; font-display: swap; src: " +
                 srcs.join(', ') + "; }");
    }
    var st = document.createElement('style');
    st.id = 'ct-system-code-fonts';
    st.textContent = lines.join('\n');
    document.head.appendChild(st);
  })()""".}

proc seqIsNil[T](s: seq[T]): bool {.importjs: "(# == null)".}

var current = -1

proc currentCodeFont*(): int =
  ## The choice in force: the remembered one, read once.
  if current < 0:
    current = codeFontIndexOfLabel($jsReadCodeFont(cstring(CodeFontStorageKey)))
  current

proc currentCodeFontEditorFamily*(): string =
  ## The family list the editors are given for the choice in force.
  codeFontEditorFamily(currentCodeFont())

proc applyCodeFontStyles*() =
  ## Put the choice in force on the page: the system faces registered, the
  ## root's `--ct-code-font` set. Space Mono, the default, sets it too, so the
  ## property is never left from an earlier choice.
  registerSystemCodeFaces()
  jsSetCodeFontProperty(cstring(codeFontStack(currentCodeFont())))

proc setCodeFont*(index: int) =
  ## Make choice `index` the one in force and remember it.
  let i = if index in 0 .. CodeFontChoices.high: index else: DefaultCodeFont
  current = i
  jsWriteCodeFont(cstring(CodeFontStorageKey), cstring(CodeFontChoices[i].label))
  applyCodeFontStyles()

proc whenCodeFontLoaded*(then: proc()) =
  ## `then` once the choice in force has loaded (or could not, or 3 s have
  ## passed): when the editors can measure it.
  jsWhenFacesLoaded(cstring(CodeFontChoices[currentCodeFont()].face), then)

proc markCodeFontChecked*(node: MenuNode; index: int) =
  ## Tick the choice in force in View > Fonts, and only it (the native macOS
  ## menu is built from this tree; the in-page menu asks `isCodeFontChecked`).
  if node.isNil: return
  if node.checkable:
    let i = codeFontIndexOfAction($node.action)
    if i >= 0: node.checked = i == index
  if not seqIsNil(node.elements):
    for child in node.elements:
      markCodeFontChecked(child, index)

proc isCodeFontAction*(node: MenuNode): bool =
  not node.isNil and codeFontIndexOfAction($node.action) >= 0

proc isCodeFontChecked*(node: MenuNode): bool =
  ## Whether `node` is the choice in force.
  codeFontIndexOfAction($node.action) == currentCodeFont()

applyCodeFontStyles()
