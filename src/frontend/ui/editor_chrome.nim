## ui/editor_chrome.nim — desktop and web bridge for editor gutter, scrollbar
## overview ruler, and status bar configuration, over the shared pure value
## `viewmodels/editor_chrome_settings`.

import std/jsffi

import ../types
import ../lib/logging
import ../lib/monaco_appearance
import ../viewmodel/viewmodels/editor_chrome_settings

export editor_chrome_settings

proc jsNew(): JsObject {.importjs: "({})@".}
proc isNilOrUndef(v: JsObject): bool {.importjs: "(# == null)".}

proc readStr(v: JsObject): string =
  var s: cstring
  {.emit: [s, " = String(", v, ");"].}
  $s

proc readSub(obj: JsObject; key: cstring): JsObject =
  if isNilOrUndef(obj): return nil
  let v = obj[key]
  if isNilOrUndef(v): nil else: v

proc applySection(settings: var EditorChromeSettings; obj: JsObject;
                  prefix: string; keys: openArray[string];
                  problems: var seq[string]) =
  if isNilOrUndef(obj): return
  for key in keys:
    let v = readSub(obj, cstring(key))
    if isNilOrUndef(v): continue
    applyChromeEntry(settings, prefix & key, readStr(v), problems)

proc chromeSettingsOfConfig*(config: Config): tuple[
    settings: EditorChromeSettings; problems: seq[string]] =
  ## Read `editor.scrollbar.*`, `editor.gutter.*`, and `editor.statusBar.*`
  ## from the loaded configuration (js-yaml or bundled defaults).
  result.settings = DefaultEditorChromeSettings
  if config.isNil: return
  let editorBlock = readSub(config.toJs, cstring"editor")
  if isNilOrUndef(editorBlock): return

  let scrollbarObj = readSub(editorBlock, cstring"scrollbar")
  if not isNilOrUndef(scrollbarObj):
    applySection(result.settings, scrollbarObj, "scrollbar.",
                 ["visibility"], result.problems)
    let rulerObj = readSub(scrollbarObj, cstring"overviewRuler")
    if not isNilOrUndef(rulerObj):
      applySection(result.settings, rulerObj, "scrollbar.overviewRuler.",
                   ["enabled", "lanes", "showDiagnostics", "showGitChanges",
                    "showExecutionLine", "showBreakpoints",
                    "showSearchMatches", "showCursor"],
                   result.problems)

  let gutterObj = readSub(editorBlock, cstring"gutter")
  if not isNilOrUndef(gutterObj):
    applySection(result.settings, gutterObj, "gutter.",
                 ["style", "showGitChanges", "showDiagnostics",
                  "showFoldControls", "highlightActiveLineNumber"],
                 result.problems)

  let statusObj = readSub(editorBlock, cstring"statusBar")
  if not isNilOrUndef(statusObj):
    applySection(result.settings, statusObj, "statusBar.",
                 ["visible", "compact", "showDiagnostics", "showCursorPosition",
                  "showDebugPosition", "showGitBranch", "showLanguage",
                  "showEncoding", "showIndentation", "showLineEndings",
                  "showWordWrap", "showKeymapMode"], result.problems)

  let lowLevelObj = readSub(editorBlock, cstring"lowLevel")
  if not isNilOrUndef(lowLevelObj):
    applySection(result.settings, lowLevelObj, "lowLevel.",
                 ["demangleNimIdentifiers"], result.problems)

  # Also accept dotted overrides directly under `editor:`.
  for dotted in [
    "scrollbar.visibility",
    "scrollbar.overviewRuler.enabled",
    "scrollbar.overviewRuler.lanes",
    "scrollbar.overviewRuler.showDiagnostics",
    "scrollbar.overviewRuler.showGitChanges",
    "scrollbar.overviewRuler.showExecutionLine",
    "scrollbar.overviewRuler.showBreakpoints",
    "scrollbar.overviewRuler.showSearchMatches",
    "scrollbar.overviewRuler.showCursor",
    "gutter.style",
    "gutter.showGitChanges",
    "gutter.showDiagnostics",
    "gutter.showFoldControls",
    "gutter.highlightActiveLineNumber",
    "statusBar.visible",
    "statusBar.compact",
    "statusBar.showDiagnostics",
    "statusBar.showCursorPosition",
    "statusBar.showDebugPosition",
    "statusBar.showGitBranch",
    "statusBar.showLanguage",
    "statusBar.showEncoding",
    "statusBar.showIndentation",
    "statusBar.showLineEndings",
    "statusBar.showWordWrap",
    "statusBar.showKeymapMode",
    "lowLevel.demangleNimIdentifiers"
  ]:
    let v = readSub(editorBlock, cstring(dotted))
    if not isNilOrUndef(v):
      applyChromeEntry(result.settings, dotted, readStr(v), result.problems)

proc statusBarSettingsOfConfig*(config: Config): StatusBarConfig =
  chromeSettingsOfConfig(config).settings.statusBar

proc demangleNimIdentifiersOfConfig*(config: Config): bool =
  chromeSettingsOfConfig(config).settings.lowLevel.demangleNimIdentifiers

proc chromeOptionsJs*(settings: EditorChromeSettings): JsObject =
  ## Encode `settings` into the options payload accepted by `SharedEditor` and
  ## Monaco (`updateOptions`).
  let s = settings.normalized
  result = jsNew()
  let sb = jsNew()
  sb["visibility"] = cstring($s.scrollbar.visibility)
  let ruler = jsNew()
  ruler["enabled"] = s.scrollbar.overviewRuler.enabled
  ruler["lanes"] = s.scrollbar.overviewRuler.lanes
  ruler["showDiagnostics"] = s.scrollbar.overviewRuler.showDiagnostics
  ruler["showGitChanges"] = s.scrollbar.overviewRuler.showGitChanges
  ruler["showExecutionLine"] = s.scrollbar.overviewRuler.showExecutionLine
  ruler["showBreakpoints"] = s.scrollbar.overviewRuler.showBreakpoints
  ruler["showSearchMatches"] = s.scrollbar.overviewRuler.showSearchMatches
  ruler["showCursor"] = s.scrollbar.overviewRuler.showCursor
  sb["overviewRuler"] = ruler
  result["ctScrollbar"] = sb

  let gut = jsNew()
  gut["style"] = cstring($s.gutter.style)
  gut["showGitChanges"] = s.gutter.showGitChanges
  gut["showDiagnostics"] = s.gutter.showDiagnostics
  gut["showFoldControls"] = cstring($s.gutter.showFoldControls)
  gut["highlightActiveLineNumber"] = s.gutter.highlightActiveLineNumber
  result["ctGutter"] = gut

  # Standard Monaco equivalents so Monaco-mode editors stay in sync too.
  result["showFoldingControls"] = cstring($s.gutter.showFoldControls)
  result["overviewRulerLanes"] =
    if s.scrollbar.overviewRuler.enabled: s.scrollbar.overviewRuler.lanes else: 0
  result["hideCursorInOverviewRuler"] = not s.scrollbar.overviewRuler.showCursor

proc applyChromeOptions(editor, opts: JsObject)
  {.importjs: "#.updateOptions(#)".}

proc applyEditorChromeSettingsToEditor*(editor: JsObject; settings: EditorChromeSettings) =
  ## Live-apply `EditorChromeSettings` to any mounted editor instance
  ## (`SharedEditor` facade or `Monaco`), installing Monaco nested glyph styles
  ## and updating root `data-ct-gutter-*` attributes cleanly.
  if editor.isNil: return
  let norm = settings.normalized
  applyChromeOptions(editor, chromeOptionsJs(norm))
  installMonacoNestedGlyphStyles()
  let g = norm.gutter
  # Only plain names are substituted inside `emit` backticks, so compute the
  # values first; an expression such as `cstring($g.style)` would be emitted
  # verbatim and throw a ReferenceError in the renderer.
  let gStyle = cstring($g.style)
  let gVcs = g.showGitChanges
  let gDiag = g.showDiagnostics
  let gFold = cstring($g.showFoldControls)
  let gActiveNum = g.highlightActiveLineNumber
  {.emit: """
    (function(ed, style, showVcs, showDiag, foldCtrl, activeNum) {
      if (!ed || typeof ed.getDomNode !== 'function') return;
      var root = ed.getDomNode();
      if (!root || root.classList.contains('ct-shared-editor')) return;
      root.setAttribute('data-ct-gutter-style', style);
      root.setAttribute('data-ct-gutter-git-changes', showVcs ? 'true' : 'false');
      root.setAttribute('data-ct-gutter-diagnostics', showDiag ? 'true' : 'false');
      root.setAttribute('data-ct-fold-controls', foldCtrl);
      root.setAttribute('data-ct-gutter-active-line-number', activeNum ? 'true' : 'false');
    })(`editor`, `gStyle`, `gVcs`, `gDiag`, `gFold`, `gActiveNum`);
  """.}

proc applyEditorChromeToEditor*(data: Data; editor: JsObject) =
  ## Apply configured scrollbar, overview-ruler, and gutter options to a newly
  ## created editor instance (SharedEditor facade or Monaco).
  if editor.isNil: return
  let (settings, problems) = chromeSettingsOfConfig(if data.isNil: nil else: data.config)
  for p in problems:
    cwarn "configuration: " & p
  applyEditorChromeSettingsToEditor(editor, settings)
